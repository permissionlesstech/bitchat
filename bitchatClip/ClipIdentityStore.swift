//
// ClipIdentityStore.swift
// bitchatClip
//
// Manages the App Clip's own device-local cryptographic identity (Curve25519
// Noise static key, Ed25519 signing key, and offline-minted secp256k1 Nostr
// key) inside the Clip's isolated Keychain service, and mirrors encrypted
// snapshots into AppClipHandoffStore for seamless Full-App upgrade continuity.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitSecp256k1
import CryptoKit
import Foundation
import Security

/// Lightweight `KeychainManagerProtocol` scoped strictly to the App Clip's own
/// bundle/service (`chat.bitchat.Clip`) so it NEVER touches the full app's
/// Keychain service or `install_lifecycle_marker`.
final class ClipLocalKeychain: KeychainManagerProtocol, @unchecked Sendable {
    private let primaryService: String

    init(service: String = Bundle.main.bundleIdentifier ?? "chat.bitchat.Clip") {
        self.primaryService = service
    }

    func saveIdentityKey(_ keyData: Data, forKey key: String) -> Bool {
        if case .success = saveIdentityKeyWithResult(keyData, forKey: key) {
            return true
        }
        return false
    }

    func getIdentityKey(forKey key: String) -> Data? {
        if case .success(let data) = getIdentityKeyWithResult(forKey: key) {
            return data
        }
        return nil
    }

    func deleteIdentityKey(forKey key: String) -> Bool {
        delete(key: "identity_\(key)", service: primaryService)
        return true
    }

    func deleteIdentityKeys(withPrefix prefix: String) -> Bool {
        false
    }

    func deleteAllKeychainData() -> Bool {
        deleteAll(service: primaryService)
        return true
    }

    func secureClear(_ data: inout Data) {
        let count = data.count
        guard count > 0 else { return }
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = memset_s(base, count, 0, count)
        }
        data.removeAll(keepingCapacity: false)
    }

    func verifyIdentityKeyExists() -> Bool {
        getIdentityKey(forKey: "noiseStaticKey") != nil
    }

    func getIdentityKeyWithResult(forKey key: String) -> KeychainReadResult {
        loadWithResult(key: "identity_\(key)", service: primaryService)
    }

    func saveIdentityKeyWithResult(_ keyData: Data, forKey key: String) -> KeychainSaveResult {
        let account = "identity_\(key)"
        let matchQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: primaryService,
            kSecAttrAccount as String: account
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: keyData,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        var status = SecItemUpdate(matchQuery as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = matchQuery
            addQuery[kSecValueData as String] = keyData
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(addQuery as CFDictionary, nil)
        }
        switch status {
        case errSecSuccess: return .success
        case errSecDuplicateItem: return .duplicateItem
        case errSecInteractionNotAllowed: return .deviceLocked
        case errSecAuthFailed: return .accessDenied
        default: return .otherError(status)
        }
    }

    func save(key: String, data: Data, service: String, accessible: CFString?) {
        let accessibility = accessible ?? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let matchQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: accessibility
        ]
        let status = SecItemUpdate(matchQuery as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = matchQuery
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = accessibility
            _ = SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    func load(key: String, service: String) -> Data? {
        if case .success(let data) = loadWithResult(key: key, service: service) {
            return data
        }
        return nil
    }

    func loadWithResult(key: String, service: String) -> KeychainReadResult {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            if let data = result as? Data {
                return .success(data)
            }
            return .itemNotFound
        case errSecItemNotFound:
            return .itemNotFound
        case errSecInteractionNotAllowed:
            return .deviceLocked
        case errSecAuthFailed:
            return .authenticationFailed
        case errSecMissingEntitlement:
            return .accessDenied
        default:
            return .otherError(status)
        }
    }

    func delete(key: String, service: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        _ = SecItemDelete(query as CFDictionary)
    }

    func deleteAll(service: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service
        ]
        _ = SecItemDelete(query as CFDictionary)
    }
}

final class ClipIdentityStore: Sendable {
    static let nicknameDefaultsKey = "bitchatClip.nickname"

    let keychain: ClipLocalKeychain
    let noiseStaticKey: Curve25519.KeyAgreement.PrivateKey
    let signingKey: Curve25519.Signing.PrivateKey
    let nostrPrivateKey: Data?

    var noisePublicKeyData: Data { noiseStaticKey.publicKey.rawRepresentation }
    var signingPublicKeyData: Data { signingKey.publicKey.rawRepresentation }
    var peerID: PeerID { PeerID(publicKey: noisePublicKeyData) }
    var peerIDData: Data { Data(hexString: peerID.id) ?? Data(repeating: 0, count: 8) }
    var fingerprint: String { noisePublicKeyData.sha256Fingerprint() }

    init(keychain: ClipLocalKeychain = ClipLocalKeychain()) {
        self.keychain = keychain

        if let savedNoise = keychain.getIdentityKey(forKey: "noiseStaticKey"),
           let decoded = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: savedNoise) {
            self.noiseStaticKey = decoded
        } else {
            let fresh = Curve25519.KeyAgreement.PrivateKey()
            _ = keychain.saveIdentityKey(fresh.rawRepresentation, forKey: "noiseStaticKey")
            self.noiseStaticKey = fresh
        }

        if let savedSigning = keychain.getIdentityKey(forKey: "ed25519SigningKey"),
           let decoded = try? Curve25519.Signing.PrivateKey(rawRepresentation: savedSigning) {
            self.signingKey = decoded
        } else {
            let fresh = Curve25519.Signing.PrivateKey()
            _ = keychain.saveIdentityKey(fresh.rawRepresentation, forKey: "ed25519SigningKey")
            self.signingKey = fresh
        }

        if let savedNostr = keychain.getIdentityKey(forKey: "nostrPrivateKey"),
           savedNostr.count == 32,
           BitSecp256k1.isValidPrivateKey(savedNostr) {
            self.nostrPrivateKey = savedNostr
        } else if let freshSchnorr = try? BitSecp256k1.SchnorrPrivateKey() {
            let raw = freshSchnorr.dataRepresentation
            _ = keychain.saveIdentityKey(raw, forKey: "nostrPrivateKey")
            self.nostrPrivateKey = raw
        } else {
            self.nostrPrivateKey = nil
        }
    }

    func defaultNickname() -> String {
        if let saved = UserDefaults.standard.string(forKey: Self.nicknameDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !saved.isEmpty {
            return saved
        }
        return "anon\(peerID.id.prefix(4))"
    }

    func saveNickname(_ nickname: String) {
        let cleaned = String(nickname.trimmingCharacters(in: .whitespacesAndNewlines).prefix(AppClipHandoffPayload.maxNicknameLength))
        if !cleaned.isEmpty {
            UserDefaults.standard.set(cleaned, forKey: Self.nicknameDefaultsKey)
        }
    }

    func signPacket(_ packet: BitchatPacket) -> BitchatPacket? {
        guard let toSign = packet.toBinaryDataForSigning(),
              let sig = try? signingKey.signature(for: toSign) else {
            return nil
        }
        var signed = packet
        signed.signature = sig
        return signed
    }

    func verifyPacketSignature(_ packet: BitchatPacket, publicKey: Data) -> Bool {
        guard let signature = packet.signature,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey) else {
            return false
        }
        return packet.signingPreimagesForVerification().contains { preimage in
            key.isValidSignature(signature, for: preimage)
        }
    }

    func stageHandoff(
        nickname: String,
        peers: [AppClipHandoffPeer],
        messages: [AppClipHandoffMessage],
        lastActivePeerIDHex: String?
    ) {
        guard let store = AppClipHandoffStore.makeShared() else { return }
        let payload = AppClipHandoffPayload(
            nickname: nickname,
            noiseStaticPrivateKey: noiseStaticKey.rawRepresentation,
            ed25519SigningPrivateKey: signingKey.rawRepresentation,
            nostrPrivateKey: nostrPrivateKey,
            peers: peers,
            messages: messages,
            lastActivePeerIDHex: lastActivePeerIDHex
        )
        try? store.stageTrimmingMessagesIfNeeded(payload)
    }
}
