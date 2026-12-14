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
import Security

@MainActor
final class NostrPeerRouteStore: ObservableObject {
    struct Route: Codable, Equatable {
        let peerNoisePublicKey: Data
        let nostrPubkeyHex: String
        var peerNickname: String
        let updatedAt: Date
    }

    private nonisolated static let encryptionKeychainKey = "nostrPeerRoutesEncryptionKey"
    private static let maxRoutes = 256

    @Published private(set) var routes: [Data: Route] = [:] {
        didSet { rebuildReverseIndex() }
    }

    private var noiseKeyByNostrHex: [String: Data] = [:]
    private var routeByFingerprint: [String: Route] = [:]
    private var routeByShortPeerID: [PeerID: Route] = [:]
    private let keychain: KeychainManagerProtocol
    private let fileStore: AppSupportFileStore
    private let defaults: UserDefaults
    private let notificationCenter: NotificationCenter
    private nonisolated(unsafe) var privacyModeObserver: NSObjectProtocol?
    private nonisolated(unsafe) var protectedDataObserver: NSObjectProtocol?
    /// True when a RAM-only key scrub failed while protected data was locked.
    private var keyScrubPending = false
    private var lastPersistenceEnabled: Bool
    private var cachedKey: SymmetricKey?
    private var loadUnavailable = false
    private var isInitialLoadPending = false
    private var needsPersistAfterLoad = false
    private var removedFingerprintsDuringLoad: Set<String> = []
    private var lifecycleGeneration: UInt64 = 0

    var isInitialLoadSettled: Bool {
        !isInitialLoadPending
    }

    private var shouldPersistToDisk: Bool {
        fileStore.fileURL != nil && PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults)
    }

    init(
        keychain: KeychainManagerProtocol,
        persistsToDisk: Bool = true,
        fileURL: URL? = nil,
        defaults: UserDefaults = .standard,
        notificationCenter: NotificationCenter = .default,
        loadSynchronously: Bool = TestEnvironment.isRunningTests
    ) {
        self.keychain = keychain
        self.defaults = defaults
        self.notificationCenter = notificationCenter
        self.lastPersistenceEnabled = PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults)
        self.fileStore = AppSupportFileStore(
            persistsToDisk: persistsToDisk,
            fileURL: fileURL,
            subdirectory: "nostr",
            fileName: "peer_routes.sealed",
            protection: .untilFirstUserAuthentication
        )
        if persistsToDisk {
            privacyModeObserver = observeOnMain(PrivacyModeSettings.didChangeNotification) { store in
                store.handlePrivacyModeChanged()
            }
            protectedDataObserver = observeOnMain(EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification) { store in
                store.retryKeyScrubIfPending()
            }
            if !PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults) {
                clearPersistedStorage(synchronous: false)
            } else if loadSynchronously {
                loadFromDisk()
            } else {
                loadFromDiskAsync()
            }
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

    func noisePublicKey(forNostrPubkey nostrPubkey: String) -> Data? {
        guard let hex = FavoritesPersistenceService.nostrPubkeyHex(from: nostrPubkey) else { return nil }
        return noiseKeyByNostrHex[hex]
    }

    func nickname(forNoiseKey noiseKey: Data) -> String? {
        routes[noiseKey]?.peerNickname
    }

    @discardableResult
    func upsert(
        noisePublicKey: Data,
        nostrPubkey: String,
        nickname: String,
        now: Date = Date()
    ) -> Bool {
        guard noisePublicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength,
              let hex = FavoritesPersistenceService.nostrPubkeyHex(from: nostrPubkey) else {
            return false
        }
        if loadUnavailable && shouldPersistToDisk {
            loadFromDisk()
        }
        // Prevent hijacking a Nostr pubkey already bound to another Noise key.
        if let existingOwner = noiseKeyByNostrHex[hex], existingOwner != noisePublicKey {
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
        if isInitialLoadPending {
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

    /// Removes sealed disk routes and the keychain encryption key while
    /// preserving live in-memory routes for the active session.
    func clearPersistedStorage(synchronous: Bool = true) {
        guard fileStore.fileURL != nil else { return }
        lifecycleGeneration &+= 1
        isInitialLoadPending = false
        needsPersistAfterLoad = false
        removedFingerprintsDuringLoad.removeAll()
        loadUnavailable = false
        lastPersistenceEnabled = false
        cachedKey = nil
        scrubDurableKey()
        if synchronous {
            fileStore.removeIgnoringErrors()
        } else {
            fileStore.removeOffMain()
        }
    }

    func wipe() {
        lifecycleGeneration &+= 1
        isInitialLoadPending = false
        needsPersistAfterLoad = false
        removedFingerprintsDuringLoad.removeAll()
        loadUnavailable = false
        routes.removeAll()
        cachedKey = nil
        scrubDurableKey()
        fileStore.removeIgnoringErrors()
    }

    private func rebuildReverseIndex() {
        var index: [String: Data] = [:]
        var byFingerprint: [String: Route] = [:]
        var byShortPeerID: [PeerID: Route] = [:]
        index.reserveCapacity(routes.count)
        byFingerprint.reserveCapacity(routes.count)
        byShortPeerID.reserveCapacity(routes.count)
        for (noiseKey, route) in routes {
            index[route.nostrPubkeyHex] = noiseKey
            let fingerprint = noiseKey.sha256Fingerprint()
            byFingerprint[fingerprint] = route
            byShortPeerID[PeerID(str: String(fingerprint.prefix(16)))] = route
        }
        noiseKeyByNostrHex = index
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

    private func observeOnMain(
        _ name: Notification.Name,
        handler: @escaping @MainActor @Sendable (NostrPeerRouteStore) -> Void
    ) -> NSObjectProtocol {
        notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    handler(self)
                }
            } else {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    handler(self)
                }
            }
        }
    }

    private func handlePrivacyModeChanged() {
        let persistenceEnabled = PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults)
        guard persistenceEnabled != lastPersistenceEnabled else {
            if !persistenceEnabled {
                retryKeyScrubIfPending()
            }
            return
        }
        lastPersistenceEnabled = persistenceEnabled
        if !persistenceEnabled {
            clearPersistedStorage(synchronous: false)
        } else {
            keyScrubPending = false
            if !routes.isEmpty {
                persist()
            }
        }
    }

    private func scrubDurableKey() {
        keyScrubPending = !keychain.deleteIdentityKey(forKey: Self.encryptionKeychainKey)
    }

    private func retryKeyScrubIfPending() {
        guard keyScrubPending,
              fileStore.fileURL != nil,
              !PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults) else { return }
        scrubDurableKey()
    }

    private func loadFromDisk() {
        AppSupportFileStore.drainPendingWrites()
        guard shouldPersistToDisk else {
            loadUnavailable = false
            return
        }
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
                var loaded = routes
                for route in decoded where route.peerNoisePublicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
                    if loaded[route.peerNoisePublicKey] == nil {
                        loaded[route.peerNoisePublicKey] = route
                    }
                }
                routes = loaded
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
        guard shouldPersistToDisk else {
            isInitialLoadPending = false
            loadUnavailable = false
            fileStore.removeOffMain()
            return
        }
        let generation = lifecycleGeneration
        isInitialLoadPending = true
        let keychainRef = keychain
        let store = fileStore
        fileStore.readRawAsync { [weak self] result in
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
                self.isInitialLoadPending = false
                guard self.shouldPersistToDisk else {
                    self.lastPersistenceEnabled = false
                    self.clearPersistedStorage(synchronous: false)
                    return
                }
                let removedFingerprints = self.removedFingerprintsDuringLoad
                self.removedFingerprintsDuringLoad.removeAll()
                let shouldFlush = self.needsPersistAfterLoad
                self.needsPersistAfterLoad = false
                switch outcome {
                case .loaded(let decoded, let key):
                    self.cachedKey = key
                    self.loadUnavailable = false
                    var loaded = self.routes
                    for route in decoded where route.peerNoisePublicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
                        if !removedFingerprints.isEmpty,
                           removedFingerprints.contains(route.peerNoisePublicKey.sha256Fingerprint()) {
                            continue
                        }
                        if loaded[route.peerNoisePublicKey] == nil {
                            loaded[route.peerNoisePublicKey] = route
                        }
                    }
                    self.routes = loaded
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
                if shouldFlush && !self.loadUnavailable {
                    self.persist()
                }
            }
        }
    }

    private func persist() {
        guard fileStore.fileURL != nil else { return }
        retryKeyScrubIfPending()
        guard shouldPersistToDisk else {
            if lastPersistenceEnabled {
                lastPersistenceEnabled = false
                clearPersistedStorage(synchronous: false)
            } else {
                fileStore.removeOffMain()
            }
            return
        }
        lastPersistenceEnabled = true
        guard !loadUnavailable else { return }
        if isInitialLoadPending {
            needsPersistAfterLoad = true
            return
        }
        if routes.isEmpty {
            fileStore.removeOffMain()
            return
        }
        guard let key = loadOrCreateEncryptionKey() else { return }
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
