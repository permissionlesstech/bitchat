//
// EmbeddedBitChatCodec.swift
// BitNostrCore
//
// Wire helpers for BitChat `bitchat1:` payloads embedded inside NIP-17 rumors:
// bounded zlib decompression, private-message TLV decoding, silent group
// telemetry detection, and favorite-control marker classification.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Compression
import Foundation

public enum EmbeddedBitChatCodec {
    /// Shared with the DM receiver: a marker followed by prose is chat text,
    /// not a favorite update. Only a colon can introduce a control payload.
    public static func isFavoriteControlContent(_ trimmed: String) -> Bool {
        trimmed == "[FAVORITED]"
            || trimmed.hasPrefix("[FAVORITED]:")
            || trimmed == "[UNFAVORITED]"
            || trimmed.hasPrefix("[UNFAVORITED]:")
    }

    public static func decompressEmbeddedPayload(
        _ payload: Data.SubSequence,
        version: UInt8,
        maxDecompressedBytes: Int
    ) -> Data? {
        let lengthFieldBytes: Int
        switch version {
        case 1: lengthFieldBytes = 2
        case 2: lengthFieldBytes = 4
        default: return nil
        }
        guard payload.count > lengthFieldBytes else { return nil }
        let start = payload.startIndex
        let originalSize: Int
        if version == 2 {
            originalSize = (Int(payload[start]) << 24)
                | (Int(payload[payload.index(start, offsetBy: 1)]) << 16)
                | (Int(payload[payload.index(start, offsetBy: 2)]) << 8)
                | Int(payload[payload.index(start, offsetBy: 3)])
        } else {
            originalSize = (Int(payload[start]) << 8) | Int(payload[payload.index(after: start)])
        }
        let compressedData = Data(payload[payload.index(start, offsetBy: lengthFieldBytes)...])
        let (maxAllowed, ratioOverflow) = compressedData.count.multipliedReportingOverflow(by: 32)
        guard originalSize > 0,
              originalSize <= maxDecompressedBytes,
              !compressedData.isEmpty,
              ratioOverflow || originalSize <= maxAllowed else {
            return nil
        }
        // Allocate one extra sentinel byte so streams expanding past `originalSize`
        // return `originalSize + 1` instead of silently truncating.
        var output = Data(count: originalSize + 1)
        let decodedSize = output.withUnsafeMutableBytes { dstRaw -> Int in
            guard let dstPtr = dstRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compressedData.withUnsafeBytes { srcRaw -> Int in
                guard let srcPtr = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(
                    dstPtr, originalSize + 1,
                    srcPtr, compressedData.count,
                    nil, COMPRESSION_ZLIB
                )
            }
        }
        guard decodedSize == originalSize else { return nil }
        output.count = originalSize
        return output
    }

    public static func decodePrivateMessageTLV(
        _ data: Data,
        maxPlaintextBytes: Int
    ) -> (messageID: String?, content: String?) {
        var idx = data.startIndex
        var messageID: String?
        var content: String?
        while idx < data.endIndex {
            guard data.distance(from: idx, to: data.endIndex) >= 2 else { break }
            let type = data[idx]
            let len: Int
            let valStart: Data.Index
            switch type {
            case 0x00, 0x01:
                len = Int(data[data.index(after: idx)])
                valStart = data.index(idx, offsetBy: 2)
            case 0x02:
                guard data.distance(from: idx, to: data.endIndex) >= 3 else { return (nil, nil) }
                let hi = Int(data[data.index(after: idx)])
                let lo = Int(data[data.index(idx, offsetBy: 2)])
                len = (hi << 8) | lo
                guard len <= maxPlaintextBytes else { return (nil, nil) }
                valStart = data.index(idx, offsetBy: 3)
            default:
                return (nil, nil)
            }
            guard data.distance(from: valStart, to: data.endIndex) >= len else { return (nil, nil) }
            let valEnd = data.index(valStart, offsetBy: len)
            if type == 0x00 {
                guard messageID == nil,
                      let decoded = String(data: data[valStart..<valEnd], encoding: .utf8),
                      !decoded.isEmpty else { return (nil, nil) }
                messageID = decoded
            } else if type == 0x01 || type == 0x02 {
                guard content == nil,
                      let decoded = String(data: data[valStart..<valEnd], encoding: .utf8) else { return (nil, nil) }
                content = decoded
            }
            idx = valEnd
        }
        guard let messageID, let content else { return (nil, nil) }
        return (messageID, content)
    }

    /// Last value of `type` in a group envelope or group state payload
    /// (`type: 1B || length: 2B || value`), which is the one the app's group
    /// message decoder keeps. With `length`, values of another size are
    /// skipped. Nil when the field is absent or the framing is malformed.
    public static func groupField(_ type: UInt8, length: Int? = nil, in data: Data) -> Data? {
        var found: Data?
        var idx = data.startIndex
        while idx < data.endIndex {
            guard data.distance(from: idx, to: data.endIndex) >= 3 else { return nil }
            let len = (Int(data[data.index(idx, offsetBy: 1)]) << 8) | Int(data[data.index(idx, offsetBy: 2)])
            let valStart = data.index(idx, offsetBy: 3)
            guard data.distance(from: valStart, to: data.endIndex) >= len else { return nil }
            let valEnd = data.index(valStart, offsetBy: len)
            if data[idx] == type, length == nil || length == len {
                found = Data(data[valStart..<valEnd])
            }
            idx = valEnd
        }
        return found
    }

    public static func isSilentGroupTelemetryEnvelope(_ data: Data) -> Bool {
        var idx = data.startIndex
        while idx < data.endIndex {
            guard data.distance(from: idx, to: data.endIndex) >= 3 else { return false }
            let type = data[idx]
            let len = (Int(data[data.index(idx, offsetBy: 1)]) << 8) | Int(data[data.index(idx, offsetBy: 2)])
            let valStart = data.index(idx, offsetBy: 3)
            guard data.distance(from: valStart, to: data.endIndex) >= len else { return false }
            let valEnd = data.index(valStart, offsetBy: len)
            if type == 0x05, len == 1, data[valStart] == 0x01 {
                return true
            }
            idx = valEnd
        }
        return false
    }
}
