import BitNostrCore
import BitLogger
import BitSecp256k1
import CryptoKit
#if canImport(Darwin)
import Darwin
#endif
import Foundation
#if canImport(Tor)
import Tor
#endif

extension NostrProtocol {
    // MARK: - Mesh bridge (rendezvous) events

    /// Create a mesh-bridge public message (kind 20000) for a geohash-cell
    /// rendezvous. The distinct `r` tag keeps bridge traffic out of geohash
    /// channel subscriptions (which filter on `#g`); `m` is
    /// `[stable ID, mesh sender ID, wire timestamp in ms]`. Element 1 is the
    /// content-stable mesh message ID (`MeshMessageIdentity`) for v1.7.0
    /// parsers, which key their dedup on `m[1]` unconditionally and need it
    /// per-message-unique. Current parsers key bridge rows by the authenticated
    /// event ID and recompute elements 2-3 only as a radio-copy hint; the mesh
    /// coordinates are public and cannot authenticate the Nostr signer.
    static func createBridgeMeshEvent(
        content: String,
        cell: String,
        senderIdentity: NostrIdentity,
        nickname: String? = nil,
        meshSenderID: String? = nil,
        meshTimestampMs: UInt64? = nil
    ) throws -> NostrEvent {
        var tags = [["r", cell]]
        if let nickname = nickname?.trimmedOrNilIfEmpty {
            tags.append(["n", nickname])
        }
        if let meshSenderID = meshSenderID?.trimmedOrNilIfEmpty, let meshTimestampMs {
            let stableID = MeshMessageIdentity.stableID(
                senderIDHex: meshSenderID,
                timestampMs: meshTimestampMs,
                content: content
            )
            tags.append(["m", stableID, meshSenderID, String(meshTimestampMs)])
        }
        let event = NostrEvent(
            pubkey: senderIdentity.publicKeyHex,
            createdAt: Date(),
            kind: .ephemeralEvent,
            tags: tags,
            content: content
        )
        let schnorrKey = try senderIdentity.schnorrSigningKey()
        return try event.sign(with: schnorrKey)
    }

    /// Create a mesh-bridge presence heartbeat (kind 20001) on a rendezvous
    /// cell: empty content, `r` tag only — the bridge analogue of geohash
    /// presence, counted into "people across the bridge".
    static func createBridgePresenceEvent(
        cell: String,
        senderIdentity: NostrIdentity
    ) throws -> NostrEvent {
        let event = NostrEvent(
            pubkey: senderIdentity.publicKeyHex,
            createdAt: Date(),
            kind: .geohashPresence,
            tags: [["r", cell]],
            content: ""
        )
        let schnorrKey = try senderIdentity.schnorrSigningKey()
        return try event.sign(with: schnorrKey)
    }

    /// Create a courier drop (kind 1401): an opaque sealed courier envelope
    /// parked on relays. `x` is the hex recipient tag the recipient (or a
    /// gateway acting for them) subscribes for; the NIP-40 expiration tracks
    /// the envelope expiry so honoring relays garbage-collect the drop. The
    /// signing identity should be a throwaway — the envelope authenticates
    /// its sender internally via Noise-X, and linking drops to a stable
    /// publisher key would leak courier traffic patterns.
    static func createCourierDropEvent(
        envelope: Data,
        recipientTagHex: String,
        expiresAt: Date,
        senderIdentity: NostrIdentity
    ) throws -> NostrEvent {
        let tags = [
            ["x", recipientTagHex],
            ["expiration", String(Int(expiresAt.timeIntervalSince1970))]
        ]
        let event = NostrEvent(
            pubkey: senderIdentity.publicKeyHex,
            createdAt: Date(),
            kind: .courierDrop,
            tags: tags,
            content: envelope.base64EncodedString()
        )
        let schnorrKey = try senderIdentity.schnorrSigningKey()
        return try event.sign(with: schnorrKey)
    }

    /// NIP-10 thread reference extracted from or written to a kind-1 note's
    /// `e` and `p` tags.
    struct ThreadReference: Equatable, Sendable {
        /// Event ID of the thread root post.
        let rootEventID: String
        /// Event ID of the direct parent when replying to a reply; nil (or
        /// equal to `rootEventID`) for a direct reply to the root post.
        let replyEventID: String?
        /// Pubkey hex of the author being replied to (`p` tag), if known.
        let replyAuthorPubkey: String?

        init(rootEventID: String, replyEventID: String? = nil, replyAuthorPubkey: String? = nil) {
            self.rootEventID = rootEventID.lowercased()
            let normalizedReply = replyEventID?.lowercased()
            self.replyEventID = (normalizedReply == self.rootEventID) ? nil : normalizedReply
            self.replyAuthorPubkey = replyAuthorPubkey?.lowercased()
        }
    }

    /// NIP-92 `imeta` attachment metadata for a Blossom content-addressed blob.
    /// Strictly requires HTTPS and a 64-char SHA-256 hash so receivers can
    /// verify downloaded bytes before decoding or displaying.
    struct MediaAttachment: Equatable, Hashable, Sendable, Identifiable {
        let url: URL
        let mimeType: String
        let sha256Hex: String
        let sizeBytes: Int?
        let dimensions: String?

        var id: String { "\(sha256Hex)|\(url.absoluteString)" }
    }

    static let maxAttachmentsPerNote = 4

    /// Encodes a `MediaAttachment` as a NIP-92 `imeta` tag.
    static func imetaTag(for attachment: MediaAttachment) -> [String] {
        var fields = [
            "imeta",
            "url \(attachment.url.absoluteString)",
            "m \(attachment.mimeType)",
            "x \(attachment.sha256Hex.lowercased())"
        ]
        if let size = attachment.sizeBytes, size > 0 {
            fields.append("size \(size)")
        }
        if let dim = attachment.dimensions?.trimmedOrNilIfEmpty {
            fields.append("dim \(dim)")
        }
        return fields
    }

    /// Parses up to `maxAttachmentsPerNote` validated NIP-92 `imeta` tags.
    /// Rejects non-HTTPS URLs, local/private hosts, and attachments missing a
    /// valid 64-character SHA-256 digest (`x`).
    static func parseMediaAttachments(from tags: [[String]]) -> [MediaAttachment] {
        var attachments: [MediaAttachment] = []
        var seenHashes = Set<String>()

        for tag in tags where tag.count >= 2 && tag[0].lowercased() == "imeta" {
            var urlString: String?
            var mimeType = "image/jpeg"
            var sha256Hex: String?
            var sizeBytes: Int?
            var dimensions: String?

            for field in tag.dropFirst() {
                guard let spaceIdx = field.firstIndex(of: " ") else { continue }
                let key = field[..<spaceIdx].lowercased()
                let value = String(field[field.index(after: spaceIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !value.isEmpty else { continue }
                switch key {
                case "url":
                    urlString = value
                case "m":
                    if value.count <= 64 { mimeType = value.lowercased() }
                case "x":
                    let lower = value.lowercased()
                    if lower.count == 64, isValidHexIdentifier(lower) {
                        sha256Hex = lower
                    }
                case "size":
                    if let parsed = Int(value), parsed > 0 { sizeBytes = parsed }
                case "dim":
                    if value.count <= 24 { dimensions = value }
                default:
                    break
                }
            }

            guard let urlString,
                  let url = validatedRemoteHTTPSURL(urlString),
                  let sha256Hex,
                  mimeType.hasPrefix("image/"),
                  seenHashes.insert(sha256Hex).inserted else {
                continue
            }

            attachments.append(MediaAttachment(
                url: url,
                mimeType: mimeType,
                sha256Hex: sha256Hex,
                sizeBytes: sizeBytes,
                dimensions: dimensions
            ))
            if attachments.count >= maxAttachmentsPerNote {
                break
            }
        }
        return attachments
    }

    /// Creates a signed BUD-02 Blossom upload authorization event (kind 24242).
    static func createBlossomUploadAuthEvent(
        sha256Hex: String,
        expiration: Date,
        senderIdentity: NostrIdentity,
        createdAt: Date = Date()
    ) throws -> NostrEvent {
        let normalizedHash = sha256Hex.lowercased()
        guard normalizedHash.count == 64, isValidHexIdentifier(normalizedHash) else {
            throw NostrError.invalidEvent
        }
        let tags = [
            ["t", "upload"],
            ["x", normalizedHash],
            ["expiration", String(Int(expiration.timeIntervalSince1970))]
        ]
        let event = NostrEvent(
            pubkey: senderIdentity.publicKeyHex,
            createdAt: createdAt,
            kind: .blossomAuth,
            tags: tags,
            content: "Upload blob"
        )
        let schnorrKey = try senderIdentity.schnorrSigningKey()
        return try event.sign(with: schnorrKey)
    }

    private static var defaultAllowOnionHosts: Bool {
        #if canImport(Tor)
        TorURLSession.shared.isUsingTorProxy
        #else
        false
        #endif
    }

    static func validatedRemoteHTTPSURL(
        _ raw: String,
        allowOnion: Bool? = nil
    ) -> URL? {
        let onionAllowed = allowOnion ?? defaultAllowOnionHosts
        guard raw.count <= 1024,
              let url = URL(string: raw),
              url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              let rawHost = url.host?.lowercased(),
              !rawHost.isEmpty,
              !isDisallowedRemoteHost(rawHost, allowOnion: onionAllowed) else {
            return nil
        }
        return url
    }

    /// Rejects local, single-label, private, loopback, link-local, site-local,
    /// documentation, multicast, trailing-dot local, IPv6-zone-scoped, special
    /// IPv6 (IPv4-compatible/mapped/translated, NAT64, Teredo, 6to4, ORCHID,
    /// benchmarking, discard), `.onion` hosts when Tor is disabled (RFC 7686),
    /// bare `.onion` labels, and non-canonical IPv4 literals (hex/octal/
    /// integer/short forms accepted by Darwin `getaddrinfo`).
    static func isDisallowedRemoteHost(
        _ rawHost: String,
        allowOnion: Bool? = nil
    ) -> Bool {
        let onionAllowed = allowOnion ?? defaultAllowOnionHosts
        let trimmed = rawHost.lowercased()
        let unbracketed: String
        if trimmed.hasPrefix("["), trimmed.hasSuffix("]"), trimmed.count > 2 {
            unbracketed = String(trimmed.dropFirst().dropLast())
        } else {
            unbracketed = trimmed
        }
        // Reject IPv6 zone identifiers (e.g. `fe80::1%en0` / `%25en0`) before
        // parsing and normalize trailing DNS root dot so `localhost.` cannot
        // bypass checks.
        guard !unbracketed.isEmpty, !unbracketed.contains("%") else {
            return true
        }
        let host = unbracketed.hasSuffix(".") ? String(unbracketed.dropLast()) : unbracketed
        // `URL.host` decodes percent escapes, but the network stack maps the
        // name later: it drops invisible characters and folds full-width ones.
        // Compare only plain ASCII names; `:` is only for IPv6 literals.
        // International names arrive as punycode (`xn--`).
        let plainScalars = "abcdefghijklmnopqrstuvwxyz0123456789-._:".unicodeScalars
        guard host.unicodeScalars.allSatisfy({ plainScalars.contains($0) }),
              !host.contains(":") || isValidIPv6Literal(host) else {
            return true
        }
        guard !host.isEmpty,
              !host.hasSuffix("."),
              !host.hasPrefix("."),
              host != "localhost",
              host != "local",
              host != "internal",
              host != "home.arpa",
              host != "onion",
              !host.hasSuffix(".localhost"),
              !host.hasSuffix(".local"),
              !host.hasSuffix(".internal"),
              !host.hasSuffix(".home.arpa"),
              !isNonGlobalIPAddress(host) else {
            return true
        }
        if host.hasSuffix(".onion") {
            let label = String(host.dropLast(".onion".count))
            guard onionAllowed,
                  !label.isEmpty,
                  !label.hasSuffix(".") else {
                return true
            }
        }
        // Reject single-label / dotless hostnames (e.g. `intranet`, `metadata`,
        // `router`) while preserving valid global IPv6 literals.
        if !host.contains(".") {
            return !isValidIPv6Literal(host)
        }
        return false
    }

    private static func isValidIPv6Literal(_ host: String) -> Bool {
        #if canImport(Darwin)
        var addr6 = in6_addr()
        return host.withCString({ inet_pton(AF_INET6, $0, &addr6) }) == 1
        #else
        return host.contains(":")
        #endif
    }

    /// Detects legacy/non-dotted-decimal IPv4 notations (`0x7f000001`,
    /// `2130706433`, `0177.0.0.1`, `127.1`, `127.0.0.0x1`) that `inet_pton`
    /// rejects while Darwin's resolver (`inet_aton`/`getaddrinfo`) accepts.
    private static func parseLegacyIPv4(_ host: String) -> UInt32? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return nil }
        var values: [UInt64] = []
        values.reserveCapacity(parts.count)
        for part in parts {
            guard !part.isEmpty else { return nil }
            let parsed: UInt64?
            if part.hasPrefix("0x") || part.hasPrefix("0X") {
                let hex = part.dropFirst(2)
                parsed = hex.isEmpty ? nil : UInt64(hex, radix: 16)
            } else if part.count > 1 && part.first == "0" {
                let oct = part.dropFirst()
                parsed = UInt64(oct, radix: 8)
            } else {
                parsed = UInt64(part, radix: 10)
            }
            guard let v = parsed else { return nil }
            values.append(v)
        }
        switch values.count {
        case 1:
            guard values[0] <= UInt64(UInt32.max) else { return nil }
            return UInt32(values[0])
        case 2:
            guard values[0] <= 0xFF, values[1] <= 0x00FF_FFFF else { return nil }
            return (UInt32(values[0]) << 24) | UInt32(values[1])
        case 3:
            guard values[0] <= 0xFF, values[1] <= 0xFF, values[2] <= 0xFFFF else { return nil }
            return (UInt32(values[0]) << 24) | (UInt32(values[1]) << 16) | UInt32(values[2])
        case 4:
            guard values.allSatisfy({ $0 <= 0xFF }) else { return nil }
            return (UInt32(values[0]) << 24)
                | (UInt32(values[1]) << 16)
                | (UInt32(values[2]) << 8)
                | UInt32(values[3])
        default:
            return nil
        }
    }

    private static func isNonGlobalIPAddress(_ host: String) -> Bool {
        #if canImport(Darwin)
        var addr4 = in_addr()
        if host.withCString({ inet_pton(AF_INET, $0, &addr4) }) == 1 {
            return isNonGlobalIPv4(UInt32(bigEndian: addr4.s_addr))
        }
        if let legacyV4 = parseLegacyIPv4(host) {
            return isNonGlobalIPv4(legacyV4)
        }
        var addr6 = in6_addr()
        if host.withCString({ inet_pton(AF_INET6, $0, &addr6) }) == 1 {
            return withUnsafeBytes(of: &addr6) { bytes in
                guard bytes.count == 16 else { return true }
                // Unspecified (::), loopback (::1), and deprecated IPv4-compatible ::/96
                if bytes[0..<12].allSatisfy({ $0 == 0 }) {
                    return true
                }
                // IPv4-translated ::ffff:0:0:0/96 (RFC 2765)
                if bytes[0..<8].allSatisfy({ $0 == 0 })
                    && bytes[8] == 0xFF && bytes[9] == 0xFF
                    && bytes[10] == 0 && bytes[11] == 0 {
                    return true
                }
                // Discard-only 100::/64 (RFC 6666)
                if bytes[0] == 0x01 && bytes[1] == 0x00 && bytes[2..<8].allSatisfy({ $0 == 0 }) {
                    return true
                }
                // Local-use NAT64 64:ff9b:1::/48 (RFC 8215)
                if bytes[0] == 0x00 && bytes[1] == 0x64
                    && bytes[2] == 0xFF && bytes[3] == 0x9B
                    && bytes[4] == 0x00 && bytes[5] == 0x01 {
                    return true
                }
                // Unique local addresses fc00::/7
                if (bytes[0] & 0xFE) == 0xFC {
                    return true
                }
                // Link-local fe80::/10 and deprecated site-local fec0::/10
                if bytes[0] == 0xFE && ((bytes[1] & 0xC0) == 0x80 || (bytes[1] & 0xC0) == 0xC0) {
                    return true
                }
                // Multicast ff00::/8
                if bytes[0] == 0xFF {
                    return true
                }
                // Special 2001::/16 ranges: Teredo (2001::/32), benchmarking (2001:2::/48),
                // ORCHID (2001:10::/28), ORCHIDv2 (2001:20::/28), documentation (2001:db8::/32)
                if bytes[0] == 0x20 && bytes[1] == 0x01 {
                    if bytes[2] == 0x00 && bytes[3] == 0x00 {
                        return true
                    }
                    if bytes[2] == 0x00 && bytes[3] == 0x02 && bytes[4] == 0x00 && bytes[5] == 0x00 {
                        return true
                    }
                    if bytes[2] == 0x00 && ((bytes[3] & 0xF0) == 0x10 || (bytes[3] & 0xF0) == 0x20) {
                        return true
                    }
                    if bytes[2] == 0x0D && bytes[3] == 0xB8 {
                        return true
                    }
                }
                // IPv4-mapped IPv6 ::ffff:0:0/96
                let isIPv4Mapped = bytes[0..<10].allSatisfy { $0 == 0 }
                    && bytes[10] == 0xFF
                    && bytes[11] == 0xFF
                // NAT64 well-known prefix 64:ff9b::/96 (RFC 6052)
                let isNAT64WellKnown = bytes[0] == 0x00 && bytes[1] == 0x64
                    && bytes[2] == 0xFF && bytes[3] == 0x9B
                    && bytes[4..<12].allSatisfy { $0 == 0 }
                if isIPv4Mapped || isNAT64WellKnown {
                    let v4 = (UInt32(bytes[12]) << 24)
                        | (UInt32(bytes[13]) << 16)
                        | (UInt32(bytes[14]) << 8)
                        | UInt32(bytes[15])
                    return isNonGlobalIPv4(v4)
                }
                // 6to4 2002::/16 (embeds IPv4 in bytes 2..5)
                if bytes[0] == 0x20 && bytes[1] == 0x02 {
                    let v4 = (UInt32(bytes[2]) << 24)
                        | (UInt32(bytes[3]) << 16)
                        | (UInt32(bytes[4]) << 8)
                        | UInt32(bytes[5])
                    return isNonGlobalIPv4(v4)
                }
                return false
            }
        }
        return false
        #else
        if let legacyV4 = parseLegacyIPv4(host) {
            return isNonGlobalIPv4(legacyV4)
        }
        return host.hasPrefix("127.")
            || host.hasPrefix("10.")
            || host.hasPrefix("192.168.")
            || host.hasPrefix("169.254.")
            || host.hasPrefix("0.")
            || host == "::1"
            || host == "::"
        #endif
    }

    private static func isNonGlobalIPv4(_ ip: UInt32) -> Bool {
        let a = (ip >> 24) & 0xFF
        let b = (ip >> 16) & 0xFF
        let c = (ip >> 8) & 0xFF
        if a == 0 || a == 10 || a == 127 { return true }
        if a == 100 && (64...127).contains(b) { return true }      // 100.64.0.0/10 CGNAT
        if a == 169 && b == 254 { return true }                    // 169.254.0.0/16 link-local / metadata
        if a == 172 && (16...31).contains(b) { return true }       // 172.16.0.0/12 private
        if a == 192 && b == 0 && (c == 0 || c == 2) { return true } // 192.0.0.0/24, 192.0.2.0/24
        if a == 192 && b == 168 { return true }                    // 192.168.0.0/16 private
        if a == 198 && (b == 18 || b == 19) { return true }        // 198.18.0.0/15 benchmark
        if a == 198 && b == 51 && c == 100 { return true }         // 198.51.100.0/24 TEST-NET-2
        if a == 203 && b == 0 && c == 113 { return true }          // 203.0.113.0/24 TEST-NET-3
        if a >= 224 { return true }                                // 224.0.0.0/4 multicast + 240.0.0.0/4 reserved
        return false
    }

    /// Minimum committed NIP-13 leading-zero bit count required for a note to
    /// carry the verified-PoW feed badge or match the PoW feed filter.
    static let verifiedPoWThresholdBits = 8

    /// Passive read-only NIP-13 proof-of-work validator for inbound events.
    /// Returns the committed target difficulty if the event carries a valid
    /// `["nonce", <nonce>, <target>]` tag and its `idHex` meets at least that
    /// many leading zero bits; otherwise returns 0.
    static func validatedPoWDifficulty(idHex: String, tags: [[String]]) -> Int {
        guard let nonceTag = tags.first(where: { $0.count >= 3 && $0[0] == "nonce" }),
              let committed = Int(nonceTag[2]),
              committed > 0, committed <= 256 else {
            return 0
        }
        guard let idData = Data(hexString: idHex), idData.count == 32 else {
            return 0
        }
        var leadingZeros = 0
        for byte in idData {
            if byte == 0 {
                leadingZeros += 8
            } else {
                leadingZeros += byte.leadingZeroBitCount
                break
            }
        }
        return leadingZeros >= committed ? committed : 0
    }

    /// Create a persistent location note (kind 1: text note) tagged to a geohash.
    /// Supports optional NIP-40 expiration, urgency, teleport marker, NIP-10
    /// thread reply tags, NIP-92 `imeta` attachments, and extra tags.
    static func createGeohashTextNote(
        content: String,
        geohash: String,
        senderIdentity: NostrIdentity,
        nickname: String? = nil,
        expiresAt: Date? = nil,
        urgent: Bool = false,
        replyTo: ThreadReference? = nil,
        teleported: Bool = false,
        attachments: [MediaAttachment] = [],
        createdAt: Date = Date(),
        extraTags: [[String]] = []
    ) throws -> NostrEvent {
        var tags = geohashTextNoteTags(
            geohash: geohash,
            nickname: nickname,
            expiresAt: expiresAt,
            urgent: urgent,
            replyTo: replyTo,
            teleported: teleported
        )
        for attachment in attachments.prefix(maxAttachmentsPerNote) {
            tags.append(imetaTag(for: attachment))
        }
        if !extraTags.isEmpty {
            tags.append(contentsOf: extraTags)
        }
        let event = NostrEvent(
            pubkey: senderIdentity.publicKeyHex,
            createdAt: createdAt,
            kind: .textNote,
            tags: tags,
            content: content
        )
        let schnorrKey = try senderIdentity.schnorrSigningKey()
        return try event.sign(with: schnorrKey)
    }

    private static func geohashTextNoteTags(
        geohash: String,
        nickname: String?,
        expiresAt: Date?,
        urgent: Bool,
        replyTo: ThreadReference?,
        teleported: Bool
    ) -> [[String]] {
        var tags = [["g", geohash]]
        if let nickname = nickname?.trimmedOrNilIfEmpty {
            tags.append(["n", nickname])
        }
        if let expiresAt {
            tags.append(["expiration", String(Int(expiresAt.timeIntervalSince1970))])
        }
        if urgent {
            tags.append(["t", "urgent"])
        }
        if teleported {
            tags.append(["t", "teleport"])
        }
        if let replyTo, isValidHexIdentifier(replyTo.rootEventID) {
            tags.append(["e", replyTo.rootEventID, "", "root"])
            if let directReply = replyTo.replyEventID,
               directReply != replyTo.rootEventID,
               isValidHexIdentifier(directReply) {
                tags.append(["e", directReply, "", "reply"])
            }
            if let authorPubkey = replyTo.replyAuthorPubkey,
               isValidHexIdentifier(authorPubkey) {
                tags.append(["p", authorPubkey])
            }
        }
        return tags
    }

    /// Create a NIP-25 reaction (kind 7) targeting a note inside a geohash feed.
    /// Carries the place's `g` tag so the single per-place relay subscription
    /// receives both posts and reactions without extra Tor socket overhead.
    static func createGeohashReactionEvent(
        emoji: String,
        targetEventID: String,
        targetAuthorPubkey: String?,
        geohash: String,
        senderIdentity: NostrIdentity,
        createdAt: Date = Date()
    ) throws -> NostrEvent {
        let normalizedEmoji = normalizeReactionContent(emoji) ?? "❤️"
        var tags = [
            ["g", geohash],
            ["e", targetEventID.lowercased()]
        ]
        if let author = targetAuthorPubkey?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           isValidHexIdentifier(author) {
            tags.append(["p", author])
        }
        let event = NostrEvent(
            pubkey: senderIdentity.publicKeyHex,
            createdAt: createdAt,
            kind: .reaction,
            tags: tags,
            content: normalizedEmoji
        )
        let schnorrKey = try senderIdentity.schnorrSigningKey()
        return try event.sign(with: schnorrKey)
    }

    /// Parse a NIP-10 thread reference from a kind-1 note's tags.
    /// Prefers marked `e` tags (`root` / `reply`, ignoring `mention`); falls
    /// back to positional `e` tags when no markers are present.
    static func parseThreadReference(from tags: [[String]]) -> ThreadReference? {
        var markedRoot: String?
        var markedReply: String?
        var positionalEventIDs: [String] = []
        var replyAuthorPubkey: String?

        for tag in tags where tag.count >= 2 {
            let key = tag[0].lowercased()
            switch key {
            case "e":
                let candidate = tag[1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard isValidHexIdentifier(candidate) else { continue }
                let marker = tag.count >= 4
                    ? tag[3].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    : ""
                switch marker {
                case "root":
                    if markedRoot == nil { markedRoot = candidate }
                case "reply":
                    markedReply = candidate
                case "mention":
                    continue
                default:
                    positionalEventIDs.append(candidate)
                }
            case "p":
                let candidate = tag[1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if isValidHexIdentifier(candidate) {
                    replyAuthorPubkey = candidate
                }
            default:
                break
            }
        }

        if let root = markedRoot {
            return ThreadReference(
                rootEventID: root,
                replyEventID: markedReply,
                replyAuthorPubkey: replyAuthorPubkey
            )
        }
        if let replyOnly = markedReply {
            // Some clients emit only a single "reply" marker on direct replies.
            return ThreadReference(
                rootEventID: replyOnly,
                replyEventID: nil,
                replyAuthorPubkey: replyAuthorPubkey
            )
        }
        if let first = positionalEventIDs.first {
            let last = positionalEventIDs.count > 1 ? positionalEventIDs.last : nil
            return ThreadReference(
                rootEventID: first,
                replyEventID: last,
                replyAuthorPubkey: replyAuthorPubkey
            )
        }
        return nil
    }

    /// Parses a NIP-40 `expiration` tag value (Unix seconds) into a finite `Date`.
    /// Non-finite (`NaN`, `±Infinity`, overflow) and non-numeric strings return `nil`
    /// so malformed tags are ignored cleanly without poisoning expiry checks or timers.
    static func parseExpirationDate(from rawValue: String) -> Date? {
        guard let seconds = TimeInterval(rawValue), seconds.isFinite else {
            return nil
        }
        return Date(timeIntervalSince1970: seconds)
    }

    /// Parse a NIP-25 kind-7 reaction event into its target event ID (first
    /// valid `e` tag, ignoring any additional appended `e` tags) and normalized
    /// display emoji.
    static func parseReactionTarget(from event: NostrEvent) -> (targetEventID: String, emoji: String)? {
        guard event.kind == EventKind.reaction.rawValue,
              let emoji = normalizeReactionContent(event.content) else {
            return nil
        }
        for tag in event.tags where tag.count >= 2 && tag[0].lowercased() == "e" {
            let candidate = tag[1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if isValidHexIdentifier(candidate) {
                return (candidate, emoji)
            }
        }
        return nil
    }

    /// Normalizes NIP-25 reaction content: empty or `"+"` maps to `"❤️"`,
    /// `"-"` is ignored, and custom emoji strings are restricted to a single
    /// emoji grapheme cluster so arbitrary text cannot render as an emoji chip.
    static func normalizeReactionContent(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "+" {
            return "❤️"
        }
        if trimmed == "-" {
            return nil
        }
        guard trimmed.count == 1, trimmed.utf8.count <= 16 else {
            return nil
        }
        // Reject combining diacriticals/marks stacked onto emojis (which would let
        // a spammer mint millions of visually identical distinct reaction keys),
        // while keeping at most one U+FE0F per ZWJ emoji component (e.g. `❤️`, `🏳️‍⚧️`)
        // and one U+20E3 (combining enclosing keycap for `1️⃣`/`#️⃣`).
        var hasComponentBase = false
        var componentVariationSelectorCount = 0
        var keycapMarkCount = 0
        for scalar in trimmed.unicodeScalars {
            if scalar.value == 0x200D {
                guard hasComponentBase else { return nil }
                hasComponentBase = false
                componentVariationSelectorCount = 0
                continue
            }
            if scalar.value == 0xFE0F {
                guard hasComponentBase else { return nil }
                componentVariationSelectorCount += 1
                if componentVariationSelectorCount > 1 { return nil }
                continue
            }
            if scalar.value == 0x20E3 {
                guard hasComponentBase else { return nil }
                keycapMarkCount += 1
                if keycapMarkCount > 1 { return nil }
                continue
            }
            let category = scalar.properties.generalCategory
            if category == .nonspacingMark
                || category == .enclosingMark
                || category == .spacingMark {
                return nil
            }
            hasComponentBase = true
        }
        guard hasComponentBase else {
            return nil
        }
        let hasEmojiScalar = trimmed.unicodeScalars.contains { scalar in
            scalar.properties.isEmojiPresentation
                || (scalar.properties.isEmoji && !scalar.isASCII)
                || scalar.value == 0xFE0F
        }
        guard hasEmojiScalar else {
            return nil
        }
        return trimmed
    }

    /// Sanitized NIP-01 kind-0 profile metadata. Intentionally excludes remote
    /// avatar/banner URLs so reading profiles never triggers clearnet image
    /// fetches or IP leaks in Stealth Mode.
    struct ProfileMetadata: Codable, Equatable, Sendable {
        let name: String?
        let displayName: String?
        let about: String?
        let nip05: String?

        var preferredName: String? {
            displayName?.trimmedOrNilIfEmpty ?? name?.trimmedOrNilIfEmpty
        }

        private enum CodingKeys: String, CodingKey {
            case name
            case displayName = "display_name"
            case about
            case nip05
        }
    }

    /// Defensive upper bound on untrusted kind-0 metadata JSON content.
    static let maximumProfileMetadataBytes = 8 * 1024

    /// Create a signed NIP-01 kind-0 metadata event for an opt-in persistent
    /// Nostr public handle.
    static func createMetadataEvent(
        profile: ProfileMetadata,
        senderIdentity: NostrIdentity,
        createdAt: Date = Date()
    ) throws -> NostrEvent {
        var payload: [String: String] = [:]
        if let name = sanitizeMetadataField(profile.name, maxLength: 64, allowNewlines: false) {
            payload["name"] = name
        }
        if let displayName = sanitizeMetadataField(profile.displayName, maxLength: 64, allowNewlines: false) {
            payload["display_name"] = displayName
        }
        if let about = sanitizeMetadataField(profile.about, maxLength: 280, allowNewlines: true) {
            payload["about"] = about
        }
        if let nip05 = sanitizeMetadataField(profile.nip05, maxLength: 120, allowNewlines: false) {
            payload["nip05"] = nip05
        }
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes])
        let content = String(data: data, encoding: .utf8) ?? "{}"
        let event = NostrEvent(
            pubkey: senderIdentity.publicKeyHex,
            createdAt: createdAt,
            kind: .metadata,
            tags: [],
            content: content
        )
        let schnorrKey = try senderIdentity.schnorrSigningKey()
        return try event.sign(with: schnorrKey)
    }

    /// Parse and sanitize a NIP-01 kind-0 profile metadata event.
    static func parseMetadataEvent(_ event: NostrEvent) -> ProfileMetadata? {
        guard event.kind == EventKind.metadata.rawValue,
              event.content.utf8.count <= maximumProfileMetadataBytes,
              let data = event.content.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let name = sanitizeMetadataField(dict["name"] as? String, maxLength: 64, allowNewlines: false)
        let displayName = sanitizeMetadataField(dict["display_name"] as? String, maxLength: 64, allowNewlines: false)
        let about = sanitizeMetadataField(dict["about"] as? String, maxLength: 280, allowNewlines: true)
        let nip05 = sanitizeMetadataField(dict["nip05"] as? String, maxLength: 120, allowNewlines: false)
        guard name != nil || displayName != nil || about != nil || nip05 != nil else {
            return nil
        }
        return ProfileMetadata(
            name: name,
            displayName: displayName,
            about: about,
            nip05: nip05
        )
    }

    /// Create a global (non-geohash) kind-1 text note signed synchronously by a
    /// persistent public handle, with optional NIP-10 reply tags and NIP-92 `imeta`.
    static func createPublicTextNote(
        content: String,
        senderIdentity: NostrIdentity,
        nickname: String? = nil,
        expiresAt: Date? = nil,
        replyTo: ThreadReference? = nil,
        attachments: [MediaAttachment] = [],
        createdAt: Date = Date()
    ) throws -> NostrEvent {
        var tags: [[String]] = []
        if let nickname = nickname?.trimmedOrNilIfEmpty {
            tags.append(["n", nickname])
        }
        if let expiresAt {
            tags.append(["expiration", String(Int(expiresAt.timeIntervalSince1970))])
        }
        if let replyTo, isValidHexIdentifier(replyTo.rootEventID) {
            tags.append(["e", replyTo.rootEventID, "", "root"])
            if let directReply = replyTo.replyEventID,
               directReply != replyTo.rootEventID,
               isValidHexIdentifier(directReply) {
                tags.append(["e", directReply, "", "reply"])
            }
            if let authorPubkey = replyTo.replyAuthorPubkey,
               isValidHexIdentifier(authorPubkey) {
                tags.append(["p", authorPubkey])
            }
        }
        for attachment in attachments.prefix(maxAttachmentsPerNote) {
            tags.append(imetaTag(for: attachment))
        }
        let event = NostrEvent(
            pubkey: senderIdentity.publicKeyHex,
            createdAt: createdAt,
            kind: .textNote,
            tags: tags,
            content: content
        )
        let schnorrKey = try senderIdentity.schnorrSigningKey()
        return try event.sign(with: schnorrKey)
    }

    /// Decode either a 64-character hex pubkey or a `npub1...` Bech32 string
    /// into canonical lowercase 64-char hex.
    static func normalizePubkeyHex(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("npub1") {
            // BIP-173 forbids mixed case, so check before lowercasing hides it.
            // ASCII first: lowercasing folds characters such as U+212A into "k".
            guard trimmed.utf8.allSatisfy({ $0 < 128 }),
                  trimmed == lower || trimmed == trimmed.uppercased(),
                  let (hrp, data) = try? Bech32.decode(lower),
                  hrp == "npub",
                  data.count == 32 else {
                return nil
            }
            return data.hexEncodedString().lowercased()
        }
        guard lower.count == 64, isValidHexIdentifier(lower) else {
            return nil
        }
        return lower
    }

    private static func sanitizeMetadataField(_ raw: String?, maxLength: Int, allowNewlines: Bool) -> String? {
        guard let raw else { return nil }
        let disallowed = allowNewlines
            ? CharacterSet.controlCharacters.subtracting(.newlines)
            : CharacterSet.controlCharacters.union(.newlines)
        var cleaned = ""
        cleaned.unicodeScalars.append(contentsOf: raw.unicodeScalars.filter { !disallowed.contains($0) })
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        return String(cleaned.prefix(maxLength))
    }

    private static func isValidHexIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 64 else { return false }
        return value.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39)
                || (byte >= 0x61 && byte <= 0x66)
                || (byte >= 0x41 && byte <= 0x46)
        }
    }

    /// Create a NIP-09 deletion request for one of our own events. Relays that
    /// honor NIP-09 drop the referenced event; it must be signed by the same
    /// key that signed the original.
    static func createDeleteEvent(
        ofEventID eventID: String,
        senderIdentity: NostrIdentity,
        geohash: String? = nil
    ) throws -> NostrEvent {
        var tags: [[String]] = [["e", eventID]]
        if let geohash = geohash?.trimmedOrNilIfEmpty {
            tags.append(["g", geohash.lowercased()])
        }
        let event = NostrEvent(
            pubkey: senderIdentity.publicKeyHex,
            createdAt: Date(),
            kind: .deletion,
            tags: tags,
            content: ""
        )
        let schnorrKey = try senderIdentity.schnorrSigningKey()
        return try event.sign(with: schnorrKey)
    }

}
