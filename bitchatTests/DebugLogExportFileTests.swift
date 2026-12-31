//
// DebugLogExportFileTests.swift
// bitchatTests
//
// The debug log sheet keeps one export file, and Clear and panic wipe delete it.
//

#if DEBUG
import Foundation
import Testing
@testable import bitchat

struct DebugLogExportFileTests {
    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DebugLogExportFileTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func fileNames(in directory: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
    }

    @Test func writeKeepsOneFileAndOverwritesIt() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = DebugLogExportFile.write("first", in: directory)
        let second = DebugLogExportFile.write("second", in: directory)

        #expect(first == second)
        #expect(second?.lastPathComponent == DebugLogExportFile.fileName)
        #expect(try fileNames(in: directory) == [DebugLogExportFile.fileName])
        let url = try #require(second)
        #expect(try String(contentsOf: url, encoding: .utf8) == "second")
    }

    @Test func writeReturnsNilWhenTheDirectoryIsMissing() throws {
        let directory = try makeDirectory()
        try FileManager.default.removeItem(at: directory)

        #expect(DebugLogExportFile.write("text", in: directory) == nil)
    }

    @Test func removeAllDeletesCurrentAndOlderExportsOnly() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let exports = [DebugLogExportFile.fileName, "bitchat-debug-20261130-031358.log"]
        let others = ["other.log", "bitchat-debug.txt", "notes-bitchat-debug.log"]
        for name in exports + others {
            try Data("x".utf8).write(to: directory.appendingPathComponent(name))
        }

        DebugLogExportFile.removeAll(in: directory)

        #expect(try fileNames(in: directory) == Set(others))
    }

    @Test func removeAllIgnoresAMissingDirectory() throws {
        let directory = try makeDirectory()
        try FileManager.default.removeItem(at: directory)

        DebugLogExportFile.removeAll(in: directory)

        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }
}
#endif
