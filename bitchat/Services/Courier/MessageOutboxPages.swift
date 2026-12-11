import BitFoundation
import BitLogger
import CryptoKit
import Foundation

/// Large queues use immutable sealed pages. The existing outbox file is the
/// sole commit point: write the changed pages first, atomically replace the
/// sealed index, then retire superseded pages. Called under the store lock.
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
    private var committed: [PeerID: [Page]] = [:]
    private let directory: URL?

    init(fileURL: URL?) {
        directory = fileURL?.appendingPathExtension("pages")
    }

    private func pageStore(_ id: UUID) -> AppSupportFileStore {
        AppSupportFileStore(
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
                    let box = try ChaChaPoly.SealedBox(combined: bytes)
                    let data = try ChaChaPoly.open(box, using: key, authenticating: Data(id.uuidString.utf8))
                    return Page(id: id, messages: try decoder.decode([Message].self, from: data))
                } catch {
                    SecureLogger.error("Unreadable outbox page, recovering remaining pages", category: .courier)
                    return nil
                }
            }
            if !pages.isEmpty { loaded[PeerID(str: peer)] = pages }
        }
        committed = loaded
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
        if snapshot.values.reduce(0, { $0 + $1.count }) <= Self.pageSize {
            let inline = Dictionary(uniqueKeysWithValues: snapshot.map { ($0.key.id, $0.value) })
            let sealed = try ChaChaPoly.seal(encoder.encode(inline), using: key).combined
            try root.writeRaw(sealed, write: writeData)
            if !committed.isEmpty { removeAll() }
            return
        }

        var next: [PeerID: [Page]] = [:]
        var created: [UUID] = []
        do {
            for (peer, messages) in snapshot {
                // Preserve page boundaries by ID. An ACK for the first item
                // must not shift and rewrite every subsequent page.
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
                    let oldPage = previous[messages[start].messageID]
                    start = end
                    if let oldPage, chunk.elementsEqual(oldPage.messages) {
                        pages.append(oldPage)
                        continue
                    }
                    let id = UUID()
                    let page = Page(id: id, messages: Array(chunk))
                    let data = try encoder.encode(page.messages)
                    let sealed = try ChaChaPoly.seal(data, using: key, authenticating: Data(id.uuidString.utf8))
                    created.append(id)
                    try pageStore(id).writeRaw(sealed.combined, write: writeData)
                    pages.append(page)
                }
                next[peer] = pages
            }
            let index = Index(pagesByPeer: Dictionary(uniqueKeysWithValues: next.map { ($0.key.id, $0.value.map(\.id)) }))
            let sealed = try ChaChaPoly.seal(encoder.encode(index), using: key).combined
            try root.writeRaw(sealed, write: writeData)
        } catch {
            remove(created)
            throw error
        }

        let live = Set(next.values.joined().map(\.id))
        remove(committed.values.joined().map(\.id).filter { !live.contains($0) })
        committed = next
    }

    mutating func removeAll() {
        committed.removeAll()
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private func remove(_ ids: [UUID]) {
        guard let directory else { return }
        for id in ids {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(id.uuidString))
        }
    }
}
