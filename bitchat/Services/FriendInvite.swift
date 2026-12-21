//
// FriendInvite.swift
// bitchat
//
// Shareable friend invite links & QR payloads so two people can add each other
// and start an end-to-end encrypted chat over Nostr (and seamlessly upgrade to
// Bluetooth mesh when nearby) without meeting in radio range first.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitSecp256k1
import CryptoKit
import Foundation
import Security

enum FriendInviteError: LocalizedError, Equatable {
    case invalidLink
    case missingOwnIdentity
    case cannotInviteSelf
    /// The link can be real, but we know this person only from mesh and cannot
    /// prove that the link is theirs.
    case identityNotVerified(nickname: String)

    var errorDescription: String? {
        switch self {
        case .invalidLink:
            return String(localized: "friend_invite.error.invalid", defaultValue: "That doesn't look like a valid bitchat invite link.", comment: "Error when a pasted or scanned friend invite link is malformed")
        case .missingOwnIdentity:
            return String(localized: "friend_invite.error.identity_unavailable", defaultValue: "Your identity keys are not ready yet. Try again in a moment.", comment: "Error when local keys are unavailable while creating or accepting an invite")
        case .cannotInviteSelf:
            return String(localized: "friend_invite.error.self", defaultValue: "That's your own invite link — share it with a friend instead.", comment: "Error when a user scans or pastes their own invite link")
        case .identityNotVerified(let nickname):
            return String(
                format: String(localized: "friend_invite.error.not_verified", defaultValue: "Can't verify %@'s identity yet. Favorite each other over Bluetooth, then try again.", comment: "Error when an invite link names a mesh contact but cannot prove that it is theirs; placeholder is the nickname"),
                locale: .current,
                nickname
            )
        }
    }
}

/// Authenticated multi-key friend invite bundle.
///
/// BitChat uses three distinct cryptographic primitives by design:
/// - `noisePublicKey`: 32-byte Curve25519 (X25519) static key for BLE Noise sessions.
/// - `signingPublicKey`: 32-byte Ed25519 key for BLE mesh announces and group auth.
/// - `nostrNpub`: 32-byte secp256k1 x-only key for Nostr NIP-17 DMs.
///
/// Because these keys live on different curves, `bindingSignature` carries a
/// 64-byte BIP-340 Schnorr signature created with the `nostrNpub`'s private key
/// over `SHA256("bitchat-invite-v1" || noisePublicKey || signingPublicKey)`.
/// `parse` rejects any invite whose binding signature is missing or invalid so
/// an attacker cannot pair a victim's `npub` with their own Noise/signing keys.
struct FriendInvite: Equatable, Sendable {
    static let currentVersion = "1"
    static let universalHost = "bitchat.free"
    static let path = "/invite"
    static let maxNicknameLength = 32
    static let bindingDomain = Data("bitchat-invite-v1".utf8)
    static let ed25519BindingDomain = Data("bitchat-invite-ed25519-v1".utf8)

    let nickname: String
    let noisePublicKey: Data
    let signingPublicKey: Data
    let nostrNpub: String
    /// 64-byte BIP-340 Schnorr signature by `nostrNpub` over `bindingDigest`.
    let bindingSignature: Data
    /// Optional 64-byte Ed25519 co-signature by `signingPublicKey` over
    /// `ed25519BindingDigest`, proving bidirectional possession of the mesh
    /// signing key alongside the Nostr key. Present on all newly generated
    /// invites; absent only on legacy v1 invites.
    let ed25519BindingSignature: Data?

    init(
        nickname: String,
        noisePublicKey: Data,
        signingPublicKey: Data,
        nostrNpub: String,
        bindingSignature: Data,
        ed25519BindingSignature: Data? = nil
    ) {
        self.nickname = nickname
        self.noisePublicKey = noisePublicKey
        self.signingPublicKey = signingPublicKey
        self.nostrNpub = nostrNpub
        self.bindingSignature = bindingSignature
        self.ed25519BindingSignature = ed25519BindingSignature
    }

    var hasVerifiedEd25519Binding: Bool {
        guard let edSig = ed25519BindingSignature else { return false }
        return Self.verifyEd25519Binding(
            noisePublicKey: noisePublicKey,
            signingPublicKey: signingPublicKey,
            nostrNpub: nostrNpub,
            signature: edSig
        )
    }

    var noiseFingerprint: String {
        noisePublicKey.sha256Fingerprint()
    }

    var stablePeerID: PeerID {
        PeerID(hexData: noisePublicKey)
    }

    /// Creates a cryptographically bound invite signed by `nostrIdentity`
    /// (and co-signed by the mesh Ed25519 signing key when `signWithEd25519` is supplied).
    static func makeSigned(
        nickname: String,
        noisePublicKey: Data,
        signingPublicKey: Data,
        nostrIdentity: NostrIdentity,
        signWithEd25519: ((Data) -> Data?)? = nil
    ) -> FriendInvite? {
        guard noisePublicKey.count == 32,
              signingPublicKey.count == 32,
              let normalizedNpub = FavoritesPersistenceService.normalizeNostrNpub(nostrIdentity.npub),
              let schnorrKey = try? nostrIdentity.schnorrSigningKey() else {
            return nil
        }
        var auxRand = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, auxRand.count, &auxRand) == errSecSuccess else {
            return nil
        }
        let digest = bindingDigest(noisePublicKey: noisePublicKey, signingPublicKey: signingPublicKey)
        guard let signature = try? schnorrKey.sign(message: Array(digest), auxiliaryRand: auxRand),
              signature.count == 64 else {
            return nil
        }
        var edSignature: Data?
        if let signWithEd25519 {
            guard let edDigest = ed25519BindingDigest(
                noisePublicKey: noisePublicKey,
                signingPublicKey: signingPublicKey,
                nostrNpub: normalizedNpub
            ),
                  let candidate = signWithEd25519(edDigest),
                  candidate.count == 64,
                  verifyEd25519Binding(
                      noisePublicKey: noisePublicKey,
                      signingPublicKey: signingPublicKey,
                      nostrNpub: normalizedNpub,
                      signature: candidate
                  ) else {
                return nil
            }
            edSignature = candidate
        }
        let cleanedNick = sanitizedNickname(nickname)
        return FriendInvite(
            nickname: cleanedNick,
            noisePublicKey: noisePublicKey,
            signingPublicKey: signingPublicKey,
            nostrNpub: normalizedNpub,
            bindingSignature: signature,
            ed25519BindingSignature: edSignature
        )
    }

    /// SHA-256 digest signed by the invitee's Nostr secp256k1 key to bind
    /// their Curve25519 Noise key and Ed25519 mesh signing key to their `npub`.
    static func bindingDigest(noisePublicKey: Data, signingPublicKey: Data) -> Data {
        var preimage = bindingDomain
        preimage.append(noisePublicKey)
        preimage.append(signingPublicKey)
        return Data(SHA256.hash(data: preimage))
    }

    /// SHA-256 digest co-signed by the invitee's Ed25519 mesh signing key to
    /// prove bidirectional binding to `nostrNpub` and `noisePublicKey`.
    static func ed25519BindingDigest(
        noisePublicKey: Data,
        signingPublicKey: Data,
        nostrNpub: String
    ) -> Data? {
        guard noisePublicKey.count == 32,
              signingPublicKey.count == 32,
              let (_, xonlyPubkey) = try? Bech32.decode(nostrNpub.lowercased()),
              xonlyPubkey.count == 32 else {
            return nil
        }
        var preimage = ed25519BindingDomain
        preimage.append(noisePublicKey)
        preimage.append(signingPublicKey)
        preimage.append(xonlyPubkey)
        return Data(SHA256.hash(data: preimage))
    }

    /// Verifies that `signature` is a valid Ed25519 signature by
    /// `signingPublicKey` over `ed25519BindingDigest`.
    static func verifyEd25519Binding(
        noisePublicKey: Data,
        signingPublicKey: Data,
        nostrNpub: String,
        signature: Data
    ) -> Bool {
        guard signature.count == 64,
              let digest = ed25519BindingDigest(
                  noisePublicKey: noisePublicKey,
                  signingPublicKey: signingPublicKey,
                  nostrNpub: nostrNpub
              ),
              let pubKey = try? Curve25519.Signing.PublicKey(rawRepresentation: signingPublicKey) else {
            return false
        }
        return pubKey.isValidSignature(signature, for: digest)
    }

    /// Verifies that `signature` is a valid BIP-340 Schnorr signature by
    /// `nostrNpub` over `(noisePublicKey, signingPublicKey)`.
    static func verifyBinding(
        noisePublicKey: Data,
        signingPublicKey: Data,
        nostrNpub: String,
        signature: Data
    ) -> Bool {
        guard noisePublicKey.count == 32,
              signingPublicKey.count == 32,
              signature.count == 64,
              let (_, xonlyPubkey) = try? Bech32.decode(nostrNpub.lowercased()),
              xonlyPubkey.count == 32 else {
            return false
        }
        let digest = bindingDigest(noisePublicKey: noisePublicKey, signingPublicKey: signingPublicKey)
        return BitSecp256k1.verifySchnorr(
            signature: signature,
            message: Array(digest),
            xonlyPublicKey: xonlyPubkey
        )
    }

    /// Universal Link (`https://bitchat.free/invite#...`) accepted by `parse`
    /// and `onContinueUserActivity`. Emits client-only `#` URL fragments so
    /// Noise/Ed25519/Nostr public keys and cross-protocol identity bindings
    /// stay off the wire (never sent in HTTP requests to `bitchat.free`, CDNs,
    /// proxies, or link previewers); `parse(url:)` remains backward-compatible
    /// with legacy `?` query links.
    var universalURL: URL? {
        universalURL(useFragment: true)
    }

    /// Builds a Universal Link carrying parameters either in the client-only
    /// URL fragment (`#`, `useFragment: true`) or in the legacy query string (`?`).
    func universalURL(useFragment: Bool) -> URL? {
        buildURL(scheme: "https", host: Self.universalHost, path: Self.path, useFragment: useFragment)
    }

    /// Custom-scheme deep link (`bitchat://invite?...`) handled directly by
    /// the app's registered `bitchat` URL scheme.
    var deepLinkURL: URL? {
        buildURL(scheme: "bitchat", host: "invite", path: "", useFragment: false)
    }

    /// Offline-first payload for in-person QR codes, preferring the custom
    /// `bitchat://` scheme so scanning never triggers an HTTPS lookup.
    var qrCodeURL: URL? {
        deepLinkURL ?? universalURL
    }

    /// Share sheet text using the Universal Link (`https://bitchat.free/invite#...`)
    /// so it auto-linkifies in SMS, iMessage, and other apps and opens bitchat
    /// directly (or falls back to the App Store landing page).
    var sharePayloadText: String {
        let link = universalURL?.absoluteString ?? deepLinkURL?.absoluteString ?? ""
        return Self.sharePayloadText(
            nickname: nickname,
            link: link,
            format: String(
                localized: "friend_invite.share_payload",
                defaultValue: "Add me (@%1$@) on bitchat to chat privately — even offline:\n%2$@\n\nGet bitchat: %3$@",
                comment: "Share sheet message for a personal friend invite; %1$@ is nickname, %2$@ is invite link, %3$@ is App Store URL"
            )
        )
    }

    /// Formats without a locale on purpose so Foundation does not wrap `%@` URL
    /// arguments of right-to-left formats (`ar`, `ckb`, `fa`, `he`, `ps`, `ur`)
    /// in BiDi isolates (`U+2068…U+2069`), which truncate `NSDataDetector` links.
    static func sharePayloadText(nickname: String, link: String, format: String) -> String {
        String(format: format, locale: nil, nickname, link, ChannelShare.appStoreURL)
    }

    /// Encodes a backwards-compatible `[FAVORITED]` notification carrying this
    /// user's cryptographically bound Noise + Ed25519 + Nostr identity. It is
    /// sent as a Nostr invite acceptance, as the mesh `[FAVORITED]`, and inside
    /// the `nostrRouteExchange` Noise payload. iOS 1.x clients split on `:` and
    /// read only `parts[1]`.
    func favoriteAcceptancePayload(includeEd25519Binding: Bool = true) -> String {
        let k = Base64URLCoding.encode(noisePublicKey)
        let s = Base64URLCoding.encode(signingPublicKey)
        let b = Base64URLCoding.encode(bindingSignature)
        if includeEd25519Binding,
           let ed25519BindingSignature,
           ed25519BindingSignature.count == 64 {
            let e = Base64URLCoding.encode(ed25519BindingSignature)
            return "[FAVORITED]:\(nostrNpub):\(k):\(s):\(b):ed25519=\(e)"
        }
        return "[FAVORITED]:\(nostrNpub):\(k):\(s):\(b)"
    }

    /// Parses and verifies the optional signed identity bundle appended to a
    /// `[FAVORITED]` notification (Nostr or mesh). When `expectedSenderPubkeyHex` is
    /// provided (the NIP-17 authenticated sender), the embedded `npub` must
    /// match it exactly so a sender cannot claim another person's `npub`.
    static func parseFavoriteAcceptancePayload(
        _ content: String,
        expectedSenderPubkeyHex: String?,
        nickname: String
    ) -> FriendInvite? {
        guard content.hasPrefix("[FAVORITED]:") else { return nil }
        let parts = content.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 5,
              let normalizedNpub = FavoritesPersistenceService.normalizeNostrNpub(String(parts[1])),
              let noiseKey = Base64URLCoding.decode(String(parts[2])),
              noiseKey.count == 32,
              let signingKey = Base64URLCoding.decode(String(parts[3])),
              signingKey.count == 32,
              let signature = Base64URLCoding.decode(String(parts[4])),
              signature.count == 64 else {
            return nil
        }

        if let expectedHex = expectedSenderPubkeyHex?.lowercased(), !expectedHex.isEmpty {
            guard let (_, npubBytes) = try? Bech32.decode(normalizedNpub),
                  npubBytes.hexEncodedString().lowercased() == expectedHex else {
                return nil
            }
        }

        guard verifyBinding(
            noisePublicKey: noiseKey,
            signingPublicKey: signingKey,
            nostrNpub: normalizedNpub,
            signature: signature
        ) else {
            return nil
        }

        var edSignature: Data?
        for trailing in parts.dropFirst(5) where trailing.hasPrefix("ed25519=") {
            // Reject duplicate or malformed Ed25519 co-signature tokens.
            guard edSignature == nil,
                  let decoded = Base64URLCoding.decode(String(trailing.dropFirst("ed25519=".count))),
                  decoded.count == 64,
                  verifyEd25519Binding(
                      noisePublicKey: noiseKey,
                      signingPublicKey: signingKey,
                      nostrNpub: normalizedNpub,
                      signature: decoded
                  ) else {
                return nil
            }
            edSignature = decoded
        }

        return FriendInvite(
            nickname: sanitizedNickname(nickname),
            noisePublicKey: noiseKey,
            signingPublicKey: signingKey,
            nostrNpub: normalizedNpub,
            bindingSignature: signature,
            ed25519BindingSignature: edSignature
        )
    }

    private static let linkTrimCharacters = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: ".,;!?()[]<>\"'\u{200E}\u{200F}\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}"))

    /// Parses a FriendInvite from a URL (`https://bitchat.free/invite#...`,
    /// legacy `https://bitchat.free/invite?...`, or `bitchat://invite?...`)
    /// or from a pasted share message containing one.
    static func parse(from rawText: String) -> FriendInvite? {
        let trimmed = rawText.trimmingCharacters(in: linkTrimCharacters)
        guard !trimmed.isEmpty else { return nil }

        if let directURL = URL(string: trimmed), let invite = parse(url: directURL) {
            return invite
        }

        // Extract an embedded invite URL from a pasted share message.
        let tokens = trimmed.components(separatedBy: .whitespacesAndNewlines)
        for token in tokens {
            let cleaned = token.trimmingCharacters(in: linkTrimCharacters)
            if let url = URL(string: cleaned), let invite = parse(url: url) {
                return invite
            }
        }
        return nil
    }

    static func parse(url: URL) -> FriendInvite? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }

        let scheme = components.scheme?.lowercased()
        let host = components.host?.lowercased()
        let path = components.path.lowercased()
        let isCustomScheme = scheme == "bitchat"
            && host == "invite"
        let isUniversalLink = scheme == "https"
            && (host == Self.universalHost || host == "www.\(Self.universalHost)")
            && (path == Self.path || path == "\(Self.path)/")

        guard isCustomScheme || isUniversalLink else { return nil }

        let params = extractParameters(from: components)

        if let version = params["v"], version != Self.currentVersion {
            return nil
        }

        guard let noiseEncoded = params["k"],
              let noiseKey = Base64URLCoding.decode(noiseEncoded),
              noiseKey.count == 32,
              let signingEncoded = params["s"],
              let signingKey = Base64URLCoding.decode(signingEncoded),
              signingKey.count == 32,
              let rawNostr = params["p"],
              let normalizedNpub = FavoritesPersistenceService.normalizeNostrNpub(rawNostr),
              let bindingEncoded = params["b"],
              let bindingSig = Base64URLCoding.decode(bindingEncoded),
              bindingSig.count == 64,
              verifyBinding(
                  noisePublicKey: noiseKey,
                  signingPublicKey: signingKey,
                  nostrNpub: normalizedNpub,
                  signature: bindingSig
              ) else {
            return nil
        }

        var edSignature: Data?
        if let edEncoded = params["e"] {
            guard let decoded = Base64URLCoding.decode(edEncoded),
                  decoded.count == 64,
                  verifyEd25519Binding(
                      noisePublicKey: noiseKey,
                      signingPublicKey: signingKey,
                      nostrNpub: normalizedNpub,
                      signature: decoded
                  ) else {
                return nil
            }
            edSignature = decoded
        }

        return FriendInvite(
            nickname: sanitizedNickname(params["n"] ?? ""),
            noisePublicKey: noiseKey,
            signingPublicKey: signingKey,
            nostrNpub: normalizedNpub,
            bindingSignature: bindingSig,
            ed25519BindingSignature: edSignature
        )
    }

    private func buildURL(
        scheme: String,
        host: String,
        path: String,
        useFragment: Bool
    ) -> URL? {
        guard noisePublicKey.count == 32,
              signingPublicKey.count == 32,
              FavoritesPersistenceService.normalizeNostrNpub(nostrNpub) != nil,
              bindingSignature.count == 64,
              Self.verifyBinding(
                  noisePublicKey: noisePublicKey,
                  signingPublicKey: signingPublicKey,
                  nostrNpub: nostrNpub,
                  signature: bindingSignature
              ) else {
            return nil
        }
        if let ed25519BindingSignature,
           !Self.verifyEd25519Binding(
               noisePublicKey: noisePublicKey,
               signingPublicKey: signingPublicKey,
               nostrNpub: nostrNpub,
               signature: ed25519BindingSignature
           ) {
            return nil
        }
        var queryItems = [
            URLQueryItem(name: "v", value: Self.currentVersion),
            URLQueryItem(name: "n", value: Self.sanitizedNickname(nickname)),
            URLQueryItem(name: "k", value: Base64URLCoding.encode(noisePublicKey)),
            URLQueryItem(name: "s", value: Base64URLCoding.encode(signingPublicKey)),
            URLQueryItem(name: "p", value: nostrNpub),
            URLQueryItem(name: "b", value: Base64URLCoding.encode(bindingSignature))
        ]
        if let ed25519BindingSignature {
            queryItems.append(URLQueryItem(name: "e", value: Base64URLCoding.encode(ed25519BindingSignature)))
        }
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        if !path.isEmpty {
            components.path = path
        }
        if useFragment {
            var encoder = URLComponents()
            encoder.queryItems = queryItems
            components.percentEncodedFragment = encoder.percentEncodedQuery
        } else {
            components.queryItems = queryItems
        }
        return components.url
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
        var params: [String: String] = [:]
        for item in items {
            if let value = item.value, params[item.name] == nil {
                params[item.name] = value
            }
        }
        return params
    }

    private static func sanitizedNickname(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "friend" : String(trimmed.prefix(Self.maxNicknameLength))
    }
}
