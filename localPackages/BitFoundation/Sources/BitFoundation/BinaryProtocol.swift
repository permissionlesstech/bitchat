//
// BinaryProtocol.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

///
/// # BinaryProtocol
///
/// Low-level binary encoding and decoding for BitChat protocol messages.
/// Optimized for Bluetooth LE's limited bandwidth and MTU constraints.
///
/// ## Overview
/// BinaryProtocol implements an efficient binary wire format that minimizes
/// overhead while maintaining extensibility. It handles:
/// - Compact binary encoding with fixed headers
/// - Optional field support via flags
/// - Automatic compression for large payloads
/// - Endianness handling for cross-platform compatibility
///
/// ## Wire Format
/// ```
/// Header (Fixed 14 bytes for v1, 16 bytes for v2):
/// +--------+------+-----+-----------+-------+------------------+
/// |Version | Type | TTL | Timestamp | Flags | PayloadLength    |
/// |1 byte  |1 byte|1byte| 8 bytes   | 1 byte| 2 or 4 bytes     |
/// +--------+------+-----+-----------+-------+------------------+
///
/// Variable sections:
/// +----------+-------------+---------+------------+
/// | SenderID | RecipientID | Payload | Signature  |
/// | 8 bytes  | 8 bytes*    | Variable| 64 bytes*  |
/// +----------+-------------+---------+------------+
/// * Optional fields based on flags
/// ```
///
/// ## Design Rationale
/// The protocol is designed for:
/// - **Efficiency**: Minimal overhead for small messages
/// - **Flexibility**: Optional fields via flag bits
/// - **Compatibility**: Network byte order (big-endian)
/// - **Performance**: Zero-copy where possible
///
/// ## Compression Strategy
/// - Automatic compression for payloads > 256 bytes
/// - zlib compression for broad compatibility on Apple platforms
/// - Original size stored for decompression; decoded payloads, compressed or
///   not, are capped per message type (see `PacketPayloadLimits`)
/// - Flag bit indicates compressed payload
///
/// ## Flag Bits
/// - Bit 0: Has recipient ID (directed message)
/// - Bit 1: Has signature (authenticated message)
/// - Bit 2: Is compressed (zlib compression applied)
/// - Bits 3-7: Reserved for future use
///
/// ## Size Constraints
/// - Maximum packet size: 65,535 bytes (16-bit length field)
/// - Typical packet size: < 512 bytes (BLE MTU)
/// - Minimum packet size: 21 bytes (header + sender ID)
///
/// ## Encoding Process
/// 1. Construct header with fixed fields
/// 2. Set appropriate flags
/// 3. Compress payload if beneficial
/// 4. Append variable-length fields
/// 5. Calculate and append signature if needed
///
/// ## Decoding Process
/// 1. Validate minimum packet size
/// 2. Parse fixed header
/// 3. Extract flags and determine field presence
/// 4. Parse variable fields based on flags
/// 5. Decompress payload if compressed
/// 6. Verify signature if present
///
/// ## Error Handling
/// - Graceful handling of malformed packets
/// - Clear error messages for debugging
/// - No crashes on invalid input
/// - Logging of protocol violations
///
/// ## Performance Notes
/// - Allocation-free for small messages
/// - Streaming support for large payloads
/// - Efficient bit manipulation
/// - Platform-optimized byte swapping
///

import struct Foundation.Data
private import BitLogger

/// Implements binary encoding and decoding for BitChat protocol messages.
/// Provides static methods for converting between BitchatPacket objects and
/// their binary wire format representation.
/// - Note: All multi-byte values use network byte order (big-endian)
public struct BinaryProtocol {
    public static let v1HeaderSize = 14
    static let v2HeaderSize = 16
    public static let senderIDSize = 8
    public static let recipientIDSize = 8
    public static let signatureSize = 64

    // Field offsets within packet header
    public struct Offsets {
        public static let flags = 11  // After version(1) + type(1) + ttl(1) + timestamp(8)
    }

    public static func headerSize(for version: UInt8) -> Int? {
        switch version {
        case 1: return v1HeaderSize
        case 2: return v2HeaderSize
        default: return nil
        }
    }

    public enum FrameLengthCheck: Equatable {
        case incomplete
        case invalid
        case length(Int)
    }

    /// Inspects a wire-format buffer prefix and computes the expected total
    /// unpadded frame length without decoding or decompressing the payload.
    public static func expectedFrameLength(for data: Data) -> FrameLengthCheck {
        guard data.count >= v1HeaderSize + senderIDSize else {
            return .incomplete
        }
        let start = data.startIndex
        let version = data[start]
        guard let headerSize = headerSize(for: version) else {
            return .invalid
        }
        let framePrefix = headerSize + senderIDSize
        guard data.count >= framePrefix else {
            return .incomplete
        }

        let flags = data[start + Offsets.flags]
        let hasRecipient = (flags & Flags.hasRecipient) != 0
        let hasSignature = (flags & Flags.hasSignature) != 0
        let isCompressed = (flags & Flags.isCompressed) != 0
        let hasRoute = (version >= 2) && (flags & Flags.hasRoute) != 0

        let lenStart = start + Offsets.flags + 1
        let payloadLength: Int
        if version == 2 {
            let b0 = UInt32(data[lenStart]) << 24
            let b1 = UInt32(data[lenStart + 1]) << 16
            let b2 = UInt32(data[lenStart + 2]) << 8
            let b3 = UInt32(data[lenStart + 3])
            payloadLength = Int(b0 | b1 | b2 | b3)
        } else {
            let b0 = UInt16(data[lenStart]) << 8
            let b1 = UInt16(data[lenStart + 1])
            payloadLength = Int(b0 | b1)
        }

        if isCompressed, payloadLength < lengthFieldSize(for: version) {
            return .invalid
        }

        var required = framePrefix + (hasRecipient ? recipientIDSize : 0)
        if hasRoute {
            guard data.count > required else { return .incomplete }
            let routeCount = Int(data[start + required])
            required += 1 + routeCount * senderIDSize
        }
        let (withPayload, payloadOverflow) = required.addingReportingOverflow(payloadLength)
        guard !payloadOverflow else { return .invalid }
        let (total, sigOverflow) = withPayload.addingReportingOverflow(hasSignature ? signatureSize : 0)
        guard !sigOverflow, total > 0 else { return .invalid }
        return .length(total)
    }

    private static func lengthFieldSize(for version: UInt8) -> Int {
        return version == 2 ? 4 : 2
    }
    
    public struct Flags {
        public static let hasRecipient: UInt8 = 0x01
        public static let hasSignature: UInt8 = 0x02
        public static let isCompressed: UInt8 = 0x04
        public static let hasRoute: UInt8 = 0x08
        static let isRSR: UInt8 = 0x10
    }
    
    // Encode BitchatPacket to binary format
    static func encode(_ packet: BitchatPacket, padding: Bool = true) -> Data? {
        let version = packet.version
        guard version == 1 || version == 2 else { return nil }

        // Preserve the received wire payload encoding when re-encoding a decoded
        // packet (for signature verification or relay) so cross-platform DEFLATE
        // differences and differing compression decisions never alter the signed
        // bytes. Newly constructed packets (`wirePayload == nil`) compress as usual.
        var payload = packet.payload
        var isCompressed = false
        var originalPayloadSize: Int?
        switch packet.wirePayload {
        case .compressed(let compressedPayload):
            let maxRepresentable = version == 2 ? Int(UInt32.max) : Int(UInt16.max)
            guard !compressedPayload.isEmpty, payload.count <= maxRepresentable else { return nil }
            originalPayloadSize = payload.count
            payload = compressedPayload
            isCompressed = true
        case .uncompressed:
            break
        case .none:
            if CompressionUtil.shouldCompress(payload) {
                // Only compress when we can represent the original length in the outbound frame
                // and the compressed ratio stays within the decoder's per-type deflate cap.
                let maxRepresentable = version == 2 ? Int(UInt32.max) : Int(UInt16.max)
                let maxDeflateRatio = PacketPayloadLimits.maxDeflateRatio(forType: packet.type)
                if payload.count <= maxRepresentable,
                   let compressedPayload = CompressionUtil.compress(payload),
                   !compressedPayload.isEmpty {
                    let (maxAllowed, overflow) = compressedPayload.count.multipliedReportingOverflow(by: maxDeflateRatio)
                    if overflow || payload.count <= maxAllowed {
                        originalPayloadSize = payload.count
                        payload = compressedPayload
                        isCompressed = true
                    }
                }
            }
        }

        let lengthFieldBytes = lengthFieldSize(for: version)
        
        // Route is only supported for v2+ packets (per SOURCE_ROUTING.md spec)
        let originalRoute: [Data] = (version >= 2) ? (packet.route ?? []) : []
        let hasRoute = !originalRoute.isEmpty
        if hasRoute {
            guard originalRoute.count <= 255 else { return nil }
            for hop in originalRoute where hop.isEmpty { return nil }
        }

        let routeLength = hasRoute ? 1 + originalRoute.count * senderIDSize : 0
        let originalSizeFieldBytes = isCompressed ? lengthFieldBytes : 0
        // payloadLength in header is payload-only (does NOT include route bytes)
        let payloadDataSize = payload.count + originalSizeFieldBytes

        if version == 1 && payloadDataSize > Int(UInt16.max) { return nil }
        if version == 2 && payloadDataSize > Int(UInt32.max) { return nil }

        guard let headerSize = headerSize(for: version) else { return nil }
        let estimatedHeader = headerSize + senderIDSize + (packet.recipientID == nil ? 0 : recipientIDSize) + routeLength
        let estimatedPayload = payloadDataSize
        let estimatedSignature = (packet.signature == nil ? 0 : signatureSize)
        var data = Data()
        data.reserveCapacity(estimatedHeader + estimatedPayload + estimatedSignature + 255)

        data.append(version)
        data.append(packet.type)
        data.append(packet.ttl)

        var tsBE = packet.timestamp.bigEndian
        withUnsafeBytes(of: &tsBE) { data.append($0.bindMemory(to: UInt8.self)) }

        var flags: UInt8 = 0
        if packet.recipientID != nil { flags |= Flags.hasRecipient }
        if packet.signature != nil { flags |= Flags.hasSignature }
        if isCompressed { flags |= Flags.isCompressed }
        // HAS_ROUTE is only valid for v2+ packets
        if hasRoute && version >= 2 { flags |= Flags.hasRoute }
        if packet.isRSR { flags |= Flags.isRSR }
        data.append(flags)
        
        if version == 2 {
            var lengthBE = UInt32(payloadDataSize).bigEndian
            withUnsafeBytes(of: &lengthBE) { data.append($0.bindMemory(to: UInt8.self)) }
        } else {
            var lengthBE = UInt16(payloadDataSize).bigEndian
            withUnsafeBytes(of: &lengthBE) { data.append($0.bindMemory(to: UInt8.self)) }
        }

        let senderBytes = packet.senderID.prefix(senderIDSize)
        data.append(senderBytes)
        if senderBytes.count < senderIDSize {
            data.count += senderIDSize - senderBytes.count
        }

        if let recipientID = packet.recipientID {
            let recipientBytes = recipientID.prefix(recipientIDSize)
            data.append(recipientBytes)
            if recipientBytes.count < recipientIDSize {
                data.count += recipientIDSize - recipientBytes.count
            }
        }

        if hasRoute {
            data.append(UInt8(originalRoute.count))
            for hop in originalRoute {
                let hopBytes = hop.prefix(senderIDSize)
                data.append(hopBytes)
                if hopBytes.count < senderIDSize {
                    data.count += senderIDSize - hopBytes.count
                }
            }
        }

        if isCompressed, let originalSize = originalPayloadSize {
            if version == 2 {
                var valueBE = UInt32(originalSize).bigEndian
                withUnsafeBytes(of: &valueBE) { data.append($0.bindMemory(to: UInt8.self)) }
            } else {
                var valueBE = UInt16(originalSize).bigEndian
                withUnsafeBytes(of: &valueBE) { data.append($0.bindMemory(to: UInt8.self)) }
            }
        }
        data.append(payload)

        if let signature = packet.signature {
            data.append(signature.prefix(signatureSize))
        }

        if padding {
            let optimalSize = MessagePadding.optimalBlockSize(for: data.count)
            MessagePadding.padInPlace(&data, toSize: optimalSize)
        }
        return data
    }
    
    // Decode binary data to BitchatPacket
    public static func decode(_ data: Data) -> BitchatPacket? {
        // Try decode as-is first (robust when padding wasn't applied)
        if let pkt = decodeCore(data, validCount: data.count) { return pkt }
        // If that fails, try after computing unpadded length without copying
        guard let unpaddedCount = MessagePadding.unpaddedCount(for: data) else { return nil }
        return decodeCore(data, validCount: unpaddedCount)
    }

    // Core decoding implementation used by decode(_:) with and without padding removal
    private static func decodeCore(_ raw: Data, validCount: Int) -> BitchatPacket? {
        guard validCount >= v1HeaderSize + senderIDSize else { return nil }

        return raw.withUnsafeBytes { (buf: UnsafeRawBufferPointer) -> BitchatPacket? in
            guard let base = buf.baseAddress, validCount <= buf.count else { return nil }
            let bytes = base.assumingMemoryBound(to: UInt8.self)

            let version = bytes[0]
            guard version == 1 || version == 2 else { return nil }
            let lengthFieldBytes = version == 2 ? 4 : 2
            let headerSize = version == 2 ? v2HeaderSize : v1HeaderSize
            guard validCount >= headerSize + senderIDSize else { return nil }

            let type = bytes[1]
            let ttl = bytes[2]
            let timestamp = buf.loadUnaligned(fromByteOffset: 3, as: UInt64.self).bigEndian
            let flags = bytes[11]

            let hasRecipient = (flags & Flags.hasRecipient) != 0
            let hasSignature = (flags & Flags.hasSignature) != 0
            let isCompressed = (flags & Flags.isCompressed) != 0
            // HAS_ROUTE is only valid for v2+ packets; ignore the flag for v1
            let hasRoute = (version >= 2) && (flags & Flags.hasRoute) != 0
            let isRSR = (flags & Flags.isRSR) != 0

            let payloadLength: Int
            var offset: Int
            if version == 2 {
                payloadLength = Int(buf.loadUnaligned(fromByteOffset: 12, as: UInt32.self).bigEndian)
                offset = 16
            } else {
                payloadLength = Int(buf.loadUnaligned(fromByteOffset: 12, as: UInt16.self).bigEndian)
                offset = 14
            }

            guard payloadLength >= 0 else { return nil }

            let senderOffset = offset
            offset &+= senderIDSize

            let recipientOffset = offset
            if hasRecipient {
                guard offset &+ recipientIDSize <= validCount else { return nil }
                offset &+= recipientIDSize
            }

            // Route (optional, v2+ only): route bytes are NOT included in payloadLength
            var routeCount = 0
            var routeHopsOffset = 0
            if hasRoute {
                guard offset < validCount else { return nil }
                routeCount = Int(bytes[offset])
                offset &+= 1
                routeHopsOffset = offset
                if routeCount > 0 {
                    let routeBytes = routeCount &* senderIDSize
                    guard offset &+ routeBytes <= validCount else { return nil }
                    offset &+= routeBytes
                }
            }

            // Require `validCount` to match the exact unpadded frame length before
            // evaluating payload-cap warnings, decompressing, or allocating fields.
            // Truncated or trailing-garbage buffers stay silent, and `decode(_:)`'s
            // two-pass PKCS#7 retry reaches payload checks (and any cap warning) on
            // at most the single pass whose `validCount` matches the frame.
            let signatureBytes = hasSignature ? signatureSize : 0
            guard validCount &- offset >= signatureBytes,
                  payloadLength == validCount &- offset &- signatureBytes else {
                return nil
            }

            // Payload: payloadLength is exactly the payload size (+ compression preamble if compressed)
            // Per-type ceiling on the decoded payload, compressed or not,
            // checked before any allocation: see PacketPayloadLimits for why
            // one frame-wide cap is not enough.
            let maxPayloadSize = min(
                PacketPayloadLimits.maxPayloadBytes(forType: type),
                FileTransferLimits.maxFramedFileBytes
            )
            let payload: Data
            let wirePayload: WirePayloadEncoding
            if isCompressed {
                guard payloadLength >= lengthFieldBytes else { return nil }
                guard payloadLength <= FileTransferLimits.maxFramedFileBytes else {
                    SecureLogger.warning(
                        "🚫 Compressed wire payload for type \(type) is \(payloadLength) bytes (cap \(FileTransferLimits.maxFramedFileBytes))",
                        category: .security
                    )
                    return nil
                }
                let originalSize: Int
                if version == 2 {
                    originalSize = Int(buf.loadUnaligned(fromByteOffset: offset, as: UInt32.self).bigEndian)
                    offset &+= 4
                } else {
                    originalSize = Int(buf.loadUnaligned(fromByteOffset: offset, as: UInt16.self).bigEndian)
                    offset &+= 2
                }
                guard originalSize >= 0 && originalSize <= maxPayloadSize else {
                    SecureLogger.warning("🚫 Compressed payload for type \(type) declares \(originalSize) bytes (cap \(maxPayloadSize))", category: .security)
                    return nil
                }
                let compressedSize = payloadLength &- lengthFieldBytes
                guard compressedSize > 0 else { return nil }
                guard compressedSize <= maxPayloadSize else {
                    SecureLogger.warning("🚫 Compressed wire payload for type \(type) is \(compressedSize) bytes (cap \(maxPayloadSize))", category: .security)
                    return nil
                }

                let ratioCap = PacketPayloadLimits.maxDeflateRatio(forType: type)
                guard originalSize <= compressedSize * ratioCap else {
                    SecureLogger.warning("🚫 Impossible compression ratio for type \(type): \(originalSize) bytes from \(compressedSize) (max \(ratioCap)x)", category: .security)
                    return nil
                }

                let compressedStart = bytes.advanced(by: offset)
                guard let decompressed = CompressionUtil.decompress(
                    compressedStart,
                    sourceCount: compressedSize,
                    originalSize: originalSize
                ), decompressed.count == originalSize else { return nil }
                let compressedBytes = Data(bytes: compressedStart, count: compressedSize)
                offset &+= compressedSize
                payload = decompressed
                wirePayload = .compressed(compressedBytes)
            } else {
                // Uncompressed payloads get the same ceiling, or a large frame
                // could arrive as small compressed fragments and be reassembled.
                guard payloadLength <= maxPayloadSize else {
                    SecureLogger.warning("🚫 Payload for type \(type) is \(payloadLength) bytes (cap \(maxPayloadSize))", category: .security)
                    return nil
                }
                payload = Data(bytes: base.advanced(by: offset), count: payloadLength)
                offset &+= payloadLength
                wirePayload = .uncompressed
            }

            let senderID = Data(bytes: base.advanced(by: senderOffset), count: senderIDSize)
            let recipientID: Data? = hasRecipient
                ? Data(bytes: base.advanced(by: recipientOffset), count: recipientIDSize)
                : nil

            var route: [Data]? = nil
            if hasRoute && routeCount > 0 {
                var hops: [Data] = []
                hops.reserveCapacity(routeCount)
                var hopOffset = routeHopsOffset
                for _ in 0..<routeCount {
                    hops.append(Data(bytes: base.advanced(by: hopOffset), count: senderIDSize))
                    hopOffset &+= senderIDSize
                }
                route = hops
            }

            var signature: Data? = nil
            if hasSignature {
                signature = Data(bytes: base.advanced(by: offset), count: signatureSize)
                offset &+= signatureSize
            }

            guard offset == validCount else { return nil }

            return BitchatPacket(
                type: type,
                senderID: senderID,
                recipientID: recipientID,
                timestamp: timestamp,
                payload: payload,
                signature: signature,
                ttl: ttl,
                version: version,
                route: route,
                isRSR: isRSR,
                wirePayload: wirePayload
            )
        }
    }
}
