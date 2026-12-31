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
/// Redelivery grace: spray-and-wait means the same prekey-sealed ciphertext
/// (or a re-seal of the same message to the same prekey ID) can arrive via
/// several couriers days apart. A consumed prekey's private key is therefore
/// retained for `consumedGraceSeconds` after first use and only then deleted.
/// Tradeoff: during the grace window a compromise of the device still exposes
/// mail sealed to that prekey — the forward-secrecy clock starts at deletion,
/// not at first open. Refusing new ciphertexts while accepting redeliveries
/// is not possible (the recipient cannot distinguish them), so the window is
/// kept short and fixed.
final class LocalPrekeyStore {
    struct Record: Codable, Equatable, Sendable {
        let id: UInt32
        let privateKey: Data
        let createdAt: Date
        var consumedAt: Date?
    }

    private struct Persisted: Codable, Equatable, Sendable {
        var records: [Record]
        var nextID: UInt32
        var generatedAt: UInt64
    }

    enum Policy {
        static let batchSize = PrekeyBundle.maxPrekeys
        static let replenishThreshold = 3
        /// How long a consumed prekey private survives for duplicate courier
        /// deliveries of mail sealed to it.
        static let consumedGraceSeconds: TimeInterval = 48 * 60 * 60
        /// Unconsumed prekeys older than this are rotated out: no honest
        /// sender seals to a bundle that stale (see
        /// `PrekeyBundleStore.Limits.maxBundleAgeForSealingSeconds`).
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

    /// Private key for a prekey ID: unconsumed, or consumed within the
    /// redelivery grace window.
    func privateKey(for id: UInt32) -> Curve25519.KeyAgreement.PrivateKey? {
        queue.sync {
            guard loadLocked() else { return nil }
            let date = now()
            guard let record = records.first(where: { $0.id == id }) else { return nil }
            if let consumedAt = record.consumedAt,
               elapsed(since: consumedAt, now: date) > Policy.consumedGraceSeconds {
                return nil
            }
            return try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: record.privateKey)
        }
    }

    /// Marks a prekey consumed (starts its grace clock). Idempotent: a
    /// redelivery within the grace window does not restart the clock.
    ///
    /// Returns true when this call actually retired a prekey, i.e. the
    /// published bundle shrank. Consuming a prekey drops it from
    /// `currentBundlePrekeys()`, so `generatedAt` must advance strictly too:
    /// otherwise peers that cached the old bundle reject the same-`generatedAt`
    /// replacement in `PrekeyBundleStore.ingest`, keep assigning the consumed
    /// ID, and their mail starts failing `unknownPrekey` once the 48h grace
    /// lapses. The caller re-gossips on a true result.
    @discardableResult
    func markConsumed(_ id: UInt32) -> Bool {
        queue.sync {
            guard loadLocked() else { return false }
            guard let index = records.firstIndex(where: { $0.id == id }),
                  records[index].consumedAt == nil else { return false }
            records[index].consumedAt = now()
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

    /// Reloads the persisted `prekeysV1` snapshot from Keychain after a
    /// same-identity backup restore or device link. Returns `true` when the
    /// active in-memory prekey snapshot changed so callers can republish the
    /// updated bundle, while leaving the active cache untouched if Keychain is
    /// transiently locked or unreadable.
    @discardableResult
    func reloadFromKeychain() -> Bool {
        queue.sync {
            switch keychain.getIdentityKeyWithResult(forKey: Self.keychainKey) {
            case .success(let data):
                guard let persisted = Self.decodeValidated(data) else {
                    return false
                }
                let maxRecordID = persisted.records.map(\.id).max()
                let minNextID = maxRecordID.map { $0 &+ 1 } ?? 0
                let normalizedNextID = max(persisted.nextID, minNextID)
                let changed = !loaded
                    || records != persisted.records
                    || nextID != normalizedNextID
                    || generatedAt != persisted.generatedAt
                records = persisted.records
                nextID = normalizedNextID
                generatedAt = persisted.generatedAt
                loaded = true
                return changed
            case .itemNotFound:
                let changed = loaded && (!records.isEmpty || nextID != 0 || generatedAt != 0)
                records.removeAll()
                nextID = 0
                generatedAt = 0
                loaded = false
                return changed
            case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
                return false
            }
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

    // MARK: - Internals (call only on `queue`)

    private func replenishLocked() -> Bool {
        let date = now()

        // Consumed prekeys past the grace window are gone for good; stale
        // unconsumed ones rotate out (their bundle is too old to seal to).
        let recordsBefore = records.count
        let unconsumedBefore = records.filter { $0.consumedAt == nil }.count
        records.removeAll { record in
            if let consumedAt = record.consumedAt {
                return elapsed(since: consumedAt, now: date) > Policy.consumedGraceSeconds
            }
            return elapsed(since: record.createdAt, now: date) > Policy.unconsumedRetentionSeconds
        }
        // Only a change to the *unconsumed* set alters the published bundle;
        // grace-expired consumed keys were never in it.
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
