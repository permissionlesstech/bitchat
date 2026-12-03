//
// CashuCBORReader.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation

/// Reads the definite-length CBOR used by Cashu V4 tokens.
struct CashuCBORReader {
    enum Mode {
        case chat
        case wallet
    }

    enum Value {
        case uint(UInt64)
        case bytes(Data)
        case text(String, utf8: ArraySlice<UInt8>)
        case array([Value])
        case map([(Value, Value)])
        case other
    }

    private let bytes: [UInt8]
    private var offset = 0
    private var itemsRemaining: Int
    private let maxDepth: Int
    private let maxContainerCount: UInt64
    private let retainsByteStrings: Bool

    init(data: Data, mode: Mode) {
        bytes = Array(data)
        retainsByteStrings = mode == .wallet
        switch mode {
        case .chat:
            itemsRemaining = 50_000
            maxDepth = 15
            maxContainerCount = 10_000
        case .wallet:
            // Up to 256 V4 proofs with NUT-12 DLEQ (`e`, `s`, `r`) consume 15 CBOR items
            // per proof (plus up to 5 items per keyset group and root metadata), so 8,192
            // comfortably accommodates every valid 256-proof token while bounding DoS cost.
            itemsRemaining = 8_192
            maxDepth = 12
            maxContainerCount = 2_048
        }
    }

    mutating func readCompleteValue() -> Value? {
        guard let value = readValue(depth: 0), offset == bytes.count else { return nil }
        return value
    }

    private mutating func readValue(depth: Int) -> Value? {
        guard depth <= maxDepth, itemsRemaining > 0, offset < bytes.count else { return nil }
        itemsRemaining -= 1
        let initial = bytes[offset]
        offset += 1
        guard let argument = readArgument(initial & 0x1F) else { return nil }

        switch initial >> 5 {
        case 0:
            return .uint(argument)
        case 2:
            guard let raw = readBytes(count: argument) else { return nil }
            return retainsByteStrings ? .bytes(Data(raw)) : .other
        case 3:
            guard let raw = readBytes(count: argument),
                  let text = String(bytes: raw, encoding: .utf8) else { return nil }
            return .text(text, utf8: raw)
        case 4:
            guard argument <= maxContainerCount, argument <= UInt64(itemsRemaining) else { return nil }
            var items: [Value] = []
            items.reserveCapacity(Int(min(argument, 64)))
            for _ in 0..<argument {
                guard let item = readValue(depth: depth + 1) else { return nil }
                items.append(item)
            }
            return .array(items)
        case 5:
            guard argument <= maxContainerCount, argument <= UInt64(itemsRemaining / 2) else { return nil }
            var pairs: [(Value, Value)] = []
            var textKeys: Set<ArraySlice<UInt8>> = []
            pairs.reserveCapacity(Int(min(argument, 64)))
            for _ in 0..<argument {
                guard let key = readValue(depth: depth + 1),
                      let value = readValue(depth: depth + 1) else { return nil }
                // CBOR compares text keys by their bytes, independent of Swift's Unicode equality.
                if case .text(_, let utf8) = key, !textKeys.insert(utf8).inserted { return nil }
                pairs.append((key, value))
            }
            return .map(pairs)
        case 6:
            // Validate and bound the tagged item, but never unwrap tags into Cashu protocol fields.
            guard readValue(depth: depth + 1) != nil else { return nil }
            return .other
        default:
            // Negative integers and simple values are not used in Cashu token summaries or proofs.
            return .other
        }
    }

    private mutating func readArgument(_ additionalInfo: UInt8) -> UInt64? {
        let width: Int
        switch additionalInfo {
        case 0...23: return UInt64(additionalInfo)
        case 24: width = 1
        case 25: width = 2
        case 26: width = 4
        case 27: width = 8
        default: return nil
        }
        guard let raw = readBytes(count: UInt64(width)) else { return nil }
        return raw.reduce(0) { ($0 << 8) | UInt64($1) }
    }

    private mutating func readBytes(count: UInt64) -> ArraySlice<UInt8>? {
        guard count <= UInt64(bytes.count - offset) else { return nil }
        let start = offset
        offset += Int(count)
        return bytes[start..<offset]
    }
}
