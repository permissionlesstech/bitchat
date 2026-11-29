//
// DeviceLinkingService.swift
// bitchat
//
// Mac ↔ iPhone linked identity & multi-device sync:
// - Primary device generates a short-lived (5 min) 6-digit PIN + `bitchat://link?...`
//   QR/code carrying the identity bundle sealed with HKDF-SHA256(pin || nonce).
// - Secondary device (Mac or iPhone) scans/pastes the link code + enters the
//   6-digit PIN shown on the primary device to atomically adopt the exact same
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

struct DeviceLinkOffer: Equatable, Sendable {
    let sessionID: String
    let pin: String
    let codeURL: URL
    let expiresAt: Date
}

enum DeviceLinkError: Error, Equatable, LocalizedError {
    case invalidCode
    case expired
    case wrongPin
    case identityUnavailable

    var errorDescription: String? {
        switch self {
        case .invalidCode:
            return "That doesn't look like a valid bitchat device link code."
        case .expired:
            return "This link code has expired. Generate a fresh code on your other device."
        case .wrongPin:
            return "Incorrect 6-digit pairing PIN."
        case .identityUnavailable:
            return "Local identity is not ready for device linking."
        }
    }
}

@MainActor
final class DeviceLinkingService: ObservableObject {
    static let shared = DeviceLinkingService()

    static let linkScheme = "bitchat"
    static let linkHost = "link"
    static let offerLifetimeSeconds: TimeInterval = 5 * 60
    private static let linkedDevicesKey = "linkedDevicesV1"

    @Published private(set) var linkedDevices: [LinkedDeviceRecord] = []

    var hasLinkedDevices: Bool {
        !linkedDevices.isEmpty
    }

    private let keychain: KeychainManagerProtocol
    private let now: () -> Date

    init(
        keychain: KeychainManagerProtocol = KeychainManager.makeDefault(),
        now: @escaping () -> Date = Date.init
    ) {
        self.keychain = keychain
        self.now = now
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

        // Generate 6-digit pairing PIN + 16-byte random salt
        let pin = try Self.generateSixDigitPIN()
        var salt = Data(count: 16)
        guard salt.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }) == errSecSuccess else {
            throw DeviceLinkError.identityUnavailable
        }

        let sessionID = UUID().uuidString
        let expiresAt = now().addingTimeInterval(Self.offerLifetimeSeconds)
        let expiresEpoch = Int64(expiresAt.timeIntervalSince1970)

        struct LinkEnvelope: Codable {
            let sourceDeviceID: String
            let sourceDeviceName: String
            let sourcePlatform: String
            let expiresAtEpoch: Int64
            let payload: IdentityBackupPayload
        }

        let envelope = LinkEnvelope(
            sourceDeviceID: sessionID,
            sourceDeviceName: sourceDeviceName,
            sourcePlatform: sourcePlatform,
            expiresAtEpoch: expiresEpoch,
            payload: payload
        )
        let plaintext = try JSONEncoder().encode(envelope)
        let key = Self.deriveLinkKey(pin: pin, salt: salt, expiresAtEpoch: expiresEpoch)
        let aad = Self.linkAAD(salt: salt, expiresAtEpoch: expiresEpoch)
        let sealed = try ChaChaPoly.seal(plaintext, using: key, authenticating: aad)

        var components = URLComponents()
        components.scheme = Self.linkScheme
        components.host = Self.linkHost
        components.queryItems = [
            URLQueryItem(name: "v", value: "1"),
            URLQueryItem(name: "e", value: String(expiresEpoch)),
            URLQueryItem(name: "s", value: Base64URLCoding.encode(salt)),
            URLQueryItem(name: "d", value: Base64URLCoding.encode(sealed.combined))
        ]
        guard let url = components.url else {
            throw DeviceLinkError.identityUnavailable
        }

        // Record that this primary device has linked another device (so NIP-17 self-copies activate).
        addLinkedDevice(LinkedDeviceRecord(
            id: sessionID,
            name: sourcePlatform == "iOS" ? "Linked Mac / Device" : "Linked iPhone / Device",
            platform: sourcePlatform == "iOS" ? "macOS" : "iOS",
            linkedAt: now()
        ))

        return DeviceLinkOffer(
            sessionID: sessionID,
            pin: pin,
            codeURL: url,
            expiresAt: expiresAt
        )
    }

    // MARK: - Secondary Device: Open & Adopt Identity

    func openLinkCode(
        _ rawCode: String,
        pin rawPin: String
    ) throws -> (payload: IdentityBackupPayload, sourceDevice: LinkedDeviceRecord) {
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

        guard map["v"] == "1",
              let expStr = map["e"], let expiresEpoch = Int64(expStr),
              let sRaw = map["s"], let salt = Base64URLCoding.decode(sRaw), salt.count == 16,
              let dRaw = map["d"], let combined = Base64URLCoding.decode(dRaw) else {
            throw DeviceLinkError.invalidCode
        }

        let currentEpoch = Int64(now().timeIntervalSince1970)
        guard currentEpoch <= expiresEpoch else {
            throw DeviceLinkError.expired
        }

        let pin = rawPin.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = Self.deriveLinkKey(pin: pin, salt: salt, expiresAtEpoch: expiresEpoch)
        let aad = Self.linkAAD(salt: salt, expiresAtEpoch: expiresEpoch)

        struct LinkEnvelope: Codable {
            let sourceDeviceID: String
            let sourceDeviceName: String
            let sourcePlatform: String
            let expiresAtEpoch: Int64
            let payload: IdentityBackupPayload
        }

        let plaintext: Data
        do {
            let box = try ChaChaPoly.SealedBox(combined: combined)
            plaintext = try ChaChaPoly.open(box, using: key, authenticating: aad)
        } catch {
            throw DeviceLinkError.wrongPin
        }

        guard let envelope = try? JSONDecoder().decode(LinkEnvelope.self, from: plaintext),
              envelope.expiresAtEpoch == expiresEpoch else {
            throw DeviceLinkError.invalidCode
        }
        try IdentityRecoveryKit.validateKeyMaterial(envelope.payload)

        let sourceRecord = LinkedDeviceRecord(
            id: envelope.sourceDeviceID,
            name: envelope.sourceDeviceName,
            platform: envelope.sourcePlatform,
            linkedAt: now()
        )
        return (envelope.payload, sourceRecord)
    }

    func addLinkedDevice(_ record: LinkedDeviceRecord) {
        if !linkedDevices.contains(where: { $0.id == record.id }) {
            linkedDevices.append(record)
            persistLinkedDevices()
        }
    }

    func removeLinkedDevice(id: String) {
        linkedDevices.removeAll { $0.id == id }
        persistLinkedDevices()
    }

    func resetForPanic() {
        linkedDevices.removeAll(keepingCapacity: false)
        _ = keychain.deleteIdentityKey(forKey: Self.linkedDevicesKey)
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

    private static func generateSixDigitPIN() throws -> String {
        var raw: UInt32 = 0
        let status = withUnsafeMutableBytes(of: &raw) { ptr in
            SecRandomCopyBytes(kSecRandomDefault, 4, ptr.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw DeviceLinkError.identityUnavailable
        }
        return String(format: "%06u", raw % 1_000_000)
    }

    private static func deriveLinkKey(pin: String, salt: Data, expiresAtEpoch: Int64) -> SymmetricKey {
        var info = Data("bitchat-device-link-v1:".utf8)
        info.append(Data(String(expiresAtEpoch).utf8))
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(pin.utf8)),
            salt: salt,
            info: info,
            outputByteCount: 32
        )
    }

    private static func linkAAD(salt: Data, expiresAtEpoch: Int64) -> Data {
        var aad = Data("bitchat-device-link-v1".utf8)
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
