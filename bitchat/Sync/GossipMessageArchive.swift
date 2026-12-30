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
    private static let binaryMagic: UInt32 = 0x4247_4D41 // "BGMA" v1 length-prefixed binary format
    private let fileURL: URL?

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? Self.defaultFileURL()
    }

    /// Raw binary packets, decoded and freshness-filtered by the caller.
    /// Reads the fast length-prefixed binary format first and transparently
    /// falls back to legacy JSON+Base64 archives.
    func load() -> [Data] {
        guard let fileURL,
              let data = try? Data(contentsOf: fileURL),
              !data.isEmpty else {
            return []
        }
        if let decoded = Self.decodeBinary(data) {
            return decoded
        }
        if let packets = try? JSONDecoder().decode([Data].self, from: data) {
            return packets
        }
        return []
    }

    func save(_ packets: [Data]) {
        guard let fileURL else { return }
        guard !packets.isEmpty else {
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        do {
            let parentDir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: parentDir,
                withIntermediateDirectories: true
            )
            AppSupportFileStore.excludeFromBackup(parentDir)
            let data = Self.encodeBinary(packets)
            var options: Data.WritingOptions = [.atomic]
            #if os(iOS)
            options.insert(.completeFileProtectionUntilFirstUserAuthentication)
            #endif
            try data.write(to: fileURL, options: options)
            AppSupportFileStore.excludeFromBackup(fileURL)
        } catch {
            SecureLogger.error("Failed to persist gossip archive: \(error)", category: .sync)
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
        guard let fileURL else { return true }
        do {
            try FileManager.default.removeItem(at: fileURL)
            return true
        } catch {
            if AppSupportFileStore.isMissingFileError(error) {
                return true
            }
            SecureLogger.error("Failed to wipe gossip archive: \(error)", category: .security)
            return !FileManager.default.fileExists(atPath: fileURL.path)
        }
    }

    /// Panic-wipe hook for callers that don't hold the live instance.
    @discardableResult
    static func wipeDefault() -> Bool {
        guard let url = defaultFileURL(create: false) else { return false }
        return GossipMessageArchive(fileURL: url).wipe()
    }

    private static func defaultFileURL(create: Bool = true) -> URL? {
        guard let base = try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: create
        ) else { return nil }
        return base
            .appendingPathComponent("sync", isDirectory: true)
            .appendingPathComponent("public-messages.json")
    }
}
