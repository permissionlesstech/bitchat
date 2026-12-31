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

@Observable
@MainActor
final class NostrPeerRouteStore {
    struct Route: Codable, Equatable {
        let peerNoisePublicKey: Data
        let nostrPubkeyHex: String
        var peerNickname: String
        let updatedAt: Date
    }

    private struct PendingUpsert {
        let route: Route
        let authenticatedOverNoise: Bool
    }

    private nonisolated static let encryptionKeychainKey = "nostrPeerRoutesEncryptionKey"
    private static let maxRoutes = 256

    private(set) var routes: [Data: Route] = [:] {
        didSet { rebuildReverseIndex() }
    }

    @ObservationIgnored private var noiseKeyByNostrHex: [String: Data] = [:]
    @ObservationIgnored private var routeByFingerprint: [String: Route] = [:]
    @ObservationIgnored private var routeByShortPeerID: [PeerID: Route] = [:]
    @ObservationIgnored private var noiseKeysByShortPeerID: [PeerID: Set<Data>] = [:]
    @ObservationIgnored private let keychain: KeychainManagerProtocol
    @ObservationIgnored private let fileStore: AppSupportFileStore
    @ObservationIgnored private let sealedStore: SealedFileStore
    @ObservationIgnored private var protectedDataChanges: AnyCancellable?
    @ObservationIgnored private var retryAfterLoad = false
    @ObservationIgnored private let persistenceEnabledProvider: () -> Bool
    @ObservationIgnored private var cachedKey: SymmetricKey?
    @ObservationIgnored private var hasUnloadedDiskData = false
    private var loadUnavailable = false
    private var isInitialLoadPending = false
    @ObservationIgnored private var needsPersistAfterLoad = false
    @ObservationIgnored private var pendingUpserts: [Data: PendingUpsert] = [:]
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
        self.sealedStore = SealedFileStore(
            fileStore: fileStore,
            keychainKey: Self.encryptionKeychainKey
        )
        self.readRoutesAsync = readRoutesAsync ?? fileStore.readRawAsync
        if persistsToDisk {
            protectedDataChanges = notificationCenter
                .publisher(for: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.retryUnavailableLoad() }
            privacySettingsChanges = Self.subscribePrivacySettingsChanges(
                center: notificationCenter,
                store: self
            )
            if lastPersistenceEnabled {
                hasUnloadedDiskData = true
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

    private nonisolated static func subscribePrivacySettingsChanges(
        center: NotificationCenter,
        store: NostrPeerRouteStore
    ) -> AnyCancellable {
        center
            .publisher(for: PrivacyModeSettings.didChangeNotification)
            .sink { [weak store] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        store?.syncPersistencePreference()
                    }
                } else {
                    Task { @MainActor [weak store] in
                        store?.syncPersistencePreference()
                    }
                }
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
        routes[noiseKey]?.nostrPubkeyHex
    }

    func nostrPubkeyHex(forPeerID peerID: PeerID) -> String? {
        route(forPeerID: peerID)?.nostrPubkeyHex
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

    /// O(1) collision-aware lookup of all routed 32-byte Noise keys sharing `peerID`'s 16-hex short prefix.
    func noisePublicKeys(matchingShortPeerID peerID: PeerID) -> Set<Data> {
        guard peerID.prefix == .empty, peerID.isShort else { return [] }
        return noiseKeysByShortPeerID[peerID] ?? []
    }

    func noisePublicKey(forNostrPubkey nostrPubkey: String) -> Data? {
        guard let hex = FavoritesPersistenceService.nostrPubkeyHex(from: nostrPubkey) else { return nil }
        return noiseKeyByNostrHex[hex]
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
        if loadUnavailable {
            loadFromDisk()
        }
        // Prevent hijacking a Nostr pubkey already bound to another Noise key.
        if let existingOwner = noiseKeyByNostrHex[hex], existingOwner != noisePublicKey {
            return false
        }
        if let pendingOwner = pendingUpserts.values.first(where: { $0.route.nostrPubkeyHex == hex })?.route.peerNoisePublicKey,
           pendingOwner != noisePublicKey {
            return false
        }
        // Only a Noise session for this key may change its stored npub.
        if !authenticatedOverNoise,
           let existing = routes[noisePublicKey],
           existing.nostrPubkeyHex != hex {
            return false
        }
        if !authenticatedOverNoise,
           let existingPending = pendingUpserts[noisePublicKey],
           existingPending.route.nostrPubkeyHex != hex {
            return false
        }
        let cleanNick = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        if isInitialLoadPending || hasUnloadedDiskData {
            let existingPending = pendingUpserts[noisePublicKey]
            let resolvedNick = cleanNick.isEmpty
                ? (existingPending?.route.peerNickname ?? routes[noisePublicKey]?.peerNickname ?? "")
                : cleanNick
            let next = Route(
                peerNoisePublicKey: noisePublicKey,
                nostrPubkeyHex: hex,
                peerNickname: resolvedNick,
                updatedAt: now
            )
            let nextAuthenticated = (existingPending?.authenticatedOverNoise ?? false)
                || (routes[noisePublicKey]?.nostrPubkeyHex == hex)
                || authenticatedOverNoise
            if let existingPending,
               existingPending.route.nostrPubkeyHex == next.nostrPubkeyHex,
               existingPending.route.peerNickname == next.peerNickname,
               existingPending.authenticatedOverNoise == nextAuthenticated {
                return false
            }
            pendingUpserts[noisePublicKey] = PendingUpsert(
                route: next,
                authenticatedOverNoise: nextAuthenticated
            )
            return true
        }
        // Without Noise, a new route does not push out an older one.
        if !authenticatedOverNoise,
           routes[noisePublicKey] == nil,
           routes.count >= Self.maxRoutes {
            return false
        }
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
        trimOverflowRoutes(&routes)
        persist()
        return true
    }

    func removeRoute(forFingerprint fingerprint: String) {
        if isInitialLoadPending || loadUnavailable {
            removedFingerprintsDuringLoad.insert(fingerprint)
            needsPersistAfterLoad = true
        }
        let matchingPending = pendingUpserts.keys.filter { $0.sha256Fingerprint() == fingerprint }
        for key in matchingPending {
            pendingUpserts.removeValue(forKey: key)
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
        hasUnloadedDiskData = false
        needsPersistAfterLoad = false
        pendingUpserts.removeAll()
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
        var byFingerprint: [String: Route] = [:]
        var byShortPeerID: [PeerID: Route] = [:]
        var keysByShortPeerID: [PeerID: Set<Data>] = [:]
        index.reserveCapacity(routes.count)
        byFingerprint.reserveCapacity(routes.count)
        byShortPeerID.reserveCapacity(routes.count)
        keysByShortPeerID.reserveCapacity(routes.count)
        for (noiseKey, route) in routes {
            index[route.nostrPubkeyHex] = noiseKey
            let fingerprint = noiseKey.sha256Fingerprint()
            byFingerprint[fingerprint] = route
            let shortPeerID = PeerID(str: String(fingerprint.prefix(16)))
            byShortPeerID[shortPeerID] = route
            if noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
                keysByShortPeerID[shortPeerID, default: []].insert(noiseKey)
            }
        }
        noiseKeyByNostrHex = index
        routeByFingerprint = byFingerprint
        routeByShortPeerID = byShortPeerID
        noiseKeysByShortPeerID = keysByShortPeerID
    }

    private func loadOrCreateEncryptionKey() -> SymmetricKey? {
        SealedFileStore.loadOrCreateKey(
            in: keychain,
            key: Self.encryptionKeychainKey,
            cached: &cachedKey,
            onUnavailable: { loadUnavailable = true }
        )
    }

    private func retryUnavailableLoad() {
        if isInitialLoadPending {
            // Unlock can precede delivery of the locked read's result.
            retryAfterLoad = true
        } else if loadUnavailable {
            loadFromDiskAsync()
        }
    }

    private func trimOverflowRoutes(_ map: inout [Data: Route]) {
        guard map.count > Self.maxRoutes else { return }
        let overflow = map.count - Self.maxRoutes
        let oldestKeys = map.values
            .sorted { $0.updatedAt < $1.updatedAt }
            .prefix(overflow)
            .map(\.peerNoisePublicKey)
        for key in oldestKeys {
            map.removeValue(forKey: key)
        }
    }

    private func mergeStoredRoutes(_ decoded: [Route]) {
        var merged: [Data: Route] = [:]
        var ownerByPubkey: [String: Data] = [:]
        for route in decoded {
            let key = route.peerNoisePublicKey
            guard key.count == FavoritesPersistenceService.expectedNoiseKeyLength,
                  let hex = FavoritesPersistenceService.nostrPubkeyHex(from: route.nostrPubkeyHex) else {
                continue
            }
            if !removedFingerprintsDuringLoad.isEmpty,
               removedFingerprintsDuringLoad.contains(key.sha256Fingerprint()) {
                continue
            }
            guard merged[key] == nil, ownerByPubkey[hex] == nil else { continue }
            if route.nostrPubkeyHex == hex {
                merged[key] = route
            } else {
                merged[key] = Route(
                    peerNoisePublicKey: key,
                    nostrPubkeyHex: hex,
                    peerNickname: route.peerNickname,
                    updatedAt: route.updatedAt
                )
            }
            ownerByPubkey[hex] = key
        }

        var overlay: [Data: PendingUpsert] = [:]
        for (key, route) in routes {
            overlay[key] = PendingUpsert(route: route, authenticatedOverNoise: true)
        }
        let stagedUpserts = pendingUpserts
        pendingUpserts.removeAll()
        for (key, pending) in stagedUpserts {
            overlay[key] = pending
        }

        let orderedOverlay = overlay.values.sorted { lhs, rhs in
            if lhs.route.updatedAt != rhs.route.updatedAt {
                return lhs.route.updatedAt < rhs.route.updatedAt
            }
            return lhs.route.peerNoisePublicKey.lexicographicallyPrecedes(rhs.route.peerNoisePublicKey)
        }

        for candidate in orderedOverlay {
            let key = candidate.route.peerNoisePublicKey
            guard key.count == FavoritesPersistenceService.expectedNoiseKeyLength,
                  let hex = FavoritesPersistenceService.nostrPubkeyHex(from: candidate.route.nostrPubkeyHex) else {
                continue
            }
            if let existingOwner = ownerByPubkey[hex], existingOwner != key {
                continue
            }
            let existing = merged[key]
            // Only a Noise session for this key may change its stored npub.
            if !candidate.authenticatedOverNoise,
               let existing,
               existing.nostrPubkeyHex != hex {
                continue
            }
            // Without Noise, a new route does not push out an older one.
            if !candidate.authenticatedOverNoise,
               existing == nil,
               merged.count >= Self.maxRoutes {
                continue
            }
            let resolvedNick = candidate.route.peerNickname.isEmpty
                ? (existing?.peerNickname ?? "")
                : candidate.route.peerNickname
            let next = Route(
                peerNoisePublicKey: key,
                nostrPubkeyHex: hex,
                peerNickname: resolvedNick,
                updatedAt: candidate.route.updatedAt
            )
            if let previousHex = existing?.nostrPubkeyHex, previousHex != hex {
                ownerByPubkey.removeValue(forKey: previousHex)
            }
            if existing?.nostrPubkeyHex != next.nostrPubkeyHex || existing?.peerNickname != next.peerNickname {
                if stagedUpserts[key] != nil {
                    needsPersistAfterLoad = true
                }
            }
            merged[key] = next
            ownerByPubkey[hex] = key
        }

        trimOverflowRoutes(&merged)
        if routes != merged {
            routes = merged
        }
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
        if isInitialLoadPending {
            lifecycleGeneration &+= 1
            isInitialLoadPending = false
            retryAfterLoad = false
        }
        defer {
            finishLoad()
            if !isInitialLoadPending {
                finishRouteWaiters(ready: hasCompleteRouteState)
            }
        }
        switch sealedStore.readAndOpenJSON([Route].self, keychain: keychain) {
        case .loaded(let decoded, let key):
            cachedKey = key
            loadUnavailable = false
            hasUnloadedDiskData = false
            mergeStoredRoutes(decoded)
        case .empty:
            loadUnavailable = false
            hasUnloadedDiskData = false
            mergeStoredRoutes([])
        case .corrupt:
            loadUnavailable = false
            hasUnloadedDiskData = false
            fileStore.removeIgnoringErrors()
            mergeStoredRoutes([])
        case .unavailable:
            loadUnavailable = true
            hasUnloadedDiskData = true
        }
    }

    private func loadFromDiskAsync() {
        let generation = lifecycleGeneration
        isInitialLoadPending = true
        let keychainRef = keychain
        let store = fileStore
        let sealed = sealedStore
        readRoutesAsync { [weak self] result in
            let outcome = sealed.openAsyncReadResult(result, as: [Route].self, keychain: keychainRef)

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
                    self.hasUnloadedDiskData = false
                    self.mergeStoredRoutes(decoded)
                case .empty:
                    self.loadUnavailable = false
                    self.hasUnloadedDiskData = false
                    self.mergeStoredRoutes([])
                case .corrupt:
                    self.loadUnavailable = false
                    self.hasUnloadedDiskData = false
                    self.mergeStoredRoutes([])
                    if self.routes.isEmpty {
                        store.removeOffMain()
                    }
                case .unavailable:
                    self.loadUnavailable = true
                    self.hasUnloadedDiskData = true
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
        let sealed = sealedStore
        AppSupportFileStore.performOffMain {
            do {
                let payload = try sealed.sealJSON(snapshot, using: key)
                try store.writeRaw(payload)
            } catch {
                SecureLogger.error("Failed to persist Nostr peer routes: \(error)", category: .nostr)
            }
        }
    }
}
