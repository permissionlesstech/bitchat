//
// GossipMessageArchiveTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import Testing
@testable import bitchat

/// The binary archive reader takes the packet count and each length from the
/// file and then reads raw bytes. A damaged file must load as empty.
struct GossipMessageArchiveTests {

    struct DamagedFile: CustomTestStringConvertible, Sendable {
        let testDescription: String
        let bytes: [UInt8]
    }

    private static let magic: [UInt8] = Array("BGMA".utf8)

    private static func be32(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
    }

    static let damagedFiles: [DamagedFile] = [
        DamagedFile(testDescription: "magic only", bytes: magic),
        DamagedFile(testDescription: "count cut off", bytes: magic + [0, 0]),
        DamagedFile(testDescription: "count far above the file size", bytes: magic + be32(.max)),
        DamagedFile(testDescription: "count one above the entries", bytes: magic + be32(2) + be32(1) + [0xAA]),
        DamagedFile(testDescription: "length far above the file size", bytes: magic + be32(1) + be32(.max)),
        DamagedFile(testDescription: "length one byte past the end", bytes: magic + be32(1) + be32(3) + [1, 2]),
        DamagedFile(
            testDescription: "second length cut off",
            bytes: magic + be32(2) + be32(6) + [1, 2, 3, 4, 5, 6] + [0, 0]
        ),
        DamagedFile(testDescription: "bytes after the last packet", bytes: magic + be32(1) + be32(1) + [0xAA, 0xBB])
    ]

    private static func makeFileURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bitchat-gossip-archive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("public-messages.json")
    }

    private static func load(_ bytes: [UInt8]) throws -> [Data] {
        let url = try makeFileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try Data(bytes).write(to: url)
        return GossipMessageArchive(fileURL: url).load()
    }

    @Test(arguments: GossipMessageArchiveTests.damagedFiles)
    func damagedFileLoadsAsEmpty(_ file: DamagedFile) throws {
        #expect(try Self.load(file.bytes).isEmpty)
    }

    @Test func wellFormedFileLoadsItsPackets() throws {
        let bytes = Self.magic + Self.be32(2) + Self.be32(3) + [1, 2, 3] + Self.be32(0)
        #expect(try Self.load(bytes) == [Data([1, 2, 3]), Data()])
    }

    @Test func savedFileCutByOneByteLoadsAsEmpty() throws {
        let url = try Self.makeFileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let archive = GossipMessageArchive(fileURL: url)
        archive.save([Data([1, 2, 3]), Data(repeating: 0x5A, count: 40)])
        #expect(archive.load().count == 2)

        let saved = try Data(contentsOf: url)
        try saved.dropLast().write(to: url)
        #expect(archive.load().isEmpty)
    }
}
