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
    private var protectedDataChanges: AnyCancellable?
    private var retryAfterLoad = false
    private var cachedKey: SymmetricKey?
    private var loadUnavailable = false
    private var isInitialLoadPending = false
    private var needsPersistAfterLoad = false
    private var removedFingerprintsDuringLoad: Set<String> = []
    private var lifecycleGeneration: UInt64 = 0

    var isInitialLoadSettled: Bool {
        !isInitialLoadPending
    }

    init(
        keychain: KeychainManagerProtocol,
        notificationCenter: NotificationCenter = .default,
        persistsToDisk: Bool = true,
        fileURL: URL? = nil,
        loadSynchronously: Bool = TestEnvironment.isRunningTests
    ) {
        self.keychain = keychain
        self.fileStore = AppSupportFileStore(
            persistsToDisk: persistsToDisk,
            fileURL: fileURL,
            subdirectory: "nostr",
            fileName: "peer_routes.sealed",
            protection: .untilFirstUserAuthentication
        )
        if persistsToDisk {
            protectedDataChanges = notificationCenter
                .publisher(for: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.retryUnavailableLoad() }
            if loadSynchronously {
                loadFromDisk()
            } else {
                loadFromDiskAsync()
            }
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
        if loadUnavailable && !isInitialLoadPending {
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

    func wipe() {
        lifecycleGeneration &+= 1
        retryAfterLoad = false
        isInitialLoadPending = false
        needsPersistAfterLoad = false
        removedFingerprintsDuringLoad.removeAll()
        loadUnavailable = false
        routes.removeAll()
        cachedKey = nil
        _ = keychain.deleteIdentityKey(forKey: Self.encryptionKeychainKey)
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
        defer { finishLoad() }
        AppSupportFileStore.drainPendingWrites()
        guard let fileURL = fileStore.fileURL,
              FileManager.default.fileExists(atPath: fileURL.path) else {
            loadUnavailable = false
            return
        }
        let sealedData: Data
        do {
            sealedData = try Data(contentsOf: fileURL)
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
            }
        }
    }

    private func persist() {
        guard fileStore.fileURL != nil else { return }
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
