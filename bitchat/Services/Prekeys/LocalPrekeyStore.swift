//
// LocalPrekeyStore.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import CryptoKit
import Foundation

/// Owns this device's one-time Curve25519 prekey private keys.
///
/// Privates persist in the Keychain (single blob, same protection class as
/// the identity keys). A batch of `batchSize` unconsumed prekeys backs the
/// gossiped bundle; when consumption drops the unconsumed count below
/// `replenishThreshold`, the batch tops back up and the bundle's
/// `generatedAt` bumps so peers replace their cached copy.
///
/// Retention after use: a prekey leaves the published bundle when mail
/// sealed to it is opened, or when it is rotated out unused. Its private key
/// stays until no mail sealed to it can still arrive. Every sender picks from
/// its own cached copy of a bundle and seals to that copy for
/// `PrekeyBundleStore.Limits.maxBundleAgeForSealingSeconds`, so a second
/// sender, or one who was away, can still seal to a prekey that someone
/// else's mail already used. The key therefore lives until the last bundle
/// that offered it can no longer be sealed to and its envelopes have expired
/// (`Policy.sealedMailArrivalSeconds`), and at least `consumedGraceSeconds`
/// after it left the bundle for redeliveries of the same ciphertext.
/// Tradeoff: until the key is deleted, a compromise of the device still
/// exposes mail sealed to it. The forward-secrecy clock starts at deletion,
/// not at first open, and that is up to about eight days after the bundle's
/// stamp. Deleting sooner loses mail and tells nobody: the recipient cannot
/// tell late mail from a redelivery, and the sender never learns that the
/// key is gone.
final class LocalPrekeyStore {
    struct Record: Codable, Equatable, Sendable {
        let id: UInt32
        let privateKey: Data
        let createdAt: Date
        /// When the prekey left the published bundle: opened mail used it up,
        /// or it was rotated out unused.
        var consumedAt: Date?
        /// `generatedAt` of the last bundle that offered the prekey, recorded
        /// when it leaves the bundle. Nil for a key that an earlier build
        /// marked consumed.
        var lastBundleGeneratedAt: UInt64?
    }

    private struct Persisted: Codable, Equatable, Sendable {
        var records: [Record]
        var nextID: UInt32
        var generatedAt: UInt64
    }

    enum Policy {
        static let batchSize = PrekeyBundle.maxPrekeys
        static let replenishThreshold = 3
        /// The least time a consumed prekey private survives, for duplicate
        /// courier deliveries of mail sealed to it.
        static let consumedGraceSeconds: TimeInterval = 48 * 60 * 60
        /// How long after a bundle's `generatedAt` mail sealed to one of its
        /// prekeys can still arrive: a sender seals to its cached copy for
        /// `maxBundleAgeForSealingSeconds`, the envelope then lives for
        /// `CourierEnvelope.maxLifetimeSeconds`, and the sender's clock may
        /// run behind by the skew the bundle store accepts.
        static let sealedMailArrivalSeconds: TimeInterval =
            PrekeyBundleStore.Limits.maxBundleAgeForSealingSeconds
            + CourierEnvelope.maxLifetimeSeconds
            + PrekeyBundleStore.Limits.maxFutureClockSkewSeconds
        /// Unconsumed prekeys older than this leave the published bundle. A
        /// bundle stamped a few days ago can still offer a prekey minted long
        /// before, so their private keys are kept like consumed ones.
        static let unconsumedRetentionSeconds: TimeInterval = 30 * 24 * 60 * 60
        static let maxSerializedBytes = 64 * 1024
        static let maxSerializedRecords = 256
    }

    static let keychainKey = "prekeysV1"

    private let keychain: KeychainManagerProtocol
    private let now: () -> Date
    private let queue = DispatchQueue(label: "chat.bitchat.prekeys.local")

    // Guarded by `queue`.
    private var records: [Record] = []
    private var nextID: UInt32 = 0
    private var generatedAt: UInt64 = 0
    private var loaded = false

    init(keychain: KeychainManagerProtocol, now: @escaping () -> Date = Date.init) {
        self.keychain = keychain
        self.now = now
    }

    // MARK: - Bundle contents (public prekeys)

    /// Unconsumed public prekeys for the gossiped bundle, generating the
    /// initial batch on first use. Sorted by ID for canonical signing bytes.
    func currentBundlePrekeys() -> (prekeys: [PrekeyBundle.Prekey], generatedAt: UInt64) {
        queue.sync {
            guard loadLocked() else { return ([], 0) }
            _ = replenishLocked()
            let prekeys = records
                .filter { $0.consumedAt == nil }
                .sorted { $0.id < $1.id }
                .compactMap { record -> PrekeyBundle.Prekey? in
                    guard let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: record.privateKey) else { return nil }
                    return PrekeyBundle.Prekey(id: record.id, publicKey: key.publicKey.rawRepresentation)
                }
            return (prekeys, generatedAt)
        }
    }

    // MARK: - Opening (private prekeys)

    /// Private key for a prekey ID: still published, or out of the bundle
    /// while mail sealed to it can still arrive.
    func privateKey(for id: UInt32) -> Curve25519.KeyAgreement.PrivateKey? {
        queue.sync {
            guard loadLocked() else { return nil }
            let date = now()
            guard let record = records.first(where: { $0.id == id }) else { return nil }
            if let consumedAt = record.consumedAt,
               elapsed(since: consumedAt, now: date) > retention(of: record, leftBundleAt: consumedAt) {
                return nil
            }
            return try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: record.privateKey)
        }
    }

    /// Marks a prekey consumed (starts its retention clock). Idempotent: a
    /// redelivery, or later mail to the same prekey, does not restart it.
    ///
    /// Returns true when this call actually retired a prekey, i.e. the
    /// published bundle shrank. Consuming a prekey drops it from
    /// `currentBundlePrekeys()`, so `generatedAt` must advance strictly too:
    /// otherwise peers that cached the old bundle reject the same-`generatedAt`
    /// replacement in `PrekeyBundleStore.ingest` and keep assigning the
    /// consumed ID for as long as their copy stays fresh. The caller
    /// re-gossips on a true result.
    @discardableResult
    func markConsumed(_ id: UInt32) -> Bool {
        queue.sync {
            guard loadLocked() else { return false }
            guard let index = records.firstIndex(where: { $0.id == id }),
                  records[index].consumedAt == nil else { return false }
            records[index].consumedAt = now()
            // The bundle published until now is the last one that offers it.
            records[index].lastBundleGeneratedAt = generatedAt
            advanceGeneratedAtLocked()
            persistLocked()
            return true
        }
    }

    /// Prunes dead prekeys and tops the unconsumed batch back up when it runs
    /// low. Returns true when the published bundle changed (caller should
    /// re-gossip).
    @discardableResult
    func replenishIfNeeded() -> Bool {
        queue.sync {
            guard loadLocked() else { return false }
            return replenishLocked()
        }
    }

    #if DEBUG
    var unconsumedCount: Int {
        queue.sync {
            guard loadLocked() else { return 0 }
            return records.filter { $0.consumedAt == nil }.count
        }
    }
    #endif

    /// Panic wipe: drop all prekey privates from memory and the Keychain.
    func wipe() {
        queue.sync {
            records.removeAll()
            nextID = 0
            generatedAt = 0
            loaded = true
            _ = keychain.deleteIdentityKey(forKey: Self.keychainKey)
        }
    }

    // MARK: - Portable Snapshot & Restore Hygiene

    /// Validates a serialized `prekeysV1` snapshot before backup seal/open or
    /// device-link import accepts it.
    static func isValidSerialized(_ data: Data) -> Bool {
        decodeValidated(data) != nil
    }

    /// Exports the current serialized `prekeysV1` store for identity backup or
    /// multi-device linking, optionally minting the initial batch first so
    /// primary and linked devices start from the exact same prekey set.
    func exportSerialized(mintIfNeeded: Bool = true) -> Data? {
        queue.sync {
            guard loadLocked() else { return nil }
            if mintIfNeeded {
                _ = replenishLocked()
            }
            let persisted = Persisted(records: records, nextID: nextID, generatedAt: generatedAt)
            return try? JSONEncoder().encode(persisted)
        }
    }

    /// Replaces the local prekey store with a validated snapshot from an
    /// encrypted backup or linked primary device.
    @discardableResult
    func importSerialized(_ data: Data) -> Bool {
        guard let decoded = Self.decodeValidated(data) else { return false }
        return queue.sync {
            let maxRecordID = decoded.records.map(\.id).max()
            let minNextID = maxRecordID.map { $0 &+ 1 } ?? 0
            records = decoded.records
            nextID = max(decoded.nextID, minNextID)
            generatedAt = decoded.generatedAt
            loaded = true
            return persistLocked()
        }
    }

    /// Wipes any pre-restore device-local `prekeysV1` keys and mints a fresh
    /// batch under a strictly monotonic `generatedAt` stamp when restoring an
    /// older backup that did not include `prekeysV1`.
    @discardableResult
    func resetAndRegenerate(minimumGeneratedAt: UInt64 = 0) -> Bool {
        queue.sync {
            var existingFloor: UInt64 = generatedAt
            if let existingData = keychain.getIdentityKey(forKey: Self.keychainKey),
               let existingPersisted = try? JSONDecoder().decode(Persisted.self, from: existingData) {
                existingFloor = max(existingFloor, existingPersisted.generatedAt)
            }
            records.removeAll()
            nextID = 0
            _ = keychain.deleteIdentityKey(forKey: Self.keychainKey)

            let date = now()
            let nowMillis = UInt64(max(0, date.timeIntervalSince1970 * 1000))
            let maxAllowedFutureMillis = nowMillis &+ UInt64(max(0, PrekeyBundleStore.Limits.maxFutureClockSkewSeconds * 1000)) - 1_000
            let rawFloor = max(existingFloor, minimumGeneratedAt)
            let clampedFloor = min(rawFloor, maxAllowedFutureMillis)

            for _ in 0..<Policy.batchSize {
                let key = Curve25519.KeyAgreement.PrivateKey()
                records.append(Record(id: nextID, privateKey: key.rawRepresentation, createdAt: date, consumedAt: nil))
                nextID &+= 1
            }
            generatedAt = rawFloor > 0 ? max(nowMillis, clampedFloor &+ 1) : max(nowMillis, 1)
            loaded = true
            return persistLocked()
        }
    }

    private static func decodeValidated(_ data: Data) -> Persisted? {
        guard !data.isEmpty,
              data.count <= Policy.maxSerializedBytes,
              let decoded = try? JSONDecoder().decode(Persisted.self, from: data),
              decoded.records.count <= Policy.maxSerializedRecords else {
            return nil
        }
        var seenIDs = Set<UInt32>()
        seenIDs.reserveCapacity(decoded.records.count)
        for record in decoded.records {
            guard seenIDs.insert(record.id).inserted,
                  record.privateKey.count == PrekeyBundle.keyLength,
                  let privateKey = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: record.privateKey),
                  (try? NoiseHandshakeState.validatePublicKey(privateKey.publicKey.rawRepresentation)) != nil else {
                return nil
            }
        }
        return decoded
    }

    /// Age of a persisted stamp. A stamp further ahead than the skew
    /// `PrekeyBundleStore` already accepts is not a live window: the clock
    /// stepped back, and `now - stamp` would stay negative until wall time
    /// caught up. A smaller gap is normal between two devices.
    private func elapsed(since stamp: Date, now: Date) -> TimeInterval {
        let delta = now.timeIntervalSince(stamp)
        if delta >= 0 { return delta }
        if -delta > PrekeyBundleStore.Limits.maxFutureClockSkewSeconds {
            return .infinity
        }
        return 0
    }

    /// How long a prekey private key is kept after it left the published
    /// bundle: the redelivery grace, or longer while mail sealed from the
    /// last bundle that offered it can still arrive.
    private func retention(of record: Record, leftBundleAt consumedAt: Date) -> TimeInterval {
        // An earlier build did not record the stamp: the bundle may have
        // offered the key until the moment it was consumed. A stamp further
        // ahead than the skew peers accept was not sealable at that moment,
        // and following it would stretch the window by a clock step.
        let lastOffered = min(
            record.lastBundleGeneratedAt.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
                ?? consumedAt,
            consumedAt.addingTimeInterval(PrekeyBundleStore.Limits.maxFutureClockSkewSeconds)
        )
        let sealedMailWindow = lastOffered
            .addingTimeInterval(Policy.sealedMailArrivalSeconds)
            .timeIntervalSince(consumedAt)
        return max(Policy.consumedGraceSeconds, sealedMailWindow)
    }

    // MARK: - Internals (call only on `queue`)

    private func replenishLocked() -> Bool {
        let date = now()

        let recordsBefore = records.count
        let unconsumedBefore = records.filter { $0.consumedAt == nil }.count
        // Stale unconsumed prekeys leave the published bundle. A sender may
        // still hold the bundle that offered them, so their private keys stay
        // on the same terms as consumed ones.
        var rotatedOut = false
        for index in records.indices where records[index].consumedAt == nil
            && elapsed(since: records[index].createdAt, now: date) > Policy.unconsumedRetentionSeconds {
            records[index].consumedAt = date
            records[index].lastBundleGeneratedAt = generatedAt
            rotatedOut = true
        }
        // A key that left the bundle is gone for good once no mail sealed to
        // it can still arrive.
        records.removeAll { record in
            guard let consumedAt = record.consumedAt else { return false }
            return elapsed(since: consumedAt, now: date) > retention(of: record, leftBundleAt: consumedAt)
        }
        // Only a change to the *unconsumed* set alters the published bundle;
        // expired consumed keys were never in it.
        let unconsumed = records.filter { $0.consumedAt == nil }.count
        var bundleChanged = unconsumed != unconsumedBefore

        if unconsumed < Policy.replenishThreshold {
            for _ in unconsumed..<Policy.batchSize {
                let key = Curve25519.KeyAgreement.PrivateKey()
                records.append(Record(id: nextID, privateKey: key.rawRepresentation, createdAt: date, consumedAt: nil))
                nextID &+= 1
            }
            advanceGeneratedAtLocked()
            bundleChanged = true
            SecureLogger.debug("🔑 Replenished one-time prekeys (unconsumed was \(unconsumed))", category: .security)
        } else if rotatedOut {
            // The bundle shrank: peers replace their copy only under a newer
            // stamp, and until then they keep assigning the rotated-out IDs.
            advanceGeneratedAtLocked()
        }

        if bundleChanged || records.count != recordsBefore { _ = persistLocked() }
        return bundleChanged
    }

    /// Advance `generatedAt` strictly monotonically. Uses wall-clock millis but
    /// never repeats or regresses, so two changes within the same millisecond
    /// still produce distinct, increasing stamps that peers' monotonic ingest
    /// accepts.
    private func advanceGeneratedAtLocked() {
        let nowMillis = UInt64(max(0, now().timeIntervalSince1970 * 1000))
        generatedAt = max(nowMillis, generatedAt &+ 1)
    }

    private func loadLocked() -> Bool {
        guard !loaded else { return true }
        switch keychain.getIdentityKeyWithResult(forKey: Self.keychainKey) {
        case .success(let data):
            loaded = true
            if let persisted = try? JSONDecoder().decode(Persisted.self, from: data) {
                records = persisted.records
                nextID = persisted.nextID
                generatedAt = persisted.generatedAt
            }
            return true
        case .itemNotFound:
            // Leave `loaded = false` until a persist or wipe occurs so a store
            // probed before `snapshotCurrentIdentity` / `createLinkOffer` mints
            // `prekeysV1` picks up the newly persisted prekey batch on next use.
            return true
        case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
            // Leave `loaded = false` so a subsequent unlocked call retries,
            // and refuse to replenish/overwrite the persisted prekey store.
            SecureLogger.warning(
                "Local prekey store unavailable from keychain; refusing to overwrite",
                category: .keychain
            )
            return false
        }
    }

    @discardableResult
    private func persistLocked() -> Bool {
        let persisted = Persisted(records: records, nextID: nextID, generatedAt: generatedAt)
        guard let data = try? JSONEncoder().encode(persisted) else {
            SecureLogger.error("Failed to encode prekey store", category: .keychain)
            return false
        }
        if !keychain.saveIdentityKey(data, forKey: Self.keychainKey) {
            SecureLogger.error("Failed to persist prekey store", category: .keychain)
            return false
        }
        loaded = true
        return true
    }
}
