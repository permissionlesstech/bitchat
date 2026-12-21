//
// NostrProcessedEventStoreRecoveryTests.swift
// bitchatTests
//
// Regression tests for a damaged append-only log: a record that is not valid
// UTF-8, and a last record cut short by a crash in the middle of an append.
// This is free and unencumbered software released into the public domain.
//

import Foundation
import Testing
@testable import bitchat

@Suite("Nostr Processed Event Store Recovery")
struct NostrProcessedEventStoreRecoveryTests {
    private func makeFileURL(_ prefix: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString).json")
    }

    /// Three good records with one record of invalid UTF-8 in the middle.
    private func writeLogWithDamagedMiddleRecord(to fileURL: URL) throws {
        var data = Data("evt-1\nevt-2\n".utf8)
        data.append(contentsOf: [0xFF, 0xFE, 0x0A])
        data.append(Data("evt-3\n".utf8))
        try data.write(to: fileURL, options: [.atomic])
    }

    @Test func load_keepsValidRecordsAroundDamagedRecord() throws {
        let fileURL = makeFileURL("nostr-damaged-load")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        try writeLogWithDamagedMiddleRecord(to: fileURL)

        #expect(NostrProcessedEventStore(fileURL: fileURL).load() == ["evt-1", "evt-2", "evt-3"])
    }

    @Test func append_rewritesDamagedLogSoLaterLaunchesRecover() throws {
        let fileURL = makeFileURL("nostr-damaged-append")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        try writeLogWithDamagedMiddleRecord(to: fileURL)

        let store = NostrProcessedEventStore(fileURL: fileURL)
        store.append(["evt-4"], cap: 100)
        #expect(store.load() == ["evt-1", "evt-2", "evt-3", "evt-4"])

        // The damaged bytes are gone from disk, not only skipped at load.
        let onDisk = try Data(contentsOf: fileURL)
        #expect(String(bytes: onDisk, encoding: .utf8) == "evt-1\nevt-2\nevt-3\nevt-4\n")
        #expect(NostrProcessedEventStore(fileURL: fileURL).load() == ["evt-1", "evt-2", "evt-3", "evt-4"])
    }

    /// A crash in the middle of an append leaves no final newline.
    @Test(arguments: [
        (log: "evt-1\nevt-2\npart", intact: ["evt-1", "evt-2"]),
        (log: "part", intact: [])
    ])
    func append_afterTornTailDropsPartialRecord(log: String, intact: [String]) throws {
        let fileURL = makeFileURL("nostr-torn-tail")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        try Data(log.utf8).write(to: fileURL, options: [.atomic])

        let store = NostrProcessedEventStore(fileURL: fileURL)
        #expect(store.load() == intact)
        store.append(["evt-3"], cap: 100)
        // Reading through the same store waits for the append to finish.
        #expect(store.load() == intact + ["evt-3"])

        #expect(NostrProcessedEventStore(fileURL: fileURL).load() == intact + ["evt-3"])
    }

    @Test func append_toIntactLogStaysAppendOnly() throws {
        let fileURL = makeFileURL("nostr-intact-append")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        // A full rewrite would drop the repeated line; a plain append keeps it.
        try Data("evt-1\nevt-1\n".utf8).write(to: fileURL, options: [.atomic])

        let store = NostrProcessedEventStore(fileURL: fileURL)
        store.append(["evt-2"], cap: 100)
        #expect(store.load() == ["evt-1", "evt-2"])

        let onDisk = try Data(contentsOf: fileURL)
        #expect(String(bytes: onDisk, encoding: .utf8) == "evt-1\nevt-1\nevt-2\n")
    }
}
