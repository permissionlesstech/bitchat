//
// DeviceLinkingService.swift
// bitchat
//
// Mac ↔ iPhone linked identity & multi-device sync:
// - Primary device generates a short-lived (5 min) 120-bit pairing code + `bitchat://link?...`
//   QR/code carrying the identity bundle sealed with HKDF-SHA256(secret || salt || expiry).
// - Secondary device (Mac or iPhone) scans/pastes the link code + enters the
//   pairing code shown on the primary device to atomically adopt the exact same
//   Noise X25519, Ed25519, and Nostr secp256k1 identity + contacts + groups.
// - Tracks linked devices in Keychain (`identity_linkedDevicesV1`, wiped on panic)
//   and activates NIP-17 multi-device self-copies so outbound Nostr DMs stay in sync.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Combine
import CryptoKit
import Foundation
import Security

struct LinkedDeviceRecord: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let platform: String // "iOS" or "macOS"
    let linkedAt: Date
}

struct PendingLinkOffer: Equatable, Identifiable, Sendable {
    let id: String
    let expectedDeviceName: String
    let expectedPlatform: String
    let createdAt: Date
    let expiresAt: Date
}

struct DeviceLinkOffer: Equatable, Sendable {
    let id: String
    let pin: String
    let codeURL: URL

    init(id: String = UUID().uuidString, pin: String, codeURL: URL) {
        self.id = id
        self.pin = pin
        self.codeURL = codeURL
    }
}

enum DeviceLinkError: Error, Equatable, LocalizedError {
    case invalidCode
    case payloadTooLarge
    case expired
    case wrongPin
    case identityUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidCode:
            return "That doesn't look like a valid bitchat device link code."
        case .payloadTooLarge:
            return "This identity backup exceeds the maximum size supported by device link codes."
        case .expired:
            return "This link code has expired. Generate a fresh code on your other device."
        case .wrongPin:
            return "Incorrect pairing code."
        case .identityUnavailable:
            return "Local identity is not ready for device linking."
        }
    }
}

@MainActor
final class DeviceLinkingService: ObservableObject {
    static let shared = DeviceLinkingService()
    nonisolated static let didChangeNotification = Notification.Name("bitchat.deviceLinkingDidChange")

    static let linkScheme = "bitchat"
    static let linkHost = "link"
    static let offerLifetimeSeconds: TimeInterval = 5 * 60
    /// Shared upper bound enforced on both offer generation and link decoding so
    /// established identities with many contacts/groups round-trip reliably while
    /// untrusted paste/QR inputs remain bounded before URL/Base64URL decoding.
    static let maxLinkCodeUTF8Bytes = 512 * 1024
    static let linkedDevicesKey = "linkedDevicesV1"
    /// Set when the user removes a linked device, so a later self-copy from a device
    /// that still holds the keys does not silently link it again.
    static let implicitRelinkBlockedKey = "linkedDevicesImplicitRelinkBlockedV1"

    @Published private(set) var linkedDevices: [LinkedDeviceRecord] = []
    @Published private(set) var pendingOffers: [PendingLinkOffer] = []
    /// The unlink block for this process, so it holds even when the Keychain
    /// write of `implicitRelinkBlockedKey` fails.
    private var implicitRelinkBlockedInProcess = false

    /// True only when at least one secondary/primary device has completed pairing
    /// (pending offers never activate permanent NIP-17 self-copy fanout).
    var hasLinkedDevices: Bool {
        !linkedDevices.isEmpty
    }

    var hasPendingLinkOffer: Bool {
        let current = now()
        return pendingOffers.contains { $0.expiresAt >= current }
    }

    private let keychain: KeychainManagerProtocol
    private let now: () -> Date
    private let notificationCenter: NotificationCenter

    init(
        keychain: KeychainManagerProtocol = KeychainManager.makeDefault(),
        now: @escaping () -> Date = Date.init,
        notificationCenter: NotificationCenter = .default
    ) {
        self.keychain = keychain
        self.now = now
        self.notificationCenter = notificationCenter
        loadLinkedDevices()
    }

    // MARK: - Primary Device: Create Short-Lived Link Offer

    func createLinkOffer(
        payload: IdentityBackupPayload,
        sourceDeviceName: String,
        sourcePlatform providedPlatform: String? = nil
    ) throws -> DeviceLinkOffer {
        let sourcePlatform = providedPlatform ?? Self.currentPlatformName
        try IdentityRecoveryKit.validateKeyMaterial(payload)

        // Ensure one-time prekey state (`prekeysV1`) travels with the pairing
        // offer so both linked devices hold the exact same prekey privates and
        // never clobber each other's gossiped PrekeyBundles on peers.
        let resolvedPrekeys = payload.prekeysV1
            ?? LocalPrekeyStore(keychain: keychain, now: now).exportSerialized(mintIfNeeded: true)
        let sourceNostrHex = (try? NostrIdentity(privateKeyData: payload.nostrPrivateKey))?.publicKeyHex
        let sourceNoiseFingerprint = (try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: payload.noiseStaticPrivateKey))?
            .publicKey.rawRepresentation.sha256Fingerprint()
        let resolvedControlCausal = payload.favoriteControlCausalV1
            ?? FavoriteControlID.live.exportCausalSnapshot(
                keychain: keychain,
                senderNostrPubkeyHex: sourceNostrHex,
                senderNoiseFingerprint: sourceNoiseFingerprint
            )
        let syncedPayload = IdentityBackupPayload(
            version: payload.version,
            createdAt: payload.createdAt,
            nickname: payload.nickname,
            noiseStaticPrivateKey: payload.noiseStaticPrivateKey,
            ed25519SigningPrivateKey: payload.ed25519SigningPrivateKey,
            nostrPrivateKey: payload.nostrPrivateKey,
            nostrDeviceSeed: payload.nostrDeviceSeed,
            favorites: payload.favorites,
            groups: payload.groups,
            prekeysV1: resolvedPrekeys,
            favoriteControlCausalV1: resolvedControlCausal
        )

        // Generate a high-entropy (120-bit) pairing secret + 16-byte random salt
        // so captured link URLs cannot be brute-forced offline.
        let pin = try Self.generatePairingSecret()
        var salt = Data(count: 16)
        guard salt.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }) == errSecSuccess else {
            throw DeviceLinkError.identityUnavailable
        }

        let sessionID = UUID().uuidString
        let currentDate = now()
        let expiresAt = currentDate.addingTimeInterval(Self.offerLifetimeSeconds)
        let expiresEpoch = Int64(expiresAt.timeIntervalSince1970)

        struct LinkEnvelope: Codable {
            let sourceDeviceID: String
            let sourceDeviceName: String
            let sourcePlatform: String
            let expiresAtEpoch: Int64
            let payload: IdentityBackupPayload
            let prekeysV1: Data?
        }

        let envelope = LinkEnvelope(
            sourceDeviceID: sessionID,
            sourceDeviceName: sourceDeviceName,
            sourcePlatform: sourcePlatform,
            expiresAtEpoch: expiresEpoch,
            payload: syncedPayload,
            prekeysV1: resolvedPrekeys
        )
        var plaintext = try JSONEncoder().encode(envelope)
        defer { Self.wipe(&plaintext) }
        let normalizedSecret = Self.normalizePairingSecret(pin)
        let key = Self.deriveLinkKey(secret: normalizedSecret, salt: salt, expiresAtEpoch: expiresEpoch)
        let aad = Self.linkAAD(salt: salt, expiresAtEpoch: expiresEpoch)
        let sealed = try ChaChaPoly.seal(plaintext, using: key, authenticating: aad)

        var components = URLComponents()
        components.scheme = Self.linkScheme
        components.host = Self.linkHost
        components.queryItems = [
            URLQueryItem(name: "v", value: "2"),
            URLQueryItem(name: "e", value: String(expiresEpoch)),
            URLQueryItem(name: "s", value: Base64URLCoding.encode(salt)),
            URLQueryItem(name: "d", value: Base64URLCoding.encode(sealed.combined))
        ]
        guard let url = components.url else {
            throw DeviceLinkError.identityUnavailable
        }
        guard url.absoluteString.utf8.count <= Self.maxLinkCodeUTF8Bytes else {
            throw DeviceLinkError.payloadTooLarge
        }

        // Track the offer as pending in memory only; never persist a phantom
        // `LinkedDeviceRecord` to Keychain before a secondary device pairs.
        pruneExpiredPendingOffers(at: currentDate)
        pendingOffers.append(PendingLinkOffer(
            id: sessionID,
            expectedDeviceName: sourcePlatform == "iOS" ? "Linked Mac / Device" : "Linked iPhone / Device",
            expectedPlatform: sourcePlatform == "iOS" ? "macOS" : "iOS",
            createdAt: currentDate,
            expiresAt: expiresAt
        ))

        return DeviceLinkOffer(
            id: sessionID,
            pin: pin,
            codeURL: url
        )
    }

    // MARK: - Secondary Device: Open & Adopt Identity

    func openLinkCode(
        _ rawCode: String,
        pin rawPin: String
    ) throws -> (payload: IdentityBackupPayload, sourceDevice: LinkedDeviceRecord) {
        // Reject oversized QR/URI strings before trimming, URL parsing, or Base64URL allocation.
        guard rawCode.utf8.count <= Self.maxLinkCodeUTF8Bytes else {
            throw DeviceLinkError.invalidCode
        }
        let trimmed = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              url.scheme?.lowercased() == Self.linkScheme,
              url.host?.lowercased() == Self.linkHost,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems else {
            throw DeviceLinkError.invalidCode
        }

        let map = Dictionary(items.compactMap { item -> (String, String)? in
            guard let v = item.value else { return nil }
            return (item.name, v)
        }, uniquingKeysWith: { first, _ in first })

        guard map["v"] == "2",
              let expStr = map["e"], let expiresEpoch = Int64(expStr),
              let sRaw = map["s"], let salt = Base64URLCoding.decode(sRaw), salt.count == 16,
              let dRaw = map["d"], let combined = Base64URLCoding.decode(dRaw) else {
            throw DeviceLinkError.invalidCode
        }

        let currentEpoch = Int64(now().timeIntervalSince1970)
        guard currentEpoch <= expiresEpoch else {
            throw DeviceLinkError.expired
        }

        let normalizedSecret = Self.normalizePairingSecret(rawPin)
        guard normalizedSecret.count == Self.pairingSecretCharacterCount else {
            throw DeviceLinkError.wrongPin
        }
        let key = Self.deriveLinkKey(secret: normalizedSecret, salt: salt, expiresAtEpoch: expiresEpoch)
        let aad = Self.linkAAD(salt: salt, expiresAtEpoch: expiresEpoch)

        struct LinkEnvelope: Codable {
            let sourceDeviceID: String
            let sourceDeviceName: String
            let sourcePlatform: String
            let expiresAtEpoch: Int64
            let payload: IdentityBackupPayload
            let prekeysV1: Data?
        }

        var plaintext: Data
        do {
            let box = try ChaChaPoly.SealedBox(combined: combined)
            plaintext = try ChaChaPoly.open(box, using: key, authenticating: aad)
        } catch {
            throw DeviceLinkError.wrongPin
        }
        defer { Self.wipe(&plaintext) }

        guard let envelope = try? JSONDecoder().decode(LinkEnvelope.self, from: plaintext),
              envelope.expiresAtEpoch == expiresEpoch else {
            throw DeviceLinkError.invalidCode
        }

        let resolvedPrekeys = envelope.payload.prekeysV1 ?? envelope.prekeysV1
        let resolvedPayload = IdentityBackupPayload(
            version: envelope.payload.version,
            createdAt: envelope.payload.createdAt,
            nickname: envelope.payload.nickname,
            noiseStaticPrivateKey: envelope.payload.noiseStaticPrivateKey,
            ed25519SigningPrivateKey: envelope.payload.ed25519SigningPrivateKey,
            nostrPrivateKey: envelope.payload.nostrPrivateKey,
            nostrDeviceSeed: envelope.payload.nostrDeviceSeed,
            favorites: envelope.payload.favorites,
            groups: envelope.payload.groups,
            prekeysV1: resolvedPrekeys,
            favoriteControlCausalV1: envelope.payload.favoriteControlCausalV1
        )
        try IdentityRecoveryKit.validateKeyMaterial(resolvedPayload)

        let sourceRecord = LinkedDeviceRecord(
            id: envelope.sourceDeviceID,
            name: envelope.sourceDeviceName,
            platform: envelope.sourcePlatform,
            linkedAt: now()
        )
        return (resolvedPayload, sourceRecord)
    }

    func addLinkedDevice(_ record: LinkedDeviceRecord) {
        pendingOffers.removeAll { $0.id == record.id }
        if !linkedDevices.contains(where: { $0.id == record.id }) {
            linkedDevices.append(record)
            persistLinkedDevices()
            notificationCenter.post(name: Self.didChangeNotification, object: self)
        }
    }

    /// Promotes a pending link offer to a confirmed `LinkedDeviceRecord` once
    /// pairing completes (or records a confirmed linked sibling).
    @discardableResult
    func confirmLinkOffer(
        id: String,
        deviceName: String? = nil,
        platform: String? = nil
    ) -> Bool {
        let currentDate = now()
        pruneExpiredPendingOffers(at: currentDate)
        if let index = pendingOffers.firstIndex(where: { $0.id == id }) {
            // A deliberate pairing lifts the block set by an earlier unlink.
            clearImplicitRelinkBlock()
            let pending = pendingOffers.remove(at: index)
            addLinkedDevice(LinkedDeviceRecord(
                id: pending.id,
                name: deviceName ?? pending.expectedDeviceName,
                platform: platform ?? pending.expectedPlatform,
                linkedAt: currentDate
            ))
            return true
        }
        guard let deviceName, let platform else {
            return linkedDevices.contains(where: { $0.id == id })
        }
        clearImplicitRelinkBlock()
        addLinkedDevice(LinkedDeviceRecord(
            id: id,
            name: deviceName,
            platform: platform,
            linkedAt: currentDate
        ))
        return true
    }

    /// Promotes the oldest unexpired pending link offer to a confirmed record.
    @discardableResult
    func confirmOldestPendingOffer() -> Bool {
        let currentDate = now()
        pruneExpiredPendingOffers(at: currentDate)
        guard let oldest = pendingOffers.min(by: { $0.createdAt < $1.createdAt }) else {
            return false
        }
        return confirmLinkOffer(id: oldest.id)
    }

    /// Automatically confirms the oldest pending link offer (if unexpired) or
    /// records an implicit linked sibling when a cryptographically verified
    /// NIP-17 self-copy arrives from another device holding our identity key.
    @discardableResult
    func recordImplicitLinkedDeviceIfNeeded() -> Bool {
        let currentDate = now()
        pruneExpiredPendingOffers(at: currentDate)
        // Fast path: when no pending link offer awaits confirmation and at least
        // one linked device is already recorded, a self-copy is a no-op — avoid
        // synchronous Keychain IPC on every inbound NIP-17 self-copy.
        guard !pendingOffers.isEmpty || linkedDevices.isEmpty else {
            return false
        }
        // After an unlink, a self-copy can come from the removed device, which
        // still holds the keys. It must not confirm a pending offer or link a
        // device; the user confirms a new link in the linking sheet.
        guard !isImplicitRelinkBlocked else { return false }
        if let oldest = pendingOffers.min(by: { $0.createdAt < $1.createdAt }) {
            return confirmLinkOffer(id: oldest.id)
        }
        let siblingPlatform = Self.currentPlatformName == "macOS" ? "iOS" : "macOS"
        let siblingName = siblingPlatform == "macOS" ? "Linked Mac / Device" : "Linked iPhone / Device"
        addLinkedDevice(LinkedDeviceRecord(
            id: "implicit-sibling-v1",
            name: siblingName,
            platform: siblingPlatform,
            linkedAt: currentDate
        ))
        return true
    }

    func removeLinkedDevice(id: String) {
        let hadPending = pendingOffers.contains { $0.id == id }
        let hadLinked = linkedDevices.contains { $0.id == id }
        pendingOffers.removeAll { $0.id == id }
        linkedDevices.removeAll { $0.id == id }
        if hadLinked {
            persistLinkedDevices()
            implicitRelinkBlockedInProcess = true
            _ = keychain.saveIdentityKey(Data([1]), forKey: Self.implicitRelinkBlockedKey)
        }
        if hadLinked || hadPending {
            notificationCenter.post(name: Self.didChangeNotification, object: self)
        }
    }

    func resetForPanic() {
        let hadState = !pendingOffers.isEmpty || !linkedDevices.isEmpty
        pendingOffers.removeAll(keepingCapacity: false)
        linkedDevices.removeAll(keepingCapacity: false)
        _ = keychain.deleteIdentityKey(forKey: Self.linkedDevicesKey)
        clearImplicitRelinkBlock()
        if hadState {
            notificationCenter.post(name: Self.didChangeNotification, object: self)
        }
    }

    /// Cached non-transient Keychain state for `implicitRelinkBlockedKey`.
    /// Transient Keychain failures (locked device, access denied) are never cached
    /// and fail closed as blocked.
    private var implicitRelinkBlockedCached: Bool?

    /// True after the user removed a linked device and has not confirmed a new
    /// link since. A Keychain read that fails (for example on a locked device)
    /// also counts as blocked.
    private var isImplicitRelinkBlocked: Bool {
        if implicitRelinkBlockedInProcess { return true }
        if let cached = implicitRelinkBlockedCached { return cached }
        switch keychain.getIdentityKeyWithResult(forKey: Self.implicitRelinkBlockedKey) {
        case .itemNotFound:
            implicitRelinkBlockedCached = false
            return false
        case .success:
            implicitRelinkBlockedCached = true
            return true
        case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
            return true
        }
    }

    private func clearImplicitRelinkBlock() {
        implicitRelinkBlockedInProcess = false
        implicitRelinkBlockedCached = false
        _ = keychain.deleteIdentityKey(forKey: Self.implicitRelinkBlockedKey)
    }

    private func pruneExpiredPendingOffers(at currentDate: Date) {
        pendingOffers.removeAll { $0.expiresAt < currentDate }
    }

    // MARK: - Helpers

    static var currentPlatformName: String {
        #if os(macOS)
        return "macOS"
        #else
        return "iOS"
        #endif
    }

    static var defaultDeviceName: String {
        #if os(macOS)
        return Host.current().localizedName ?? "Mac"
        #else
        return "iPhone"
        #endif
    }

    /// Crockford Base32 alphabet (32 unambiguous symbols = 5 bits/char).
    private static let crockfordAlphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    /// 24 Crockford Base32 characters = 120 bits of cryptographic entropy.
    static let pairingSecretCharacterCount = 24

    private static func wipe(_ data: inout Data) {
        data.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress, raw.count > 0 {
                _ = memset_s(base, raw.count, 0, raw.count)
            }
        }
        data = Data()
    }

    private static func generatePairingSecret() throws -> String {
        var bytes = [UInt8](repeating: 0, count: pairingSecretCharacterCount)
        defer {
            bytes.withUnsafeMutableBytes { raw in
                if let base = raw.baseAddress, raw.count > 0 {
                    _ = memset_s(base, raw.count, 0, raw.count)
                }
            }
        }
        let status = bytes.withUnsafeMutableBytes { ptr in
            SecRandomCopyBytes(kSecRandomDefault, ptr.count, ptr.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw DeviceLinkError.identityUnavailable
        }
        var chars: [Character] = []
        chars.reserveCapacity(pairingSecretCharacterCount + 5)
        for (idx, byte) in bytes.enumerated() {
            if idx > 0 && idx % 4 == 0 {
                chars.append("-")
            }
            chars.append(crockfordAlphabet[Int(byte & 0x1F)])
        }
        return String(chars)
    }

    static func normalizePairingSecret(_ raw: String) -> String {
        raw.uppercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func deriveLinkKey(secret: String, salt: Data, expiresAtEpoch: Int64) -> SymmetricKey {
        var info = Data("bitchat-device-link-v2:".utf8)
        info.append(Data(String(expiresAtEpoch).utf8))
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(secret.utf8)),
            salt: salt,
            info: info,
            outputByteCount: 32
        )
    }

    private static func linkAAD(salt: Data, expiresAtEpoch: Int64) -> Data {
        var aad = Data("bitchat-device-link-v2".utf8)
        aad.append(salt)
        var expBE = expiresAtEpoch.bigEndian
        withUnsafeBytes(of: &expBE) { aad.append(contentsOf: $0) }
        return aad
    }

    private func loadLinkedDevices() {
        guard let data = keychain.getIdentityKey(forKey: Self.linkedDevicesKey),
              let decoded = try? JSONDecoder().decode([LinkedDeviceRecord].self, from: data) else {
            return
        }
        linkedDevices = decoded
    }

    private func persistLinkedDevices() {
        guard let data = try? JSONEncoder().encode(linkedDevices) else { return }
        _ = keychain.saveIdentityKey(data, forKey: Self.linkedDevicesKey)
    }
}
