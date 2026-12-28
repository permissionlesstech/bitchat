//
// IdentityCacheStrangerBoundTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CryptoKit
import Foundation
import Observation
import Testing
@testable import bitchat

/// A device that is only heard on the mesh is a stranger. The identity cache
/// holds strangers in memory, within a bound, and writes a peer to the
/// Keychain only while the user has a relationship with it.
@Suite("Identity cache: peers the user has no relationship with")
struct IdentityCacheStrangerBoundTests {
    private static let cacheKey = "bitchat.identityCache.v2"
    private static let encryptionKeyName = "identityCacheEncryptionKey"

    private struct Peer {
        let noiseKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let signingKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        var fingerprint: String { noiseKey.sha256Fingerprint() }
        var peerID: PeerID { PeerID(publicKey: noiseKey) }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var date = Date(timeIntervalSince1970: 1_800_000_000)

        var now: Date { lock.withLock { date } }

        func advance(by interval: TimeInterval) {
            lock.withLock { date = date.addingTimeInterval(interval) }
        }
    }

    /// What a verified announce does.
    private func hear(_ peer: Peer, nickname: String = "peer", on manager: SecureIdentityStateManager) {
        manager.upsertCryptographicIdentity(
            fingerprint: peer.fingerprint,
            noisePublicKey: peer.noiseKey,
            signingPublicKey: peer.signingKey,
            claimedNickname: nickname
        )
    }

    /// What a completed Noise handshake does.
    private func authenticate(_ peer: Peer, on manager: SecureIdentityStateManager) {
        manager.applyAuthenticatedPeerState(
            fingerprint: peer.fingerprint,
            noisePublicKey: peer.noiseKey,
            signingPublicKey: peer.signingKey,
            markPrivateMediaCapable: true
        )
    }

    private func knows(_ peer: Peer, _ manager: SecureIdentityStateManager) -> Bool {
        !manager.getCryptoIdentitiesByPeerIDPrefix(peer.peerID).isEmpty
            || manager.getSocialIdentity(for: peer.fingerprint) != nil
            || manager.authenticatedSigningPublicKey(forFingerprint: peer.fingerprint) != nil
            || manager.hasObservedPrivateMediaCapability(fingerprint: peer.fingerprint)
    }

    private func holdsEverythingAbout(_ peer: Peer, nickname: String, _ manager: SecureIdentityStateManager) -> Bool {
        manager.signingPublicKey(forFingerprint: peer.fingerprint) == peer.signingKey
            && manager.getSocialIdentity(for: peer.fingerprint)?.claimedNickname == nickname
            && manager.authenticatedSigningPublicKey(forFingerprint: peer.fingerprint) == peer.signingKey
            && manager.hasObservedPrivateMediaCapability(fingerprint: peer.fingerprint)
    }

    private func encryptionKey(in keychain: MockKeychain) throws -> SymmetricKey {
        let keyData = try #require(keychain.getIdentityKey(forKey: Self.encryptionKeyName))
        return SymmetricKey(data: keyData)
    }

    /// The cache as it is stored in the Keychain.
    private func storedCache(in keychain: MockKeychain) throws -> IdentityCache {
        let stored = try #require(keychain.getIdentityKey(forKey: Self.cacheKey))
        let sealed = try AES.GCM.SealedBox(combined: stored)
        let plaintext = try AES.GCM.open(sealed, using: try encryptionKey(in: keychain))
        return try JSONDecoder().decode(IdentityCache.self, from: plaintext)
    }

    /// Stores a cache the way a build that saved every heard device did.
    private func store(_ cache: IdentityCache, in keychain: MockKeychain) throws {
        let plaintext = try JSONEncoder().encode(cache)
        let sealed = try AES.GCM.seal(plaintext, using: try encryptionKey(in: keychain))
        let combined = try #require(sealed.combined)
        #expect(keychain.saveIdentityKey(combined, forKey: Self.cacheKey))
    }

    // MARK: - Strangers

    @Test("A device that is only heard on the mesh is never written to the Keychain")
    func heardDevicesAreNotWrittenToTheKeychain() {
        let keychain = MockKeychain()
        let manager = SecureIdentityStateManager(keychain)
        let writesBefore = keychain.saveIdentityKeyCallCount
        let strangers = (0..<40).map { _ in Peer() }

        for (index, stranger) in strangers.enumerated() {
            hear(stranger, nickname: "stranger\(index)", on: manager)
            authenticate(stranger, on: manager)
        }

        // The session still knows them: the signing-key pin holds while the app runs.
        #expect(holdsEverythingAbout(strangers[0], nickname: "stranger0", manager))
        manager.upsertCryptographicIdentity(
            fingerprint: strangers[0].fingerprint,
            noisePublicKey: strangers[0].noiseKey,
            signingPublicKey: Peer().signingKey,
            claimedNickname: "impostor"
        )
        #expect(holdsEverythingAbout(strangers[0], nickname: "stranger0", manager))

        #expect(keychain.saveIdentityKeyCallCount == writesBefore)
        #expect(keychain.getIdentityKey(forKey: Self.cacheKey) == nil)

        manager.forceSave()
        let nextLaunch = SecureIdentityStateManager(keychain)
        #expect(strangers.allSatisfy { !knows($0, nextLaunch) })
    }

    @Test("Only the newest strangers are held in memory")
    func onlyTheNewestStrangersAreHeld() {
        let clock = Clock()
        let manager = SecureIdentityStateManager(MockKeychain(), now: { clock.now })
        let limit = SecureIdentityStateManager.maxStrangerIdentities
        let strangers = (0..<(limit + 200)).map { _ in Peer() }

        for stranger in strangers {
            clock.advance(by: 1)
            hear(stranger, on: manager)
            authenticate(stranger, on: manager)
        }

        #expect(strangers.filter { knows($0, manager) }.count == limit)
        #expect(strangers.prefix(200).allSatisfy { !knows($0, manager) })
        #expect(strangers.suffix(limit).allSatisfy { knows($0, manager) })
    }

    @Test("A stranger is dropped when its time is up")
    func strangersAgeOut() {
        let clock = Clock()
        let manager = SecureIdentityStateManager(MockKeychain(), now: { clock.now })
        let early = Peer()
        let late = Peer()

        hear(early, on: manager)
        clock.advance(by: SecureIdentityStateManager.strangerIdentityLifetime - 60)
        hear(late, on: manager)
        #expect(knows(early, manager))

        clock.advance(by: 120)
        manager.forceSave()
        #expect(!knows(early, manager))
        #expect(knows(late, manager))
    }

    @Test("Strangers heard before the first unlock are not written after it")
    func strangersHeardWhileLockedAreNotWrittenAfterUnlock() throws {
        let keychain = MockKeychain()
        keychain.simulatedReadError = .deviceLocked
        let manager = SecureIdentityStateManager(keychain)
        let stranger = Peer()
        let contact = Peer()

        hear(stranger, on: manager)
        hear(contact, on: manager)
        manager.setVerified(fingerprint: contact.fingerprint, verified: true)

        keychain.simulatedReadError = nil
        manager.retryDeferredLoad()

        #expect(knows(stranger, manager))
        let stored = try storedCache(in: keychain)
        #expect(stored.cryptographicIdentities[stranger.fingerprint] == nil)
        #expect(stored.socialIdentities[stranger.fingerprint] == nil)
        #expect(stored.cryptographicIdentities[contact.fingerprint]?.signingPublicKey == contact.signingKey)
    }

    // MARK: - Peers the user has a relationship with

    @Test("A peer the user verified, blocked, named or was vouched for is written with its keys")
    func contactsAreWrittenWithTheirKeys() {
        let keychain = MockKeychain()
        let manager = SecureIdentityStateManager(keychain)
        let verified = Peer()
        let blocked = Peer()
        let named = Peer()
        let vouched = Peer()

        manager.setVerified(fingerprint: verified.fingerprint, verified: true)
        manager.setBlocked(blocked.fingerprint, isBlocked: true)
        manager.updateSocialIdentity(SocialIdentity(
            fingerprint: named.fingerprint,
            localPetname: "Sam",
            claimedNickname: "peer",
            trustLevel: .unknown,
            isFavorite: false,
            isBlocked: false,
            notes: nil
        ))
        #expect(manager.recordVouch(
            voucheeFingerprint: vouched.fingerprint,
            voucherFingerprint: verified.fingerprint,
            timestamp: Date()
        ))
        let contacts = [verified, blocked, named, vouched]
        for contact in contacts {
            hear(contact, on: manager)
            authenticate(contact, on: manager)
        }

        let nextLaunch = SecureIdentityStateManager(keychain)
        #expect(contacts.allSatisfy { holdsEverythingAbout($0, nickname: "peer", nextLaunch) })
    }

    @Test("A stranger that becomes a contact is written, and leaves the Keychain when it stops being one")
    func relationshipDecidesWhatIsWritten() {
        let keychain = MockKeychain()
        let manager = SecureIdentityStateManager(keychain)
        let peer = Peer()
        // Favorites, groups and private chats have loaded and do not name the peer.
        manager.setPeerRelationships(remembered: [], sessionOnly: [], isComplete: true)

        hear(peer, on: manager)
        authenticate(peer, on: manager)
        manager.setVerified(fingerprint: peer.fingerprint, verified: true)
        #expect(holdsEverythingAbout(peer, nickname: "peer", SecureIdentityStateManager(keychain)))

        manager.setVerified(fingerprint: peer.fingerprint, verified: false)
        #expect(knows(peer, manager))
        #expect(!knows(peer, SecureIdentityStateManager(keychain)))
    }

    @Test("A vouch keeps a peer in the Keychain only while it is valid", arguments: [false, true])
    func onlyAValidVouchIsARelationship(expires: Bool) {
        let clock = Clock()
        let keychain = MockKeychain()
        let manager = SecureIdentityStateManager(keychain, now: { clock.now })
        let voucher = Peer()
        let vouchee = Peer()
        // Favorites, groups and private chats have loaded and do not name the peer.
        manager.setPeerRelationships(remembered: [], sessionOnly: [], isComplete: true)
        manager.setVerified(fingerprint: voucher.fingerprint, verified: true)
        #expect(manager.recordVouch(
            voucheeFingerprint: vouchee.fingerprint,
            voucherFingerprint: voucher.fingerprint,
            timestamp: clock.now,
            now: clock.now
        ))
        hear(vouchee, on: manager)
        authenticate(vouchee, on: manager)
        #expect(holdsEverythingAbout(vouchee, nickname: "peer", SecureIdentityStateManager(keychain)))

        if expires {
            clock.advance(by: VouchAttestation.maxAge + 60)
            // The next report from the other stores sorts the peers again.
            manager.setPeerRelationships(remembered: [], sessionOnly: [], isComplete: true)
        } else {
            manager.setVerified(fingerprint: voucher.fingerprint, verified: false)
        }

        // The vouch no longer counts, so the peer is a stranger again: held in
        // memory, within the bound.
        #expect(manager.validVouchers(for: vouchee.fingerprint, now: clock.now).isEmpty)
        #expect(knows(vouchee, manager))
        #expect(!knows(vouchee, SecureIdentityStateManager(keychain)))
        for _ in 0..<SecureIdentityStateManager.maxStrangerIdentities {
            clock.advance(by: 1)
            hear(Peer(), on: manager)
        }
        #expect(!knows(vouchee, manager))
    }

    @Test("A favorite, group member or chat partner named by another store is written")
    func peersOfOtherStoresAreWritten() {
        let keychain = MockKeychain()
        let manager = SecureIdentityStateManager(keychain)
        let knownFirst = Peer()
        let heardFirst = Peer()

        manager.setPeerRelationships(remembered: [knownFirst.peerID], sessionOnly: [], isComplete: true)
        for peer in [knownFirst, heardFirst] {
            hear(peer, on: manager)
            authenticate(peer, on: manager)
        }
        // The full Noise key names the same peer as its short ID.
        manager.setPeerRelationships(
            remembered: [knownFirst.peerID, PeerID(hexData: heardFirst.noiseKey)],
            sessionOnly: [],
            isComplete: true
        )

        let nextLaunch = SecureIdentityStateManager(keychain)
        #expect(holdsEverythingAbout(knownFirst, nickname: "peer", nextLaunch))
        #expect(holdsEverythingAbout(heardFirst, nickname: "peer", nextLaunch))
    }

    @Test("A relationship that lives in memory only keeps the peer in memory only")
    func memoryOnlyRelationshipIsNotWritten() {
        let keychain = MockKeychain()
        let manager = SecureIdentityStateManager(keychain)
        let chatPartner = Peer()

        manager.setPeerRelationships(remembered: [], sessionOnly: [chatPartner.peerID], isComplete: true)
        hear(chatPartner, on: manager)
        authenticate(chatPartner, on: manager)
        for _ in 0..<(SecureIdentityStateManager.maxStrangerIdentities + 10) {
            hear(Peer(), on: manager)
        }

        #expect(holdsEverythingAbout(chatPartner, nickname: "peer", manager))
        #expect(keychain.getIdentityKey(forKey: Self.cacheKey) == nil)
        #expect(!knows(chatPartner, SecureIdentityStateManager(keychain)))
    }

    @Test("The bound never drops a peer the user has a relationship with")
    func boundNeverDropsContacts() {
        let keychain = MockKeychain()
        let manager = SecureIdentityStateManager(keychain)
        let verified = Peer()
        let favorite = Peer()

        manager.setVerified(fingerprint: verified.fingerprint, verified: true)
        manager.setPeerRelationships(remembered: [favorite.peerID], sessionOnly: [], isComplete: true)
        for contact in [verified, favorite] {
            hear(contact, on: manager)
            authenticate(contact, on: manager)
        }
        let writesBefore = keychain.saveIdentityKeyCallCount
        for _ in 0..<(SecureIdentityStateManager.maxStrangerIdentities + 50) {
            hear(Peer(), on: manager)
        }

        #expect(keychain.saveIdentityKeyCallCount == writesBefore)
        for contact in [verified, favorite] {
            #expect(holdsEverythingAbout(contact, nickname: "peer", manager))
            #expect(holdsEverythingAbout(contact, nickname: "peer", SecureIdentityStateManager(keychain)))
        }
    }

    @Test("A private-chat partner is saved while local history is on, and held in memory in Stealth Mode")
    @MainActor
    func chatPartnersFollowTheHistorySetting() throws {
        for stealth in [false, true] {
            let keychain = MockKeychain()
            let manager = SecureIdentityStateManager(keychain)
            let suiteName = "identity-cache-chat-partner-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            if stealth {
                PrivacyModeSettings.setMode(.stealth, in: defaults, notificationCenter: NotificationCenter())
            }
            let viewModel = ChatViewModel(
                keychain: keychain,
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                identityManager: manager,
                transport: MockTransport(),
                locationManager: LocationChannelManager(storage: defaults),
                userDefaults: defaults,
                panicMediaWipe: {}
            )
            let partner = Peer()
            hear(partner, on: manager)
            authenticate(partner, on: manager)

            viewModel.conversations.append(
                BitchatMessage(
                    id: "chat-partner-\(stealth)",
                    sender: "peer",
                    content: "hello",
                    timestamp: Date(),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: partner.peerID
                ),
                to: .directPeer(partner.peerID)
            )
            viewModel.syncPeerRelationshipsToIdentityStore()

            #expect(holdsEverythingAbout(partner, nickname: "peer", manager))
            #expect(knows(partner, SecureIdentityStateManager(keychain)) == !stealth)
        }
    }

    @Test("A group member is saved while local history is on, whatever the group's timer is")
    @MainActor
    func groupMembersAreSavedWithTheRosterWhateverTheTimer() throws {
        let keychain = MockKeychain()
        let manager = SecureIdentityStateManager(keychain)
        let suiteName = "identity-cache-group-member-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: manager,
            transport: MockTransport(),
            locationManager: LocationChannelManager(storage: defaults),
            userDefaults: defaults,
            panicMediaWipe: {}
        )
        let member = Peer()
        let group = BitchatGroup(
            groupID: Data(repeating: 0x52, count: BitchatGroup.groupIDLength),
            name: "crew",
            epoch: 0,
            members: [GroupMember(fingerprint: member.fingerprint, signingKey: member.signingKey, nickname: "peer")],
            creatorFingerprint: member.fingerprint
        )
        #expect(viewModel.groupStore.upsert(group, key: Data(repeating: 3, count: BitchatGroup.keyLength)))
        // RAM only covers the group's messages. The group store saves the
        // roster with this member's fingerprint, signing key and nickname
        // whatever the timer is, so the identity store keeps the member too.
        viewModel.encryptedHistoryStore.setTimer(.ephemeral, for: group.peerID)
        hear(member, on: manager)
        authenticate(member, on: manager)

        viewModel.syncPeerRelationshipsToIdentityStore()

        #expect(holdsEverythingAbout(member, nickname: "peer", SecureIdentityStateManager(keychain)))
    }

    @Test("A wiped identity store treats a chat partner as a stranger until it is told again that the chat exists")
    @MainActor
    func wipedStoreIsToldAgainWhichPeersHaveARelationship() async throws {
        let keychain = MockKeychain()
        let manager = SecureIdentityStateManager(keychain)
        let suiteName = "identity-cache-wiped-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: manager,
            transport: MockTransport(),
            locationManager: LocationChannelManager(storage: defaults),
            userDefaults: defaults,
            panicMediaWipe: {}
        )
        let partner = Peer()
        viewModel.conversations.append(
            BitchatMessage(
                id: "chat-partner-wiped",
                sender: "peer",
                content: "hello",
                timestamp: Date(),
                isRelay: false,
                isPrivate: true,
                senderPeerID: partner.peerID
            ),
            to: .directPeer(partner.peerID)
        )
        // The new chat reaches the identity store on the next main-queue turn.
        await TestHelpers.waitForMainQueueTurn()
        hear(partner, on: manager)
        #expect(knows(partner, SecureIdentityStateManager(keychain)))

        // The identity store is wiped while another store still names the
        // peer, as when a restored identity keeps the favorites and groups.
        viewModel.clearIdentityStore()
        hear(partner, on: manager)
        authenticate(partner, on: manager)
        #expect(knows(partner, manager))
        #expect(!knows(partner, SecureIdentityStateManager(keychain)))

        // The wipe deleted the saved cache, and a stranger causes no write.
        let savedAgain = await TestHelpers.waitUntil({
            keychain.getIdentityKey(forKey: Self.cacheKey) != nil
        }, timeout: TestConstants.settleTimeout)
        #expect(savedAgain)
        #expect(holdsEverythingAbout(partner, nickname: "peer", SecureIdentityStateManager(keychain)))
    }

    // MARK: - Caches written by earlier builds

    @Test("Devices that an earlier build saved are removed once every store has loaded, and not before")
    func savedStrangersAreRemovedOnlyAfterEveryStoreHasLoaded() throws {
        let keychain = MockKeychain()
        _ = SecureIdentityStateManager(keychain)
        let stranger = Peer()
        let favorite = Peer()
        let vouchee = Peer()
        let voucher = Peer()
        var saved = IdentityCache()
        for peer in [stranger, favorite, vouchee] {
            saved.cryptographicIdentities[peer.fingerprint] = CryptographicIdentity(
                fingerprint: peer.fingerprint,
                publicKey: peer.noiseKey,
                signingPublicKey: peer.signingKey,
                firstSeen: Date()
            )
            saved.socialIdentities[peer.fingerprint] = SocialIdentity(
                fingerprint: peer.fingerprint,
                localPetname: nil,
                claimedNickname: "peer",
                trustLevel: .unknown,
                isFavorite: false,
                isBlocked: false,
                notes: nil
            )
        }
        saved.authenticatedSigningKeysByFingerprint = [
            stranger.fingerprint: stranger.signingKey,
            favorite.fingerprint: favorite.signingKey,
            vouchee.fingerprint: vouchee.signingKey
        ]
        saved.privateMediaCapableFingerprints = [stranger.fingerprint, favorite.fingerprint, vouchee.fingerprint]
        saved.verifiedFingerprints = [voucher.fingerprint]
        saved.vouchesByVouchee = [
            vouchee.fingerprint: [VouchRecord(voucherFingerprint: voucher.fingerprint, timestamp: Date())]
        ]
        try store(saved, in: keychain)

        let upgraded = SecureIdentityStateManager(keychain)
        #expect(holdsEverythingAbout(stranger, nickname: "peer", upgraded))

        // Favorites have loaded, private chats have not: the stranger may be a chat partner.
        upgraded.setPeerRelationships(remembered: [favorite.peerID], sessionOnly: [], isComplete: false)
        upgraded.setBlocked(Peer().fingerprint, isBlocked: true)
        #expect(holdsEverythingAbout(stranger, nickname: "peer", SecureIdentityStateManager(keychain)))

        upgraded.setPeerRelationships(remembered: [favorite.peerID], sessionOnly: [], isComplete: true)
        let nextLaunch = SecureIdentityStateManager(keychain)
        #expect(!knows(stranger, nextLaunch))
        #expect(holdsEverythingAbout(favorite, nickname: "peer", nextLaunch))
        // A vouch record and the signing key it came with are kept.
        #expect(holdsEverythingAbout(vouchee, nickname: "peer", nextLaunch))
        #expect(nextLaunch.isVouched(fingerprint: vouchee.fingerprint))
    }

    @Test("Devices that an earlier build saved are removed when history is cleared during its first read")
    @MainActor
    func savedStrangersAreRemovedWhenHistoryIsClearedDuringItsFirstRead() async throws {
        let keychain = MockKeychain()
        _ = SecureIdentityStateManager(keychain)
        let stranger = Peer()
        var saved = IdentityCache()
        saved.cryptographicIdentities[stranger.fingerprint] = CryptographicIdentity(
            fingerprint: stranger.fingerprint,
            publicKey: stranger.noiseKey,
            signingPublicKey: stranger.signingKey,
            firstSeen: Date()
        )
        try store(saved, in: keychain)
        let manager = SecureIdentityStateManager(keychain)

        let suiteName = "identity-cache-cleared-history-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // The first read of the saved history stays in flight until the gate
        // opens. The deadline only keeps a failure from blocking the queue
        // that every history store reads on.
        let readGate = DispatchSemaphore(value: 0)
        defer { readGate.signal() }
        let history = EncryptedHistoryStore(
            keychain: keychain,
            fileURL: directory.appendingPathComponent("history.enc"),
            persistenceEnabledProvider: { true },
            readData: { _ in
                _ = readGate.wait(timeout: .now() + TestConstants.settleTimeout)
                throw CocoaError(.fileReadNoSuchFile)
            }
        )
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: manager,
            transport: MockTransport(),
            locationManager: LocationChannelManager(storage: defaults),
            userDefaults: defaults,
            encryptedHistoryStore: history,
            panicMediaWipe: {}
        )
        #expect(viewModel.isInitialPrivateHistoryRestorePending)

        // History is cleared, as on a switch to Stealth Mode, and the read
        // comes back while that happens: after the store has said that no
        // read is in flight, and before the clear returns.
        withObservationTracking {
            _ = history.hasPendingTimerLoad
        } onChange: {
            readGate.signal()
        }
        history.clearPersistedHistory()
        // The restore has not been told yet, so a private chat may still name the stranger.
        #expect(viewModel.isInitialPrivateHistoryRestorePending)
        #expect(try storedCache(in: keychain).cryptographicIdentities[stranger.fingerprint] != nil)

        let restoreSettled = await TestHelpers.waitUntil(
            { !viewModel.isInitialPrivateHistoryRestorePending },
            timeout: TestConstants.settleTimeout
        )
        try #require(restoreSettled)
        let removed = await TestHelpers.waitUntil({
            (try? storedCache(in: keychain))?.cryptographicIdentities[stranger.fingerprint] == nil
        }, timeout: TestConstants.settleTimeout)
        #expect(removed)
    }

    @Test("The time a contact was first heard is not written")
    func firstHeardTimeIsNotWritten() throws {
        let keychain = MockKeychain()
        let manager = SecureIdentityStateManager(keychain)
        let contact = Peer()

        manager.setVerified(fingerprint: contact.fingerprint, verified: true)
        hear(contact, on: manager)

        let stored = try storedCache(in: keychain)
        #expect(
            stored.cryptographicIdentities[contact.fingerprint]?.firstSeen
                == CryptographicIdentity.unrecordedFirstSeen
        )
    }

    @Test("The first-heard times that an earlier build saved are removed, with one write", arguments: [false, true])
    func savedFirstHeardTimesAreRemoved(everyStoreHasLoaded: Bool) throws {
        let keychain = MockKeychain()
        _ = SecureIdentityStateManager(keychain)
        let contact = Peer()
        var saved = IdentityCache()
        saved.cryptographicIdentities[contact.fingerprint] = CryptographicIdentity(
            fingerprint: contact.fingerprint,
            publicKey: contact.noiseKey,
            signingPublicKey: contact.signingKey,
            firstSeen: Date()
        )
        saved.verifiedFingerprints = [contact.fingerprint]
        try store(saved, in: keychain)
        let writesBefore = keychain.saveIdentityKeyCallCount

        // The second launch finds nothing left to remove.
        for _ in 0..<2 {
            let manager = SecureIdentityStateManager(keychain)
            manager.setPeerRelationships(remembered: [], sessionOnly: [], isComplete: everyStoreHasLoaded)
            let stored = try storedCache(in: keychain).cryptographicIdentities[contact.fingerprint]
            #expect(stored?.firstSeen == CryptographicIdentity.unrecordedFirstSeen)
            #expect(stored?.signingPublicKey == contact.signingKey)
            #expect(keychain.saveIdentityKeyCallCount == writesBefore + 1)
        }
    }
}
