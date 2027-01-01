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

    @Test("A lookup that had no socket is sent again when default relays become usable, while its own pool is still down")
    func ensureProfilesRetriesWhenRelaysBecomeUsableBeforeItsPoolConnects() async throws {
        let peer = try NostrIdentity.generate()
        let relaysBecameUsable = PassthroughSubject<Bool, Never>()
        var lookupPoolConnected = false
        var subscribeCalls = 0

        let deps = NostrProfileStoreDependencies(
            subscribe: { _, _, handler, onEOSE in
                subscribeCalls += 1
                if subscribeCalls >= 2 {
                    // The second request opens its pool and gets an answer.
                    lookupPoolConnected = true
                    if let event = try? NostrProtocol.createMetadataEvent(
                        profile: NostrProtocol.ProfileMetadata(name: "Alice", displayName: "Alice", about: nil, nip05: nil),
                        senderIdentity: peer,
                        createdAt: Date()
                    ) {
                        handler(event)
                    }
                }
                onEOSE?()
            },
            unsubscribe: { _ in },
            sendEvent: { _ in },
            currentIdentity: { nil },
            now: Date.init,
            isAnyDefaultRelayConnected: { lookupPoolConnected },
            defaultRelayConnectedUpdates: { relaysBecameUsable.eraseToAnyPublisher() }
        )
        let store = NostrProfileStore(keychain: MockKeychain(), dependencies: deps)

        // The network gate is closed: the request gets an empty EOSE and opens no pool.
        store.ensureProfiles(for: [peer.publicKeyHex])
        #expect(subscribeCalls == 1)

        // The gate opens and the DM pool connects. The lookup pool is still
        // down, and only a new request can open it.
        relaysBecameUsable.send(true)
        let retried = await TestHelpers.waitUntil({ subscribeCalls == 2 }, timeout: TestConstants.settleTimeout)
        #expect(retried)
        #expect(store.displayName(for: peer.publicKeyHex, fallbackNickname: "old") == "Alice")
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

    @Test("Decode failures block disablePublicHandle without retrying until explicit save or panic reset")
    func decodeFailureBlocksDisableUntilExplicitSaveOrPanicReset() throws {
        let identity = try NostrIdentity.generate()
        let replacement = NostrProfileStore.OwnPublicProfile(
            isEnabled: true, displayName: "New Name", about: "bio", nip05: "new@example.com"
        )
        var expectedDisabled = replacement
        expectedDisabled.isEnabled = false
        let payloads: [Data] = [
            Data("not-json".utf8),
            Data(),
            Data("{\"isEnabled\":true,\"displayName\":\"MissingFields\"}".utf8)
        ]

        for payload in payloads {
            let keychain = MockKeychain()
            keychain.save(key: Self.profileStorageKey, data: payload, service: Self.profileServiceKey, accessible: nil)
            var sentEvents: [NostrEvent] = []
            let deps = Self.makeDeps(identity: identity, onSend: { sentEvents.append($0) })

            let store = NostrProfileStore(keychain: keychain, dependencies: deps)
            #expect(keychain.loadCallCount == 1)
            #expect(!store.isPublicHandleEnabled)

            // Read-modify-write disable must neither retry nor overwrite unreadable bytes.
            store.disablePublicHandle()
            #expect(keychain.loadCallCount == 1)
            #expect(keychain.load(key: Self.profileStorageKey, service: Self.profileServiceKey) == payload)

            // Explicit full-profile save heals decodeFailure -> loaded without an extra read.
            let readsBeforeSave = keychain.loadCallCount
            #expect(store.saveAndPublishOwnProfile(replacement))
            #expect(keychain.loadCallCount == readsBeforeSave)
            #expect(sentEvents.count == 1)
            #expect(store.ownProfile == replacement)
            #expect(NostrProfileStore(keychain: keychain, dependencies: deps).ownProfile == replacement)

            // Subsequent disablePublicHandle now persists normally.
            store.disablePublicHandle()
            #expect(store.ownProfile == expectedDisabled)
            #expect(NostrProfileStore(keychain: keychain, dependencies: deps).ownProfile == expectedDisabled)
        }

        // Panic reset clears decodeFailure back to loaded and removes unreadable bytes.
        let panicKeychain = MockKeychain()
        let broken = Data("broken".utf8)
        panicKeychain.save(key: Self.profileStorageKey, data: broken, service: Self.profileServiceKey, accessible: nil)
        let panicDeps = Self.makeDeps(identity: identity)
        let panicStore = NostrProfileStore(keychain: panicKeychain, dependencies: panicDeps)
        panicStore.disablePublicHandle()
        #expect(panicKeychain.load(key: Self.profileStorageKey, service: Self.profileServiceKey) == broken)

        panicStore.resetForPanic()
        #expect(panicKeychain.load(key: Self.profileStorageKey, service: Self.profileServiceKey) == nil)
        panicStore.disablePublicHandle()
        #expect(panicKeychain.load(key: Self.profileStorageKey, service: Self.profileServiceKey) != nil)
        #expect(panicStore.saveAndPublishOwnProfile(replacement))
        #expect(NostrProfileStore(keychain: panicKeychain, dependencies: panicDeps).ownProfile == replacement)
    }

    @Test("Unavailable Keychain blocks saves until unlock or panic reset")
    func unavailableKeychainBlocksSavesUntilUnlockOrPanicReset() throws {
        let identity = try NostrIdentity.generate()
        var sentEvents: [NostrEvent] = []
        let deps = Self.makeDeps(identity: identity, onSend: { sentEvents.append($0) })
        let saved = NostrProfileStore.OwnPublicProfile(
            isEnabled: true, displayName: "Alice", about: "mesh", nip05: "alice@example.com"
        )
        let updated = NostrProfileStore.OwnPublicProfile(
            isEnabled: true, displayName: "Alice Updated", about: "mesh v2", nip05: "alice2@example.com"
        )

        // Locked launch: enabled and disabled saves both return false with no mutation or publish.
        let keychain = MockKeychain()
        keychain.save(key: Self.profileStorageKey, data: try JSONEncoder().encode(saved), service: Self.profileServiceKey, accessible: nil)
        keychain.simulatedGenericReadError = .deviceLocked
        let store = NostrProfileStore(keychain: keychain, dependencies: deps)
        #expect(!store.saveAndPublishOwnProfile(.init(isEnabled: true, displayName: "Replacement", about: "", nip05: "")))
        #expect(!store.saveAndPublishOwnProfile(.init(isEnabled: false, displayName: "Updated", about: "", nip05: "")))
        #expect(store.ownProfile == NostrProfileStore.OwnPublicProfile())
        #expect(sentEvents.isEmpty)

        // Unlock before saveAndPublishOwnProfile: stored profile survived locked writes, then update persists and publishes kind-0.
        keychain.simulatedGenericReadError = nil
        #expect(NostrProfileStore(keychain: keychain, dependencies: deps).ownProfile == saved)
        #expect(store.saveAndPublishOwnProfile(updated))
        #expect(sentEvents.count == 1)
        #expect(store.ownProfile == updated)
        #expect(NostrProfileStore(keychain: keychain, dependencies: deps).ownProfile == updated)

        // Panic reset clears retryableFailure state without triggering a retry read on next save.
        let panicKeychain = MockKeychain()
        panicKeychain.simulatedGenericReadError = .deviceLocked
        let panicStore = NostrProfileStore(keychain: panicKeychain, dependencies: Self.makeDeps(identity: identity))
        #expect(!panicStore.saveAndPublishOwnProfile(saved))
        #expect(panicKeychain.loadCallCount == 2)
        panicStore.resetForPanic()
        panicKeychain.simulatedGenericReadError = nil
        #expect(panicStore.saveAndPublishOwnProfile(saved))
        #expect(panicKeychain.loadCallCount == 2)
        #expect(NostrProfileStore(keychain: panicKeychain, dependencies: Self.makeDeps(identity: identity)).ownProfile == saved)
    }

    @Test("disablePublicHandle retries after unlock and guards newly discovered corrupt data")
    func disablePublicHandleRetriesAfterUnlockAndGuardsCorruptDiscovery() throws {
        let identity = try NostrIdentity.generate()
        let saved = NostrProfileStore.OwnPublicProfile(
            isEnabled: true, displayName: "Alice", about: "mesh", nip05: "alice@example.com"
        )

        // Valid unlock: retries load, preserves displayName/about/nip05, persists isEnabled = false.
        let validKeychain = MockKeychain()
        validKeychain.save(key: Self.profileStorageKey, data: try JSONEncoder().encode(saved), service: Self.profileServiceKey, accessible: nil)
        validKeychain.simulatedGenericReadError = .deviceLocked
        let validStore = NostrProfileStore(keychain: validKeychain, dependencies: Self.makeDeps(identity: identity))

        validKeychain.simulatedGenericReadError = nil
        validStore.disablePublicHandle()
        var expectedDisabled = saved
        expectedDisabled.isEnabled = false
        #expect(validStore.ownProfile == expectedDisabled)
        #expect(NostrProfileStore(keychain: validKeychain, dependencies: Self.makeDeps(identity: identity)).ownProfile == expectedDisabled)

        // Corrupt unlock: transitions retryableFailure -> decodeFailure and blocks disable without overwriting or retrying.
        let corruptKeychain = MockKeychain()
        let corruptData = Data("{corrupt".utf8)
        corruptKeychain.save(key: Self.profileStorageKey, data: corruptData, service: Self.profileServiceKey, accessible: nil)
        corruptKeychain.simulatedGenericReadError = .deviceLocked
        let corruptStore = NostrProfileStore(keychain: corruptKeychain, dependencies: Self.makeDeps(identity: identity))
        #expect(corruptKeychain.loadCallCount == 1)

        corruptKeychain.simulatedGenericReadError = nil
        corruptStore.disablePublicHandle()
        #expect(corruptKeychain.loadCallCount == 2)
        #expect(!corruptStore.isPublicHandleEnabled)
        corruptStore.disablePublicHandle()
        #expect(corruptKeychain.loadCallCount == 2)
        #expect(corruptKeychain.load(key: Self.profileStorageKey, service: Self.profileServiceKey) == corruptData)
    }

    private static let profileStorageKey = "own-public-profile"
    private static let profileServiceKey = "chat.bitchat.nostr.profile"

    private static func makeDeps(
        identity: NostrIdentity?,
        onSend: @escaping @MainActor (NostrEvent) -> Void = { _ in }
    ) -> NostrProfileStoreDependencies {
        NostrProfileStoreDependencies(
            subscribe: { _, _, _, _ in },
            unsubscribe: { _ in },
            sendEvent: onSend,
            currentIdentity: { identity },
            now: Date.init
        )
    }
}
