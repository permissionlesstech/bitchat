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
        inviteToken providedToken: Data? = nil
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

        return CrewInvite(
            groupID: group.groupID,
            groupName: cleanName,
            crewModeEnabled: group.crewModeEnabled,
            inviterNickname: cleanNick,
            inviterNoisePublicKey: inviterNoisePublicKey,
            inviterSigningPublicKey: inviterSigningPublicKey,
            inviterNostrNpub: inviterNostrIdentity.npub,
            inviteToken: token,
            bindingSignature: signature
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
        let queryItems = [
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

        return CrewInvite(
            groupID: groupID,
            groupName: groupName,
            crewModeEnabled: crewMode,
            inviterNickname: nick,
            inviterNoisePublicKey: noiseKey,
            inviterSigningPublicKey: signingKey,
            inviterNostrNpub: npub,
            inviteToken: token,
            bindingSignature: sig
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
