import BitFoundation
import BitLogger
import Foundation
import CryptoKit
import Synchronization

/// Bridge between Noise and Nostr identities
final class NostrIdentityBridge: @unchecked Sendable {
    static let shared = NostrIdentityBridge()

    private let keychainService = "chat.bitchat.nostr"
    private let currentIdentityKey = "nostr-current-identity"
    private let deviceSeedKey = "nostr-device-seed"
    private struct CacheState: Sendable {
        // In-memory cache to avoid transient keychain access issues
        var currentIdentity: NostrIdentity?
        var deviceSeed: Data?
        // Cache derived identities to avoid repeated crypto during view rendering
        var derivedIdentities: [String: NostrIdentity] = [:]
        // Incremented on every cache clear/panic wipe so a concurrent cold-start
        // Keychain load or HMAC derivation that started before a wipe can never
        // repopulate the shared cache with pre-wipe private keys.
        var generation: UInt64 = 0
        // Monotonic counters incremented whenever an import replaces an existing
        // persisted primary Nostr identity vs. an existing 32-byte device seed.
        var primaryReplacementGeneration: UInt64 = 0
        var deviceSeedReplacementGeneration: UInt64 = 0
    }

    private let cacheState = Mutex(CacheState())
    // Serializes cold-start Keychain read/create so two concurrent callers
    // hitting `.itemNotFound` cannot generate and persist divergent identities
    // or seeds. Lock ordering: always acquire `keyCreationMutex` before `cacheState`.
    private let keyCreationMutex = Mutex<Void>(())

    private let keychain: KeychainManagerProtocol

    init(keychain: KeychainManagerProtocol = KeychainManager.makeDefault()) {
        self.keychain = keychain
    }
    
    /// Get or create the current Nostr identity
    func getCurrentNostrIdentity() throws -> NostrIdentity? {
        if let cached = cacheState.withLock({ $0.currentIdentity }) {
            return cached
        }

        return try keyCreationMutex.withLock { _ in
            let (cached, generation) = cacheState.withLock { ($0.currentIdentity, $0.generation) }
            if let cached {
                return cached
            }

            // Distinguish missing vs transiently unavailable Keychain so a locked-device
            // read neither overwrites an existing identity nor caches a throwaway key.
            switch keychain.loadWithResult(key: currentIdentityKey, service: keychainService) {
            case .success(let existingData):
                if let identity = try? JSONDecoder().decode(NostrIdentity.self, from: existingData) {
                    cacheState.withLock { state in
                        if state.generation == generation {
                            state.currentIdentity = identity
                        }
                    }
                    return identity
                }
            case .itemNotFound:
                break
            case .deviceLocked, .accessDenied, .authenticationFailed, .otherError:
                SecureLogger.warning(
                    "Nostr identity unavailable from keychain; refusing to overwrite",
                    category: .security
                )
                return nil
            }

            // Generate new Nostr identity
            let nostrIdentity = try NostrIdentity.generate()

            // Store it and confirm retention before caching, since save is void-returning
            let data = try JSONEncoder().encode(nostrIdentity)
            keychain.save(key: currentIdentityKey, data: data, service: keychainService, accessible: nil)

            if case .success(let stored) = keychain.loadWithResult(key: currentIdentityKey, service: keychainService),
               stored == data {
                cacheState.withLock { state in
                    if state.generation == generation {
                        state.currentIdentity = nostrIdentity
                    }
                }
            }

            return nostrIdentity
        }
    }
    
    /// Drop in-memory private key caches without touching Keychain.
    /// Used by shadow service bridges during panic wipe so post-panic events
    /// cannot keep signing with pre-panic keys cached in memory.
    func clearInMemoryCaches() {
        cacheState.withLock { state in
            state.generation &+= 1
            state.currentIdentity = nil
            state.deviceSeed = nil
            state.derivedIdentities.removeAll()
        }
    }

    var currentPrimaryIdentityReplacementGeneration: UInt64 {
        cacheState.withLock { $0.primaryReplacementGeneration }
    }

    var currentDeviceSeedReplacementGeneration: UInt64 {
        cacheState.withLock { $0.deviceSeedReplacementGeneration }
    }

    struct ReplacementGenerationSnapshot: Sendable, Equatable {
        let primary: UInt64
        let deviceSeed: UInt64
    }

    func captureReplacementGenerations() -> ReplacementGenerationSnapshot {
        cacheState.withLock { state in
            ReplacementGenerationSnapshot(
                primary: state.primaryReplacementGeneration,
                deviceSeed: state.deviceSeedReplacementGeneration
            )
        }
    }

    func restoreReplacementGenerations(_ snapshot: ReplacementGenerationSnapshot) {
        cacheState.withLock { state in
            state.primaryReplacementGeneration = snapshot.primary
            state.deviceSeedReplacementGeneration = snapshot.deviceSeed
        }
    }

    /// Reads the persisted Nostr identity if one already exists in memory or
    /// Keychain, without generating or saving a new identity on `.itemNotFound`.
    func existingNostrIdentityIfPresent() -> NostrIdentity? {
        if let cached = cacheState.withLock({ $0.currentIdentity }) {
            return cached
        }
        if case .success(let existingData) = keychain.loadWithResult(key: currentIdentityKey, service: keychainService),
           let identity = try? JSONDecoder().decode(NostrIdentity.self, from: existingData) {
            return identity
        }
        return nil
    }

    /// Imports a restored or linked Nostr identity (and optional geohash/bridge
    /// device seed) into the Keychain and invalidates all cached derived identities.
    @discardableResult
    func importNostrIdentity(_ identity: NostrIdentity, deviceSeed: Data? = nil) throws -> Bool {
        try keyCreationMutex.withLock { _ in
            let priorIdentity = existingNostrIdentityIfPresent()
            let priorSeed = exportDeviceSeedIfPresent()

            let encoded = try JSONEncoder().encode(identity)
            keychain.save(key: currentIdentityKey, data: encoded, service: keychainService, accessible: nil)
            guard case .success(let stored) = keychain.loadWithResult(key: currentIdentityKey, service: keychainService),
                  stored == encoded else {
                return false
            }

            let persistedSeed: Data?
            if let deviceSeed, deviceSeed.count == 32 {
                keychain.save(
                    key: deviceSeedKey,
                    data: deviceSeed,
                    service: keychainService,
                    accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                )
                if case .success(let storedSeed) = keychain.loadWithResult(key: deviceSeedKey, service: keychainService),
                   storedSeed == deviceSeed {
                    persistedSeed = deviceSeed
                } else {
                    persistedSeed = nil
                }
            } else {
                // Clear any prior device seed from Keychain so a subsequent
                // `getOrCreateDeviceSeed()` cannot resurrect the pre-import seed.
                keychain.delete(key: deviceSeedKey, service: keychainService)
                persistedSeed = nil
            }

            let replacedExistingIdentity = priorIdentity.map {
                $0.publicKeyHex.lowercased() != identity.publicKeyHex.lowercased()
                    || $0.privateKey != identity.privateKey
            } ?? false
            let replacedExistingSeed = (priorSeed != nil && priorSeed != persistedSeed)

            cacheState.withLock { state in
                state.generation &+= 1
                if replacedExistingIdentity {
                    state.primaryReplacementGeneration &+= 1
                }
                if replacedExistingSeed {
                    state.deviceSeedReplacementGeneration &+= 1
                }
                state.currentIdentity = identity
                state.deviceSeed = persistedSeed
                state.derivedIdentities.removeAll()
            }
            return true
        }
    }

    /// Reads the persisted 32-byte Nostr device seed if already created.
    func exportDeviceSeedIfPresent() -> Data? {
        if let cached = cacheState.withLock({ $0.deviceSeed }) {
            return cached
        }
        if case .success(let data) = keychain.loadWithResult(key: deviceSeedKey, service: keychainService),
           data.count == 32 {
            return data
        }
        return nil
    }

    /// Clear all Nostr identity associations and current identity
    func clearAllAssociations() {
        // Serialize against cold-start `getCurrentNostrIdentity()` /
        // `getOrCreateDeviceSeed()` so a concurrent Keychain save cannot
        // complete after `deleteAll` and resurrect pre-wipe private keys.
        keyCreationMutex.withLock { _ in
            clearInMemoryCaches()
            // Must go through the injected keychain, not raw SecItem calls:
            // under test that keychain is in-memory, and a direct delete here
            // would wipe the developer's real Nostr identity on every test run.
            keychain.deleteAll(service: keychainService)
            clearInMemoryCaches()
        }
    }

    // MARK: - Per-Geohash Identities (Location Channels)

    /// Returns a stable device seed used to derive unlinkable per-geohash identities,
    /// along with whether the seed is durably backed by Keychain and safe to cache.
    private func getOrCreateDeviceSeed() throws -> (seed: Data, durable: Bool, generation: UInt64) {
        if let cached: (Data, UInt64) = cacheState.withLock({ state in
            guard let seed = state.deviceSeed else { return nil }
            return (seed, state.generation)
        }) {
            return (cached.0, true, cached.1)
        }

        return try keyCreationMutex.withLock { _ in
            let (cached, generation) = cacheState.withLock { ($0.deviceSeed, $0.generation) }
            if let cached {
                return (cached, true, generation)
            }

            switch keychain.loadWithResult(key: deviceSeedKey, service: keychainService) {
            case .success(let existing):
                let durable = cacheState.withLock { state -> Bool in
                    if state.generation == generation {
                        state.deviceSeed = existing
                        return true
                    }
                    return false
                }
                return (existing, durable, generation)
            case .itemNotFound:
                break
            case .deviceLocked, .accessDenied, .authenticationFailed, .otherError:
                // Fail closed rather than overwriting the stored seed or deriving
                // a throwaway geohash identity while Keychain is transiently locked.
                SecureLogger.warning(
                    "Nostr device seed unavailable from keychain; refusing to overwrite",
                    category: .security
                )
                throw NSError(
                    domain: "NostrIdentity",
                    code: -2,
                    userInfo: [NSLocalizedDescriptionKey: "Keychain unavailable for device seed"]
                )
            }

            // CryptoKit key generation cannot fail, unlike SecRandomCopyBytes —
            // a discarded failure here would persist an all-zero identity seed.
            let seed = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            // Ensure availability after first unlock to prevent unintended rotation when locked
            keychain.save(key: deviceSeedKey, data: seed, service: keychainService, accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
            let persisted: Bool
            if case .success(let stored) = keychain.loadWithResult(key: deviceSeedKey, service: keychainService),
               stored == seed {
                persisted = cacheState.withLock { state -> Bool in
                    if state.generation == generation {
                        state.deviceSeed = seed
                        return true
                    }
                    return false
                }
            } else {
                persisted = false
            }
            return (seed, persisted, generation)
        }
    }

    /// Derive a deterministic, unlinkable Nostr identity for a mesh-bridge
    /// rendezvous cell. Distinct HMAC label keeps it unlinkable from the
    /// geohash-chat identity for the same cell string.
    func deriveIdentity(forBridgeRendezvous cell: String) throws -> NostrIdentity {
        try deriveIdentity(forGeohash: "bridge|" + cell)
    }

    private static let maxDerivedIdentityCacheCount = 256

    /// Derive a deterministic, unlinkable Nostr identity for a given geohash.
    /// Uses HMAC-SHA256(deviceSeed, geohash) as private key material, with fallback rehashing
    /// if the candidate is not a valid secp256k1 private key.
    func deriveIdentity(forGeohash geohash: String) throws -> NostrIdentity {
        let normalizedGeohash = geohash.lowercased()
        // Check cache first to avoid repeated crypto + keychain I/O during view rendering
        if let cached = cacheState.withLock({ $0.derivedIdentities[normalizedGeohash] }) {
            return cached
        }

        let (seed, durable, generation) = try getOrCreateDeviceSeed()
        guard let msg = normalizedGeohash.data(using: .utf8) else {
            throw NSError(domain: "NostrIdentity", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid geohash string"])
        }

        func storeDerivedInCache(_ identity: NostrIdentity) {
            guard durable else { return }
            cacheState.withLock { state in
                if state.generation == generation {
                    if state.derivedIdentities.count >= Self.maxDerivedIdentityCacheCount {
                        state.derivedIdentities.removeAll(keepingCapacity: true)
                    }
                    state.derivedIdentities[normalizedGeohash] = identity
                }
            }
        }

        func candidateKey(iteration: UInt32) -> Data {
            var input = Data(msg)
            var iterBE = iteration.bigEndian
            withUnsafeBytes(of: &iterBE) { bytes in
                input.append(contentsOf: bytes)
            }
            let code = HMAC<SHA256>.authenticationCode(for: input, using: SymmetricKey(data: seed))
            return Data(code)
        }

        // Try a few iterations to ensure a valid key can be formed
        for i in 0..<10 {
            let keyData = candidateKey(iteration: UInt32(i))
            if let identity = try? NostrIdentity(privateKeyData: keyData) {
                storeDerivedInCache(identity)
                return identity
            }
        }
        // As a final fallback, hash the seed+msg and try again
        let fallback = (seed + msg).sha256Hash()
        let identity = try NostrIdentity(privateKeyData: fallback)

        storeDerivedInCache(identity)

        return identity
    }
}
