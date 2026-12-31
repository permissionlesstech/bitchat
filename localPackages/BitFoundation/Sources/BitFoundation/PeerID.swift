//
// PeerID.swift
// BitFoundation
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import struct Foundation.Data
import struct Foundation.CharacterSet

public struct PeerID: Equatable, Hashable, Sendable {
    enum Constants {
        /// 16
        static let nostrConvKeyPrefixLength = 16
        /// 64
        fileprivate static let maxIDLength = 64
        /// 16
        fileprivate static let hexIDLength = 16 // 8 bytes = 16 hex chars
    }

    public enum Prefix: String, CaseIterable, Sendable {
        /// When no prefix is provided
        case empty = ""
        /// `"mesh:"`
        case mesh = "mesh:"
        /// `"name:"`
        case name = "name:"
        /// `"noise:"` (+ 64 characters hex)
        case noise = "noise:"
        /// `"nostr_"` (+ 16 characters hex)
        case geoDM = "nostr_"
        /// `"nostr:"` (+ 64 characters hex) — a location-channel sender,
        /// identified by their whole Nostr public key. Never a mesh peer.
        case geoChat = "nostr:"
        /// `"group_"` (+ 32 characters hex) — virtual conversation ID for a
        /// private group (16-byte group ID). Never routed to a single peer.
        case group = "group_"
        /// `"bridge:"` (+ 16 characters hex) — a sender reached across a mesh
        /// bridge, identified by their rendezvous Nostr pubkey. Not a
        /// routable mesh peer.
        case bridge = "bridge:"
    }

    public let prefix: Prefix

    /// Returns the actual value without any prefix
    public let bare: String

    /// Returns the full `id` value by combining `(prefix + bare)`
    public var id: String {
        prefix == .empty ? bare : (prefix.rawValue + bare)
    }

    // Fast path when caller guarantees `lowercaseBare` is already lowercase and stripped.
    @inline(__always)
    private init(knownPrefix: Prefix, lowercaseBare: String) {
        self.prefix = knownPrefix
        self.bare = lowercaseBare
    }

    // Private so the callers have to go through a convenience init
    private init(prefix: Prefix, bare: any StringProtocol) {
        self.prefix = prefix
        let utf8 = bare.utf8
        var needsLowercase = false
        for byte in utf8 {
            if (byte >= 65 && byte <= 90) || byte >= 128 {
                needsLowercase = true
                break
            }
        }
        if needsLowercase {
            self.bare = String(bare).lowercased()
        } else if let str = bare as? String {
            self.bare = str
        } else {
            self.bare = String(bare)
        }
    }
}

// MARK: - Convenience Inits

public extension PeerID {
    /// Convenience init to create GeoDM PeerID by appending `"nostr_"` to the first 16 characters of `pubKey`
    init(nostr_ pubKey: String) {
        self.init(prefix: .geoDM, bare: pubKey.prefix(Constants.nostrConvKeyPrefixLength))
    }

    /// Convenience init to create GeoChat PeerID by appending the whole `pubKey` to `"nostr:"`.
    ///
    /// The whole key and not a prefix of it: two different keys can begin
    /// with the same characters, and what is done to a sender (a direct
    /// message, a block) has to reach the key that signed their message.
    init(nostr pubKey: String) {
        self.init(prefix: .geoChat, bare: pubKey)
    }

    /// Convenience init to create a bridged-sender PeerID by appending
    /// `"bridge:"` to the first 16 characters of the rendezvous Nostr pubkey.
    init(bridge pubKey: String) {
        self.init(prefix: .bridge, bare: pubKey.prefix(Constants.nostrConvKeyPrefixLength))
    }

    /// Convenience init to create PeerID from String/Substring by splitting it into prefix and bare parts
    init(str: any StringProtocol) {
        if let firstByte = str.utf8.first {
            // Fast first-byte dispatch avoids scanning all 7 prefixes for hex IDs (0-9, a-f, A-F).
            switch firstByte {
            case UInt8(ascii: "m"):
                if str.hasPrefix("mesh:") {
                    self.init(prefix: .mesh, bare: str.dropFirst(5))
                    return
                }
            case UInt8(ascii: "n"):
                if str.hasPrefix("name:") {
                    self.init(prefix: .name, bare: str.dropFirst(5))
                    return
                } else if str.hasPrefix("noise:") {
                    self.init(prefix: .noise, bare: str.dropFirst(6))
                    return
                } else if str.hasPrefix("nostr_") {
                    self.init(prefix: .geoDM, bare: str.dropFirst(6))
                    return
                } else if str.hasPrefix("nostr:") {
                    self.init(prefix: .geoChat, bare: str.dropFirst(6))
                    return
                }
            case UInt8(ascii: "g"):
                if str.hasPrefix("group_") {
                    self.init(prefix: .group, bare: str.dropFirst(6))
                    return
                }
            case UInt8(ascii: "b"):
                if str.hasPrefix("bridge:") {
                    self.init(prefix: .bridge, bare: str.dropFirst(7))
                    return
                }
            default:
                break
            }
        }
        self.init(prefix: .empty, bare: str)
    }

    /// Convenience init to handle `Optional<String>`
    init?(str: (any StringProtocol)?) {
        guard let str else { return nil }
        self.init(str: str)
    }

    /// Convenience init to create PeerID by converting Data to String
    init?(data: Data) {
        self.init(str: String(data: data, encoding: .utf8))
    }

    /// Convenience init to "hide" hex-encoding implementation detail
    init(hexData: Data) {
        self.init(knownPrefix: .empty, lowercaseBare: hexData.hexEncodedString())
    }

    /// Convenience init to "hide" hex-encoding implementation detail
    init?(hexData: Data?) {
        guard let hexData else { return nil }
        self.init(hexData: hexData)
    }
}

// MARK: - Group Conversation Helpers

public extension PeerID {
    /// Convenience init to create a virtual group conversation PeerID from a
    /// 16-byte group ID ("group_" + 32 hex characters).
    init(groupID: Data) {
        self.init(knownPrefix: .group, lowercaseBare: groupID.hexEncodedString())
    }

    /// The 16-byte group ID behind a "group_" PeerID, if this is one.
    var groupIDData: Data? {
        guard isGroup, bare.utf8.count == 32 else { return nil }
        return Data(hexString: bare)
    }
}

// MARK: - Noise Public Key Helpers

public extension PeerID {
    /// Derive the stable 16-hex peer ID from a Noise static public key
    init(publicKey: Data) {
        self.init(knownPrefix: .empty, lowercaseBare: publicKey.sha256PrefixHex(bytes: 8))
    }

    /// Returns a 16-hex short peer ID derived from a 64-hex Noise public key if needed
    func toShort() -> PeerID {
        if let noiseKey {
            return PeerID(publicKey: noiseKey)
        }
        return self
    }
}

// MARK: - Codable

extension PeerID: Codable {
    public init(from decoder: any Decoder) throws {
        self.init(str: try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(id)
    }
}

// MARK: - Helpers

public extension PeerID {
    var isEmpty: Bool {
        id.isEmpty
    }

    /// Returns true if `id` starts with "`nostr:`"
    var isGeoChat: Bool {
        prefix == .geoChat
    }

    /// Returns true if `id` starts with "`nostr_`"
    var isGeoDM: Bool {
        prefix == .geoDM
    }

    /// Returns true if `id` starts with "`group_`"
    var isGroup: Bool {
        prefix == .group
    }

    /// Returns true if `id` starts with "`bridge:`"
    var isBridge: Bool {
        prefix == .bridge
    }

    func toPercentEncoded() -> String {
        id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
    }
}

public extension PeerID {
    var routingData: Data? {
        // A location-channel sender is a Nostr key, with no route on the mesh.
        guard prefix != .geoChat else { return nil }
        let len = bare.utf8.count
        if len == Constants.hexIDLength {
            return Data(hexString: bare)
        }
        if len == Constants.maxIDLength, let keyData = Data(hexString: bare) {
            return keyData.sha256PrefixBytes(8)
        }
        // Fallback for odd prefixed / non-standard hex shapes (e.g. "0x..." padded)
        if prefix == .empty, let direct = Data(hexString: bare) {
            return direct
        }
        if let bareData = Data(hexString: bare), bareData.count == 8 {
            return bareData
        }
        let short = toShort()
        return Data(hexString: short.id)
    }

    init?(routingData: Data) {
        guard routingData.count == 8 else { return nil }
        self.init(hexData: routingData)
    }
}

// MARK: - Validation

private let peerIDValidCharsetInverted: CharacterSet = CharacterSet.alphanumerics
    .union(CharacterSet(charactersIn: "-_"))
    .inverted

public extension PeerID {
    /// Validates a peer ID from any source (short 16-hex, full 64-hex, or internal alnum/-/_ up to 64)
    var isValid: Bool {
        if prefix != .empty {
            return PeerID(str: bare).isValid
        }

        // Accept short routing IDs (exact 16-hex) or Full Noise key hex (exact 64-hex)
        if isShort || isNoiseKeyHex {
            return true
        }

        let utf8Count = bare.utf8.count
        // If length equals short or full but isn't valid hex, reject
        if utf8Count == Constants.hexIDLength || utf8Count == Constants.maxIDLength {
            return false
        }

        guard !bare.isEmpty else { return false }

        // Fast ASCII path (avoids CharacterSet / NSString bridging for >99% of peer IDs)
        var allASCII = true
        for byte in bare.utf8 {
            if byte >= 128 {
                allASCII = false
                break
            }
            let isAlnumOrDash = (byte >= 48 && byte <= 57) // 0-9
                || (byte >= 97 && byte <= 122)             // a-z
                || (byte >= 65 && byte <= 90)              // A-Z
                || byte == 45 || byte == 95                // - or _
            if !isAlnumOrDash {
                return false
            }
        }
        if allASCII {
            return utf8Count < Constants.maxIDLength
        }

        // Internal format: alphanumeric + dash/underscore up to 63 (not 16 or 64)
        let charCount = bare.count
        if charCount == Constants.hexIDLength || charCount == Constants.maxIDLength {
            return false
        }
        return charCount < Constants.maxIDLength &&
               bare.rangeOfCharacter(from: peerIDValidCharsetInverted) == nil
    }

    /// Returns true if the `bare` id is all hex
    var isHex: Bool {
        for byte in bare.utf8 {
            let valid = (byte >= 48 && byte <= 57) // 0-9
                || (byte >= 97 && byte <= 102)     // a-f
                || (byte >= 65 && byte <= 70)      // A-F
            if !valid { return false }
        }
        return true
    }

    /// Short routing IDs (exact 16-hex)
    var isShort: Bool {
        bare.utf8.count == Constants.hexIDLength && isHex
    }

    /// Full Noise key hex (exact 64-hex). A location-channel sender ID is as
    /// long, but holds a Nostr key.
    var isNoiseKeyHex: Bool {
        prefix != .geoChat && bare.utf8.count == Constants.maxIDLength && isHex
    }

    /// Full Noise key (exact 64-hex) as Data
    var noiseKey: Data? {
        guard prefix != .geoChat, bare.utf8.count == Constants.maxIDLength else { return nil }
        return Data(hexString: bare)
    }
}

// MARK: - Comparable

extension PeerID: Comparable {
    public static func < (lhs: PeerID, rhs: PeerID) -> Bool {
        lhs.id < rhs.id
    }
}

// MARK: - CustomStringConvertible

extension PeerID: CustomStringConvertible {
    /// So it returns the actual `id` like before even inside another String
    public var description: String {
        id
    }
}
