//
// NostrPeerRouteStore.swift
// bitchat
//
// Encrypted persistence for cryptographically verified Nostr DM routes learned
// via mutual 1:1 BLE DM exchanges (NoisePayloadType.nostrRouteExchange).
// Kept separate from user-visible favorites so hybrid mesh ↔ Nostr 1:1 DMs
// work seamlessly without fabricating star/favorite state.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import Combine
import CryptoKit
import Foundation
import Observation
import Security

@Observable
@MainActor
final class NostrPeerRouteStore {
    struct Route: Codable, Equatable {
        let peerNoisePublicKey: Data
        let nostrPubkeyHex: String
        var peerNickname: String
        let updatedAt: Date
    }

    private nonisolated static let encryptionKeychainKey = "nostrPeerRoutesEncryptionKey"
    private static let maxRoutes = 256

    private(set) var routes: [Data: Route] = [:] {
        didSet { rebuildReverseIndex() }
    }

    @ObservationIgnored private var noiseKeyByNostrHex: [String: Data] = [:]
    @ObservationIgnored private var noiseKeysByNostrHex: [String: [Data]] = [:]
    @ObservationIgnored private var nostrHexByNoiseKey: [Data: String] = [:]
    @ObservationIgnored private var fingerprintByNoiseKey: [Data: String] = [:]
    @ObservationIgnored private var routeByFingerprint: [String: Route] = [:]
    @ObservationIgnored private var routeByShortPeerID: [PeerID: Route] = [:]
    @ObservationIgnored private let keychain: KeychainManagerProtocol
    @ObservationIgnored private let fileStore: AppSupportFileStore
    @ObservationIgnored private var protectedDataChanges: AnyCancellable?
    @ObservationIgnored private var retryAfterLoad = false
    @ObservationIgnored private let persistenceEnabledProvider: () -> Bool
    @ObservationIgnored private var cachedKey: SymmetricKey?
    private var loadUnavailable = false
    private var isInitialLoadPending = false
    @ObservationIgnored private var needsPersistAfterLoad = false
    @ObservationIgnored private var removedFingerprintsDuringLoad: Set<String> = []
    @ObservationIgnored private var lifecycleGeneration: UInt64 = 0
    typealias RouteReadCompletion = @Sendable (Result<Data?, Error>) -> Void
    @ObservationIgnored private let readRoutesAsync: (@escaping RouteReadCompletion) -> Void
    @ObservationIgnored private nonisolated(unsafe) var routeWaiters: [CheckedContinuation<Bool, Never>] = []
    @ObservationIgnored private var lastPersistenceEnabled: Bool
    @ObservationIgnored private var privacySettingsChanges: AnyCancellable?

    /// True once the first disk load has ended and the stored routes are readable.
    var hasCompleteRouteState: Bool {
        let pending = isInitialLoadPending
        let unavailable = loadUnavailable
        return !pending && !unavailable
    }

    var isInitialLoadSettled: Bool {
        !isInitialLoadPending
    }

    /// - Parameter readRoutesAsync: Overrides the background file read (tests).
    init(
        keychain: KeychainManagerProtocol,
        notificationCenter: NotificationCenter = .default,
        persistsToDisk: Bool = true,
        fileURL: URL? = nil,
        loadSynchronously: Bool = TestEnvironment.isRunningTests,
        readRoutesAsync: ((@escaping RouteReadCompletion) -> Void)? = nil,
        persistenceEnabledProvider: @escaping () -> Bool = { PrivacyModeSettings.shouldPersistPrivateHistory() }
    ) {
        self.keychain = keychain
        self.persistenceEnabledProvider = persistenceEnabledProvider
        self.lastPersistenceEnabled = persistenceEnabledProvider()
        let fileStore = AppSupportFileStore(
            persistsToDisk: persistsToDisk,
            fileURL: fileURL,
            subdirectory: "nostr",
            fileName: "peer_routes.sealed",
            protection: .untilFirstUserAuthentication
        )
        self.fileStore = fileStore
        self.readRoutesAsync = readRoutesAsync ?? fileStore.readRawAsync
        if persistsToDisk {
            protectedDataChanges = notificationCenter
                .publisher(for: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.retryUnavailableLoad() }
            privacySettingsChanges = notificationCenter.publisher(for: PrivacyModeSettings.didChangeNotification)
                .sink { [weak self] _ in
                    if Thread.isMainThread {
                        MainActor.assumeIsolated { self?.syncPersistencePreference() }
                    } else {
                        Task { @MainActor [weak self] in self?.syncPersistencePreference() }
                    }
                }
            if lastPersistenceEnabled {
                if loadSynchronously {
                    loadFromDisk()
                } else {
                    loadFromDiskAsync()
                }
            } else {
                clearPersistedData()
            }
        }
    }

    deinit {
        for waiter in routeWaiters {
            waiter.resume(returning: false)
        }
    }

    /// Waits for the first disk load. Returns `false` when the routes stay
    /// unreadable, for example while the Keychain is locked, or after a wipe.
    func waitForCompleteRouteState() async -> Bool {
        if isInitialLoadPending {
            return await withCheckedContinuation { routeWaiters.append($0) }
        }
        if loadUnavailable {
            loadFromDisk()
        }
        return hasCompleteRouteState
    }

    private func finishRouteWaiters(ready: Bool) {
        let waiters = routeWaiters
        routeWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: ready)
        }
    }

    private func syncPersistencePreference() {
        let enabled = persistenceEnabledProvider()
        guard lastPersistenceEnabled != enabled else { return }
        lastPersistenceEnabled = enabled
        if enabled {
            persist()
        } else {
            clearPersistedData()
        }
    }

    func nostrPubkeyHex(forNoiseKey noiseKey: Data) -> String? {
        nostrHexByNoiseKey[noiseKey]
    }

    func fingerprint(forNoiseKey noiseKey: Data) -> String? {
        fingerprintByNoiseKey[noiseKey]
    }

    func nostrPubkeyHex(forPeerID peerID: PeerID) -> String? {
        guard let route = route(forPeerID: peerID) else { return nil }
        return nostrHexByNoiseKey[route.peerNoisePublicKey]
    }

    func route(forPeerID peerID: PeerID) -> Route? {
        if (peerID.prefix == .empty || peerID.prefix == .noise),
           peerID.isNoiseKeyHex,
           let noiseKey = peerID.noiseKey {
            return routes[noiseKey]
        }
        guard peerID.prefix == .empty else { return nil }
        return routeByShortPeerID[peerID.toShort()]
    }

    func route(forFingerprint fingerprint: String) -> Route? {
        routeByFingerprint[fingerprint]
    }

    func noisePublicKey(forNostrPubkey nostrPubkey: String) -> Data? {
        guard let key = FavoritesPersistenceService.normalizedPubkeyKey(nostrPubkey) else { return nil }
        return noiseKeyByNostrHex[key]
    }

    func noisePublicKeys(forNostrPubkey nostrPubkey: String) -> [Data] {
        guard let key = FavoritesPersistenceService.normalizedPubkeyKey(nostrPubkey) else { return [] }
        return noiseKeysByNostrHex[key] ?? []
    }

    func nickname(forNoiseKey noiseKey: Data) -> String? {
        routes[noiseKey]?.peerNickname
    }

    /// - Parameter authenticatedOverNoise: `true` only when the binding arrived
    ///   over a Noise session (or Noise-sealed courier mail) for
    ///   `noisePublicKey`. Without it, a stored route to a different npub stays.
    @discardableResult
    func upsert(
        noisePublicKey: Data,
        nostrPubkey: String,
        nickname: String,
        authenticatedOverNoise: Bool = false,
        now: Date = Date()
    ) -> Bool {
        guard noisePublicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength,
              let hex = FavoritesPersistenceService.nostrPubkeyHex(from: nostrPubkey) else {
            return false
        }
        if loadUnavailable && !isInitialLoadPending {
            loadFromDisk()
        }
        // Prevent hijacking a Nostr pubkey already bound to another Noise key.
        if let existingOwner = noiseKeyByNostrHex[hex], existingOwner != noisePublicKey {
            return false
        }
        // Only a Noise session for this key may change its stored npub.
        if !authenticatedOverNoise,
           let existing = routes[noisePublicKey],
           existing.nostrPubkeyHex != hex {
            return false
        }
        // Without Noise, a new route does not push out an older one.
        if !authenticatedOverNoise,
           routes[noisePublicKey] == nil,
           routes.count >= Self.maxRoutes {
            return false
        }
        let cleanNick = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedNick = cleanNick.isEmpty ? (routes[noisePublicKey]?.peerNickname ?? "") : cleanNick
        let next = Route(
            peerNoisePublicKey: noisePublicKey,
            nostrPubkeyHex: hex,
            peerNickname: resolvedNick,
            updatedAt: now
        )
        if let existing = routes[noisePublicKey],
           existing.nostrPubkeyHex == next.nostrPubkeyHex,
           existing.peerNickname == next.peerNickname {
            return false
        }
        routes[noisePublicKey] = next
        if routes.count > Self.maxRoutes {
            let overflow = routes.count - Self.maxRoutes
            let oldestKeys = routes.values
                .sorted { $0.updatedAt < $1.updatedAt }
                .prefix(overflow)
                .map(\.peerNoisePublicKey)
            for key in oldestKeys {
                routes.removeValue(forKey: key)
            }
        }
        persist()
        return true
    }

    func removeRoute(forFingerprint fingerprint: String) {
        if isInitialLoadPending || loadUnavailable {
            removedFingerprintsDuringLoad.insert(fingerprint)
            needsPersistAfterLoad = true
        }
        let matching = routes.keys.filter { $0.sha256Fingerprint() == fingerprint }
        guard !matching.isEmpty else { return }
        for key in matching {
            routes.removeValue(forKey: key)
        }
        persist()
    }

    func clearPersistedData() {
        lifecycleGeneration &+= 1
        retryAfterLoad = false
        isInitialLoadPending = false
        needsPersistAfterLoad = false
        removedFingerprintsDuringLoad.removeAll()
        loadUnavailable = false
        cachedKey = nil
        _ = keychain.deleteIdentityKey(forKey: Self.encryptionKeychainKey)
        fileStore.removeIgnoringErrors()
        // Work that waited for the old routes must not run against a wiped store.
        finishRouteWaiters(ready: false)
    }

    func wipe() {
        routes.removeAll()
        clearPersistedData()
    }

    private func rebuildReverseIndex() {
        var index: [String: Data] = [:]
        var keysByHex: [String: [Data]] = [:]
        var hexByNoiseKey: [Data: String] = [:]
        var fpByNoiseKey: [Data: String] = [:]
        var byFingerprint: [String: Route] = [:]
        var byShortPeerID: [PeerID: Route] = [:]
        index.reserveCapacity(routes.count)
        keysByHex.reserveCapacity(routes.count)
        hexByNoiseKey.reserveCapacity(routes.count)
        fpByNoiseKey.reserveCapacity(routes.count)
        byFingerprint.reserveCapacity(routes.count)
        byShortPeerID.reserveCapacity(routes.count)
        let ordered = routes.sorted { lhs, rhs in
            if lhs.value.updatedAt != rhs.value.updatedAt {
                return lhs.value.updatedAt < rhs.value.updatedAt
            }
            return lhs.key.lexicographicallyPrecedes(rhs.key)
        }
        for (noiseKey, route) in ordered {
            if let normalized = FavoritesPersistenceService.normalizedPubkeyKey(route.nostrPubkeyHex) {
                index[normalized] = noiseKey
                keysByHex[normalized, default: []].append(noiseKey)
                hexByNoiseKey[noiseKey] = normalized
            }
            let fingerprint = noiseKey.sha256Fingerprint()
            fpByNoiseKey[noiseKey] = fingerprint
            byFingerprint[fingerprint] = route
            byShortPeerID[PeerID(str: String(fingerprint.prefix(16)))] = route
        }
        for (hex, keys) in keysByHex where keys.count > 1 {
            keysByHex[hex] = keys.reversed()
        }
        noiseKeyByNostrHex = index
        noiseKeysByNostrHex = keysByHex
        nostrHexByNoiseKey = hexByNoiseKey
        fingerprintByNoiseKey = fpByNoiseKey
        routeByFingerprint = byFingerprint
        routeByShortPeerID = byShortPeerID
    }

    private func loadOrCreateEncryptionKey() -> SymmetricKey? {
        if let cachedKey { return cachedKey }
        switch keychain.getIdentityKeyWithResult(forKey: Self.encryptionKeychainKey) {
        case .success(let keyData) where keyData.count == 32:
            let key = SymmetricKey(data: keyData)
            cachedKey = key
            return key
        case .itemNotFound, .success:
            var bytes = Data(count: 32)
            let status = bytes.withUnsafeMutableBytes { buf -> OSStatus in
                guard let base = buf.baseAddress else { return errSecParam }
                return SecRandomCopyBytes(kSecRandomDefault, 32, base)
            }
            guard status == errSecSuccess,
                  keychain.saveIdentityKey(bytes, forKey: Self.encryptionKeychainKey) else {
                return nil
            }
            let key = SymmetricKey(data: bytes)
            cachedKey = key
            return key
        case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
            loadUnavailable = true
            return nil
        }
    }

    private func retryUnavailableLoad() {
        if isInitialLoadPending {
            // Unlock can precede delivery of the locked read's result.
            retryAfterLoad = true
        } else if loadUnavailable {
            loadFromDiskAsync()
        }
    }

    private func mergeStoredRoutes(_ decoded: [Route]) {
        var loaded = routes
        for route in decoded {
            let key = route.peerNoisePublicKey
            guard key.count == FavoritesPersistenceService.expectedNoiseKeyLength,
                  loaded[key] == nil else { continue }
            if !removedFingerprintsDuringLoad.isEmpty,
               removedFingerprintsDuringLoad.contains(key.sha256Fingerprint()) { continue }
            loaded[key] = route
        }
        routes = loaded
    }

    private func finishLoad() {
        let retry = retryAfterLoad
        retryAfterLoad = false
        // Keep removals and deferred writes across unsuccessful attempts.
        guard !loadUnavailable else {
            if retry { loadFromDiskAsync() }
            return
        }
        removedFingerprintsDuringLoad.removeAll()
        if needsPersistAfterLoad {
            needsPersistAfterLoad = false
            persist()
        }
    }

    private func loadFromDisk() {
        guard persistenceEnabledProvider() else {
            loadUnavailable = false
            clearPersistedData()
            finishLoad()
            return
        }
        defer { finishLoad() }
        AppSupportFileStore.drainPendingWrites()
        guard let fileURL = fileStore.fileURL else {
            loadUnavailable = false
            return
        }
        let sealedData: Data
        do {
            sealedData = try Data(contentsOf: fileURL)
        } catch where AppSupportFileStore.isMissingFileError(error) {
            loadUnavailable = false
            return
        } catch {
            loadUnavailable = true
            return
        }
        switch keychain.getIdentityKeyWithResult(forKey: Self.encryptionKeychainKey) {
        case .success(let keyData) where keyData.count == 32:
            let key = SymmetricKey(data: keyData)
            cachedKey = key
            do {
                let box = try ChaChaPoly.SealedBox(combined: sealedData)
                let plaintext = try ChaChaPoly.open(box, using: key)
                let decoded = try JSONDecoder().decode([Route].self, from: plaintext)
                loadUnavailable = false
                mergeStoredRoutes(decoded)
            } catch {
                loadUnavailable = false
                fileStore.removeIgnoringErrors()
            }
        case .itemNotFound, .success:
            loadUnavailable = false
            fileStore.removeIgnoringErrors()
        case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
            loadUnavailable = true
        }
    }

    private func loadFromDiskAsync() {
        let generation = lifecycleGeneration
        isInitialLoadPending = true
        let keychainRef = keychain
        let store = fileStore
        readRoutesAsync { [weak self] result in
            enum Outcome {
                case loaded([Route], SymmetricKey)
                case empty
                case corrupt
                case unavailable
            }
            let outcome: Outcome = {
                switch result {
                case .success(nil):
                    return .empty
                case .success(let sealedData?):
                    switch keychainRef.getIdentityKeyWithResult(forKey: Self.encryptionKeychainKey) {
                    case .success(let keyData) where keyData.count == 32:
                        let key = SymmetricKey(data: keyData)
                        do {
                            let box = try ChaChaPoly.SealedBox(combined: sealedData)
                            let plaintext = try ChaChaPoly.open(box, using: key)
                            let decoded = try JSONDecoder().decode([Route].self, from: plaintext)
                            return .loaded(decoded, key)
                        } catch {
                            return .corrupt
                        }
                    case .itemNotFound, .success:
                        return .corrupt
                    case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
                        return .unavailable
                    }
                case .failure(let error):
                    return AppSupportFileStore.isMissingFileError(error) ? .empty : .unavailable
                }
            }()

            Task { @MainActor [weak self] in
                guard let self, self.lifecycleGeneration == generation else { return }
                guard self.persistenceEnabledProvider() else {
                    self.isInitialLoadPending = false
                    self.loadUnavailable = false
                    self.clearPersistedData()
                    self.finishRouteWaiters(ready: self.hasCompleteRouteState)
                    return
                }
                self.isInitialLoadPending = false
                switch outcome {
                case .loaded(let decoded, let key):
                    self.cachedKey = key
                    self.loadUnavailable = false
                    self.mergeStoredRoutes(decoded)
                case .empty:
                    self.loadUnavailable = false
                case .corrupt:
                    self.loadUnavailable = false
                    if self.routes.isEmpty {
                        store.removeOffMain()
                    }
                case .unavailable:
                    self.loadUnavailable = true
                }
                self.finishLoad()
                // An unlock during the read can immediately start a second load.
                if !self.isInitialLoadPending {
                    self.finishRouteWaiters(ready: self.hasCompleteRouteState)
                }
            }
        }
    }

    private func persist() {
        guard fileStore.fileURL != nil else { return }
        guard persistenceEnabledProvider() else {
            clearPersistedData()
            return
        }
        if isInitialLoadPending || loadUnavailable {
            needsPersistAfterLoad = true
            return
        }
        if routes.isEmpty {
            fileStore.removeOffMain()
            return
        }
        guard let key = loadOrCreateEncryptionKey() else {
            needsPersistAfterLoad = loadUnavailable
            return
        }
        let snapshot = Array(routes.values)
        let store = fileStore
        AppSupportFileStore.performOffMain {
            do {
                let plaintext = try JSONEncoder().encode(snapshot)
                let sealed = try ChaChaPoly.seal(plaintext, using: key).combined
                try store.writeRaw(sealed)
            } catch {
                SecureLogger.error("Failed to persist Nostr peer routes: \(error)", category: .nostr)
            }
        }
    }
}
