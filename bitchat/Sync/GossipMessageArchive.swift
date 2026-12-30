//
// GossipMessageArchive.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitLogger
import Foundation

/// Disk persistence for the gossip-sync public message store, so the recent
/// public history a device carries survives app restarts. This is what lets
/// a phone act as a town crier: walk between two mesh partitions (or relaunch
/// hours later) and sync the room's backlog to whoever missed it.
///
/// Contents are signed public broadcasts — already visible to anyone in radio
/// range — so file protection (no additional sealing) is the right at-rest
/// posture. Wiped on panic.
final class GossipMessageArchive {
    enum LoadResult {
        case loaded([Data])
        case missing
        case unavailable
    }

    private static let binaryMagic: UInt32 = 0x4247_4D41 // "BGMA" v1 length-prefixed binary format
    private let fileStore: AppSupportFileStore

    init(fileURL: URL? = nil) {
        self.fileStore = AppSupportFileStore(
            fileURL: fileURL,
            subdirectory: "sync",
            fileName: "public-messages.json",
            protection: .untilFirstUserAuthentication
        )
    }

    #if DEBUG
    /// Raw binary packets, decoded and freshness-filtered by the caller.
    /// Reads the fast length-prefixed binary format first and transparently
    /// falls back to legacy JSON+Base64 archives.
    func load() -> [Data] {
        switch loadWithStatus() {
        case .loaded(let packets):
            return packets
        case .missing, .unavailable:
            return []
        }
    }
    #endif

    /// Distinguishes an absent archive from a protected file that is
    /// temporarily unreadable (such as an iOS wake before first unlock), so
    /// callers never clobber an unread archive with a fresh snapshot.
    func loadWithStatus() -> LoadResult {
        guard let fileURL = fileStore.fileURL else {
            return .missing
        }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            if AppSupportFileStore.isMissingFileError(error) {
                return .missing
            }
            SecureLogger.warning(
                "Gossip archive unavailable; deferring load until protected data is available: \(error)",
                category: .sync
            )
            return .unavailable
        }
        fileStore.migrateProtectionIfNeeded(logContext: "gossip archive")
        if let decoded = Self.decodeBinary(data) {
            return .loaded(decoded)
        }
        if let packets = try? JSONDecoder().decode([Data].self, from: data) {
            return .loaded(packets)
        }
        if !data.isEmpty {
            SecureLogger.warning("Failed to decode gossip archive (\(data.count) bytes)", category: .sync)
        }
        return .loaded([])
    }

    @discardableResult
    func save(_ packets: [Data]) -> Bool {
        guard fileStore.fileURL != nil else { return true }
        guard !packets.isEmpty else {
            return wipe()
        }
        do {
            try fileStore.writeRaw(Self.encodeBinary(packets))
            return true
        } catch {
            SecureLogger.error("Failed to persist gossip archive: \(error)", category: .sync)
            return false
        }
    }

    private static func encodeBinary(_ packets: [Data]) -> Data {
        var totalSize = 8
        for pkt in packets {
            totalSize += 4 + pkt.count
        }
        var out = Data()
        out.reserveCapacity(totalSize)
        var magicBE = binaryMagic.bigEndian
        withUnsafeBytes(of: &magicBE) { out.append($0.bindMemory(to: UInt8.self)) }
        var countBE = UInt32(packets.count).bigEndian
        withUnsafeBytes(of: &countBE) { out.append($0.bindMemory(to: UInt8.self)) }
        for pkt in packets {
            var lenBE = UInt32(pkt.count).bigEndian
            withUnsafeBytes(of: &lenBE) { out.append($0.bindMemory(to: UInt8.self)) }
            out.append(pkt)
        }
        return out
    }

    private static func decodeBinary(_ data: Data) -> [Data]? {
        guard data.count >= 8 else { return nil }
        return data.withUnsafeBytes { raw -> [Data]? in
            guard let base = raw.baseAddress else { return nil }
            let magic = raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self).bigEndian
            guard magic == binaryMagic else { return nil }
            let count = Int(raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self).bigEndian)
            // Sanity bound: every entry takes at least 4 bytes for length.
            guard count >= 0, count <= (raw.count - 8) / 4 else { return nil }
            var packets: [Data] = []
            packets.reserveCapacity(count)
            var offset = 8
            for _ in 0..<count {
                guard offset + 4 <= raw.count else { return nil }
                let len = Int(raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self).bigEndian)
                offset += 4
                guard len >= 0, offset + len <= raw.count else { return nil }
                packets.append(Data(bytes: base.advanced(by: offset), count: len))
                offset += len
            }
            guard offset == raw.count else { return nil }
            return packets
        }
    }

    /// Panic wipe: removes the archived public-message file and returns `true`
    /// only when the file is confirmed absent on disk.
    @discardableResult
    func wipe() -> Bool {
        fileStore.removeVerifyingAbsence()
    }

    /// Panic-wipe hook for callers that don't hold the live instance.
    @discardableResult
    static func wipeDefault() -> Bool {
        let archive = GossipMessageArchive()
        return archive.fileStore.fileURL != nil && archive.wipe()
    }
}
