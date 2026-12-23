import BitFoundation
import BitLogger
import Foundation
import CryptoKit

/// Bridge between Noise and Nostr identities
final class NostrIdentityBridge: @unchecked Sendable {
    static let shared = NostrIdentityBridge()

    private let keychainService = "chat.bitchat.nostr"
    private let currentIdentityKey = "nostr-current-identity"
    private let deviceSeedKey = "nostr-device-seed"
    // In-memory cache to avoid transient keychain access issues
    private var currentIdentityCache: NostrIdentity?
    private var deviceSeedCache: Data?
    // Cache derived identities to avoid repeated crypto during view rendering
    private var derivedIdentityCache: [String: NostrIdentity] = [:]
    // Incremented on every cache clear/panic wipe so a concurrent cold-start
    // Keychain load or HMAC derivation that started before a wipe can never
    // repopulate the shared cache with pre-wipe private keys.
    private var cacheGeneration: UInt64 = 0
    private let cacheLock = NSLock()
    // Serializes cold-start Keychain read/create so two concurrent callers
    // hitting `.itemNotFound` cannot generate and persist divergent identities
    // or seeds. Lock ordering: always acquire `keyCreationLock` before `cacheLock`.
    private let keyCreationLock = NSLock()

    private let keychain: KeychainManagerProtocol

    init(keychain: KeychainManagerProtocol = KeychainManager.makeDefault()) {
        self.keychain = keychain
    }
    
    /// Get or create the current Nostr identity
    func getCurrentNostrIdentity() throws -> NostrIdentity? {
        cacheLock.lock()
        if let cached = currentIdentityCache {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        keyCreationLock.lock()
        defer { keyCreationLock.unlock() }

        cacheLock.lock()
        if let cached = currentIdentityCache {
            cacheLock.unlock()
            return cached
        }
        let generation = cacheGeneration
        cacheLock.unlock()

        // Distinguish missing vs transiently unavailable Keychain so a locked-device
        // read neither overwrites an existing identity nor caches a throwaway key.
        switch keychain.loadWithResult(key: currentIdentityKey, service: keychainService) {
        case .success(let existingData):
            if let identity = try? JSONDecoder().decode(NostrIdentity.self, from: existingData) {
                cacheLock.lock()
                if cacheGeneration == generation {
                    currentIdentityCache = identity
                }
                cacheLock.unlock()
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
            cacheLock.lock()
            if cacheGeneration == generation {
                currentIdentityCache = nostrIdentity
            }
            cacheLock.unlock()
        }

        return nostrIdentity
    }
    
    /// Drop in-memory private key caches without touching Keychain.
    /// Used by shadow service bridges during panic wipe so post-panic events
    /// cannot keep signing with pre-panic keys cached in memory.
    func clearInMemoryCaches() {
        cacheLock.lock()
        cacheGeneration &+= 1
        currentIdentityCache = nil
        deviceSeedCache = nil
        lastMaterializedDeviceSeedFingerprint = nil
        derivedIdentityCache.removeAll()
        cacheLock.unlock()
    }

    /// Imports a restored or linked Nostr identity (and optional geohash/bridge
    /// device seed) into the Keychain and invalidates all cached derived identities.
    @discardableResult
    func importNostrIdentity(_ identity: NostrIdentity, deviceSeed: Data? = nil) throws -> Bool {
        keyCreationLock.lock()
        defer { keyCreationLock.unlock() }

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

        cacheLock.lock()
        cacheGeneration &+= 1
        currentIdentityCache = identity
        deviceSeedCache = persistedSeed
        derivedIdentityCache.removeAll()
        cacheLock.unlock()
        return true
    }

    /// Reads the persisted 32-byte Nostr device seed if already created.
    func exportDeviceSeedIfPresent() -> Data? {
        cacheLock.lock()
        if let cached = deviceSeedCache {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()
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
        keyCreationLock.lock()
        defer { keyCreationLock.unlock() }
        clearInMemoryCaches()
        // Must go through the injected keychain, not raw SecItem calls:
        // under test that keychain is in-memory, and a direct delete here
        // would wipe the developer's real Nostr identity on every test run.
        keychain.deleteAll(service: keychainService)
        clearInMemoryCaches()
    }

    // MARK: - Per-Geohash Identities (Location Channels)

    private static let deviceSeedFingerprintDomain = Data("bitchat:nostr-device-seed-fingerprint:v1\0".utf8)

    /// Returns a non-secret 32-byte SHA-256 fingerprint of `seed` so rotation
    /// checks never retain raw device-seed key material in memory.
    static func deviceSeedFingerprint(for seed: Data) -> Data {
        var hasher = SHA256()
        hasher.update(data: deviceSeedFingerprintDomain)
        hasher.update(data: seed)
        return Data(hasher.finalize())
    }

    enum PersistedDeviceSeedState: Equatable, Sendable {
        /// Holds a non-secret SHA-256 fingerprint of the persisted 32-byte seed.
        case present(Data)
        case absent
        case unavailable
    }

    // Tracks a non-secret SHA-256 fingerprint of the most recent 32-byte device
    // seed materialized by this bridge so seed rotations are still detected even
    // if `deriveIdentity(forGeohash:)` lazily created a seed directly on
    // `NostrIdentityBridge` before restore.
    private var lastMaterializedDeviceSeedFingerprint: Data?

    /// Returns a stable device seed used to derive unlinkable per-geohash identities,
    /// along with whether the seed is durably backed by Keychain and safe to cache.
    private func getOrCreateDeviceSeed() throws -> (seed: Data, durable: Bool, generation: UInt64) {
        cacheLock.lock()
        if let cached = deviceSeedCache {
            lastMaterializedDeviceSeedFingerprint = Self.deviceSeedFingerprint(for: cached)
            let generation = cacheGeneration
            cacheLock.unlock()
            return (cached, true, generation)
        }
        cacheLock.unlock()

        keyCreationLock.lock()
        defer { keyCreationLock.unlock() }

        cacheLock.lock()
        if let cached = deviceSeedCache {
            lastMaterializedDeviceSeedFingerprint = Self.deviceSeedFingerprint(for: cached)
            let generation = cacheGeneration
            cacheLock.unlock()
            return (cached, true, generation)
        }
        let generation = cacheGeneration
        cacheLock.unlock()

        switch keychain.loadWithResult(key: deviceSeedKey, service: keychainService) {
        case .success(let existing):
            cacheLock.lock()
            let currentGen = cacheGeneration
            if currentGen == generation {
                deviceSeedCache = existing
                lastMaterializedDeviceSeedFingerprint = Self.deviceSeedFingerprint(for: existing)
            }
            cacheLock.unlock()
            return (existing, currentGen == generation, generation)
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
            cacheLock.lock()
            let currentGen = cacheGeneration
            if currentGen == generation {
                deviceSeedCache = seed
                lastMaterializedDeviceSeedFingerprint = Self.deviceSeedFingerprint(for: seed)
                persisted = true
            } else {
                persisted = false
            }
            cacheLock.unlock()
        } else {
            persisted = false
        }
        return (seed, persisted, generation)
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
        cacheLock.lock()
        if let cached = derivedIdentityCache[normalizedGeohash] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let (seed, durable, generation) = try getOrCreateDeviceSeed()
        guard let msg = normalizedGeohash.data(using: .utf8) else {
            throw NSError(domain: "NostrIdentity", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid geohash string"])
        }

        func storeDerivedInCache(_ identity: NostrIdentity) {
            guard durable else { return }
            cacheLock.lock()
            if cacheGeneration == generation {
                if derivedIdentityCache.count >= Self.maxDerivedIdentityCacheCount {
                    derivedIdentityCache.removeAll(keepingCapacity: true)
                }
                derivedIdentityCache[normalizedGeohash] = identity
            }
            cacheLock.unlock()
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

    func persistedDeviceSeedState() -> PersistedDeviceSeedState {
        cacheLock.lock()
        if let cached = deviceSeedCache {
            let fingerprint = Self.deviceSeedFingerprint(for: cached)
            cacheLock.unlock()
            return .present(fingerprint)
        }
        cacheLock.unlock()

        switch keychain.loadWithResult(key: deviceSeedKey, service: keychainService) {
        case .success(let data) where data.count == 32:
            return .present(Self.deviceSeedFingerprint(for: data))
        case .success, .itemNotFound:
            return .absent
        case .deviceLocked, .accessDenied, .authenticationFailed, .otherError:
            return .unavailable
        }
    }

    func lastMaterializedDeviceSeedFingerprintSnapshot() -> Data? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return lastMaterializedDeviceSeedFingerprint
    }

    func recordMaterializedDeviceSeedFingerprint(_ fingerprint: Data?) {
        cacheLock.lock()
        lastMaterializedDeviceSeedFingerprint = fingerprint
        cacheLock.unlock()
    }

    func currentPersistedNostrPublicKeyHex() -> String? {
        cacheLock.lock()
        if let cached = currentIdentityCache {
            cacheLock.unlock()
            return cached.publicKeyHex.lowercased()
        }
        cacheLock.unlock()

        if case .success(let data) = keychain.loadWithResult(key: currentIdentityKey, service: keychainService),
           let identity = try? JSONDecoder().decode(NostrIdentity.self, from: data) {
            return identity.publicKeyHex.lowercased()
        }
        return nil
    }
}
