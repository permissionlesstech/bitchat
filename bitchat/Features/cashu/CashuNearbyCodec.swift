//
// CashuNearbyCodec.swift
// bitchat
//
// The bytes of a nearby payment as the Cashu wallet app speaks them
// (docs/cashu-nearby.md): message bodies, the NUT-18 request and the emoji code.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CryptoKit
import Foundation

/// The body of one nearby message: type, length, value members.
struct CashuNearbyMessage: Equatable {
    enum Kind { case request, cancel, select, offer, token, receipt, verify }

    static let accepted: UInt8 = 1, rejected: UInt8 = 2
    /// Kept without the mint (docs/cashu-attestation.md): counted, or not counted until it is swapped.
    static let pending: UInt8 = 0xE1, unconfirmed: UInt8 = 0xE2
    static let started: UInt8 = 1, matched: UInt8 = 2, stopped: UInt8 = 3

    var id: String
    /// The request (request broadcast, offer) or the token.
    var text: String?
    var expires: Int64?
    var direct = false
    var status: UInt8?
    var amount: Int?
    var reason: UInt8?
    /// The 32 bytes of the emoji check: the payer's commitment in a `select`, the receiver's nonce
    /// in an `offer`, the payer's nonce in a `started` `verify`.
    var sas: Data?
    /// A token with evidence, in place of `text`: the payer's fresh key (33 bytes) and the NIP-44 payload.
    var key: Data?
    var payload: String?

    func encode(_ kind: Kind) -> Data? {
        let id = Data(self.id.utf8)
        guard (1...255).contains(id.count), sas == nil || sas?.count == 32 else { return nil }
        var out = Data([0x01, UInt8(id.count)]) + id
        func short(_ type: UInt8, _ value: [UInt8]) { out += [type, UInt8(value.count)] + value }
        func wide(_ value: Int) -> [UInt8] { (0..<8).map { UInt8(truncatingIfNeeded: value >> (56 - 8 * $0)) } }
        switch kind {
        case .token where key != nil || payload != nil:
            let sealed = Data((payload ?? "").utf8)
            guard text == nil, let key, key.count == 33, (1...0xFFFF).contains(sealed.count) else { return nil }
            out += [0xE1, 33] + key + [0xE2, UInt8(sealed.count >> 8), UInt8(sealed.count & 0xFF)] + sealed
        case .request, .offer, .token:
            let text = Data((self.text ?? "").utf8)
            guard (1...0xFFFF).contains(text.count) else { return nil }
            out += [0x02, UInt8(text.count >> 8), UInt8(text.count & 0xFF)] + text
            if kind == .request, let expires { short(0x03, wide(Int(expires))) }
            if kind == .offer, let sas { short(0x03, [UInt8](sas)) }
        case .receipt, .verify:
            guard let status else { return nil }
            short(0x02, [status])
            if kind == .receipt, let amount { short(0x03, wide(amount)) }
            if kind == .receipt, let reason { short(0x05, [reason]) }
            if kind == .verify, let sas {
                guard status == Self.started else { return nil }
                short(0x03, [UInt8](sas))
            }
        case .select:
            if let sas { short(0x02, [UInt8](sas)) }
            // Only for peers that advertise it: the wallet app drops a body with a member it does not know.
            if direct { short(0xE0, [1]) }
        case .cancel:
            break
        }
        return out
    }

    /// nil for a member this kind does not have, a wrong length or a missing required member.
    static func decode(_ kind: Kind, _ data: Data) -> CashuNearbyMessage? {
        let bytes = [UInt8](data)
        var message = CashuNearbyMessage(id: "")
        var at = 0
        while at < bytes.count {
            let type = bytes[at]
            let long = type == 0x02 && [.request, .offer, .token].contains(kind) || type == 0xE2 && kind == .token
            let head = long ? 3 : 2
            guard at + head <= bytes.count else { return nil }
            let length = long ? Int(bytes[at + 1]) << 8 | Int(bytes[at + 2]) : Int(bytes[at + 1])
            guard at + head + length <= bytes.count else { return nil }
            let value = Array(bytes[(at + head)..<(at + head + length)])
            at += head + length
            let number = value.count == 8 ? value.reduce(Int64(0)) { $0 << 8 | Int64($1) } : nil
            switch (type, kind) {
            case (0x01, _):
                guard let id = String(bytes: value, encoding: .utf8) else { return nil }
                message.id = id
            case (0x02, .request), (0x02, .offer), (0x02, .token):
                guard let text = String(bytes: value, encoding: .utf8) else { return nil }
                message.text = text
            case (0x02, .receipt) where value.count == 1 && [accepted, rejected, pending, unconfirmed].contains(value[0]),
                 (0x02, .verify) where value.count == 1 && (1...3).contains(value[0]):
                message.status = value[0]
            case (0x03, .request) where number != nil:
                message.expires = number
            case (0x03, .receipt) where (number ?? 0) > 0:
                message.amount = Int(number ?? 0)
            case (0x05, .receipt) where value.count == 1:
                message.reason = value[0] <= 5 ? value[0] : 0
            case (0x02, .select) where value.count == 32 && message.sas == nil,
                 (0x03, .offer) where value.count == 32 && message.sas == nil,
                 (0x03, .verify) where value.count == 32 && message.sas == nil:
                message.sas = Data(value)
            case (0xE0, .select) where value == [1]:
                message.direct = true
            case (0xE1, .token) where value.count == 33:
                message.key = Data(value)
            case (0xE2, .token):
                guard let payload = String(bytes: value, encoding: .utf8) else { return nil }
                message.payload = payload
            default:
                return nil
            }
        }
        func blank(_ text: String?) -> Bool { (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !blank(message.id) else { return nil }
        switch kind {
        case .request, .offer: return blank(message.text) ? nil : message
        case .token:
            // A token or evidence, never both.
            if message.key == nil, message.payload == nil { return blank(message.text) ? nil : message }
            return message.text == nil && message.key != nil && !blank(message.payload) ? message : nil
        case .receipt where [pending, unconfirmed].contains(message.status ?? 0): return message.amount == nil ? nil : message
        case .receipt: return message.status == nil ? nil : message
        // Only `started` reveals the nonce.
        case .verify: return message.status == nil || (message.sas != nil && message.status != started) ? nil : message
        case .select, .cancel: return message
        }
    }
}

/// NUT-XX's `att` option of a payment request: the receiver has no internet and asks for device evidence.
struct CashuAttOption: Equatable {
    /// The receiver's single-use secp256k1 key, compressed, lowercase hex: challenge and encryption key.
    var k: String
    /// Evidence formats the receiver can verify right now, by preference.
    var f: [String]
    /// The most the receiver counts on evidence alone.
    var mx: Int?
    /// Unix seconds after which the key is gone. bitchat receivers never set it: both sides time the exchange themselves.
    var exp: Int64?
}

/// A NUT-18 payment request, `creqA` + unpadded base64url CBOR, with the bitchat transport.
struct CashuNearbyRequest: Equatable {
    var id: String
    var amount: Int?
    var unit: String? = "sat"
    var singleUse: Bool?
    var mints: [String] = []
    var description: String?
    /// The receiver's Noise static key, lowercase hex. Without it the request cannot be paid over bitchat.
    var noiseKey: String?
    /// The receiver's Ed25519 announce key, lowercase hex.
    var signingKey: String?
    var att: CashuAttOption?

    /// The members in the order the wallet app writes them; `att` last.
    var encoded: String {
        var fields: [(String, RequestCBOR)] = [("i", .text(id))]
        if let amount, amount > 0 { fields.append(("a", .uint(UInt64(amount)))) }
        if let unit { fields.append(("u", .text(unit))) }
        if let singleUse { fields.append(("s", .bool(singleUse))) }
        if !mints.isEmpty { fields.append(("m", .array(mints.map(RequestCBOR.text)))) }
        if let description { fields.append(("d", .text(description))) }
        fields.append(("t", .array([.map([
            ("t", .text("bitchat")), ("a", .text(noiseKey ?? "")),
            ("g", .array([.array([.text("s"), .text(signingKey ?? "")])]))
        ])])))
        if let att {
            var option: [(String, RequestCBOR)] = [("k", .text(att.k)), ("f", .array(att.f.map(RequestCBOR.text)))]
            if let mx = att.mx { option.append(("mx", .uint(UInt64(max(0, mx))))) }
            if let exp = att.exp { option.append(("exp", .uint(UInt64(max(0, exp))))) }
            fields.append(("att", .map(option)))
        }
        var out = Data()
        RequestCBOR.map(fields).write(to: &out)
        return "creqA" + out.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    init(id: String, amount: Int? = nil, singleUse: Bool? = nil, mints: [String] = [], description: String? = nil,
         noiseKey: String? = nil, signingKey: String? = nil, att: CashuAttOption? = nil) {
        self.id = id
        self.amount = amount
        self.singleUse = singleUse
        self.mints = mints
        self.description = description
        self.noiseKey = noiseKey
        self.signingKey = signingKey
        self.att = att
    }

    /// Reads a request the way the wallet app does: members it does not know are ignored.
    init?(_ text: String) {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["cashu://", "cashu:"] where body.lowercased().hasPrefix(prefix) {
            body = String(body.dropFirst(prefix.count))
            break
        }
        guard body.lowercased().hasPrefix("creqa") else { return nil }
        var base64 = body.dropFirst(5).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard base64.count % 4 != 1 else { return nil }
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64) else { return nil }
        var reader = RequestCBOR.Reader(bytes: [UInt8](data))
        guard let root = reader.read(depth: 0), reader.at == reader.bytes.count, case .map(let entries) = root else { return nil }
        let map = Dictionary(entries, uniquingKeysWith: { $1 })
        id = map["i"]?.string ?? ""
        if let a = map["a"] {
            guard case .uint(let value) = a else { return nil }
            amount = Int(value)
        }
        unit = map["u"]?.string
        if case .bool(let single) = map["s"] { singleUse = single }
        if case .array(let items) = map["m"] { mints = items.compactMap(\.string) }
        description = map["d"]?.string
        if case .map(let entries)? = map["att"] {
            // An option without a usable key or a format cannot be paid: the request is not read at all.
            let option = Dictionary(entries, uniquingKeysWith: { $1 })
            guard let k = option["k"]?.string?.lowercased(), k.count == 66, Data(hexString: k)?.count == 33,
                  case .array(let formats)? = option["f"], !formats.compactMap(\.string).isEmpty else { return nil }
            att = CashuAttOption(k: k, f: formats.compactMap(\.string))
            for (name, value) in [("mx", option["mx"]), ("exp", option["exp"])] {
                guard let value else { continue }
                guard case .uint(let number) = value else { return nil }
                if name == "mx" { att?.mx = Int(number) } else { att?.exp = Int64(number) }
            }
        } else if map["att"] != nil {
            return nil
        }
        func key(_ value: RequestCBOR?) -> String? {
            guard let hex = value?.string?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  hex.count == 64, hex.allSatisfy(\.isHexDigit) else { return nil }
            return hex
        }
        guard case .array(let transports) = map["t"] else { return }
        for case .map(let entries) in transports {
            let transport = Dictionary(entries, uniquingKeysWith: { $1 })
            guard transport["t"]?.string?.lowercased() == "bitchat", let noise = key(transport["a"]) else { continue }
            noiseKey = noise
            if case .array(let tags) = transport["g"] {
                for case .array(let tag) in tags where tag.count >= 2 && tag[0].string == "s" {
                    guard let signing = key(tag[1]) else { continue }
                    signingKey = signing
                    break
                }
            }
            break
        }
    }
}

/// As much CBOR as a payment request needs. (`CBOR` reads App Attest objects.)
private indirect enum RequestCBOR {
    case uint(UInt64), text(String), bool(Bool), array([RequestCBOR]), map([(String, RequestCBOR)]), other

    var string: String? {
        if case .text(let text) = self { return text }
        return nil
    }

    func write(to out: inout Data) {
        func head(_ major: UInt8, _ n: UInt64) {
            let size = n < 24 ? 0 : n < 0x100 ? 1 : n < 0x1_0000 ? 2 : n < 0x1_0000_0000 ? 4 : 8
            out.append(major << 5 | (size == 0 ? UInt8(n) : size == 1 ? 24 : size == 2 ? 25 : size == 4 ? 26 : 27))
            for shift in stride(from: (size - 1) * 8, through: 0, by: -8) { out.append(UInt8(truncatingIfNeeded: n >> UInt64(shift))) }
        }
        switch self {
        case .uint(let n): head(0, n)
        case .text(let text):
            head(3, UInt64(text.utf8.count))
            out.append(contentsOf: text.utf8)
        case .bool(let value): out.append(value ? 0xF5 : 0xF4)
        case .array(let items):
            head(4, UInt64(items.count))
            items.forEach { $0.write(to: &out) }
        case .map(let entries):
            head(5, UInt64(entries.count))
            for (key, value) in entries {
                RequestCBOR.text(key).write(to: &out)
                value.write(to: &out)
            }
        case .other: out.append(0xF6)
        }
    }

    /// Bounded like the wallet app's reader: 16 levels, 256 items, no length past the input.
    struct Reader {
        let bytes: [UInt8]
        var at = 0

        private mutating func take(_ count: Int) -> ArraySlice<UInt8>? {
            guard count >= 0, count <= bytes.count - at else { return nil }
            at += count
            return bytes[(at - count)..<at]
        }

        private mutating func number(_ info: UInt8) -> UInt64? {
            if info < 24 { return UInt64(info) }
            guard (24...27).contains(info), let raw = take(1 << Int(info - 24)) else { return nil }
            let value = raw.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            return value <= UInt64(Int64.max) ? value : nil
        }

        mutating func read(depth: Int) -> RequestCBOR? {
            guard depth <= 16, let first = take(1)?.first else { return nil }
            let info = first & 0x1F
            switch first >> 5 {
            case 0:
                return number(info).map(RequestCBOR.uint)
            case 2:
                guard let length = number(info), take(Int(clamping: length)) != nil else { return nil }
                return .other
            case 3:
                guard let length = number(info), let raw = take(Int(clamping: length)) else { return nil }
                return String(bytes: raw, encoding: .utf8).map { .text($0) }
            case 4:
                guard let count = number(info), count <= 256, count <= UInt64(bytes.count - at) else { return nil }
                var items: [RequestCBOR] = []
                for _ in 0..<count {
                    guard let item = read(depth: depth + 1) else { return nil }
                    items.append(item)
                }
                return .array(items)
            case 5:
                guard let count = number(info), count <= 256, count * 2 <= UInt64(bytes.count - at) else { return nil }
                var entries: [(String, RequestCBOR)] = []
                for _ in 0..<count {
                    guard let key = read(depth: depth + 1), let value = read(depth: depth + 1) else { return nil }
                    // Only text keys mean something in a request.
                    if let key = key.string { entries.append((key, value)) }
                }
                return .map(entries)
            case 7:
                return info == 20 ? .bool(false) : info == 21 ? .bool(true) : info == 22 ? .other : nil
            default:
                return nil
            }
        }
    }
}

/// One of the four emojis both phones show when the payer checks who it is paying.
struct CashuNearbyEmoji: Equatable {
    let emoji: String
    let label: String

    /// What the payer sends before it has seen the receiver's nonce: it cannot pick its own to fit afterwards.
    /// `handshakeHash`: the final hash of the Noise session the `select` travels on.
    static func commitment(handshakeHash: Data, id: String, payerNonce: Data) -> Data {
        Data(SHA256.hash(data: Data("cashu-nearby-sas-commit-v2".utf8) + handshakeHash + payerNonce + Data(id.utf8)))
    }

    /// The four emojis both phones show: bound to the session, the request and one fresh nonce from each side.
    static func code(handshakeHash: Data, id: String, payerNonce: Data, receiverNonce: Data) -> [CashuNearbyEmoji] {
        SHA256.hash(data: Data("cashu-nearby-sas-v2".utf8) + handshakeHash + payerNonce + receiverNonce + Data(id.utf8))
            .prefix(4).map { list[Int($0)] }
    }

    static func nonce() -> Data { Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }) }
}
