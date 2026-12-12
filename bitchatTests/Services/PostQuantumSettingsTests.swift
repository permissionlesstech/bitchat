//
// PostQuantumSettingsTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import Testing
@testable import bitchat

struct PostQuantumSettingsTests {
    private func makeDefaults() throws -> UserDefaults {
        let suiteName = "PostQuantumSettingsTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    @Test func offIsTheDefaultAndOffersNothing() throws {
        let defaults = try makeDefaults()
        #expect(!PostQuantumSettings.storedEnabled(in: defaults))
        #expect(!PostQuantumSettings.isEnabled(in: defaults))
        #expect(PostQuantumSettings.offeredKEM(in: defaults) == nil)
    }

    @Test func optingInOffersXWingOnlyWhereSupported() throws {
        let defaults = try makeDefaults()
        PostQuantumSettings.setEnabled(true, in: defaults)
        #expect(PostQuantumSettings.storedEnabled(in: defaults))
        #expect(PostQuantumSettings.isEnabled(in: defaults) == XWingNoiseHybridKEM.isSupported)
        let offered = PostQuantumSettings.offeredKEM(in: defaults)
        #expect((offered != nil) == XWingNoiseHybridKEM.isSupported)
        if let offered {
            #expect(offered.suite == XWingNoiseHybridKEM.suiteID)
        }
    }

    @Test func panicWipeTurnsTheOptInBackOff() throws {
        let defaults = try makeDefaults()
        PostQuantumSettings.setEnabled(true, in: defaults)
        PostQuantumSettings.resetForPanic(in: defaults)
        #expect(!PostQuantumSettings.storedEnabled(in: defaults))
        #expect(PostQuantumSettings.offeredKEM(in: defaults) == nil)
    }
}
