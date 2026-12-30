//
// SecureIdentityStateManager.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitLogger
import BitFoundation
import Foundation
import CryptoKit
#if os(iOS)
import UIKit
#endif

protocol SecureIdentityStateManagerProtocol {
    // MARK: Secure Loading/Saving
    func forceSave()
    
    // MARK: Social Identity Management
    func getSocialIdentity(for fingerprint: String) -> SocialIdentity?
    func getBlockedSocialIdentities() -> [SocialIdentity]
    
    // MARK: Cryptographic Identities
    func upsertCryptographicIdentity(fingerprint: String, noisePublicKey: Data, signingPublicKey: Data?, claimedNickname: String?)
    /// Stores the signing key from an invite without pinning it.
    func recordInviteSigningKey(_ signingPublicKey: Data, fingerprint: String, noisePublicKey: Data, claimedNickname: String)
    func getCryptoIdentitiesByPeerIDPrefix(_ peerID: PeerID) -> [CryptographicIdentity]
    func updateSocialIdentity(_ identity: SocialIdentity)
    
    // MARK: Blocked Users Management
    func isBlocked(fingerprint: String) -> Bool
    func setBlocked(_ fingerprint: String, isBlocked: Bool)
    
    // MARK: Geohash (Nostr) Blocking
    func isNostrBlocked(pubkeyHexLowercased: String) -> Bool
    func setNostrBlocked(_ pubkeyHexLowercased: String, isBlocked: Bool)
    func setAssociatedNostrBlock(forFingerprint fingerprint: String, nostrPubkeyHex: String)
    func getBlockedNostrPubkeys() -> Set<String>

    // MARK: Cleanup
    func clearAllIdentityData()
    
    // MARK: Verification
    func setVerified(fingerprint: String, verified: Bool)
    func isVerified(fingerprint: String) -> Bool
    func getVerifiedFingerprints() -> Set<String>

    // MARK: Vouching (transitive verification)
    @discardableResult
    func recordVouch(voucheeFingerprint: String, voucherFingerprint: String, timestamp: Date) -> Bool
    func validVouchers(for fingerprint: String) -> [VouchRecord]
    func isVouched(fingerprint: String) -> Bool
    func lastVouchBatchSent(to fingerprint: String) -> Date?
    func markVouchBatchSent(to fingerprint: String, at date: Date)
    func signingPublicKey(forFingerprint fingerprint: String) -> Data?
    func mostRecentlyVerifiedFingerprints(limit: Int, excluding fingerprint: String) -> [String]

    // MARK: Noise-authenticated announcement identity
    func bindAuthenticatedSigningPublicKey(_ signingPublicKey: Data, fingerprint: String)
    func bindVouchedSigningPublicKey(_ signingPublicKey: Data, fingerprint: String)
    /// The signing key held for this peer: the one a Noise session bound, or
    /// else the one a verified contact vouched for. Where the key authorises
    /// something, use `sessionBoundSigningPublicKey(forFingerprint:)`.
    func authenticatedSigningPublicKey(forFingerprint fingerprint: String) -> Data?
    /// Only the signing key that this device's own Noise session with the
    /// peer bound. Never a vouched key.
    func sessionBoundSigningPublicKey(forFingerprint fingerprint: String) -> Data?

    // MARK: Private-media downgrade protection
    func markPrivateMediaCapable(fingerprint: String)
    func hasObservedPrivateMediaCapability(fingerprint: String) -> Bool

    // MARK: Atomic batch mutations
    func applyAuthenticatedPeerState(
        fingerprint: String,
        noisePublicKey: Data,
        signingPublicKey: Data,
        markPrivateMediaCapable: Bool
    )
    /// Batch-records accepted vouches and binds unpinned signing keys inside one
    /// barrier + one encrypted Keychain save instead of 2×N separate saves.
    @discardableResult
    func recordVouchesAndBindSigningKeys(
        _ entries: [(voucheeFingerprint: String, signingKey: Data, timestamp: Date)],
        voucherFingerprint: String,
        now: Date
    ) -> Int
    /// Reads blocked and verified fingerprint sets under a single queue read.
    func blockAndTrustSnapshot() -> (blockedFingerprints: Set<String>, verifiedFingerprints: Set<String>)

    // MARK: Peers that other stores hold a relationship with
    /// Names the peers that favorites, groups and private chats refer to.
    /// This store keeps what it knows about those peers; every other peer it
    /// only hears is held in memory, within a bound.
    /// - Parameters:
    ///   - remembered: peers whose relationship survives a relaunch. Their
    ///     identities are written to the Keychain.
    ///   - sessionOnly: peers whose relationship lives in memory only. Their
    ///     identities stay in memory, outside the bound.
    ///   - isComplete: `false` while a store has not loaded. Nothing already
    ///     in the Keychain is removed until every store has loaded.
    ///
    /// `clearAllIdentityData()` forgets these peers too, so they are named
    /// again after a wipe.
    func setPeerRelationships(remembered: Set<PeerID>, sessionOnly: Set<PeerID>, isComplete: Bool)
}

extension SecureIdentityStateManagerProtocol {
    func applyAuthenticatedPeerState(
        fingerprint: String,
        noisePublicKey: Data,
        signingPublicKey: Data,
        markPrivateMediaCapable: Bool
    ) {
        bindAuthenticatedSigningPublicKey(signingPublicKey, fingerprint: fingerprint)
        upsertCryptographicIdentity(
            fingerprint: fingerprint,
            noisePublicKey: noisePublicKey,
            signingPublicKey: signingPublicKey,
            claimedNickname: nil
        )
        if markPrivateMediaCapable {
            self.markPrivateMediaCapable(fingerprint: fingerprint)
        }
    }

    @discardableResult
    func recordVouchesAndBindSigningKeys(
        _ entries: [(voucheeFingerprint: String, signingKey: Data, timestamp: Date)],
        voucherFingerprint: String,
        now: Date
    ) -> Int {
        var accepted = 0
        for entry in entries {
            if let existingAuthKey = authenticatedSigningPublicKey(forFingerprint: entry.voucheeFingerprint),
               existingAuthKey != entry.signingKey {
                continue
            }
            if recordVouch(
                voucheeFingerprint: entry.voucheeFingerprint,
                voucherFingerprint: voucherFingerprint,
                timestamp: entry.timestamp
            ) {
                if authenticatedSigningPublicKey(forFingerprint: entry.voucheeFingerprint) == nil {
                    bindVouchedSigningPublicKey(entry.signingKey, fingerprint: entry.voucheeFingerprint)
                }
                accepted += 1
            }
        }
        return accepted
    }

    func blockAndTrustSnapshot() -> (blockedFingerprints: Set<String>, verifiedFingerprints: Set<String>) {
        let blocked = Set(getBlockedSocialIdentities().map(\.fingerprint))
        let verified = getVerifiedFingerprints()
        return (blocked, verified)
    }

    func setPeerRelationships(remembered: Set<PeerID>, sessionOnly: Set<PeerID>, isComplete: Bool) {}
}

/// Singleton manager for secure identity state persistence and retrieval.
/// Provides thread-safe access to identity mappings with encryption at rest.
/// All identity data is stored encrypted in the device Keychain for security.
final class SecureIdentityStateManager: SecureIdentityStateManagerProtocol, @unchecked Sendable {
    private let keychain: KeychainManagerProtocol
    private let cacheKey = "bitchat.identityCache.v2"
    private let encryptionKeyName = "identityCacheEncryptionKey"
    
    // In-memory state
    // Cryptographic identities (including pinned signing keys) live inside
    // `cache` so they persist across app restarts; see IdentityCache.
    private var cache: IdentityCache = IdentityCache()
    
    // Thread safety (serial queue ensures `queueSpecificKey` always guarantees
    // exclusive mutable access — eliminating concurrent-reader mutation races).
    private let queue = DispatchQueue(label: "bitchat.identity.state")
    private let queueSpecificKey = DispatchSpecificKey<UInt8>()
    
    // Pending-save coalescing flag. Reads/writes are serialized on `queue`.
    //
    // Persistence is SYNCHRONOUS: every mutating API runs its mutate + encrypt
    // + keychain write inside `queue.sync(flags: .barrier)`, so when the call
    // returns the write is already complete and NOTHING is left scheduled on
    // the queue. This is deliberate — a retained DispatchSourceTimer (the
    // original design) kept the dispatch machinery alive and prevented the
    // unit-test process from exiting, and fire-and-forget `queue.async(.barrier)`
    // (a later design) left a backlog of instrumented barrier saves still
    // draining when LLVM's `--enable-code-coverage` `atexit` handler dumped
    // `.profraw`, deadlocking the process at teardown on the constrained CI
    // runner. Synchronous persistence has zero outstanding dispatch at exit, so
    // neither failure mode is possible. `pendingSave` is now effectively always
    // false after any mutation (saveIdentityCache persists inline and clears
    // it); it remains only as a belt-and-suspenders flag read by `forceSave`
    // and `deinit`. A load also sets it when the saved copy must be written
    // again.
    private var pendingSave = false

    // Encryption key
    private var encryptionKey: SymmetricKey
    /// True when `encryptionKey` is a throwaway generated this session because the
    /// persisted key could not be read (device locked / access denied). In that
    /// state we must NOT persist (it would overwrite the real cache with data the
    /// next launch can't decrypt) and must NOT delete the existing cache.
    private var encryptionKeyIsEphemeral: Bool
    private var cacheReadUnavailable: Bool = false

    /// A change made while the persisted cache could not be read, kept so it
    /// can be applied again to the persisted cache once it can.
    private enum DeferredMutation {
        case upsertCryptographicIdentity(fingerprint: String, noisePublicKey: Data, signingPublicKey: Data?, claimedNickname: String?)
        case recordInviteSigningKey(Data, fingerprint: String, noisePublicKey: Data, claimedNickname: String)
        case applyAuthenticatedPeerState(fingerprint: String, noisePublicKey: Data, signingPublicKey: Data, markPrivateMediaCapable: Bool)
        case markPrivateMediaCapable(fingerprint: String)
        case bindAuthenticatedSigningPublicKey(Data, fingerprint: String)
        case bindVouchedSigningPublicKey(Data, fingerprint: String)
        /// Keeps the value it replaced, so replay writes only the changed fields.
        case updateSocialIdentity(previous: SocialIdentity?, updated: SocialIdentity)
        case setBlocked(fingerprint: String, isBlocked: Bool)
        case setNostrBlocked(pubkeyHex: String, isBlocked: Bool)
        case setAssociatedNostrBlock(fingerprint: String, nostrPubkeyHex: String)
        case setVerified(fingerprint: String, verified: Bool)
        case recordVouch(voucheeFingerprint: String, voucherFingerprint: String, timestamp: Date, now: Date)
        case recordVouchesAndBindSigningKeys(
            entries: [(voucheeFingerprint: String, signingKey: Data, timestamp: Date)],
            voucherFingerprint: String,
            now: Date
        )
        case markVouchBatchSent(fingerprint: String, at: Date)
    }

    /// Changes made while `persist` skips every save (a launch before first
    /// unlock: ephemeral key or unreadable cache). `retryDeferredLoad()`
    /// replays them in order onto the persisted cache, so blocks, pins and
    /// verifications made in that session are not lost on the next launch.
    /// Guarded by `queue`.
    private var deferredMutations: [DeferredMutation] = []
    private var isReplayingDeferredMutations = false
    /// Set by a panic wipe that ran while saves were skipped: recovery then
    /// starts from an empty cache instead of loading what the wipe could not
    /// delete. Guarded by `queue`.
    private var discardPersistedCacheOnRecovery = false
    #if os(iOS)
    private var protectedDataObserver: NSObjectProtocol?
    #endif

    /// Requires `queue`.
    private var isPersistenceDegraded: Bool {
        encryptionKeyIsEphemeral || cacheReadUnavailable
    }
    /// O(1) secondary index mapping 16-hex short peer ID prefixes to full
    /// 64-hex fingerprints in `cache.cryptographicIdentities` (guarded by `queue`).
    private var fingerprintsByShortPrefix: [String: Set<String>] = [:]

    /// Most peers without a relationship whose keys and nickname are held at
    /// once: as many as the gossip store keeps an announce for.
    static let maxStrangerIdentities = TransportConfig.syncSeenCapacity
    /// Age at which a peer without a relationship is dropped, counted from
    /// when it was first heard or its relationship ended.
    static let strangerIdentityLifetime: TimeInterval = 24 * 60 * 60

    /// Peers whose entries are in the Keychain copy of `cache`. Guarded by `queue`.
    private var persistedFingerprints: Set<String> = []
    /// Peers the user has no relationship with, and since when. Their
    /// entries in `cache` are never written to the Keychain. Guarded by
    /// `queue`.
    private var strangerSince: [String: Date] = [:]
    /// Short peer IDs from `setPeerRelationships`. Guarded by `queue`.
    private var rememberedPeerIDs: Set<String> = []
    private var sessionOnlyPeerIDs: Set<String> = []
    private var peerRelationshipsAreComplete = false
    private let now: @Sendable () -> Date

    init(_ keychain: KeychainManagerProtocol, now: @escaping @Sendable () -> Date = { Date() }) {
        self.keychain = keychain
        self.now = now

        // Retrieve (or, only on genuine first run, generate) the cache
        // encryption key. We MUST distinguish "key doesn't exist yet" from a
        // transient failure (device locked / access denied): the legacy
        // getIdentityKey(forKey:) collapses both to nil, and generating+saving a
        // new key deletes the existing one first — permanently orphaning the
        // encrypted cache on a launch that merely couldn't read the key.
        let loadedKey: SymmetricKey
        let keyIsEphemeral: Bool

        switch keychain.getIdentityKeyWithResult(forKey: encryptionKeyName) {
        case .success(let keyData):
            loadedKey = SymmetricKey(data: keyData)
            keyIsEphemeral = false
            SecureLogger.logKeyOperation(.load, keyType: "identity cache encryption key", success: true)

        case .itemNotFound:
            // Genuine first run: generate and persist a new key.
            let newKey = SymmetricKey(size: .bits256)
            let keyData = newKey.withUnsafeBytes { Data($0) }
            let saved = keychain.saveIdentityKey(keyData, forKey: encryptionKeyName)
            loadedKey = newKey
            // If even the save failed, treat the key as ephemeral so we don't
            // later try to persist a cache the next launch can't read.
            keyIsEphemeral = !saved
            SecureLogger.logKeyOperation(.generate, keyType: "identity cache encryption key", success: saved)

        case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
            // Transient/critical read failure. Do NOT overwrite the persisted
            // key. Use a session-only ephemeral key; the real key and cache are
            // left intact for a healthy launch.
            SecureLogger.warning("Identity cache key unavailable; using ephemeral key for this session (not persisting)", category: .security)
            loadedKey = SymmetricKey(size: .bits256)
            keyIsEphemeral = true
        }

        self.encryptionKey = loadedKey
        self.encryptionKeyIsEphemeral = keyIsEphemeral
        queue.setSpecific(key: queueSpecificKey, value: 1)

        // Only read the persisted cache when we hold the real key; with an
        // ephemeral key the decrypt would fail and discard the real cache.
        if !keyIsEphemeral {
            loadIdentityCache()
        }

        #if os(iOS)
        protectedDataObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.retryDeferredLoad()
        }
        #endif
    }
    
    deinit {
        #if os(iOS)
        if let protectedDataObserver {
            NotificationCenter.default.removeObserver(protectedDataObserver)
        }
        #endif
        // Do NOT dispatch onto `queue` here. `deinit` can run on any thread
        // (including one draining `queue`), and the object is being
        // deallocated: a `queue.sync` risks a re-entrant same-queue wait
        // (deadlock) and a `queue.async` schedules work that resurrects `self`
        // and may not drain before process exit.
        //
        // A flush here is redundant anyway: every mutating API already
        // persists inline within its own barrier, so the keychain is already
        // up to date. As a queue-free best-effort belt-and-suspenders, only
        // flush if something is still pending. This is a direct read of
        // in-hand state — safe because a deallocating object has no other
        // live references, so nothing can be mutating `cache` concurrently.
        if pendingSave {
            if persist(snapshot: cache) {
                pendingSave = false
            }
        }
    }
    
    // MARK: - Secure Loading/Saving
    
    private enum PersistedCacheRead {
        case loaded(IdentityCache)
        case notFound
        case unreadable(Error)
        case unavailable
    }

    private func readPersistedCache(using key: SymmetricKey) -> PersistedCacheRead {
        switch keychain.getIdentityKeyWithResult(forKey: cacheKey) {
        case .success(let encryptedData):
            do {
                let sealedBox = try AES.GCM.SealedBox(combined: encryptedData)
                let decryptedData = try AES.GCM.open(sealedBox, using: key)
                return .loaded(try JSONDecoder().decode(IdentityCache.self, from: decryptedData))
            } catch {
                return .unreadable(error)
            }
        case .itemNotFound:
            return .notFound
        case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
            return .unavailable
        }
    }

    private func discardUnreadableCache(_ error: Error) {
        let deleted = keychain.deleteIdentityKey(forKey: cacheKey)
        SecureLogger.warning(
            "Discarded unreadable identity cache; starting fresh (deleted=\(deleted), error=\(error.localizedDescription))",
            category: .security
        )
    }

    private func loadIdentityCache() {
        switch readPersistedCache(using: encryptionKey) {
        case .loaded(let loaded):
            cache = loaded
            persistedFingerprints = Self.peerEntryFingerprints(in: loaded)
            rebuildShortPrefixIndexLocked()
            // An earlier build saved when each peer was first heard. The next
            // save, at the latest in `setPeerRelationships`, removes those times.
            pendingSave = loaded.cryptographicIdentities.values.contains {
                $0.firstSeen != CryptographicIdentity.unrecordedFirstSeen
            }

        case .unreadable(let error):
            cache = IdentityCache()
            fingerprintsByShortPrefix.removeAll()
            discardUnreadableCache(error)

        case .notFound:
            // Genuine first run: no existing cache, start fresh.
            return

        case .unavailable:
            // Transient/critical read failure: leave the persisted cache intact
            // and avoid overwriting it during this session.
            cacheReadUnavailable = true
            SecureLogger.warning(
                "Identity cache unavailable from keychain; refusing to overwrite persisted cache this session",
                category: .security
            )
        }
    }

    /// Loads the persisted cache after a launch that could not read it (the
    /// device was still locked) and replays this session's changes onto it in
    /// order, then saves. Called when protected data becomes available. A
    /// no-op when the cache was readable, or while the keychain is still
    /// unavailable.
    ///
    /// Replaying through the normal mutators re-runs their checks against the
    /// persisted state; for example a signing key that conflicts with a pin
    /// the session could not see is still refused.
    func retryDeferredLoad() {
        var recovered = false
        queue.sync(flags: .barrier) {
            guard self.isPersistenceDegraded else { return }

            let key: SymmetricKey
            if self.encryptionKeyIsEphemeral {
                switch self.keychain.getIdentityKeyWithResult(forKey: self.encryptionKeyName) {
                case .success(let keyData) where !self.discardPersistedCacheOnRecovery:
                    key = SymmetricKey(data: keyData)
                case .success, .itemNotFound:
                    // No usable key: a first run, or a panic wipe whose fresh
                    // key could not be saved. Start a new one.
                    let freshKey = SymmetricKey(size: .bits256)
                    let keyData = freshKey.withUnsafeBytes { Data($0) }
                    guard self.keychain.saveIdentityKey(keyData, forKey: self.encryptionKeyName) else { return }
                    key = freshKey
                case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
                    return
                }
            } else {
                key = self.encryptionKey
            }

            var baseline = IdentityCache()
            if !self.discardPersistedCacheOnRecovery {
                switch self.readPersistedCache(using: key) {
                case .loaded(let loaded):
                    baseline = loaded
                case .unreadable(let error):
                    self.discardUnreadableCache(error)
                case .notFound:
                    break
                case .unavailable:
                    return
                }
            }

            self.encryptionKey = key
            self.encryptionKeyIsEphemeral = false
            self.cacheReadUnavailable = false
            self.discardPersistedCacheOnRecovery = false
            self.cache = baseline
            self.persistedFingerprints = Self.peerEntryFingerprints(in: baseline)
            self.rebuildShortPrefixIndexLocked()

            let mutations = self.deferredMutations
            self.deferredMutations.removeAll()
            self.isReplayingDeferredMutations = true
            for mutation in mutations {
                self.replay(mutation)
            }
            self.isReplayingDeferredMutations = false
            self.saveIdentityCache()
            recovered = true
            SecureLogger.info(
                "Recovered identity cache after unlock; replayed \(mutations.count) change(s)",
                category: .security
            )
        }
        guard recovered else { return }
        // Blocks, verifications, vouches and pins from earlier sessions are visible again.
        let managerID = ObjectIdentifier(self)
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.blockedUsersDidChangeNotification, object: nil)
            NotificationCenter.default.post(
                name: Self.identityStateDidRecoverNotification,
                object: nil,
                userInfo: [Self.managerIDUserInfoKey: managerID]
            )
        }
    }

    /// Requires `queue` (called from `retryDeferredLoad()`'s barrier).
    private func replay(_ mutation: DeferredMutation) {
        switch mutation {
        case let .upsertCryptographicIdentity(fingerprint, noisePublicKey, signingPublicKey, claimedNickname):
            upsertCryptographicIdentity(
                fingerprint: fingerprint,
                noisePublicKey: noisePublicKey,
                signingPublicKey: signingPublicKey,
                claimedNickname: claimedNickname
            )
        case let .recordInviteSigningKey(signingPublicKey, fingerprint, noisePublicKey, claimedNickname):
            recordInviteSigningKey(
                signingPublicKey,
                fingerprint: fingerprint,
                noisePublicKey: noisePublicKey,
                claimedNickname: claimedNickname
            )
        case let .applyAuthenticatedPeerState(fingerprint, noisePublicKey, signingPublicKey, markCapable):
            applyAuthenticatedPeerState(
                fingerprint: fingerprint,
                noisePublicKey: noisePublicKey,
                signingPublicKey: signingPublicKey,
                markPrivateMediaCapable: markCapable
            )
        case let .markPrivateMediaCapable(fingerprint):
            markPrivateMediaCapable(fingerprint: fingerprint)
        case let .bindAuthenticatedSigningPublicKey(signingPublicKey, fingerprint):
            bindAuthenticatedSigningPublicKey(signingPublicKey, fingerprint: fingerprint)
        case let .bindVouchedSigningPublicKey(signingPublicKey, fingerprint):
            bindVouchedSigningPublicKey(signingPublicKey, fingerprint: fingerprint)
        case let .updateSocialIdentity(previous, updated):
            updateSocialIdentity(Self.merging(
                updated,
                changedFrom: previous,
                onto: cache.socialIdentities[updated.fingerprint]
            ))
        case let .setBlocked(fingerprint, isBlocked):
            setBlocked(fingerprint, isBlocked: isBlocked)
        case let .setNostrBlocked(pubkeyHex, isBlocked):
            setNostrBlocked(pubkeyHex, isBlocked: isBlocked)
        case let .setAssociatedNostrBlock(fingerprint, nostrPubkeyHex):
            setAssociatedNostrBlock(forFingerprint: fingerprint, nostrPubkeyHex: nostrPubkeyHex)
        case let .setVerified(fingerprint, verified):
            setVerified(fingerprint: fingerprint, verified: verified)
        case let .recordVouch(vouchee, voucher, timestamp, now):
            recordVouch(voucheeFingerprint: vouchee, voucherFingerprint: voucher, timestamp: timestamp, now: now)
        case let .recordVouchesAndBindSigningKeys(entries, voucher, now):
            _ = recordVouchesAndBindSigningKeys(entries, voucherFingerprint: voucher, now: now)
        case let .markVouchBatchSent(fingerprint, date):
            markVouchBatchSent(to: fingerprint, at: date)
        }
    }

    /// Applies only the fields a session update changed, so a petname, note
    /// or trust level the session could not see survives the replay.
    private static func merging(
        _ updated: SocialIdentity,
        changedFrom previous: SocialIdentity?,
        onto persisted: SocialIdentity?
    ) -> SocialIdentity {
        let before = previous ?? SocialIdentity(
            fingerprint: updated.fingerprint,
            localPetname: nil,
            claimedNickname: "",
            trustLevel: .unknown,
            isFavorite: false,
            isBlocked: false,
            notes: nil
        )
        var merged = persisted ?? before
        if updated.localPetname != before.localPetname { merged.localPetname = updated.localPetname }
        if updated.claimedNickname != before.claimedNickname { merged.claimedNickname = updated.claimedNickname }
        if updated.trustLevel != before.trustLevel { merged.trustLevel = updated.trustLevel }
        if updated.isFavorite != before.isFavorite { merged.isFavorite = updated.isFavorite }
        if updated.isBlocked != before.isBlocked { merged.isBlocked = updated.isBlocked }
        if updated.notes != before.notes { merged.notes = updated.notes }
        return merged
    }
    
    /// Persists the cache. Always invoked on `queue` under a barrier (its
    /// callers run inside `queue.sync(flags: .barrier)`), so `cache` is read
    /// while serialized. The encode + keychain write are done here (already on
    /// the exclusive barrier context), synchronously, so no separate hop is
    /// scheduled and nothing is left to keep the process alive.
    /// Leaves `pendingSave` set if the Keychain write fails so a subsequent
    /// identical update or `forceSave()` retries persistence.
    private func saveIdentityCache(recording mutation: DeferredMutation? = nil) {
        if isReplayingDeferredMutations {
            // `retryDeferredLoad()` persists once after the whole replay.
            return
        }
        if let mutation, isPersistenceDegraded {
            deferredMutations.append(mutation)
        }
        // A peer that is only heard changes nothing in the Keychain copy, so
        // a flood of new keys costs no Keychain write.
        if let mutation, !pendingSave, !isPersistenceDegraded,
           let stranger = strangerChangedLocked(by: mutation) {
            holdStrangerLocked(stranger)
            return
        }
        pendingSave = true
        // On the barrier context already: snapshot is trivially consistent.
        if persist(snapshot: cache) {
            pendingSave = false
        }
        if !isPersistenceDegraded {
            boundStrangersLocked()
        }
    }

    /// Runs `body` with exclusive access to `cache`: inline when already on
    /// `queue` (a deferred-mutation replay calls the public mutators from
    /// inside its barrier), otherwise under a barrier.
    private func withExclusiveAccess<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueSpecificKey) != nil {
            return body()
        }
        return queue.sync(flags: .barrier, execute: body)
    }

    private let jsonEncoder = JSONEncoder()

    /// Encodes, seals, and writes a *snapshot* of the cache to the keychain.
    ///
    /// Takes the cache by value so callers can capture a consistent snapshot
    /// under `queue` and then encode without holding it. Reading `cache`
    /// concurrently with a barrier writer would be a data race on the
    /// dictionary storage, which — because `JSONEncoder` walks that storage —
    /// can spin forever (observed as a CI test-suite hang), so the snapshot
    /// must be taken on `queue`, never off it.
    /// - Returns: `true` if persisted (or intentionally skipped under an ephemeral
    ///   session key or transient cache-read failure), `false` if encoding/sealing/Keychain save failed.
    @discardableResult
    private func persist(snapshot: IdentityCache) -> Bool {
        // Never persist under an ephemeral key or after a transient cache-read
        // failure — doing so would overwrite persisted identity pins/blocks.
        guard !encryptionKeyIsEphemeral, !cacheReadUnavailable else {
            SecureLogger.debug("Skipping identity cache save (keychain unavailable at load)", category: .security)
            return true
        }

        do {
            // Only peers the user has a relationship with reach the Keychain.
            let fingerprints = fingerprintsToPersist(in: snapshot)
            let data = try jsonEncoder.encode(Self.keychainCopy(of: snapshot, keeping: fingerprints))
            let sealedBox = try AES.GCM.seal(data, using: encryptionKey)
            let saved = keychain.saveIdentityKey(sealedBox.combined!, forKey: cacheKey)
            if saved {
                persistedFingerprints = fingerprints
                SecureLogger.debug("Identity cache saved to keychain", category: .security)
            }
            return saved
        } catch {
            SecureLogger.error(error, context: "Failed to save identity cache", category: .security)
            return false
        }
    }

    // Force a flush (for app-termination / lifecycle events — NOT from
    // `deinit`, which persists inline; see the deinit note). Every mutating
    // API already persists inline inside its own barrier via
    // `saveIdentityCache`, so by the time this is called the keychain is
    // already up to date and this is normally a no-op; it exists as a
    // belt-and-suspenders flush of any `pendingSave` left set.
    //
    // Runs synchronously inside a `queue.sync(flags: .barrier)`: the barrier
    // makes the `cache` read race-free (a plain off-queue read races in-flight
    // barrier writers — JSONEncoder walking a concurrently-mutated dictionary
    // can spin forever, which surfaced as a CI hang), and being synchronous it
    // leaves nothing scheduled to keep the process alive at teardown. Safe
    // against re-entrant deadlock because this is never invoked from `deinit`
    // (the only path that can run *on* `queue`).
    func forceSave() {
        queue.sync(flags: .barrier) {
            if !isPersistenceDegraded {
                // A flush also drops strangers that have aged out.
                boundStrangersLocked()
            }
            guard pendingSave else { return }
            if persist(snapshot: cache) {
                pendingSave = false
            }
        }
    }
    
    // MARK: - Social Identity Management
    
    func getSocialIdentity(for fingerprint: String) -> SocialIdentity? {
        queue.sync {
            return cache.socialIdentities[fingerprint]
        }
    }

    func getBlockedSocialIdentities() -> [SocialIdentity] {
        queue.sync {
            return cache.socialIdentities.values.filter(\.isBlocked)
        }
    }

    // MARK: - Cryptographic Identities

    /// Insert or update a cryptographic identity and optionally persist its signing key and claimed nickname.
    ///
    /// TOFU signing-key pinning: once a signing key has been persisted for a
    /// fingerprint, an update carrying a *different* signing key is refused in
    /// full (including the claimed-nickname update) and security-logged. This
    /// mirrors `BLEPeerRegistry.upsertVerifiedAnnounce` — without it, an
    /// attacker replaying a victim's noiseKey/peerID with their own signing
    /// key could overwrite the victim's persisted identity while the victim is
    /// offline or after an app restart. The refusal is permanent: there is
    /// currently no targeted in-app way to reset the pin (`setVerified` does
    /// not touch it). Recovering from a legitimate signing re-key requires the
    /// peer to establish a new noise identity (new peerID) or the local user
    /// to wipe all identity data (`clearAllIdentityData`, e.g. panic wipe).
    ///
    /// A signing key that differs from the one in an invite is not pinned:
    /// neither is proven, and only a Noise session can settle it
    /// (`applyAuthenticatedPeerState`).
    /// - Parameters:
    ///   - fingerprint: SHA-256 hex of the Noise static public key
    ///   - noisePublicKey: Noise static public key data
    ///   - signingPublicKey: Optional Ed25519 signing public key for authenticating public messages
    ///   - claimedNickname: Optional latest claimed nickname to persist into social identity
    func upsertCryptographicIdentity(fingerprint: String, noisePublicKey: Data, signingPublicKey: Data?, claimedNickname: String? = nil) {
        withExclusiveAccess {
            var changed = false
            let now = Date()
            if var existing = self.cache.cryptographicIdentities[fingerprint] {
                if let pinnedSigningKey = existing.signingPublicKey,
                   let announcedSigningKey = signingPublicKey,
                   pinnedSigningKey != announcedSigningKey {
                    SecureLogger.warning("🚨 Refusing to replace pinned signing key for \(fingerprint.prefix(8))… (possible impersonation attempt)", category: .security)
                    return
                }
                // Update keys only if changed
                let conflictsWithInvite = existing.signingPublicKey == nil
                    && existing.inviteSigningPublicKey != nil
                    && existing.inviteSigningPublicKey != signingPublicKey
                let nextSigningKey = conflictsWithInvite ? nil : signingPublicKey ?? existing.signingPublicKey
                if existing.publicKey != noisePublicKey {
                    existing = CryptographicIdentity(
                        fingerprint: fingerprint,
                        publicKey: noisePublicKey,
                        signingPublicKey: nextSigningKey,
                        inviteSigningPublicKey: existing.inviteSigningPublicKey,
                        firstSeen: existing.firstSeen
                    )
                    self.cache.cryptographicIdentities[fingerprint] = existing
                    changed = true
                } else if existing.signingPublicKey != nextSigningKey {
                    existing.signingPublicKey = nextSigningKey
                    self.cache.cryptographicIdentities[fingerprint] = existing
                    changed = true
                }
            } else {
                // New entry
                let entry = CryptographicIdentity(
                    fingerprint: fingerprint,
                    publicKey: noisePublicKey,
                    signingPublicKey: signingPublicKey,
                    firstSeen: now
                )
                self.cache.cryptographicIdentities[fingerprint] = entry
                self.indexShortPrefixLocked(for: fingerprint)
                changed = true
            }

            // Optionally persist claimed nickname into social identity
            if let claimed = claimedNickname, self.setClaimedNicknameLocked(claimed, fingerprint: fingerprint) {
                changed = true
            }

            // Periodic peer announces re-submit identical keys and nicknames;
            // skip JSON encoding, AES-GCM sealing, and Keychain IPC when unchanged
            // unless a prior write failed and is still pending retry.
            guard changed || self.pendingSave else { return }
            self.saveIdentityCache(recording: .upsertCryptographicIdentity(
                fingerprint: fingerprint,
                noisePublicKey: noisePublicKey,
                signingPublicKey: signingPublicKey,
                claimedNickname: claimedNickname
            ))
        }
    }

    func recordInviteSigningKey(_ signingPublicKey: Data, fingerprint: String, noisePublicKey: Data, claimedNickname: String) {
        withExclusiveAccess {
            var identity = self.cache.cryptographicIdentities[fingerprint] ?? CryptographicIdentity(
                fingerprint: fingerprint,
                publicKey: noisePublicKey,
                firstSeen: Date()
            )
            if let pinned = identity.signingPublicKey, pinned != signingPublicKey { return }
            var changed = self.setClaimedNicknameLocked(claimedNickname, fingerprint: fingerprint)
            if identity.signingPublicKey == nil, identity.inviteSigningPublicKey != signingPublicKey {
                identity.inviteSigningPublicKey = signingPublicKey
                self.cache.cryptographicIdentities[fingerprint] = identity
                self.indexShortPrefixLocked(for: fingerprint)
                changed = true
            }
            guard changed || self.pendingSave else { return }
            self.saveIdentityCache(recording: .recordInviteSigningKey(
                signingPublicKey,
                fingerprint: fingerprint,
                noisePublicKey: noisePublicKey,
                claimedNickname: claimedNickname
            ))
        }
    }

    /// Returns `false` when the nickname is already stored.
    private func setClaimedNicknameLocked(_ claimed: String, fingerprint: String) -> Bool {
        if var identity = cache.socialIdentities[fingerprint] {
            guard identity.claimedNickname != claimed else { return false }
            identity.claimedNickname = claimed
            cache.socialIdentities[fingerprint] = identity
        } else {
            cache.socialIdentities[fingerprint] = SocialIdentity(
                fingerprint: fingerprint,
                localPetname: nil,
                claimedNickname: claimed,
                trustLevel: .unknown,
                isFavorite: false,
                isBlocked: false,
                notes: nil
            )
        }
        return true
    }

    private func rebuildShortPrefixIndexLocked() {
        fingerprintsByShortPrefix.removeAll(keepingCapacity: true)
        for fingerprint in cache.cryptographicIdentities.keys {
            indexShortPrefixLocked(for: fingerprint)
        }
    }

    private func indexShortPrefixLocked(for fingerprint: String) {
        guard fingerprint.utf8.count >= 16 else { return }
        let prefix = String(fingerprint.prefix(16))
        fingerprintsByShortPrefix[prefix, default: []].insert(fingerprint)
    }

    /// Find cryptographic identities whose fingerprint prefix matches a peerID (16-hex) short ID — O(1).
    func getCryptoIdentitiesByPeerIDPrefix(_ peerID: PeerID) -> [CryptographicIdentity] {
        queue.sync {
            // Defensive: ensure hex and correct length
            guard peerID.isShort else { return [] }
            guard let fps = fingerprintsByShortPrefix[peerID.id] else { return [] }
            return fps.compactMap { cache.cryptographicIdentities[$0] }
        }
    }

    /// Atomic single-barrier, single-Keychain-persist update for authenticated Noise peer state
    /// (replaces 3 separate barriers + 3 JSON/AES-GCM/Keychain writes per handshake).
    func applyAuthenticatedPeerState(
        fingerprint: String,
        noisePublicKey: Data,
        signingPublicKey: Data,
        markPrivateMediaCapable: Bool
    ) {
        guard !fingerprint.isEmpty else { return }
        let apply = {
            var changed = false
            if signingPublicKey.count == AuthenticatedPeerStatePacket.signingPublicKeyLength {
                var bindings = self.cache.authenticatedSigningKeysByFingerprint ?? [:]
                if bindings[fingerprint] != signingPublicKey {
                    bindings[fingerprint] = signingPublicKey
                    self.cache.authenticatedSigningKeysByFingerprint = bindings
                    changed = true
                }
                // The session's key takes the place of a vouched one.
                if self.cache.vouchedSigningKeysByFingerprint.removeValue(forKey: fingerprint) != nil {
                    changed = true
                }
            }
            let now = Date()
            if var existing = self.cache.cryptographicIdentities[fingerprint] {
                if existing.publicKey != noisePublicKey {
                    existing = CryptographicIdentity(
                        fingerprint: fingerprint,
                        publicKey: noisePublicKey,
                        signingPublicKey: signingPublicKey,
                        firstSeen: existing.firstSeen
                    )
                    self.cache.cryptographicIdentities[fingerprint] = existing
                    self.indexShortPrefixLocked(for: fingerprint)
                    changed = true
                } else if existing.signingPublicKey != signingPublicKey {
                    existing.signingPublicKey = signingPublicKey
                    self.cache.cryptographicIdentities[fingerprint] = existing
                    changed = true
                }
            } else {
                self.cache.cryptographicIdentities[fingerprint] = CryptographicIdentity(
                    fingerprint: fingerprint,
                    publicKey: noisePublicKey,
                    signingPublicKey: signingPublicKey,
                    firstSeen: now
                )
                self.indexShortPrefixLocked(for: fingerprint)
                changed = true
            }
            if markPrivateMediaCapable {
                var pinned = self.cache.privateMediaCapableFingerprints ?? []
                if pinned.insert(fingerprint).inserted {
                    self.cache.privateMediaCapableFingerprints = pinned
                    changed = true
                }
            }
            guard changed || self.pendingSave || self.isPersistenceDegraded else { return }
            self.saveIdentityCache(recording: .applyAuthenticatedPeerState(
                fingerprint: fingerprint,
                noisePublicKey: noisePublicKey,
                signingPublicKey: signingPublicKey,
                markPrivateMediaCapable: markPrivateMediaCapable
            ))
        }
        if DispatchQueue.getSpecific(key: queueSpecificKey) != nil {
            apply()
        } else {
            queue.sync(flags: .barrier, execute: apply)
        }
    }

    // MARK: - Private-media downgrade protection

    func markPrivateMediaCapable(fingerprint: String) {
        guard !fingerprint.isEmpty else { return }
        let insertAndPersist = {
            var pinned = self.cache.privateMediaCapableFingerprints ?? []
            let inserted = pinned.insert(fingerprint).inserted
            if inserted {
                self.cache.privateMediaCapableFingerprints = pinned
            }
            guard inserted || self.pendingSave else { return }
            self.saveIdentityCache(recording: .markPrivateMediaCapable(fingerprint: fingerprint))
        }
        // Downgrade decisions can run immediately after an authenticated
        // announce. Make the pin visible before returning; merely enqueueing a
        // barrier leaves a cross-queue window where a replay can look legacy.
        // The queue-specific fast path prevents self-deadlock if a future
        // identity-state mutation records the capability from inside `queue`.
        if DispatchQueue.getSpecific(key: queueSpecificKey) != nil {
            insertAndPersist()
        } else {
            queue.sync(flags: .barrier, execute: insertAndPersist)
        }
    }

    func hasObservedPrivateMediaCapability(fingerprint: String) -> Bool {
        guard !fingerprint.isEmpty else { return false }
        return queue.sync {
            cache.privateMediaCapableFingerprints?.contains(fingerprint) == true
        }
    }

    // MARK: - Noise-authenticated announcement identity

    func bindAuthenticatedSigningPublicKey(_ signingPublicKey: Data, fingerprint: String) {
        guard signingPublicKey.count == AuthenticatedPeerStatePacket.signingPublicKeyLength,
              !fingerprint.isEmpty else { return }
        let bindAndPersist = {
            var bindings = self.cache.authenticatedSigningKeysByFingerprint ?? [:]
            var bindingChanged = bindings[fingerprint] != signingPublicKey
            bindings[fingerprint] = signingPublicKey
            self.cache.authenticatedSigningKeysByFingerprint = bindings
            // The session's key takes the place of a vouched one.
            if self.cache.vouchedSigningKeysByFingerprint.removeValue(forKey: fingerprint) != nil {
                bindingChanged = true
            }
            if var cryptoIdentity = self.cache.cryptographicIdentities[fingerprint] {
                cryptoIdentity.signingPublicKey = signingPublicKey
                self.cache.cryptographicIdentities[fingerprint] = cryptoIdentity
            }
            guard bindingChanged || self.pendingSave || self.isPersistenceDegraded else { return }
            self.saveIdentityCache(recording: .bindAuthenticatedSigningPublicKey(signingPublicKey, fingerprint: fingerprint))
        }
        if DispatchQueue.getSpecific(key: queueSpecificKey) != nil {
            bindAndPersist()
        } else {
            queue.sync(flags: .barrier, execute: bindAndPersist)
        }
    }

    /// Stores the signing key that a verified voucher attested for
    /// `fingerprint`, apart from the keys that Noise sessions bound. Unlike
    /// a Noise-authenticated binding, a vouch only fills a gap: it never
    /// replaces a stored key and never binds a key for a peer I verified.
    /// These are the live vouch path's own conditions.
    /// A replay after a locked launch checks them again against the
    /// persisted cache, which the locked session could not read.
    func bindVouchedSigningPublicKey(_ signingPublicKey: Data, fingerprint: String) {
        guard signingPublicKey.count == AuthenticatedPeerStatePacket.signingPublicKeyLength,
              !fingerprint.isEmpty else { return }
        withExclusiveAccess {
            guard self.cache.authenticatedSigningKeysByFingerprint?[fingerprint] == nil,
                  self.cache.vouchedSigningKeysByFingerprint[fingerprint] == nil,
                  !self.cache.verifiedFingerprints.contains(fingerprint) else {
                if self.pendingSave {
                    self.saveIdentityCache()
                }
                return
            }
            self.cache.vouchedSigningKeysByFingerprint[fingerprint] = signingPublicKey
            if var cryptoIdentity = self.cache.cryptographicIdentities[fingerprint] {
                cryptoIdentity.signingPublicKey = signingPublicKey
                self.cache.cryptographicIdentities[fingerprint] = cryptoIdentity
            }
            self.saveIdentityCache(recording: .bindVouchedSigningPublicKey(signingPublicKey, fingerprint: fingerprint))
        }
    }

    func authenticatedSigningPublicKey(forFingerprint fingerprint: String) -> Data? {
        guard !fingerprint.isEmpty else { return nil }
        return queue.sync {
            cache.authenticatedSigningKeysByFingerprint?[fingerprint]
                ?? cache.vouchedSigningKeysByFingerprint[fingerprint]
        }
    }

    func sessionBoundSigningPublicKey(forFingerprint fingerprint: String) -> Data? {
        guard !fingerprint.isEmpty else { return nil }
        return queue.sync {
            cache.authenticatedSigningKeysByFingerprint?[fingerprint]
        }
    }
    
    func updateSocialIdentity(_ identity: SocialIdentity) {
        withExclusiveAccess {
            let previous = self.cache.socialIdentities[identity.fingerprint]
            guard previous != identity || self.pendingSave else { return }
            self.cache.socialIdentities[identity.fingerprint] = identity
            self.saveIdentityCache(recording: .updateSocialIdentity(previous: previous, updated: identity))
        }
    }
    
    // MARK: - Blocked Users Management
    
    func isBlocked(fingerprint: String) -> Bool {
        queue.sync {
            return cache.socialIdentities[fingerprint]?.isBlocked ?? false
        }
    }

    func blockAndTrustSnapshot() -> (blockedFingerprints: Set<String>, verifiedFingerprints: Set<String>) {
        queue.sync {
            var blocked = Set<String>()
            for (fp, social) in cache.socialIdentities where social.isBlocked {
                blocked.insert(fp)
            }
            return (blocked, cache.verifiedFingerprints)
        }
    }
    
    func setBlocked(_ fingerprint: String, isBlocked: Bool) {
        SecureLogger.info("User \(isBlocked ? "blocked" : "unblocked"): \(fingerprint)", category: .security)
        
        withExclusiveAccess {
            var changed = false
            if var identity = self.cache.socialIdentities[fingerprint] {
                let nextFavorite = isBlocked ? false : identity.isFavorite
                if identity.isBlocked != isBlocked || identity.isFavorite != nextFavorite {
                    identity.isBlocked = isBlocked
                    identity.isFavorite = nextFavorite
                    self.cache.socialIdentities[fingerprint] = identity
                    changed = true
                }
            } else {
                // Create new social identity for this fingerprint
                let newIdentity = SocialIdentity(
                    fingerprint: fingerprint,
                    localPetname: nil,
                    claimedNickname: "Unknown",
                    trustLevel: .unknown,
                    isFavorite: false,
                    isBlocked: isBlocked,
                    notes: nil
                )
                self.cache.socialIdentities[fingerprint] = newIdentity
                changed = true
            }

            if !isBlocked {
                var removedHexes: Set<String> = []
                if var mapping = self.cache.blockedNostrPubkeysByFingerprint,
                   let associatedHex = mapping.removeValue(forKey: fingerprint) {
                    self.cache.blockedNostrPubkeysByFingerprint = mapping.isEmpty ? nil : mapping
                    removedHexes.insert(associatedHex)
                }
                if var additional = self.cache.additionalBlockedNostrPubkeysByFingerprint,
                   let extraHexes = additional.removeValue(forKey: fingerprint) {
                    self.cache.additionalBlockedNostrPubkeysByFingerprint = additional.isEmpty ? nil : additional
                    removedHexes.formUnion(extraHexes)
                }
                if !removedHexes.isEmpty {
                    let remainingPrimary = self.cache.blockedNostrPubkeysByFingerprint?.values
                    let remainingAdditional = self.cache.additionalBlockedNostrPubkeysByFingerprint?.values
                    for associatedHex in removedHexes {
                        let stillInPrimary = remainingPrimary?.contains(associatedHex) ?? false
                        let stillInAdditional = remainingAdditional?.contains(where: { $0.contains(associatedHex) }) ?? false
                        if !stillInPrimary && !stillInAdditional {
                            self.cache.blockedNostrPubkeys.remove(associatedHex)
                        }
                    }
                    changed = true
                }
            }

            // Record explicit unblocks (and blocks) while persistence is degraded even
            // when the incomplete session cache already matches, so recovery replay
            // does not restore a cleared persisted block.
            guard changed || self.pendingSave || self.isPersistenceDegraded else { return }
            self.saveIdentityCache(recording: .setBlocked(fingerprint: fingerprint, isBlocked: isBlocked))
        }
    }

    // MARK: - Geohash (Nostr) Blocking

    static let blockedUsersDidChangeNotification = Notification.Name("bitchat.blockedUsersDidChange")
    static let identityStateDidRecoverNotification = Notification.Name("bitchat.identityStateDidRecover")
    static let managerIDUserInfoKey = "managerID"
    
    func isNostrBlocked(pubkeyHexLowercased: String) -> Bool {
        queue.sync {
            return cache.blockedNostrPubkeys.contains(pubkeyHexLowercased.lowercased())
        }
    }
    
    func setNostrBlocked(_ pubkeyHexLowercased: String, isBlocked: Bool) {
        let key = pubkeyHexLowercased.lowercased()
        var didChange = false
        withExclusiveAccess {
            var changed: Bool
            if isBlocked {
                changed = self.cache.blockedNostrPubkeys.insert(key).inserted
            } else {
                changed = self.cache.blockedNostrPubkeys.remove(key) != nil
                if var mapping = self.cache.blockedNostrPubkeysByFingerprint {
                    let beforeCount = mapping.count
                    mapping = mapping.filter { $0.value != key }
                    if mapping.count != beforeCount {
                        self.cache.blockedNostrPubkeysByFingerprint = mapping.isEmpty ? nil : mapping
                        changed = true
                    }
                }
                if var additional = self.cache.additionalBlockedNostrPubkeysByFingerprint {
                    var additionalChanged = false
                    for (fp, var keys) in additional where keys.remove(key) != nil {
                        additionalChanged = true
                        if keys.isEmpty {
                            additional.removeValue(forKey: fp)
                        } else {
                            additional[fp] = keys
                        }
                    }
                    if additionalChanged {
                        self.cache.additionalBlockedNostrPubkeysByFingerprint = additional.isEmpty ? nil : additional
                        changed = true
                    }
                }
            }
            // A replay posts once, after it finishes.
            didChange = changed && !self.isReplayingDeferredMutations
            // Record explicit unblocks while persistence is degraded even when the key
            // is absent from the incomplete session cache, so recovery replay does not
            // revive a previously persisted block.
            guard changed || self.pendingSave || self.isPersistenceDegraded else { return }
            self.saveIdentityCache(recording: .setNostrBlocked(pubkeyHex: key, isBlocked: isBlocked))
        }
        if didChange {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.blockedUsersDidChangeNotification, object: nil)
            }
        }
    }

    func setAssociatedNostrBlock(forFingerprint fingerprint: String, nostrPubkeyHex: String) {
        let key = nostrPubkeyHex.lowercased()
        var didChange = false
        withExclusiveAccess {
            var changed = self.cache.blockedNostrPubkeys.insert(key).inserted
            var mapping = self.cache.blockedNostrPubkeysByFingerprint ?? [:]
            if let existingPrimary = mapping[fingerprint] {
                if existingPrimary != key {
                    var additional = self.cache.additionalBlockedNostrPubkeysByFingerprint ?? [:]
                    var keys = additional[fingerprint] ?? []
                    if keys.insert(key).inserted {
                        additional[fingerprint] = keys
                        self.cache.additionalBlockedNostrPubkeysByFingerprint = additional
                        changed = true
                    }
                }
            } else {
                mapping[fingerprint] = key
                self.cache.blockedNostrPubkeysByFingerprint = mapping
                if var additional = self.cache.additionalBlockedNostrPubkeysByFingerprint,
                   var keys = additional[fingerprint],
                   keys.remove(key) != nil {
                    if keys.isEmpty {
                        additional.removeValue(forKey: fingerprint)
                    } else {
                        additional[fingerprint] = keys
                    }
                    self.cache.additionalBlockedNostrPubkeysByFingerprint = additional.isEmpty ? nil : additional
                }
                changed = true
            }
            // A replay posts once, after it finishes.
            didChange = changed && !self.isReplayingDeferredMutations
            guard changed || self.pendingSave || self.isPersistenceDegraded else { return }
            self.saveIdentityCache(recording: .setAssociatedNostrBlock(fingerprint: fingerprint, nostrPubkeyHex: key))
        }
        if didChange {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.blockedUsersDidChangeNotification, object: nil)
            }
        }
    }
    
    func getBlockedNostrPubkeys() -> Set<String> {
        queue.sync { cache.blockedNostrPubkeys }
    }
    
    // MARK: - Cleanup
    
    func clearAllIdentityData() {
        SecureLogger.warning("Clearing all identity data", category: .security)
        
        queue.sync(flags: .barrier) {
            self.cache = IdentityCache()
            self.fingerprintsByShortPrefix.removeAll()
            self.persistedFingerprints.removeAll()
            self.strangerSince.removeAll()
            // Which peers the other stores referred to is from before the
            // wipe as well. A peer heard from here on is a stranger until
            // `setPeerRelationships` names it again.
            self.rememberedPeerIDs.removeAll()
            self.sessionOnlyPeerIDs.removeAll()
            self.peerRelationshipsAreComplete = false
            self.cacheReadUnavailable = false
            self.pendingSave = false
            // Nothing from before the wipe may come back through a replay.
            self.deferredMutations.removeAll()

            // Delete the encrypted cache and previous cache encryption key from
            // keychain, then generate and persist a fresh encryption key so
            // post-panic blocks, verifications, and pins remain readable across
            // the next cold launch instead of being sealed under a deleted key.
            let deletedCache = self.keychain.deleteIdentityKey(forKey: self.cacheKey)
            SecureLogger.logKeyOperation(.delete, keyType: "identity cache", success: deletedCache)
            _ = self.keychain.deleteIdentityKey(forKey: self.encryptionKeyName)

            let freshKey = SymmetricKey(size: .bits256)
            let keyData = freshKey.withUnsafeBytes { Data($0) }
            let saved = self.keychain.saveIdentityKey(keyData, forKey: self.encryptionKeyName)
            self.encryptionKey = freshKey
            self.encryptionKeyIsEphemeral = !saved
            // If the fresh key could not be saved, the old cache may still be
            // in the keychain; a later recovery must not load it.
            self.discardPersistedCacheOnRecovery = !saved
            SecureLogger.logKeyOperation(.generate, keyType: "identity cache encryption key", success: saved)
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.blockedUsersDidChangeNotification, object: nil)
        }
    }
    
    // MARK: - Verification
    
    func setVerified(fingerprint: String, verified: Bool) {
        withExclusiveAccess {
            let wasVerified = self.cache.verifiedFingerprints.contains(fingerprint)
            let desiredTrust: TrustLevel = verified ? .verified : .casual
            let socialNeedsUpdate = self.cache.socialIdentities[fingerprint].map { $0.trustLevel != desiredTrust } ?? false
            guard wasVerified != verified || socialNeedsUpdate else {
                // A no-op call still retries a save that failed earlier, and records
                // explicit unverifies/verifies against an unloaded persisted cache.
                if self.pendingSave || self.isPersistenceDegraded {
                    self.saveIdentityCache(recording: .setVerified(fingerprint: fingerprint, verified: verified))
                }
                return
            }

            SecureLogger.info("Fingerprint \(verified ? "verified" : "unverified"): \(fingerprint)", category: .security)

            if verified {
                self.cache.verifiedFingerprints.insert(fingerprint)
                var verifiedAt = self.cache.verifiedAt ?? [:]
                verifiedAt[fingerprint] = Date()
                self.cache.verifiedAt = verifiedAt
            } else {
                self.cache.verifiedFingerprints.remove(fingerprint)
                self.cache.verifiedAt?.removeValue(forKey: fingerprint)
            }

            // Update trust level if social identity exists
            if var identity = self.cache.socialIdentities[fingerprint] {
                identity.trustLevel = desiredTrust
                self.cache.socialIdentities[fingerprint] = identity
            }

            self.saveIdentityCache(recording: .setVerified(fingerprint: fingerprint, verified: verified))
        }
    }
    
    func isVerified(fingerprint: String) -> Bool {
        queue.sync {
            return cache.verifiedFingerprints.contains(fingerprint)
        }
    }
    
    func getVerifiedFingerprints() -> Set<String> {
        queue.sync {
            return cache.verifiedFingerprints
        }
    }

    // MARK: - Vouching (transitive verification)

    /// Maximum vouchers retained per vouchee (most recent kept).
    static let maxVouchersPerVouchee = 8

    /// Records an accepted vouch, enforcing every accept-policy gate that can
    /// be evaluated against stored state (signature verification is the
    /// caller's job — it needs the sender's announce-bound signing key):
    /// - the voucher must be a fingerprint *I* verified
    /// - self-vouches are ignored
    /// - vouches for peers I already verified are ignored (nothing to add)
    /// - attestations outside the validity window are ignored
    /// - at most `maxVouchersPerVouchee` vouchers are kept per vouchee
    ///
    /// Returns true when the vouch was stored (or refreshed).
    @discardableResult
    func recordVouch(voucheeFingerprint: String, voucherFingerprint: String, timestamp: Date) -> Bool {
        recordVouch(
            voucheeFingerprint: voucheeFingerprint,
            voucherFingerprint: voucherFingerprint,
            timestamp: timestamp,
            now: Date()
        )
    }

    private static func isBlocked(fingerprint: String, in cache: IdentityCache) -> Bool {
        cache.socialIdentities[fingerprint]?.isBlocked == true
    }

    @discardableResult
    func recordVouch(voucheeFingerprint: String, voucherFingerprint: String, timestamp: Date, now: Date) -> Bool {
        withExclusiveAccess {
            guard voucheeFingerprint != voucherFingerprint,
                  !Self.isBlocked(fingerprint: voucherFingerprint, in: self.cache),
                  !Self.isBlocked(fingerprint: voucheeFingerprint, in: self.cache),
                  self.cache.verifiedFingerprints.contains(voucherFingerprint),
                  !self.cache.verifiedFingerprints.contains(voucheeFingerprint) else {
                return false
            }
            let age = now.timeIntervalSince(timestamp)
            guard age <= VouchAttestation.maxAge, age >= -VouchAttestation.maxClockSkew else {
                return false
            }

            let previousRecords = self.cache.vouchesByVouchee?[voucheeFingerprint] ?? []
            var records = previousRecords
            if let index = records.firstIndex(where: { $0.voucherFingerprint == voucherFingerprint }) {
                let newest = max(records[index].timestamp, timestamp)
                records[index] = VouchRecord(voucherFingerprint: voucherFingerprint, timestamp: newest)
            } else {
                records.append(VouchRecord(voucherFingerprint: voucherFingerprint, timestamp: timestamp))
            }
            // Keep the most recent vouchers up to the cap.
            records.sort { $0.timestamp > $1.timestamp }
            let capped = Array(records.prefix(Self.maxVouchersPerVouchee))
            guard capped.contains(where: { $0.voucherFingerprint == voucherFingerprint }) else {
                return false // Full of fresher vouches; nothing changed.
            }

            if capped != previousRecords {
                var vouches = self.cache.vouchesByVouchee ?? [:]
                vouches[voucheeFingerprint] = capped
                self.cache.vouchesByVouchee = vouches
                self.saveIdentityCache(recording: .recordVouch(
                    voucheeFingerprint: voucheeFingerprint,
                    voucherFingerprint: voucherFingerprint,
                    timestamp: timestamp,
                    now: now
                ))
            } else if self.pendingSave {
                self.saveIdentityCache()
            }
            return true
        }
    }

    @discardableResult
    func recordVouchesAndBindSigningKeys(
        _ entries: [(voucheeFingerprint: String, signingKey: Data, timestamp: Date)],
        voucherFingerprint: String,
        now: Date
    ) -> Int {
        guard !entries.isEmpty else { return 0 }
        return withExclusiveAccess {
            guard !Self.isBlocked(fingerprint: voucherFingerprint, in: self.cache),
                  self.cache.verifiedFingerprints.contains(voucherFingerprint) else { return 0 }
            var accepted = 0
            var acceptedEntries: [(voucheeFingerprint: String, signingKey: Data, timestamp: Date)] = []
            var dirty = false
            var vouches = self.cache.vouchesByVouchee ?? [:]
            let sessionBoundKeys = self.cache.authenticatedSigningKeysByFingerprint ?? [:]
            var vouchedKeys = self.cache.vouchedSigningKeysByFingerprint
            var vouchesMutated = false
            var vouchedKeysMutated = false

            for entry in entries {
                let voucheeFingerprint = entry.voucheeFingerprint
                guard voucheeFingerprint != voucherFingerprint,
                      !Self.isBlocked(fingerprint: voucheeFingerprint, in: self.cache),
                      !self.cache.verifiedFingerprints.contains(voucheeFingerprint) else {
                    continue
                }
                let age = now.timeIntervalSince(entry.timestamp)
                guard age <= VouchAttestation.maxAge, age >= -VouchAttestation.maxClockSkew else {
                    continue
                }
                if let existingAuthKey = sessionBoundKeys[voucheeFingerprint] ?? vouchedKeys[voucheeFingerprint],
                   existingAuthKey != entry.signingKey {
                    SecureLogger.warning(
                        "🪪 Rejecting vouch for \(voucheeFingerprint.prefix(8))… from \(voucherFingerprint.prefix(8))…: attested signing key conflicts with authenticated key",
                        category: .security
                    )
                    continue
                }

                let previousRecords = vouches[voucheeFingerprint] ?? []
                var records = previousRecords
                if let index = records.firstIndex(where: { $0.voucherFingerprint == voucherFingerprint }) {
                    let newest = max(records[index].timestamp, entry.timestamp)
                    records[index] = VouchRecord(voucherFingerprint: voucherFingerprint, timestamp: newest)
                } else {
                    records.append(VouchRecord(voucherFingerprint: voucherFingerprint, timestamp: entry.timestamp))
                }
                records.sort { $0.timestamp > $1.timestamp }
                let capped = Array(records.prefix(Self.maxVouchersPerVouchee))
                guard capped.contains(where: { $0.voucherFingerprint == voucherFingerprint }) else {
                    continue
                }

                if capped != previousRecords {
                    vouches[voucheeFingerprint] = capped
                    vouchesMutated = true
                    dirty = true
                }
                if entry.signingKey.count == AuthenticatedPeerStatePacket.signingPublicKeyLength,
                   !voucheeFingerprint.isEmpty,
                   sessionBoundKeys[voucheeFingerprint] == nil,
                   vouchedKeys[voucheeFingerprint] == nil {
                    vouchedKeys[voucheeFingerprint] = entry.signingKey
                    vouchedKeysMutated = true
                    if var cryptoIdentity = self.cache.cryptographicIdentities[voucheeFingerprint] {
                        cryptoIdentity.signingPublicKey = entry.signingKey
                        self.cache.cryptographicIdentities[voucheeFingerprint] = cryptoIdentity
                    }
                    dirty = true
                }
                accepted += 1
                acceptedEntries.append(entry)
            }

            if vouchesMutated {
                self.cache.vouchesByVouchee = vouches
            }
            if vouchedKeysMutated {
                self.cache.vouchedSigningKeysByFingerprint = vouchedKeys
            }
            if dirty || (accepted > 0 && (self.pendingSave || self.isPersistenceDegraded)) {
                self.saveIdentityCache(recording: .recordVouchesAndBindSigningKeys(
                    entries: acceptedEntries,
                    voucherFingerprint: voucherFingerprint,
                    now: now
                ))
            }
            return accepted
        }
    }

    /// The vouches that currently count for `fingerprint`. Validity is
    /// recomputed here rather than maintained by cascade deletes: a record
    /// only counts while its voucher is still verified-by-me and its
    /// timestamp is within the expiry window.
    func validVouchers(for fingerprint: String) -> [VouchRecord] {
        validVouchers(for: fingerprint, now: Date())
    }

    func validVouchers(for fingerprint: String, now: Date) -> [VouchRecord] {
        queue.sync {
            self.validVouchersLocked(for: fingerprint, now: now)
        }
    }

    /// Requires `queue`.
    private func validVouchersLocked(for fingerprint: String, now: Date) -> [VouchRecord] {
        Self.validVouchers(for: fingerprint, in: cache, now: now)
    }

    private static func validVouchers(for fingerprint: String, in cache: IdentityCache, now: Date) -> [VouchRecord] {
        guard let records = cache.vouchesByVouchee?[fingerprint] else { return [] }
        return records.filter { record in
            record.voucherFingerprint != fingerprint
                && !isBlocked(fingerprint: record.voucherFingerprint, in: cache)
                && cache.verifiedFingerprints.contains(record.voucherFingerprint)
                && now.timeIntervalSince(record.timestamp) <= VouchAttestation.maxAge
        }
    }

    /// True when the peer has at least one valid vouch and no explicit
    /// verification of ours.
    func isVouched(fingerprint: String) -> Bool {
        isVouched(fingerprint: fingerprint, now: Date())
    }

    func isVouched(fingerprint: String, now: Date) -> Bool {
        queue.sync {
            guard !self.cache.verifiedFingerprints.contains(fingerprint) else { return false }
            return !self.validVouchersLocked(for: fingerprint, now: now).isEmpty
        }
    }

    func lastVouchBatchSent(to fingerprint: String) -> Date? {
        queue.sync { cache.vouchBatchSentAt?[fingerprint] }
    }

    func markVouchBatchSent(to fingerprint: String, at date: Date) {
        withExclusiveAccess {
            var sentAt = self.cache.vouchBatchSentAt ?? [:]
            guard sentAt[fingerprint] != date || self.pendingSave else { return }
            sentAt[fingerprint] = date
            self.cache.vouchBatchSentAt = sentAt
            self.saveIdentityCache(recording: .markVouchBatchSent(fingerprint: fingerprint, at: date))
        }
    }

    /// The peer's announce-bound Ed25519 signing key, if seen this session.
    func signingPublicKey(forFingerprint fingerprint: String) -> Data? {
        queue.sync { cache.cryptographicIdentities[fingerprint]?.signingPublicKey }
    }

    /// Verified fingerprints ordered most recently verified first (entries
    /// without a recorded verification time sort last), excluding the given
    /// fingerprint. Feeds the outgoing vouch batch.
    func mostRecentlyVerifiedFingerprints(limit: Int, excluding fingerprint: String) -> [String] {
        queue.sync {
            let verifiedAt = cache.verifiedAt ?? [:]
            let ordered = cache.verifiedFingerprints
                .filter { $0 != fingerprint && !Self.isBlocked(fingerprint: $0, in: cache) }
                .sorted {
                    (verifiedAt[$0] ?? .distantPast, $0) > (verifiedAt[$1] ?? .distantPast, $1)
                }
            return Array(ordered.prefix(limit))
        }
    }

    // MARK: - Peers the user has no relationship with

    // Any device can announce itself under a fresh key, from several hops
    // away, so the entries a stranger causes must not accumulate. A peer is
    // written to the Keychain only while the user has a relationship with
    // it: verified, blocked, vouched for, named, a favorite, a group member
    // or a private-chat partner. Every other peer is a stranger. Strangers
    // are held in memory, at most `maxStrangerIdentities` of them. One older
    // than `strangerIdentityLifetime` is dropped the next time the cache
    // changes, and all are gone after a relaunch. Their signing-key pins
    // therefore last only while they are held.

    func setPeerRelationships(remembered: Set<PeerID>, sessionOnly: Set<PeerID>, isComplete: Bool) {
        let remembered = Self.shortPeerIDs(remembered)
        let sessionOnly = Self.shortPeerIDs(sessionOnly)
        withExclusiveAccess {
            if isComplete {
                self.rememberedPeerIDs = remembered
                self.sessionOnlyPeerIDs = sessionOnly
            } else {
                // A store that has not loaded cannot say which peers it no
                // longer refers to.
                self.rememberedPeerIDs.formUnion(remembered)
                self.sessionOnlyPeerIDs.formUnion(sessionOnly)
            }
            self.peerRelationshipsAreComplete = isComplete
            // Before the persisted cache is readable there is nothing to sort.
            guard !self.isPersistenceDegraded else { return }
            if self.pendingSave || self.fingerprintsToPersist(in: self.cache) != self.persistedFingerprints {
                self.saveIdentityCache()
            } else {
                self.boundStrangersLocked()
            }
        }
    }

    /// The 16-hex mesh IDs among `peerIDs`, which are fingerprint prefixes.
    private static func shortPeerIDs(_ peerIDs: Set<PeerID>) -> Set<String> {
        var shortIDs = Set<String>()
        for peerID in peerIDs {
            let short = peerID.toShort()
            guard short.isShort, short.prefix == .empty || short.prefix == .mesh else { continue }
            shortIDs.insert(short.bare)
        }
        return shortIDs
    }

    /// The fingerprints that have an entry a stranger can cause: keys,
    /// nickname, session-bound signing key or media capability.
    private static func peerEntryFingerprints(in cache: IdentityCache) -> Set<String> {
        var fingerprints = Set(cache.cryptographicIdentities.keys)
        fingerprints.formUnion(cache.socialIdentities.keys)
        if let signingKeys = cache.authenticatedSigningKeysByFingerprint {
            fingerprints.formUnion(signingKeys.keys)
        }
        if let mediaCapable = cache.privateMediaCapableFingerprints {
            fingerprints.formUnion(mediaCapable)
        }
        return fingerprints
    }

    /// Whether `cache` itself records a relationship with the peer at `now`.
    /// A vouch is one only while it is valid: the record of a vouch that has
    /// expired, or whose voucher is no longer verified, is kept.
    private static func recordsRelationship(with fingerprint: String, in cache: IdentityCache, now: Date) -> Bool {
        if cache.verifiedFingerprints.contains(fingerprint)
            || !validVouchers(for: fingerprint, in: cache, now: now).isEmpty
            || cache.blockedNostrPubkeysByFingerprint?[fingerprint] != nil
            || cache.additionalBlockedNostrPubkeysByFingerprint?[fingerprint] != nil
            || cache.cryptographicIdentities[fingerprint]?.inviteSigningPublicKey != nil {
            return true
        }
        guard let social = cache.socialIdentities[fingerprint] else { return false }
        return social.isBlocked
            || social.isFavorite
            || social.localPetname != nil
            || social.notes != nil
            || social.trustLevel == .trusted
            || social.trustLevel == .verified
    }

    /// Requires `queue`.
    private func isRemembered(_ fingerprint: String, in cache: IdentityCache) -> Bool {
        Self.recordsRelationship(with: fingerprint, in: cache, now: now())
            || rememberedPeerIDs.contains(String(fingerprint.prefix(16)))
    }

    /// Requires `queue`.
    private func isRelatedLocked(_ fingerprint: String) -> Bool {
        isRemembered(fingerprint, in: cache)
            || sessionOnlyPeerIDs.contains(String(fingerprint.prefix(16)))
    }

    /// The peers whose entries belong in the Keychain copy of `cache`. Until
    /// every other store has loaded, a peer that is already there stays.
    /// Requires `queue`.
    private func fingerprintsToPersist(in cache: IdentityCache) -> Set<String> {
        Self.peerEntryFingerprints(in: cache).filter { fingerprint in
            isRemembered(fingerprint, in: cache)
                || (!peerRelationshipsAreComplete && persistedFingerprints.contains(fingerprint))
        }
    }

    /// `cache` without the entries of any other peer, and without the time
    /// at which a peer was first heard.
    private static func keychainCopy(of cache: IdentityCache, keeping fingerprints: Set<String>) -> IdentityCache {
        var copy = cache
        copy.cryptographicIdentities = cache.cryptographicIdentities
            .filter { fingerprints.contains($0.key) }
            .mapValues { identity in
                var identity = identity
                identity.firstSeen = CryptographicIdentity.unrecordedFirstSeen
                return identity
            }
        copy.socialIdentities = cache.socialIdentities.filter { fingerprints.contains($0.key) }
        if let signingKeys = cache.authenticatedSigningKeysByFingerprint {
            copy.authenticatedSigningKeysByFingerprint = signingKeys.filter { fingerprints.contains($0.key) }
        }
        if let mediaCapable = cache.privateMediaCapableFingerprints {
            copy.privateMediaCapableFingerprints = mediaCapable.intersection(fingerprints)
        }
        return copy
    }

    /// The peer that the change is about, when the Keychain copy holds
    /// nothing about that peer and should not. Requires `queue`.
    private func strangerChangedLocked(by mutation: DeferredMutation) -> String? {
        let fingerprint: String
        switch mutation {
        case let .upsertCryptographicIdentity(subject, _, _, _),
             let .applyAuthenticatedPeerState(subject, _, _, _),
             let .markPrivateMediaCapable(subject),
             let .bindAuthenticatedSigningPublicKey(_, subject):
            fingerprint = subject
        default:
            return nil
        }
        guard !persistedFingerprints.contains(fingerprint), !isRemembered(fingerprint, in: cache) else {
            return nil
        }
        return fingerprint
    }

    /// Counts one stranger against the bound. Requires `queue`.
    private func holdStrangerLocked(_ fingerprint: String) {
        // A relationship that lives in memory only is still a relationship.
        guard !isRelatedLocked(fingerprint) else { return }
        if strangerSince[fingerprint] == nil {
            strangerSince[fingerprint] = now()
        }
        dropStrangersOverTheBoundLocked()
    }

    /// Finds every stranger in `cache`, including a peer whose relationship
    /// has ended, and applies the bound. Requires `queue`.
    private func boundStrangersLocked() {
        let now = self.now()
        var since: [String: Date] = [:]
        for fingerprint in Self.peerEntryFingerprints(in: cache)
        where !persistedFingerprints.contains(fingerprint) && !isRelatedLocked(fingerprint) {
            since[fingerprint] = strangerSince[fingerprint] ?? now
        }
        strangerSince = since
        dropStrangersOverTheBoundLocked()
    }

    /// Drops the strangers that have aged out and the oldest ones over the
    /// limit. Requires `queue`.
    private func dropStrangersOverTheBoundLocked() {
        let now = self.now()
        for (fingerprint, date) in strangerSince
        where now.timeIntervalSince(date) > Self.strangerIdentityLifetime {
            removePeerEntriesLocked(for: fingerprint)
        }
        let excess = strangerSince.count - Self.maxStrangerIdentities
        guard excess > 0 else { return }
        let oldestFirst = strangerSince.sorted { ($0.value, $0.key) < ($1.value, $1.key) }
        for (fingerprint, _) in oldestFirst.prefix(excess) {
            removePeerEntriesLocked(for: fingerprint)
        }
    }

    /// Requires `queue`.
    private func removePeerEntriesLocked(for fingerprint: String) {
        cache.cryptographicIdentities.removeValue(forKey: fingerprint)
        cache.socialIdentities.removeValue(forKey: fingerprint)
        cache.authenticatedSigningKeysByFingerprint?.removeValue(forKey: fingerprint)
        cache.privateMediaCapableFingerprints?.remove(fingerprint)
        strangerSince.removeValue(forKey: fingerprint)
        let prefix = String(fingerprint.prefix(16))
        if var fingerprints = fingerprintsByShortPrefix[prefix] {
            fingerprints.remove(fingerprint)
            fingerprintsByShortPrefix[prefix] = fingerprints.isEmpty ? nil : fingerprints
        }
    }
}

extension CryptographicIdentity {
    /// Written to the Keychain in place of the time a peer was first heard.
    /// Builds that read the cache require the field, so it stays, but it no
    /// longer says when the user met a contact.
    static let unrecordedFirstSeen = Date(timeIntervalSinceReferenceDate: 0)
}
