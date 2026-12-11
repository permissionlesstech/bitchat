//
// NostrPeerInteropStoreTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

struct NostrPeerInteropStoreTests {

    private static let recentModeLimit = 1024

    /// A 64-character lowercase hex key that differs for each index.
    private static func floodKey(_ index: Int) -> String {
        let hex = String(index, radix: 16)
        return String(repeating: "0", count: 64 - hex.count) + hex
    }

    @Test func ignoresKeysThatAreNot64Characters() {
        let store = NostrPeerInteropStore()
        let short = String(repeating: "a", count: 63)
        let long = String(repeating: "a", count: 65)

        store.recordMode(.standardNIP17Plaintext, forPubkeyHex: "")
        store.recordMode(.standardNIP17Plaintext, forPubkeyHex: short)
        store.recordMode(.standardNIP17Plaintext, forPubkeyHex: long)

        #expect(store.allModes().isEmpty)
    }

    @Test func storesKeysInLowercase() {
        let store = NostrPeerInteropStore()
        let lower = Self.floodKey(0xabc)

        store.recordMode(.bitchatNIP44v2, forPubkeyHex: lower.uppercased())

        #expect(store.allModes() == [lower: .bitchatNIP44v2])
        #expect(store.mode(forPubkeyHex: lower) == .bitchatNIP44v2)
        #expect(store.mode(forPubkeyHex: lower.uppercased()) == .bitchatNIP44v2)
    }

    @Test func unreferencedModesStayBounded() {
        let store = NostrPeerInteropStore()
        let total = Self.recentModeLimit * 2

        for index in 0..<total {
            store.recordMode(.standardNIP17Plaintext, forPubkeyHex: Self.floodKey(index))
        }

        #expect(store.allModes().count == Self.recentModeLimit)
        #expect(store.mode(forPubkeyHex: Self.floodKey(0)) == nil)
        #expect(store.mode(forPubkeyHex: Self.floodKey(total - 1)) == .standardNIP17Plaintext)
    }

    @Test func recordingAKnownKeyAgainReplacesItsMode() {
        let store = NostrPeerInteropStore()
        for index in 0..<Self.recentModeLimit {
            store.recordMode(.bitchatLegacyV2, forPubkeyHex: Self.floodKey(index))
        }
        let known = Self.floodKey(7)

        store.recordMode(.standardNIP17Plaintext, forPubkeyHex: known.uppercased())

        #expect(store.mode(forPubkeyHex: known) == .standardNIP17Plaintext)
        #expect(store.allModes().count == Self.recentModeLimit)
    }

    /// Any key can send to the account inbox, and each new sender records a
    /// mode. Many new senders must not remove the mode of an earlier contact:
    /// without it, an account thread is no longer an account DM.
    @Test func manyNewSendersKeepAContactsAccountThread() throws {
        let store = NostrPeerInteropStore()
        let contact = try NostrIdentity.generate().publicKeyHex.lowercased()
        let accountThread = PeerID(nostr_: contact)
        let otherAlias = PeerID(str: "1234567890abcdef")
        // A retained chat can learn its mode after the timeline is created.
        store.setModeRetained(true, forPubkeyHex: contact, by: accountThread)
        store.recordMode(.standardNIP17Plaintext, forPubkeyHex: contact)
        store.setModeRetained(true, forPubkeyHex: contact, by: otherAlias)
        store.setModeRetained(false, forPubkeyHex: contact, by: accountThread)

        for index in 0...Self.recentModeLimit {
            store.recordMode(.bitchatNIP44v2, forPubkeyHex: Self.floodKey(index))
        }

        #expect(store.mode(forPubkeyHex: contact) == .standardNIP17Plaintext)
        #expect(
            store.accountDMMode(for: accountThread, mappedPubkey: contact, geohash: nil)
                == .standardNIP17Plaintext
        )
        #expect(store.allModes().count == Self.recentModeLimit + 1)

        store.setModeRetained(false, forPubkeyHex: contact, by: otherAlias)
        for index in 0..<Self.recentModeLimit {
            store.recordMode(.bitchatNIP44v2, forPubkeyHex: Self.floodKey(index + Self.recentModeLimit + 1))
        }
        #expect(store.mode(forPubkeyHex: contact) == nil)
    }

    @Test func panicResetRemovesEveryMode() {
        let store = NostrPeerInteropStore()
        let total = Self.recentModeLimit + 1
        for index in 0..<total {
            store.recordMode(.standardNIP17Plaintext, forPubkeyHex: Self.floodKey(index))
        }

        store.resetForPanic()

        #expect(store.allModes().isEmpty)
        #expect(store.mode(forPubkeyHex: Self.floodKey(0)) == nil)
    }
}
