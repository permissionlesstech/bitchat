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

    /// The store used to hold at most this many modes and dropped an
    /// arbitrary one to add a new key.
    private static let oldModeLimit = 1024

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

    @Test func newKeysPastTheOldLimitKeepEveryEarlierMode() {
        let store = NostrPeerInteropStore()
        let total = Self.oldModeLimit * 2

        for index in 0..<total {
            store.recordMode(.standardNIP17Plaintext, forPubkeyHex: Self.floodKey(index))
        }

        #expect(store.allModes().count == total)
        let missing = (0..<total).filter { store.mode(forPubkeyHex: Self.floodKey($0)) == nil }
        #expect(missing.isEmpty, "\(missing.count) of \(total) modes are missing")
    }

    @Test func recordingAKnownKeyAgainReplacesItsMode() {
        let store = NostrPeerInteropStore()
        for index in 0..<Self.oldModeLimit {
            store.recordMode(.bitchatLegacyV2, forPubkeyHex: Self.floodKey(index))
        }
        let known = Self.floodKey(7)

        store.recordMode(.standardNIP17Plaintext, forPubkeyHex: known.uppercased())

        #expect(store.mode(forPubkeyHex: known) == .standardNIP17Plaintext)
        #expect(store.allModes().count == Self.oldModeLimit)
    }

    /// Any key can send to the account inbox, and each new sender records a
    /// mode. Many new senders must not remove the mode of an earlier contact:
    /// without it, an account thread is no longer an account DM.
    @Test func manyNewSendersKeepAContactsAccountThread() throws {
        let store = NostrPeerInteropStore()
        let contact = try NostrIdentity.generate().publicKeyHex.lowercased()
        let accountThread = PeerID(nostr_: contact)
        store.recordMode(.standardNIP17Plaintext, forPubkeyHex: contact)

        for index in 0...Self.oldModeLimit {
            store.recordMode(.bitchatNIP44v2, forPubkeyHex: Self.floodKey(index))
        }

        #expect(store.mode(forPubkeyHex: contact) == .standardNIP17Plaintext)
        #expect(
            store.accountDMMode(for: accountThread, mappedPubkey: contact, geohash: nil)
                == .standardNIP17Plaintext
        )
        #expect(store.allModes().count == Self.oldModeLimit + 2)
    }

    @Test func panicResetRemovesEveryMode() {
        let store = NostrPeerInteropStore()
        let total = Self.oldModeLimit + 1
        for index in 0..<total {
            store.recordMode(.standardNIP17Plaintext, forPubkeyHex: Self.floodKey(index))
        }

        store.resetForPanic()

        #expect(store.allModes().isEmpty)
        #expect(store.mode(forPubkeyHex: Self.floodKey(0)) == nil)
    }
}
