//
// PrekeyBundleStore.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import Foundation

/// Signature-verified one-time prekey bundles received from other peers.
///
/// One bundle per Noise static key: a newer `generatedAt` replaces the cached
/// copy, keeping the IDs we already sealed with marked used so a prekey is
/// never reused across messages. Assignments are remembered per message ID so
/// deposit retries of the same message re-use its prekey (and its budget)
/// instead of burning a fresh one per courier.
///
/// Only public key material lives here; it persists to disk so a sender can
/// prekey-seal for recipients met long ago. Included in the panic wipe.
final class PrekeyBundleStore: @unchecked Sendable {
    struct StoredBundle: Codable {
        // noiseKey is read in loadFromDisk (dictionary keying), but the
        // Periphery indexer intermittently misses that read and flaked CI
        // with "assign-only" — even past its baselined USR. Covered
        // deterministically by retain_codable_properties in .periphery.yml
        // (an in-source ignore can't work: strict mode flags it as
        // superfluous on the runs where the indexer gets it right).
        let noiseKey: Data
        var generatedAt: UInt64
        var prekeyIDs: [UInt32]
        var prekeyPublicKeys: [Data]
        /// IDs this device already sealed with (never reused).
        var usedIDs: Set<UInt32>
        /// messageID → prekey ID, so re-deposits of one message share one prekey.
        var assignments: [String: UInt32]
        var updatedAt: Date
        /// Noise-authenticated Ed25519 signing key that verified this bundle.
        /// Nil only for legacy on-disk entries written before signing-key
        /// tracking; `loadFromDiskLocked` drops those.
        var signingPublicKey: Data?
        /// `PrekeyBundle.sealVersion`. Nil for entries written before it existed.
        var sealVersion: UInt8?

        /// False when the owner cannot open what this build would seal.
        var acceptsCurrentSeal: Bool { sealVersion == PrekeyBundle.currentSealVersion }
    }

    enum Limits {
        static let maxPeers = 200
        /// Don't seal to bundles older than this: the owner may have rotated
        /// the unconsumed keys out (see `LocalPrekeyStore.Policy`).
        static let maxBundleAgeForSealingSeconds: TimeInterval = 7 * 24 * 60 * 60
        /// Reject future-dated bundles beyond normal clock drift so a single
        /// far-future `generatedAt` cannot freeze out genuine replacements.
        static let maxFutureClockSkewSeconds: TimeInterval = 5 * 60
    }

    static let shared = PrekeyBundleStore()

    private var bundles: [Data: StoredBundle] = [:]
    private let queue = DispatchQueue(label: "chat.bitchat.prekeys.bundles")
    private let fileStore: AppSupportFileStore
    private let maxPeers: Int
    private let now: () -> Date
    private let readData: (URL) throws -> Data
    private let notificationCenter: NotificationCenter
    private let defaults: UserDefaults
    private var privacyModeObserver: NSObjectProtocol?
    private var protectedDataObserver: NSObjectProtocol?
    /// A protected file can be present but unreadable during an iOS background
    /// wake before first unlock. Keep that distinct from an absent file so
    /// in-memory updates never overwrite the unread durable snapshot.
    private var diskLoadDeferred = false
    private var needsPersistAfterDeferredLoad = false
    /// Records `invalidate(forNoiseKey:unlessSignedBy:)` calls made while the
    /// durable snapshot was unreadable so a later merge never resurrects
    /// mismatched signing-key bundles.
    private var invalidatedSigningKeysWhileDeferred: [Data: Data] = [:]
    private var evictedKeysWhileDeferred: Set<Data> = []
    private var evictedKeysOverflowedWhileDeferred = false
    private var fileScrubPending = false
    private var lastPersistenceEnabled: Bool

    private var shouldPersistToDisk: Bool {
        fileStore.fileURL != nil && PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults)
    }

    /// - Parameter fileURL: Overrides the on-disk location (tests). Ignored
    ///   when `persistsToDisk` is false.
    init(
        persistsToDisk: Bool = true,
        fileURL: URL? = nil,
        maxPeers: Int = Limits.maxPeers,
        now: @escaping () -> Date = Date.init,
        readData: @escaping (URL) throws -> Data = { try Data(contentsOf: $0) },
        notificationCenter: NotificationCenter = .default,
        defaults: UserDefaults = .standard
    ) {
        self.now = now
        self.maxPeers = maxPeers
        self.readData = readData
        self.notificationCenter = notificationCenter
        self.defaults = defaults
        self.fileStore = AppSupportFileStore(
            persistsToDisk: persistsToDisk,
            fileURL: fileURL,
            subdirectory: "prekeys",
            fileName: "bundles.json",
            protection: .untilFirstUserAuthentication
        )
        let initialPersistenceEnabled = self.fileStore.fileURL != nil
            && PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults)
        self.lastPersistenceEnabled = initialPersistenceEnabled
        if self.fileStore.fileURL != nil {
            queue.suspend()
            // Restore or scrub off the calling thread on the serial store queue
            // so callers serialize after startup without blocking init().
            queue.async { [self] in
                if initialPersistenceEnabled && shouldPersistToDisk {
                    _ = attemptDiskMergeLocked()
                } else {
                    scrubForRamOnlyModeLocked()
                }
            }
            privacyModeObserver = notificationCenter.addObserver(
                forName: PrivacyModeSettings.didChangeNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                let persistenceEnabled = PrivacyModeSettings.shouldPersistPrivateHistory(in: self.defaults)
                if persistenceEnabled {
                    DispatchQueue.main.async { [weak self] in
                        self?.queue.async { [weak self] in
                            self?.handlePrivacyModeChangedLocked(persistenceEnabled: true)
                        }
                    }
                } else {
                    self.queue.async { [weak self] in
                        self?.handlePrivacyModeChangedLocked(persistenceEnabled: false)
                    }
                }
            }
            protectedDataObserver = notificationCenter.addObserver(
                forName: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.queue.async { [weak self] in self?.handleProtectedDataAvailableLocked() }
            }
            queue.resume()
        }
    }

    deinit {
        if let privacyModeObserver {
            notificationCenter.removeObserver(privacyModeObserver)
        }
        if let protectedDataObserver {
            notificationCenter.removeObserver(protectedDataObserver)
        }
    }

    // MARK: - Ingest

    /// Stores a bundle whose signature the caller has already verified
    /// against the owner's Noise-authenticated signing key. Returns false when
    /// `generatedAt` is outside the valid clock window or an equal-or-newer
    /// bundle under the same signing key is already cached. An app update keeps
    /// the owner's `generatedAt`, so a higher `sealVersion` also replaces it.
    @discardableResult
    func ingest(_ bundle: PrekeyBundle, signingPublicKey: Data? = nil) -> Bool {
        guard bundle.noiseStaticPublicKey.count == PrekeyBundle.keyLength,
              !bundle.prekeys.isEmpty else { return false }
        return queue.sync {
            guard isWithinValidWindowLocked(bundle.generatedAt) else {
                return false
            }
            if diskLoadDeferred {
                _ = resolveDeferredLoadLocked()
            }
            let previous = bundles[bundle.noiseStaticPublicKey]
            let signingKeyChanged = signingPublicKey != nil && previous?.signingPublicKey != signingPublicKey
            if let existing = previous,
               !signingKeyChanged,
               isFreshLocked(existing),
               (existing.generatedAt, existing.sealVersion ?? 1) >= (bundle.generatedAt, bundle.sealVersion) {
                if needsPersistAfterDeferredLoad && !diskLoadDeferred {
                    persistLocked()
                }
                return false
            }
            var previousKeysByID: [UInt32: Data] = [:]
            if let previous, !signingKeyChanged {
                previousKeysByID = Dictionary(
                    zip(previous.prekeyIDs, previous.prekeyPublicKeys),
                    uniquingKeysWith: { _, last in last }
                )
            }
            let unchangedIDs = Set(bundle.prekeys.compactMap { prekey -> UInt32? in
                guard previousKeysByID[prekey.id] == prekey.publicKey else { return nil }
                return prekey.id
            })
            // Keep consumption state only for IDs the fresh bundle still offers
            // with the identical public key (a normal top-up keeps the owner's
            // unconsumed keys; a post-restore regeneration mints fresh keys at
            // overlapping IDs), unless the verifying signing key itself changed.
            let carriedUsed = signingKeyChanged
                ? Set<UInt32>()
                : (previous?.usedIDs ?? []).intersection(unchangedIDs)
            let carriedAssignments = signingKeyChanged
                ? [String: UInt32]()
                : (previous?.assignments ?? [:]).filter { unchangedIDs.contains($0.value) }
            bundles[bundle.noiseStaticPublicKey] = StoredBundle(
                noiseKey: bundle.noiseStaticPublicKey,
                generatedAt: bundle.generatedAt,
                prekeyIDs: bundle.prekeys.map(\.id),
                prekeyPublicKeys: bundle.prekeys.map(\.publicKey),
                usedIDs: carriedUsed,
                assignments: carriedAssignments,
                updatedAt: now(),
                signingPublicKey: signingPublicKey,
                sealVersion: bundle.sealVersion
            )
            enforceCapLocked()
            persistLocked()
            return true
        }
    }

    /// Drops any cached bundle for `noiseKey` unless it was verified under
    /// `signingPublicKey`. Called when Noise authentication binds or updates a
    /// peer's Ed25519 signing key so legacy/mismatched bundles are purged.
    func invalidate(forNoiseKey noiseKey: Data, unlessSignedBy signingPublicKey: Data) {
        queue.sync {
            if diskLoadDeferred {
                _ = resolveDeferredLoadLocked()
            }
            if diskLoadDeferred {
                invalidatedSigningKeysWhileDeferred[noiseKey] = signingPublicKey
            }
            if let existing = bundles[noiseKey], existing.signingPublicKey != signingPublicKey {
                bundles.removeValue(forKey: noiseKey)
                persistLocked()
            } else if (needsPersistAfterDeferredLoad && !diskLoadDeferred) || (!shouldPersistToDisk && fileScrubPending) {
                persistLocked()
            }
        }
    }

    // MARK: - Sealing support

    #if DEBUG
    /// Whether an unexpired bundle with sealable prekeys is cached for a peer.
    func hasUsableBundle(for noiseKey: Data) -> Bool {
        queue.sync {
            resolveDeferredLoadAndFlushIfNeededLocked()
            guard let bundle = bundles[noiseKey], isFreshLocked(bundle), bundle.acceptsCurrentSeal else { return false }
            return bundle.usedIDs.count < bundle.prekeyIDs.count
        }
    }
    #endif

    /// The prekey to seal a message with: the message's existing assignment if
    /// any (re-deposits reuse it), else the lowest unused ID, which is then
    /// marked used. Nil when no fresh bundle is cached, its owner cannot open
    /// the current envelope format, or all its prekeys are spent — callers fall
    /// back to static sealing.
    func assignPrekey(messageID: String, recipientNoiseKey: Data) -> PrekeyBundle.Prekey? {
        queue.sync {
            resolveDeferredLoadAndFlushIfNeededLocked()
            guard var bundle = bundles[recipientNoiseKey],
                  isFreshLocked(bundle),
                  bundle.acceptsCurrentSeal else { return nil }

            if let assigned = bundle.assignments[messageID],
               let index = bundle.prekeyIDs.firstIndex(of: assigned) {
                return PrekeyBundle.Prekey(id: assigned, publicKey: bundle.prekeyPublicKeys[index])
            }

            guard let index = bundle.prekeyIDs.indices
                .filter({ !bundle.usedIDs.contains(bundle.prekeyIDs[$0]) })
                .min(by: { bundle.prekeyIDs[$0] < bundle.prekeyIDs[$1] }) else {
                return nil
            }
            let id = bundle.prekeyIDs[index]
            bundle.usedIDs.insert(id)
            bundle.assignments[messageID] = id
            bundle.updatedAt = now()
            bundles[recipientNoiseKey] = bundle
            persistLocked()
            return PrekeyBundle.Prekey(id: id, publicKey: bundle.prekeyPublicKeys[index])
        }
    }

    // MARK: - Maintenance

    /// Panic wipe: drop all cached bundles from memory and disk, returning
    /// `true` only when the persisted file is confirmed absent.
    @discardableResult
    func wipe() -> Bool {
        queue.sync {
            clearDeferredMergeTrackingLocked()
            needsPersistAfterDeferredLoad = false
            lastPersistenceEnabled = shouldPersistToDisk
            bundles.removeAll()
            removeDurableFileLocked()
            return !fileScrubPending
        }
    }

    // MARK: - Internals (call only on `queue`)

    private func isFreshLocked(_ bundle: StoredBundle) -> Bool {
        isWithinValidWindowLocked(bundle.generatedAt)
    }

    private func isWithinValidWindowLocked(_ generatedAtMs: UInt64) -> Bool {
        let ageSeconds = now().timeIntervalSince1970 - Double(generatedAtMs) / 1000
        return ageSeconds <= Limits.maxBundleAgeForSealingSeconds
            && ageSeconds >= -Limits.maxFutureClockSkewSeconds
    }

    private func enforceCapLocked() {
        while bundles.count > maxPeers {
            guard let victim = bundles.min(by: { $0.value.updatedAt < $1.value.updatedAt }) else { return }
            bundles.removeValue(forKey: victim.key)
            guard diskLoadDeferred, !evictedKeysOverflowedWhileDeferred,
                  !evictedKeysWhileDeferred.contains(victim.key) else { continue }
            if evictedKeysWhileDeferred.count >= max(maxPeers * 2, 16) {
                evictedKeysOverflowedWhileDeferred = true
            } else {
                evictedKeysWhileDeferred.insert(victim.key)
            }
        }
    }

    private func clearDeferredMergeTrackingLocked() {
        diskLoadDeferred = false
        invalidatedSigningKeysWhileDeferred.removeAll()
        evictedKeysWhileDeferred.removeAll()
        evictedKeysOverflowedWhileDeferred = false
    }

    private func scrubForRamOnlyModeLocked() {
        clearDeferredMergeTrackingLocked()
        needsPersistAfterDeferredLoad = false
        lastPersistenceEnabled = false
        removeDurableFileLocked()
    }

    private func handleRamOnlyModeLocked() {
        if lastPersistenceEnabled || diskLoadDeferred || needsPersistAfterDeferredLoad {
            scrubForRamOnlyModeLocked()
        } else if fileScrubPending {
            removeDurableFileLocked()
        }
    }

    private func removeDurableFileLocked() {
        guard let fileURL = fileStore.fileURL else {
            fileScrubPending = false
            return
        }
        fileStore.drainPendingWrites()
        do {
            try FileManager.default.removeItem(at: fileURL)
            fileScrubPending = false
        } catch {
            let nsError = error as NSError
            let isMissing = AppSupportFileStore.isMissingFileError(error)
                || (nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileNoSuchFileError)
            fileScrubPending = !isMissing
            if !isMissing {
                SecureLogger.warning("Failed to scrub prekey bundle store: \(error)", category: .security)
            }
        }
    }

    private func handlePrivacyModeChangedLocked(persistenceEnabled: Bool) {
        guard persistenceEnabled, shouldPersistToDisk else {
            handleRamOnlyModeLocked()
            return
        }
        guard !lastPersistenceEnabled || fileScrubPending else { return }
        lastPersistenceEnabled = true
        if !bundles.isEmpty || fileScrubPending {
            persistLocked()
        }
    }

    private func persistLocked() {
        guard fileStore.fileURL != nil else { return }
        guard shouldPersistToDisk else {
            handleRamOnlyModeLocked()
            return
        }
        lastPersistenceEnabled = true
        if diskLoadDeferred && !resolveDeferredLoadLocked() {
            needsPersistAfterDeferredLoad = true
            return
        }
        needsPersistAfterDeferredLoad = false
        if bundles.isEmpty {
            removeDurableFileLocked()
            return
        }
        if !Thread.isMainThread {
            fileStore.drainPendingWrites()
        }
        do {
            try fileStore.saveJSON(Array(bundles.values), isEmpty: false)
            if !Thread.isMainThread || !fileScrubPending {
                fileScrubPending = false
            }
        } catch {
            SecureLogger.error("Failed to persist prekey bundle store: \(error)", category: .security)
        }
    }

    private func handleProtectedDataAvailableLocked() {
        guard shouldPersistToDisk else {
            handleRamOnlyModeLocked()
            return
        }
        resolveDeferredLoadAndFlushIfNeededLocked()
        if !diskLoadDeferred && fileScrubPending {
            persistLocked()
        }
    }

    private func resolveDeferredLoadAndFlushIfNeededLocked() {
        guard diskLoadDeferred else { return }
        if resolveDeferredLoadLocked() && (needsPersistAfterDeferredLoad || fileScrubPending) {
            persistLocked()
        }
    }

    @discardableResult
    private func resolveDeferredLoadLocked() -> Bool {
        guard diskLoadDeferred else { return true }
        guard shouldPersistToDisk else {
            scrubForRamOnlyModeLocked()
            return true
        }
        return attemptDiskMergeLocked()
    }

    @discardableResult
    private func attemptDiskMergeLocked() -> Bool {
        guard fileStore.fileURL != nil else {
            clearDeferredMergeTrackingLocked()
            return true
        }
        do {
            guard let stored = try fileStore.loadJSON([StoredBundle].self, readData: readData) else {
                clearDeferredMergeTrackingLocked()
                return true
            }
            var droppedDurable = false
            // A legacy entry has no signing key: it was verified only against a
            // self-asserted announce key. Drop it, so mail is sealed only to
            // bundles that a Noise-authenticated signing key verified.
            for durable in stored
            where durable.prekeyIDs.count == durable.prekeyPublicKeys.count && durable.signingPublicKey != nil {
                if let requiredSigningKey = invalidatedSigningKeysWhileDeferred[durable.noiseKey],
                   durable.signingPublicKey != requiredSigningKey {
                    droppedDurable = true
                    continue
                }
                if bundles[durable.noiseKey] == nil,
                   evictedKeysOverflowedWhileDeferred || evictedKeysWhileDeferred.contains(durable.noiseKey) {
                    droppedDurable = true
                    continue
                }
                if let inMemory = bundles[durable.noiseKey] {
                    bundles[durable.noiseKey] = mergeBundle(durable: durable, inMemory: inMemory)
                } else {
                    bundles[durable.noiseKey] = durable
                }
            }
            if droppedDurable {
                needsPersistAfterDeferredLoad = true
            }
            clearDeferredMergeTrackingLocked()
            enforceCapLocked()
            fileStore.migrateProtectionIfNeeded(logContext: "prekey bundle store")
            return true
        } catch let error as DecodingError {
            clearDeferredMergeTrackingLocked()
            SecureLogger.error("Failed to decode prekey bundle store: \(error)", category: .security)
            return true
        } catch {
            diskLoadDeferred = true
            SecureLogger.warning("Prekey bundle store unavailable; deferring load until protected data is available: \(error)", category: .security)
            return false
        }
    }

    private func mergeBundle(durable: StoredBundle, inMemory: StoredBundle) -> StoredBundle {
        if let memorySigningKey = inMemory.signingPublicKey,
           memorySigningKey != durable.signingPublicKey {
            return inMemory
        }
        if inMemory.signingPublicKey == nil, durable.signingPublicKey != nil {
            return durable
        }
        let durableFresh = isFreshLocked(durable)
        let inMemoryFresh = isFreshLocked(inMemory)
        let preferInMemory = (inMemoryFresh != durableFresh)
            ? inMemoryFresh
            : (inMemory.generatedAt, inMemory.sealVersion ?? 1) >= (durable.generatedAt, durable.sealVersion ?? 1)
        var base = preferInMemory ? inMemory : durable
        let other = preferInMemory ? durable : inMemory
        let baseKeysByID = Dictionary(zip(base.prekeyIDs, base.prekeyPublicKeys), uniquingKeysWith: { _, last in last })
        let otherKeysByID = Dictionary(zip(other.prekeyIDs, other.prekeyPublicKeys), uniquingKeysWith: { _, last in last })
        let unchangedIDs = Set(baseKeysByID.compactMap { otherKeysByID[$0.key] == $0.value ? $0.key : nil })
        base.usedIDs.formUnion(other.usedIDs.intersection(unchangedIDs))
        var mergedAssignments = base.assignments.filter { baseKeysByID[$0.value] != nil }
        for (msgID, prekeyID) in other.assignments
        where unchangedIDs.contains(prekeyID) && mergedAssignments[msgID] == nil {
            mergedAssignments[msgID] = prekeyID
        }
        base.assignments = mergedAssignments
        base.updatedAt = max(durable.updatedAt, inMemory.updatedAt)
        return base
    }
}
