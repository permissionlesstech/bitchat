//
// NostrProfileStoreTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Combine
import Foundation
import Testing
@testable import bitchat

@Suite("NostrProfileStore Tests")
@MainActor
struct NostrProfileStoreTests {

    @Test("saveAndPublishOwnProfile persists to Keychain, publishes kind-0 only when enabled, and disablePublicHandle turns it off")
    func ownProfilePersistPublishAndDisable() throws {
        let keychain = MockKeychain()
        let identity = try NostrIdentity.generate()
        var sentEvents: [NostrEvent] = []

        let deps = NostrProfileStoreDependencies(
            subscribe: { _, _, _, _ in },
            unsubscribe: { _ in },
            sendEvent: { sentEvents.append($0) },
            currentIdentity: { identity },
            now: Date.init
        )
        let store = NostrProfileStore(keychain: keychain, dependencies: deps)

        // Saving while disabled persists locally without broadcasting kind-0.
        let disabledProfile = NostrProfileStore.OwnPublicProfile(
            isEnabled: false,
            displayName: "Jack",
            about: "mesh builder",
            nip05: "jack@example.com"
        )
        #expect(store.saveAndPublishOwnProfile(disabledProfile))
        #expect(sentEvents.isEmpty)
        #expect(!store.isPublicHandleEnabled)

        // Enabling publishes a signed kind-0 metadata event and caches it locally.
        var enabledProfile = disabledProfile
        enabledProfile.isEnabled = true
        #expect(store.saveAndPublishOwnProfile(enabledProfile))
        #expect(sentEvents.count == 1)
        #expect(sentEvents[0].kind == NostrProtocol.EventKind.metadata.rawValue)
        #expect(store.isPublicHandleEnabled)
        #expect(store.displayName(for: identity.publicKeyHex, fallbackNickname: "fallback") == "Jack")

        // Reloading a fresh store restores the persisted profile from Keychain.
        let reloaded = NostrProfileStore(keychain: keychain, dependencies: deps)
        #expect(reloaded.ownProfile == enabledProfile)

        // Disabling updates Keychain without emitting a new relay event.
        reloaded.disablePublicHandle()
        #expect(!reloaded.isPublicHandleEnabled)
        #expect(sentEvents.count == 1)

        // Missing identity returns false when enabled.
        let noIDStore = NostrProfileStore(
            keychain: MockKeychain(),
            dependencies: NostrProfileStoreDependencies(
                subscribe: { _, _, _, _ in },
                unsubscribe: { _ in },
                sendEvent: { _ in },
                currentIdentity: { nil },
                now: Date.init
            )
        )
        #expect(!noIDStore.saveAndPublishOwnProfile(enabledProfile))
    }

    @Test("Locked Keychain at launch prevents overwriting persisted profile")
    func lockedKeychainAtLaunchDefersWrites() throws {
        let keychain = MockKeychain()
        let identity = try NostrIdentity.generate()
        let deps = NostrProfileStoreDependencies(
            subscribe: { _, _, _, _ in },
            unsubscribe: { _ in },
            sendEvent: { _ in },
            currentIdentity: { identity },
            now: Date.init
        )

        let initial = NostrProfileStore(keychain: keychain, dependencies: deps)
        let saved = NostrProfileStore.OwnPublicProfile(isEnabled: true, displayName: "Original", about: "", nip05: "")
        #expect(initial.saveAndPublishOwnProfile(saved))

        // Simulate locked Keychain on relaunch.
        keychain.simulatedGenericReadError = .deviceLocked
        let locked = NostrProfileStore(keychain: keychain, dependencies: deps)
        #expect(!locked.isPublicHandleEnabled)

        // Calling disablePublicHandle while locked must NOT clobber the stored Keychain entry.
        locked.disablePublicHandle()

        keychain.simulatedGenericReadError = nil
        let recovered = NostrProfileStore(keychain: keychain, dependencies: deps)
        #expect(recovered.ownProfile == saved)
    }

    @Test("ensureProfiles batches fetches, enforces cooldown, and retries offline EOSE when relays connect")
    func ensureProfilesCooldownAndOfflineRetry() async throws {
        let peerA = try NostrIdentity.generate()
        let peerB = try NostrIdentity.generate()
        let connectivity = CurrentValueSubject<Bool, Never>(false)
        var relayConnected = false
        var subscribeCalls: [(subID: String, authors: [String])] = []
        var unsubscribedIDs: [String] = []

        let deps = NostrProfileStoreDependencies(
            subscribe: { filter, id, handler, onEOSE in
                subscribeCalls.append((id, filter.authors ?? []))
                if relayConnected {
                    if let ev = try? NostrProtocol.createMetadataEvent(
                        profile: NostrProtocol.ProfileMetadata(name: "Alice", displayName: "Alice", about: nil, nip05: nil),
                        senderIdentity: peerA,
                        createdAt: Date()
                    ) {
                        handler(ev)
                    }
                }
                onEOSE?()
            },
            unsubscribe: { unsubscribedIDs.append($0) },
            sendEvent: { _ in },
            currentIdentity: { nil },
            now: Date.init,
            isAnyDefaultRelayConnected: { relayConnected },
            defaultRelayConnectedUpdates: { connectivity.eraseToAnyPublisher() }
        )

        let store = NostrProfileStore(keychain: MockKeychain(), dependencies: deps)

        // First request while offline: EOSE fires with 0 responses -> clears cooldown & schedules connectivity retry.
        store.ensureProfiles(for: [peerA.publicKeyHex.uppercased(), peerA.publicKeyHex, "bad-hex", peerB.publicKeyHex])
        #expect(subscribeCalls.count == 1)
        #expect(Set(subscribeCalls[0].authors) == Set([peerA.publicKeyHex, peerB.publicKeyHex]))
        #expect(unsubscribedIDs.count == 1)

        // Relay comes online -> connectivity retry flushes automatically and hydrates Alice's profile.
        relayConnected = true
        connectivity.send(true)
        let retried = await TestHelpers.waitUntil({ subscribeCalls.count == 2 }, timeout: TestConstants.longTimeout)
        #expect(retried)
        #expect(store.displayName(for: peerA.publicKeyHex, fallbackNickname: "old") == "Alice")
        #expect(store.displayName(for: peerB.publicKeyHex, fallbackNickname: "BobFallback") == "BobFallback")
        #expect(store.displayName(for: peerB.publicKeyHex, fallbackNickname: "   ") == "anon")

        // Immediate repeat request within cooldown is skipped.
        store.ensureProfiles(for: [peerA.publicKeyHex])
        #expect(subscribeCalls.count == 2)
    }

    @Test("ingestMetadataEvent enforces timestamp monotonicity and resetForPanic wipes state")
    func metadataMonotonicityAndPanicWipe() throws {
        let keychain = MockKeychain()
        let peer = try NostrIdentity.generate()
        let now = Date()
        var unsubscribed: [String] = []

        let store = NostrProfileStore(
            keychain: keychain,
            dependencies: NostrProfileStoreDependencies(
                subscribe: { _, _, _, _ in },
                unsubscribe: { unsubscribed.append($0) },
                sendEvent: { _ in },
                currentIdentity: { peer },
                now: { now }
            )
        )

        let newer = try NostrProtocol.createMetadataEvent(
            profile: NostrProtocol.ProfileMetadata(name: "NewName", displayName: "NewName", about: nil, nip05: nil),
            senderIdentity: peer,
            createdAt: now
        )
        let older = try NostrProtocol.createMetadataEvent(
            profile: NostrProtocol.ProfileMetadata(name: "OldName", displayName: "OldName", about: nil, nip05: nil),
            senderIdentity: peer,
            createdAt: now.addingTimeInterval(-60)
        )

        store.ingestMetadataEvent(newer)
        #expect(store.displayName(for: peer.publicKeyHex, fallbackNickname: nil) == "NewName")

        // Older metadata event must not overwrite newer one.
        store.ingestMetadataEvent(older)
        #expect(store.displayName(for: peer.publicKeyHex, fallbackNickname: nil) == "NewName")

        // Active subscription + persisted own profile are cleaned up on resetForPanic.
        _ = store.saveAndPublishOwnProfile(.init(isEnabled: true, displayName: "Me", about: "", nip05: ""))
        store.ensureProfiles(for: [String(repeating: "a", count: 64)])
        store.resetForPanic()

        #expect(store.profiles.isEmpty)
        #expect(!store.isPublicHandleEnabled)
        #expect(!unsubscribed.isEmpty)
    }

    @Test func ingestDropsTheOldestProfilePastTheCap() throws {
        let store = NostrProfileStore(
            keychain: MockKeychain(),
            dependencies: NostrProfileStoreDependencies(
                subscribe: { _, _, _, _ in },
                unsubscribe: { _ in },
                sendEvent: { _ in },
                currentIdentity: { nil },
                now: { Date(timeIntervalSince1970: 1_700_000_000) }
            )
        )
        for index in 0...500 {
            let pubkey = String(format: "%064x", index)
            let body = try JSONSerialization.data(withJSONObject: ["name": "n\(index)"])
            let content = String(data: body, encoding: .utf8)!
            let eventJSON = try JSONSerialization.data(withJSONObject: [
                "id": String(repeating: "a", count: 64),
                "pubkey": pubkey,
                "created_at": 1_700_000_000,
                "kind": 0,
                "tags": [] as [[String]],
                "content": content,
                "sig": String(repeating: "b", count: 128)
            ])
            let event = try JSONDecoder().decode(NostrEvent.self, from: eventJSON)
            store.ingestMetadataEvent(event)
        }
        #expect(store.profiles[String(format: "%064x", 0)] == nil)
        #expect(store.displayName(for: String(format: "%064x", 500), fallbackNickname: nil) == "n500")
        #expect(store.profiles.count == 500)
    }

    @Test func ingestOfTheSamePubkeyDoesNotEvictAnotherProfile() throws {
        let store = NostrProfileStore(
            keychain: MockKeychain(),
            dependencies: NostrProfileStoreDependencies(
                subscribe: { _, _, _, _ in },
                unsubscribe: { _ in },
                sendEvent: { _ in },
                currentIdentity: { nil },
                now: { Date(timeIntervalSince1970: 1_700_000_000) }
            )
        )
        func event(pubkey: String, name: String, createdAt: Int) throws -> NostrEvent {
            let body = try JSONSerialization.data(withJSONObject: ["name": name])
            let content = String(data: body, encoding: .utf8)!
            let eventJSON = try JSONSerialization.data(withJSONObject: [
                "id": String(repeating: "a", count: 64),
                "pubkey": pubkey,
                "created_at": createdAt,
                "kind": 0,
                "tags": [] as [[String]],
                "content": content,
                "sig": String(repeating: "b", count: 128)
            ])
            return try JSONDecoder().decode(NostrEvent.self, from: eventJSON)
        }
        let first = String(repeating: "1", count: 64)
        let second = String(repeating: "2", count: 64)
        store.ingestMetadataEvent(try event(pubkey: first, name: "one", createdAt: 10))
        store.ingestMetadataEvent(try event(pubkey: second, name: "two", createdAt: 11))
        store.ingestMetadataEvent(try event(pubkey: first, name: "one-b", createdAt: 12))
        #expect(store.profiles[second] != nil)
        #expect(store.displayName(for: first, fallbackNickname: nil) == "one-b")
    }
}
