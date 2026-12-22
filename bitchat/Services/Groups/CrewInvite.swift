//
// CrewInvite.swift
// bitchat
//
// Dual-scheme universal invite links & QR payloads (`bitchat://crew?...` and
// `https://bitchat.free/crew#...`, App Clip ready) for instant Offline Crew
// Mode onboarding at trailheads, festivals, trips, and emergencies.
//
// Carries the group ID, group name, Crew Mode flag, and the inviter's
// Schnorr-bound multi-key identity so a scanning peer can add the inviter and
// request immediate membership over BLE mesh or Nostr.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitSecp256k1
import CryptoKit
import Foundation
import Security

struct CrewInvite: Equatable, Sendable {
    static let currentVersion = "1"
    static let universalHost = "bitchat.free"
    static let path = "/crew"
    static let bindingDomain = Data("bitchat-crew-invite-v1".utf8)
    static let ed25519BindingDomain = Data("bitchat-crew-invite-ed25519-v1".utf8)

    let groupID: Data // 16 bytes
    let groupName: String
    let crewModeEnabled: Bool
    let inviterNickname: String
    let inviterNoisePublicKey: Data // 32 bytes X25519
    let inviterSigningPublicKey: Data // 32 bytes Ed25519
    let inviterNostrNpub: String
    /// Short-lived 8-byte invite token so an admin's device can auto-approve
    /// QR joins during an active Crew boarding window.
    let inviteToken: Data
    /// 64-byte BIP-340 Schnorr signature by `inviterNostrNpub` over the binding digest.
    let bindingSignature: Data
    /// Optional 64-byte Ed25519 co-signature by `inviterSigningPublicKey` proving
    /// bidirectional possession of the mesh signing key alongside the Nostr key.
    let ed25519BindingSignature: Data?

    init(
        groupID: Data,
        groupName: String,
        crewModeEnabled: Bool,
        inviterNickname: String,
        inviterNoisePublicKey: Data,
        inviterSigningPublicKey: Data,
        inviterNostrNpub: String,
        inviteToken: Data,
        bindingSignature: Data,
        ed25519BindingSignature: Data? = nil
    ) {
        self.groupID = groupID
        self.groupName = groupName
        self.crewModeEnabled = crewModeEnabled
        self.inviterNickname = inviterNickname
        self.inviterNoisePublicKey = inviterNoisePublicKey
        self.inviterSigningPublicKey = inviterSigningPublicKey
        self.inviterNostrNpub = inviterNostrNpub
        self.inviteToken = inviteToken
        self.bindingSignature = bindingSignature
        self.ed25519BindingSignature = ed25519BindingSignature
    }

    var hasVerifiedEd25519Binding: Bool {
        guard let edSig = ed25519BindingSignature else { return false }
        return Self.verifyEd25519Binding(
            groupID: groupID,
            groupName: groupName,
            crewModeEnabled: crewModeEnabled,
            noisePublicKey: inviterNoisePublicKey,
            signingPublicKey: inviterSigningPublicKey,
            inviteToken: inviteToken,
            nostrNpub: inviterNostrNpub,
            signature: edSig
        )
    }

    static func ed25519BindingDigest(
        groupID: Data,
        groupName: String,
        crewModeEnabled: Bool,
        noisePublicKey: Data,
        signingPublicKey: Data,
        inviteToken: Data,
        nostrNpub: String
    ) -> Data? {
        guard let nostrPubHex = FavoritesPersistenceService.nostrPubkeyHex(from: nostrNpub),
              let nostrPubData = Data(hexString: nostrPubHex),
              nostrPubData.count == 32 else {
            return nil
        }
        var preimage = Data(ed25519BindingDomain)
        preimage.append(groupID)
        preimage.append(Data(groupName.utf8).sha256Hash())
        preimage.append(crewModeEnabled ? 0x01 : 0x00)
        preimage.append(noisePublicKey)
        preimage.append(signingPublicKey)
        preimage.append(inviteToken)
        preimage.append(nostrPubData)
        return Data(SHA256.hash(data: preimage))
    }

    static func verifyEd25519Binding(
        groupID: Data,
        groupName: String,
        crewModeEnabled: Bool,
        noisePublicKey: Data,
        signingPublicKey: Data,
        inviteToken: Data,
        nostrNpub: String,
        signature: Data
    ) -> Bool {
        guard signature.count == 64,
              let digest = ed25519BindingDigest(
                  groupID: groupID,
                  groupName: groupName,
                  crewModeEnabled: crewModeEnabled,
                  noisePublicKey: noisePublicKey,
                  signingPublicKey: signingPublicKey,
                  inviteToken: inviteToken,
                  nostrNpub: nostrNpub
              ),
              let pubKey = try? Curve25519.Signing.PublicKey(rawRepresentation: signingPublicKey) else {
            return false
        }
        return pubKey.isValidSignature(signature, for: digest)
    }

    static func bindingDigest(
        groupID: Data,
        groupName: String,
        crewModeEnabled: Bool,
        noisePublicKey: Data,
        signingPublicKey: Data,
        inviteToken: Data
    ) -> Data {
        var preimage = Data(bindingDomain)
        preimage.append(groupID)
        preimage.append(Data(groupName.utf8).sha256Hash())
        preimage.append(crewModeEnabled ? 0x01 : 0x00)
        preimage.append(noisePublicKey)
        preimage.append(signingPublicKey)
        preimage.append(inviteToken)
        return Data(SHA256.hash(data: preimage))
    }

    static func makeSigned(
        group: BitchatGroup,
        inviterNickname: String,
        inviterNoisePublicKey: Data,
        inviterSigningPublicKey: Data,
        inviterNostrIdentity: NostrIdentity,
        inviteToken providedToken: Data? = nil,
        signWithEd25519: ((Data) -> Data?)? = nil
    ) -> CrewInvite? {
        guard group.groupID.count == BitchatGroup.groupIDLength,
              inviterNoisePublicKey.count == 32,
              inviterSigningPublicKey.count == 32,
              let schnorrKey = try? inviterNostrIdentity.schnorrSigningKey() else {
            return nil
        }

        let token: Data
        if let providedToken, providedToken.count == 8 {
            token = providedToken
        } else {
            var random = [UInt8](repeating: 0, count: 8)
            guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else {
                return nil
            }
            token = Data(random)
        }

        let cleanName = String(group.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(BitchatGroup.maxNameLength))
        let cleanNick = String(inviterNickname.trimmingCharacters(in: .whitespacesAndNewlines).prefix(FriendInvite.maxNicknameLength))
        guard !cleanName.isEmpty, !cleanNick.isEmpty else { return nil }

        let digest = bindingDigest(
            groupID: group.groupID,
            groupName: cleanName,
            crewModeEnabled: group.crewModeEnabled,
            noisePublicKey: inviterNoisePublicKey,
            signingPublicKey: inviterSigningPublicKey,
            inviteToken: token
        )
        var auxRand = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, auxRand.count, &auxRand) == errSecSuccess,
              let signature = try? schnorrKey.sign(message: Array(digest), auxiliaryRand: auxRand),
              signature.count == 64 else {
            return nil
        }

        var edSignature: Data?
        if let signWithEd25519 {
            guard let edDigest = ed25519BindingDigest(
                groupID: group.groupID,
                groupName: cleanName,
                crewModeEnabled: group.crewModeEnabled,
                noisePublicKey: inviterNoisePublicKey,
                signingPublicKey: inviterSigningPublicKey,
                inviteToken: token,
                nostrNpub: inviterNostrIdentity.npub
            ),
                  let candidate = signWithEd25519(edDigest),
                  candidate.count == 64,
                  verifyEd25519Binding(
                      groupID: group.groupID,
                      groupName: cleanName,
                      crewModeEnabled: group.crewModeEnabled,
                      noisePublicKey: inviterNoisePublicKey,
                      signingPublicKey: inviterSigningPublicKey,
                      inviteToken: token,
                      nostrNpub: inviterNostrIdentity.npub,
                      signature: candidate
                  ) else {
                return nil
            }
            edSignature = candidate
        }

        return CrewInvite(
            groupID: group.groupID,
            groupName: cleanName,
            crewModeEnabled: group.crewModeEnabled,
            inviterNickname: cleanNick,
            inviterNoisePublicKey: inviterNoisePublicKey,
            inviterSigningPublicKey: inviterSigningPublicKey,
            inviterNostrNpub: inviterNostrIdentity.npub,
            inviteToken: token,
            bindingSignature: signature,
            ed25519BindingSignature: edSignature
        )
    }

    /// Universal Link (`https://bitchat.free/crew#...`) accepted by `parse` and
    /// `onContinueUserActivity`. Emits client-only `#` URL fragments so keys,
    /// group metadata, and auto-approve invite tokens stay off the wire (never
    /// sent in HTTP requests to `bitchat.free`, CDNs, proxies, or link
    /// previewers); `parse(url:)` remains backward-compatible with legacy `?`
    /// query links.
    var universalURL: URL? { universalURL(useFragment: true) }

    /// Builds a Universal Link carrying parameters either in the client-only
    /// URL fragment (`#`, `useFragment: true`) or in the legacy query string (`?`).
    func universalURL(useFragment: Bool) -> URL? {
        buildURL(scheme: "https", host: Self.universalHost, path: Self.path, useFragment: useFragment)
    }
    var customSchemeURL: URL? { buildURL(scheme: "bitchat", host: "crew", path: "", useFragment: false) }

    private func buildURL(scheme: String, host: String, path: String, useFragment: Bool) -> URL? {
        var queryItems = [
            URLQueryItem(name: "v", value: Self.currentVersion),
            URLQueryItem(name: "g", value: Base64URLCoding.encode(groupID)),
            URLQueryItem(name: "gn", value: groupName),
            URLQueryItem(name: "c", value: crewModeEnabled ? "1" : "0"),
            URLQueryItem(name: "n", value: inviterNickname),
            URLQueryItem(name: "k", value: Base64URLCoding.encode(inviterNoisePublicKey)),
            URLQueryItem(name: "s", value: Base64URLCoding.encode(inviterSigningPublicKey)),
            URLQueryItem(name: "p", value: inviterNostrNpub),
            URLQueryItem(name: "t", value: Base64URLCoding.encode(inviteToken)),
            URLQueryItem(name: "b", value: Base64URLCoding.encode(bindingSignature))
        ]
        if let ed25519BindingSignature {
            queryItems.append(URLQueryItem(name: "e", value: Base64URLCoding.encode(ed25519BindingSignature)))
        }
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.path = path
        if useFragment {
            var encoder = URLComponents()
            encoder.queryItems = queryItems
            components.percentEncodedFragment = encoder.percentEncodedQuery
        } else {
            components.queryItems = queryItems
        }
        return components.url
    }

    static func parse(url: URL) -> CrewInvite? {
        let scheme = url.scheme?.lowercased()
        let host = url.host?.lowercased()
        let path = url.path.lowercased()
        let isValidRoute: Bool
        if scheme == "bitchat" && host == "crew" {
            isValidRoute = true
        } else if scheme == "https",
                  (host == universalHost || host == "www.\(universalHost)"),
                  (path == Self.path || path == "\(Self.path)/") {
            isValidRoute = true
        } else {
            isValidRoute = false
        }
        guard isValidRoute,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }

        let map = extractParameters(from: components)
        guard !map.isEmpty else {
            return nil
        }

        guard map["v"] == Self.currentVersion,
              let gRaw = map["g"], let groupID = Base64URLCoding.decode(gRaw), groupID.count == BitchatGroup.groupIDLength,
              let groupName = map["gn"]?.trimmedOrNilIfEmpty, groupName.count <= BitchatGroup.maxNameLength,
              let nick = map["n"]?.trimmedOrNilIfEmpty, nick.count <= FriendInvite.maxNicknameLength,
              let kRaw = map["k"], let noiseKey = Base64URLCoding.decode(kRaw), noiseKey.count == 32,
              let sRaw = map["s"], let signingKey = Base64URLCoding.decode(sRaw), signingKey.count == 32,
              let npub = map["p"]?.trimmedOrNilIfEmpty,
              let nostrPubHex = FavoritesPersistenceService.nostrPubkeyHex(from: npub),
              let nostrPubData = Data(hexString: nostrPubHex), nostrPubData.count == 32,
              let tRaw = map["t"], let token = Base64URLCoding.decode(tRaw), token.count == 8,
              let bRaw = map["b"], let sig = Base64URLCoding.decode(bRaw), sig.count == 64 else {
            return nil
        }

        let crewMode = map["c"] == "1"
        let digest = bindingDigest(
            groupID: groupID,
            groupName: groupName,
            crewModeEnabled: crewMode,
            noisePublicKey: noiseKey,
            signingPublicKey: signingKey,
            inviteToken: token
        )
        guard BitSecp256k1.verifySchnorr(signature: sig, message: Array(digest), xonlyPublicKey: nostrPubData) else {
            return nil
        }

        var edSignature: Data?
        if let eRaw = map["e"] {
            guard let decoded = Base64URLCoding.decode(eRaw),
                  decoded.count == 64,
                  verifyEd25519Binding(
                      groupID: groupID,
                      groupName: groupName,
                      crewModeEnabled: crewMode,
                      noisePublicKey: noiseKey,
                      signingPublicKey: signingKey,
                      inviteToken: token,
                      nostrNpub: npub,
                      signature: decoded
                  ) else {
                return nil
            }
            edSignature = decoded
        }

        return CrewInvite(
            groupID: groupID,
            groupName: groupName,
            crewModeEnabled: crewMode,
            inviterNickname: nick,
            inviterNoisePublicKey: noiseKey,
            inviterSigningPublicKey: signingKey,
            inviterNostrNpub: npub,
            inviteToken: token,
            bindingSignature: sig,
            ed25519BindingSignature: edSignature
        )
    }

    static func parse(from rawText: String) -> CrewInvite? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let directURL = URL(string: trimmed), let invite = parse(url: directURL) {
            return invite
        }
        // Scan whitespace-delimited tokens for an embedded bitchat://crew or https://bitchat.free/crew URL
        for token in trimmed.split(whereSeparator: { $0.isWhitespace }) {
            let cleaned = String(token).trimmingCharacters(in: CharacterSet(charactersIn: "()[]<>.,;\"'!?"))
            if let url = URL(string: cleaned), let invite = parse(url: url) {
                return invite
            }
        }
        return nil
    }

    private static func extractParameters(from components: URLComponents) -> [String: String] {
        if let encodedFragment = components.percentEncodedFragment,
           !encodedFragment.isEmpty,
           let fragmentComponents = URLComponents(string: "https://invalid/?\(encodedFragment)"),
           let fragmentItems = fragmentComponents.queryItems {
            let fragmentParams = parameterMap(from: fragmentItems)
            // Only an invite (it has the signature `b`) wins over `?`. Anchors
            // such as `#source=message` must not hide the query.
            if fragmentParams["b"] != nil {
                return fragmentParams
            }
        }
        return parameterMap(from: components.queryItems ?? [])
    }

    private static func parameterMap(from items: [URLQueryItem]) -> [String: String] {
        Dictionary(items.compactMap { item -> (String, String)? in
            guard let v = item.value else { return nil }
            return (item.name, v)
        }, uniquingKeysWith: { first, _ in first })
    }
}
