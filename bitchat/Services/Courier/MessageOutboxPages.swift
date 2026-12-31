import BitFoundation
import BitLogger
import BitNostrCore
import CryptoKit
import Foundation

/// Each save has one atomic commit point. Replace a single sealed page if
/// the index stays identical. Otherwise stage new pages, commit the index,
/// then retire superseded pages. Called under the store lock.
struct MessageOutboxPages {
    typealias Snapshot = MessageOutboxStore.Snapshot
    typealias Message = MessageOutboxStore.QueuedMessage

    private struct Index: Codable {
        let pagesByPeer: [String: [UUID]]
    }

    private struct Page {
        let id: UUID
        let messages: [Message]
    }

    private static let pageSize = 12
    // Allow one extra page inline while peers average fewer than two DMs.
    // Keep an existing page layout until the queue fits in one page again.
    private static let sparseInlineLimit = 2 * pageSize
    private var committed: [PeerID: [Page]] = [:]
    private var needsIndexRepair = false
    private let directory: URL?

    init(fileURL: URL?) {
        directory = fileURL?.appendingPathExtension("pages")
    }

    private func pageStore(_ id: UUID) -> AppSupportFileStore {
        AppSupportFileStore(
            persistsToDisk: directory != nil,
            fileURL: directory?.appendingPathComponent(id.uuidString),
            subdirectory: "courier",
            fileName: id.uuidString,
            protection: .untilFirstUserAuthentication
        )
    }

    /// Old files and small queues contain the original inline dictionary.
    /// An index contains only random page IDs inside the sealed root file.
    mutating func read(
        _ plaintext: Data, key: SymmetricKey, readData: (URL) throws -> Data
    ) throws -> Snapshot {
        let decoder = JSONDecoder()
        guard let index = try? decoder.decode(Index.self, from: plaintext) else {
            let inline = try decoder.decode([String: [Message]].self, from: plaintext)
            removeAll()
            var snapshot: Snapshot = [:]
            for (peer, queue) in inline where !queue.isEmpty {
                snapshot[PeerID(str: peer)] = queue
            }
            return snapshot
        }

        var loaded: [PeerID: [Page]] = [:]
        for (peer, ids) in index.pagesByPeer {
            let pages = try ids.compactMap { id -> Page? in
                guard let url = pageStore(id).fileURL else { throw CocoaError(.fileNoSuchFile) }
                let bytes: Data
                do {
                    bytes = try readData(url)
                } catch {
                    // Locked or temporarily unavailable files defer the whole
                    // load. A permanently missing page cannot block new mail.
                    guard AppSupportFileStore.isMissingFileError(error) else { throw error }
                    SecureLogger.error("Outbox page missing, recovering remaining pages", category: .courier)
                    return nil
                }
                do {
                    let messages = try SealedEnvelopeCodec.openJSON(
                        [Message].self,
                        from: bytes,
                        using: key,
                        aad: Data(id.uuidString.utf8),
                        decoder: decoder
                    )
                    return Page(id: id, messages: messages)
                } catch {
                    SecureLogger.error("Unreadable outbox page, recovering remaining pages", category: .courier)
                    return nil
                }
            }
            if !pages.isEmpty { loaded[PeerID(str: peer)] = pages }
        }
        committed = loaded
        needsIndexRepair = index.pagesByPeer.values.reduce(0) { $0 + $1.count }
            != loaded.values.reduce(0) { $0 + $1.count }
        // A crash on either side of the index replacement can strand pages.
        if let directory, let files = try? FileManager.default.contentsOfDirectory(atPath: directory.path) {
            let live = Set(loaded.values.joined().map(\.id))
            remove(files.compactMap(UUID.init(uuidString:)).filter { !live.contains($0) })
        }
        return loaded.mapValues { $0.flatMap(\.messages) }
    }

    mutating func write(
        _ snapshot: Snapshot, key: SymmetricKey, root: AppSupportFileStore,
        writeData: (Data, URL, Data.WritingOptions) throws -> Void
    ) throws {
        let encoder = JSONEncoder()
        let total = snapshot.values.reduce(0) { $0 + $1.count }
        let keepInline = committed.isEmpty && total <= Self.sparseInlineLimit && total < 2 * snapshot.count
        if total <= Self.pageSize || keepInline {
            let inline = Dictionary(uniqueKeysWithValues: snapshot.map { ($0.key.id, $0.value) })
            let sealed = try SealedEnvelopeCodec.sealJSON(inline, using: key, encoder: encoder)
            try root.writeRaw(sealed, write: writeData)
            if !committed.isEmpty { removeAll() }
            return
        }

        func writePage(_ page: Page) throws {
            let sealed = try SealedEnvelopeCodec.sealJSON(
                page.messages,
                using: key,
                aad: Data(page.id.uuidString.utf8),
                encoder: encoder
            )
            try pageStore(page.id).writeRaw(sealed, write: writeData)
        }

        let (next, changes) = plan(snapshot)
        // A growing tail or a receipt often changes just one page. Keep
        // that page's identity only when every other reference, including
        // its position and peer, is unchanged. No index write is needed.
        if !needsIndexRepair, changes.count == 1, let change = changes.first,
           let previous = committed[change.peer], sameIndex(as: next, replacing: change) {
            let replacement = Page(id: previous[change.offset].id, messages: change.page.messages)
            try writePage(replacement)
            committed[change.peer]?[change.offset] = replacement
            return
        }
        if changes.isEmpty, !needsIndexRepair, sameIndex(as: next) { return }

        var created: [UUID] = []
        do {
            for change in changes {
                created.append(change.page.id)
                try writePage(change.page)
            }
            let index = Index(pagesByPeer: Dictionary(uniqueKeysWithValues: next.map { ($0.key.id, $0.value.map(\.id)) }))
            let sealed = try SealedEnvelopeCodec.sealJSON(index, using: key, encoder: encoder)
            try root.writeRaw(sealed, write: writeData)
        } catch {
            remove(created)
            throw error
        }

        let live = Set(next.values.joined().map(\.id))
        remove(committed.values.joined().map(\.id).filter { !live.contains($0) })
        committed = next
        needsIndexRepair = false
    }

    private func sameIndex(as next: [PeerID: [Page]], replacing change: Change? = nil) -> Bool {
        guard next.count == committed.count else { return false }
        return next.allSatisfy { peer, pages in
            guard let old = committed[peer], old.count == pages.count else { return false }
            return pages.indices.allSatisfy { i in
                pages[i].id == old[i].id || (peer == change?.peer && i == change?.offset)
            }
        }
    }

    private typealias Change = (peer: PeerID, offset: Int, page: Page)

    /// Preserve page boundaries by ID so an acknowledgment at the front
    /// of a queue leaves later pages intact.
    private func plan(_ snapshot: Snapshot) -> ([PeerID: [Page]], [Change]) {
        var next: [PeerID: [Page]] = [:]
        var changes: [Change] = []
        for (peer, messages) in snapshot {
            var previous: [String: Page] = [:]
            for page in committed[peer] ?? [] {
                if let first = page.messages.first { previous[first.messageID] = page }
            }
            var pages: [Page] = []
            var start = 0
            while start < messages.count {
                var end = start + 1
                while end < messages.count && end - start < Self.pageSize && previous[messages[end].messageID] == nil {
                    end += 1
                }
                let chunk = messages[start..<end]
                if let old = previous[messages[start].messageID], chunk.elementsEqual(old.messages) {
                    pages.append(old)
                } else {
                    let page = Page(id: UUID(), messages: Array(chunk))
                    changes.append((peer, pages.count, page))
                    pages.append(page)
                }
                start = end
            }
            next[peer] = pages
        }
        return (next, changes)
    }

    mutating func removeAll() {
        committed.removeAll()
        needsIndexRepair = false
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private func remove(_ ids: [UUID]) {
        guard let directory else { return }
        for id in ids {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(id.uuidString))
        }
    }
}
