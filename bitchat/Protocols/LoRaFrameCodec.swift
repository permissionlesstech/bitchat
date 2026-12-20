//
// LoRaFrameCodec.swift
// bitchat
//
// Wire framing for Band 3 (LoRa Long-Range Off-Grid Bridge):
// 1. Compact LoRa airtime envelope (`LoRaChunkFrame`) with zlib compression,
//    CRC-16/CCITT integrity check, and bounded micro-fragment reassembly.
// 2. Standard KISS TNC framing (`KISSFrameCodec`) for RNode / Reticulum BLE radios.
// 3. Zero-dependency Meshtastic BLE protobuf framing (`MeshtasticBLEFrameCodec`)
//    tunneling bitchat envelopes over Meshtastic `PRIVATE_APP` (portnum 256).
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Compression
import CryptoKit
import Foundation

// MARK: - Radio Profiles & Presets

enum LoRaRadioProtocol: String, Codable, CaseIterable, Equatable, Sendable {
    /// Off-the-shelf Meshtastic BLE radios (Heltec V3, RAK WisBlock, LilyGO T-Beam/T-Echo).
    case meshtastic
    /// RNode / Reticulum / KISS TNC radios over Nordic UART BLE Service.
    case rnodeKISS

    var displayName: String {
        switch self {
        case .meshtastic: return "Meshtastic BLE"
        case .rnodeKISS: return "RNode / KISS BLE"
        }
    }
}

enum LoRaRegionPreset: String, Codable, CaseIterable, Equatable, Sendable {
    /// Maximum range (~15-40 km line-of-sight), ~1 kbps, conservative airtime budget.
    case longFast
    /// Balanced urban/suburban (~5-15 km), ~3.5 kbps.
    case mediumFast
    /// High-density festival/city (~2-6 km), ~10 kbps.
    case shortFast

    var displayName: String {
        switch self {
        case .longFast: return "LongFast (15–40 km)"
        case .mediumFast: return "MediumFast (5–15 km)"
        case .shortFast: return "ShortFast (2–6 km)"
        }
    }

    /// Maximum single-frame LoRa application payload bytes (leaving headroom for
    /// radio + Meshtastic/KISS headers).
    var maxAirFrameBytes: Int {
        switch self {
        case .longFast: return 200
        case .mediumFast: return 212
        case .shortFast: return 224
        }
    }

    /// Fair-use / regional duty-cycle frame budget per rolling 60-second window.
    var maxFramesPerMinute: Int {
        switch self {
        case .longFast: return 6
        case .mediumFast: return 14
        case .shortFast: return 24
        }
    }
}

// MARK: - BLE Service & Characteristic UUIDs for LoRa Hardware

/// Classifies a BLE advertisement as a supported LoRa radio.
/// Nordic UART alone is not enough: MeshCore companions and unrelated UART
/// devices advertise the same service, and treating them as RNode would send
/// KISS frames they do not understand.
enum LoRaRadioDiscovery {
    static func radioProtocol(
        advertisedServiceUUIDs: [String],
        advertisedName: String?
    ) -> LoRaRadioProtocol? {
        let services = Set(advertisedServiceUUIDs.map { $0.uppercased() })
        if services.contains(LoRaHardwareUUIDs.meshtasticService.uppercased()) {
            return .meshtastic
        }

        let name = (advertisedName ?? "").lowercased()
        let looksLikeMeshtastic = name.contains("meshtastic")
        if looksLikeMeshtastic {
            return .meshtastic
        }

        let advertisesNordicUART = services.contains(LoRaHardwareUUIDs.nordicUARTService.uppercased())
        let looksLikeRNode = name.contains("rnode")
            || name.contains("reticulum")
            || name.contains("kiss tnc")
            || name.contains("kiss-tnc")
        if looksLikeRNode && (advertisesNordicUART || services.isEmpty) {
            return .rnodeKISS
        }
        return nil
    }
}

enum LoRaHardwareUUIDs {
    // Meshtastic BLE GATT service & characteristics (official Meshtastic spec)
    static let meshtasticService = "6BA1B218-15A8-461F-9FA8-5DCAE273EAFD"
    static let meshtasticToRadio = "F75C76D2-129E-4DAD-A1DD-7866124401E7"
    static let meshtasticFromRadio = "2C55E69E-4993-11ED-B878-0242AC120002"
    static let meshtasticFromNum = "ED9DA18C-A800-4F66-A670-AA7547E34453"

    // Nordic UART Service (NUS) used by RNode / Reticulum BLE KISS TNC radios
    static let nordicUARTService = "6E400001-B5A3-F393-E0A9-E50E24DCCA9E"
    static let nordicUARTRX = "6E400002-B5A3-F393-E0A9-E50E24DCCA9E" // Write to radio
    static let nordicUARTTX = "6E400003-B5A3-F393-E0A9-E50E24DCCA9E" // Notify from radio
}

// MARK: - LoRa Micro-Fragment Envelope

/// Compact 11-byte header + slice payload optimized for sub-GHz LoRa links:
/// `[0..1] magic ("BC" = 0x42, 0x43)`
/// `[2]    flags (bit 0 = zlib compressed, bits 4..7 = version 1)`
/// `[3..6] packetID (4-byte truncated SHA-256 of raw BitchatPacket bytes)`
/// `[7]    chunkIndex (0-based)`
/// `[8]    chunkTotal (1...maxChunks)`
/// `[9..10] crc16 (CRC-16/CCITT-FALSE over bytes [0..8] + payload)`
struct LoRaChunkFrame: Equatable, Sendable {
    static let magic: [UInt8] = [0x42, 0x43]
    static let headerBytes = 11
    static let protocolVersion: UInt8 = 1
    static let compressedFlag: UInt8 = 0x01
    static let maxChunks = 12
    static let maxEncodedPacketBytes = 2048

    let isCompressed: Bool
    let packetID: UInt32
    let chunkIndex: UInt8
    let chunkTotal: UInt8
    let payload: Data

    func encode() -> Data? {
        guard chunkTotal >= 1,
              Int(chunkTotal) <= Self.maxChunks,
              chunkIndex < chunkTotal,
              !payload.isEmpty else {
            return nil
        }

        let flags = (Self.protocolVersion << 4) | (isCompressed ? Self.compressedFlag : 0)
        var prefix = Data(capacity: Self.headerBytes + payload.count)
        prefix.append(contentsOf: Self.magic)
        prefix.append(flags)
        prefix.appendBigEndian(packetID)
        prefix.append(chunkIndex)
        prefix.append(chunkTotal)

        var crcInput = prefix
        crcInput.append(payload)
        let crc = LoRaCRC16.ccitt(crcInput)

        prefix.appendBigEndian(crc)
        prefix.append(payload)
        return prefix
    }

    static func decode(_ data: Data) -> LoRaChunkFrame? {
        guard data.count > headerBytes else { return nil }
        let start = data.startIndex
        guard data[start] == magic[0],
              data[data.index(after: start)] == magic[1] else {
            return nil
        }
        let flags = data[data.index(start, offsetBy: 2)]
        guard (flags >> 4) == protocolVersion else { return nil }
        let isCompressed = (flags & compressedFlag) != 0

        let idStart = data.index(start, offsetBy: 3)
        let idEnd = data.index(start, offsetBy: 7)
        guard let packetID = data[idStart..<idEnd].readBigEndian(UInt32.self) else { return nil }

        let chunkIndex = data[data.index(start, offsetBy: 7)]
        let chunkTotal = data[data.index(start, offsetBy: 8)]
        guard chunkTotal >= 1,
              Int(chunkTotal) <= maxChunks,
              chunkIndex < chunkTotal else {
            return nil
        }

        let crcStart = data.index(start, offsetBy: 9)
        let crcEnd = data.index(start, offsetBy: 11)
        guard let expectedCRC = data[crcStart..<crcEnd].readBigEndian(UInt16.self) else { return nil }

        let payload = Data(data[crcEnd...])
        guard !payload.isEmpty else { return nil }

        var crcInput = Data(capacity: 9 + payload.count)
        crcInput.append(contentsOf: data[start..<crcStart])
        crcInput.append(payload)
        guard LoRaCRC16.ccitt(crcInput) == expectedCRC else { return nil }

        return LoRaChunkFrame(
            isCompressed: isCompressed,
            packetID: packetID,
            chunkIndex: chunkIndex,
            chunkTotal: chunkTotal,
            payload: payload
        )
    }
}

enum LoRaFrameCodec {
    /// Encodes a `BitchatPacket` into one or more LoRa-MTU chunk frames.
    /// Compresses with raw zlib whenever it shrinks the wire representation.
    /// Uses a TTL-invariant packet ID so hop decrements or inbound TTL clamping
    /// never bypass BLE ↔ LoRa loop prevention.
    static func encodePacket(
        _ packet: BitchatPacket,
        preset: LoRaRegionPreset
    ) -> [LoRaChunkFrame]? {
        guard let raw = packet.toBinaryData(padding: false),
              !raw.isEmpty,
              raw.count <= LoRaChunkFrame.maxEncodedPacketBytes else {
            return nil
        }
        let packetID = stablePacketID(for: packet)
        return encodeRawPayload(raw, maxAirFrameBytes: preset.maxAirFrameBytes, packetIDOverride: packetID)
    }

    static func encodeRawPayload(
        _ raw: Data,
        maxAirFrameBytes: Int,
        packetIDOverride: UInt32? = nil
    ) -> [LoRaChunkFrame]? {
        guard !raw.isEmpty,
              raw.count <= LoRaChunkFrame.maxEncodedPacketBytes else {
            return nil
        }
        let maxChunkPayload = maxAirFrameBytes - LoRaChunkFrame.headerBytes
        guard maxChunkPayload >= 32 else { return nil }

        let body: Data
        let compressed: Bool
        if raw.count >= 64,
           let deflated = zlibCompress(raw),
           deflated.count + 2 < raw.count {
            var framed = Data(capacity: 2 + deflated.count)
            framed.appendBigEndian(UInt16(raw.count))
            framed.append(deflated)
            body = framed
            compressed = true
        } else {
            body = raw
            compressed = false
        }

        let chunkCount = (body.count + maxChunkPayload - 1) / maxChunkPayload
        guard chunkCount >= 1, chunkCount <= LoRaChunkFrame.maxChunks else { return nil }

        let packetID = packetIDOverride ?? stablePacketID(for: raw)
        var frames: [LoRaChunkFrame] = []
        frames.reserveCapacity(chunkCount)
        for index in 0..<chunkCount {
            let start = index * maxChunkPayload
            let end = min(start + maxChunkPayload, body.count)
            frames.append(
                LoRaChunkFrame(
                    isCompressed: compressed,
                    packetID: packetID,
                    chunkIndex: UInt8(index),
                    chunkTotal: UInt8(chunkCount),
                    payload: body.subdata(in: start..<end)
                )
            )
        }
        return frames
    }

    static func decodeReassembledBody(_ body: Data, isCompressed: Bool) -> Data? {
        guard !body.isEmpty else { return nil }
        if !isCompressed {
            return body.count <= LoRaChunkFrame.maxEncodedPacketBytes ? body : nil
        }
        guard body.count > 2,
              let originalSize = body.prefix(2).readBigEndian(UInt16.self),
              originalSize > 0,
              Int(originalSize) <= LoRaChunkFrame.maxEncodedPacketBytes else {
            return nil
        }
        return zlibDecompress(Data(body.dropFirst(2)), expectedSize: Int(originalSize))
    }

    /// TTL- and route-invariant 32-bit digest for LoRa chunk assembly & loop
    /// prevention: relays decrement TTL and swap source routes, so hashing only
    /// the immutable packet identity fields prevents BLE ↔ LoRa echo loops.
    static func stablePacketID(for packet: BitchatPacket) -> UInt32 {
        var preimage = Data(capacity: 32 + packet.payload.count)
        preimage.append(packet.type)
        preimage.append(packet.senderID)
        if let recipient = packet.recipientID {
            preimage.append(recipient)
        }
        preimage.appendBigEndian(packet.timestamp)
        preimage.append(packet.payload)
        return stablePacketID(for: preimage)
    }

    static func stablePacketID(for data: Data) -> UInt32 {
        let digest = Data(SHA256.hash(data: data))
        return digest.prefix(4).readBigEndian(UInt32.self) ?? 0
    }

    private static func zlibCompress(_ data: Data) -> Data? {
        let dstCapacity = data.count + 64
        var output = Data(count: dstCapacity)
        let compressedSize = data.withUnsafeBytes { srcPtr in
            output.withUnsafeMutableBytes { dstPtr in
                guard let srcBase = srcPtr.bindMemory(to: UInt8.self).baseAddress,
                      let dstBase = dstPtr.bindMemory(to: UInt8.self).baseAddress else {
                    return 0
                }
                return compression_encode_buffer(
                    dstBase,
                    dstCapacity,
                    srcBase,
                    data.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        guard compressedSize > 0 else { return nil }
        output.count = compressedSize
        return output
    }

    private static func zlibDecompress(_ data: Data, expectedSize: Int) -> Data? {
        guard expectedSize > 0, expectedSize <= LoRaChunkFrame.maxEncodedPacketBytes else {
            return nil
        }
        var output = Data(count: expectedSize)
        let decodedSize = data.withUnsafeBytes { srcPtr in
            output.withUnsafeMutableBytes { dstPtr in
                guard let srcBase = srcPtr.bindMemory(to: UInt8.self).baseAddress,
                      let dstBase = dstPtr.bindMemory(to: UInt8.self).baseAddress else {
                    return 0
                }
                return compression_decode_buffer(
                    dstBase,
                    expectedSize,
                    srcBase,
                    data.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        guard decodedSize == expectedSize else { return nil }
        return output
    }
}

/// Bounded in-memory micro-fragment reassembler for LoRa chunks.
struct LoRaReassemblyBuffer {
    private struct Assembly {
        let isCompressed: Bool
        let total: Int
        let createdAt: Date
        var chunks: [Int: Data]
        var totalBytes: Int
    }

    static let maxAssemblies = 24
    /// Accommodates worst-case multi-chunk LongFast transfers (up to 12 chunks
    /// at 6 frames per 60 s rolling airtime window, including partially consumed
    /// budgets and propagation delay) while bounding memory to 24 * 2 KiB.
    static let assemblyTimeoutSeconds: TimeInterval = 240

    private var assemblies: [UInt32: Assembly] = [:]

    var activeCount: Int { assemblies.count }

    mutating func reset() {
        assemblies.removeAll()
    }

    mutating func pruneExpired(now: Date) {
        assemblies = assemblies.filter {
            now.timeIntervalSince($0.value.createdAt) <= Self.assemblyTimeoutSeconds
        }
    }

    /// Inserts a validated chunk and returns the reassembled raw `BitchatPacket`
    /// bytes once all chunks for `frame.packetID` have arrived.
    mutating func insert(_ frame: LoRaChunkFrame, now: Date) -> Data? {
        pruneExpired(now: now)

        if frame.chunkTotal == 1 {
            return LoRaFrameCodec.decodeReassembledBody(
                frame.payload,
                isCompressed: frame.isCompressed
            )
        }

        var assembly: Assembly
        if let existing = assemblies[frame.packetID] {
            guard existing.total == Int(frame.chunkTotal),
                  existing.isCompressed == frame.isCompressed else {
                return nil
            }
            assembly = existing
        } else {
            if assemblies.count >= Self.maxAssemblies,
               let oldestKey = assemblies.min(by: { $0.value.createdAt < $1.value.createdAt })?.key {
                assemblies.removeValue(forKey: oldestKey)
            }
            assembly = Assembly(
                isCompressed: frame.isCompressed,
                total: Int(frame.chunkTotal),
                createdAt: now,
                chunks: [:],
                totalBytes: 0
            )
        }

        let idx = Int(frame.chunkIndex)
        if assembly.chunks[idx] == nil {
            guard assembly.totalBytes + frame.payload.count <= LoRaChunkFrame.maxEncodedPacketBytes + 16 else {
                assemblies.removeValue(forKey: frame.packetID)
                return nil
            }
            assembly.chunks[idx] = frame.payload
            assembly.totalBytes += frame.payload.count
        }

        guard assembly.chunks.count == assembly.total else {
            assemblies[frame.packetID] = assembly
            return nil
        }

        assemblies.removeValue(forKey: frame.packetID)
        var joined = Data(capacity: assembly.totalBytes)
        for i in 0..<assembly.total {
            guard let part = assembly.chunks[i] else { return nil }
            joined.append(part)
        }
        return LoRaFrameCodec.decodeReassembledBody(joined, isCompressed: assembly.isCompressed)
    }
}

// MARK: - CRC-16/CCITT-FALSE

enum LoRaCRC16 {
    static func ccitt(_ data: Data) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for byte in data {
            crc ^= UInt16(byte) << 8
            for _ in 0..<8 {
                if (crc & 0x8000) != 0 {
                    crc = (crc << 1) ^ 0x1021
                } else {
                    crc <<= 1
                }
            }
        }
        return crc
    }
}

// MARK: - KISS TNC Framing (RNode / Reticulum BLE)

enum KISSFrameCodec {
    static let fend: UInt8 = 0xC0
    static let fesc: UInt8 = 0xDB
    static let tfend: UInt8 = 0xDC
    static let tfesc: UInt8 = 0xDD
    static let cmdDataFrame: UInt8 = 0x00

    static func encode(_ payload: Data, command: UInt8 = cmdDataFrame) -> Data {
        var out = Data(capacity: payload.count + 8)
        out.append(fend)
        out.append(command)
        for byte in payload {
            if byte == fend {
                out.append(fesc)
                out.append(tfend)
            } else if byte == fesc {
                out.append(fesc)
                out.append(tfesc)
            } else {
                out.append(byte)
            }
        }
        out.append(fend)
        return out
    }

    /// Stateful stream parser that extracts complete KISS data frames from
    /// chunked BLE UART notifications.
    struct StreamDecoder {
        static let maxFrameBytes = 512

        private var inFrame = false
        private var escaping = false
        private var buffer = Data()

        mutating func reset() {
            inFrame = false
            escaping = false
            buffer.removeAll(keepingCapacity: false)
        }

        mutating func append(_ bytes: Data) -> [Data] {
            var completed: [Data] = []
            for byte in bytes {
                if byte == fend {
                    if inFrame, buffer.count > 1 {
                        let cmd = buffer[buffer.startIndex]
                        if (cmd & 0x0F) == cmdDataFrame {
                            completed.append(Data(buffer.dropFirst()))
                        }
                    }
                    inFrame = true
                    escaping = false
                    buffer.removeAll(keepingCapacity: true)
                    continue
                }
                guard inFrame else { continue }
                if escaping {
                    escaping = false
                    if byte == tfend {
                        appendByte(fend)
                    } else if byte == tfesc {
                        appendByte(fesc)
                    } else {
                        // Malformed escape sequence; abandon current frame.
                        inFrame = false
                        buffer.removeAll(keepingCapacity: true)
                    }
                    continue
                }
                if byte == fesc {
                    escaping = true
                    continue
                }
                appendByte(byte)
            }
            return completed
        }

        private mutating func appendByte(_ byte: UInt8) {
            guard buffer.count < Self.maxFrameBytes else {
                inFrame = false
                escaping = false
                buffer.removeAll(keepingCapacity: true)
                return
            }
            buffer.append(byte)
        }
    }
}

// MARK: - Meshtastic BLE Protobuf Framing (PRIVATE_APP portnum = 256)

/// Decoded inbound Meshtastic `FromRadio` message relevant to the BLE bridge.
enum MeshtasticFromRadioMessage: Equatable, Sendable {
    /// A `PRIVATE_APP` (portnum 256) mesh packet carrying a bitchat LoRa chunk.
    case privateAppPayload(Data)
    /// `FromRadio.config_complete_id` (field 7) confirming the radio exited
    /// `STATE_SEND_NOTHING` and transitioned to `STATE_SEND_PACKETS`.
    case configComplete(id: UInt32)
    /// Any other valid `FromRadio` frame (my_info, node_info, config, channels,
    /// telemetry, non-bitchat packets) drained during config sync or steady state.
    case other
}

/// Minimal, zero-dependency protobuf encoder/decoder for Meshtastic BLE GATT:
/// - Outbound `ToRadio` (field 3: `want_config_id`) to start the Meshtastic
///   PhoneAPI configuration handshake so the firmware transitions from
///   `STATE_SEND_NOTHING` into `STATE_SEND_PACKETS`.
/// - Outbound `ToRadio` (field 1: `MeshPacket`) -> `Data` (field 4: decoded)
///   with `portnum = 256` (`PRIVATE_APP`), `payload = bytes`, `to = 0xFFFFFFFF` (broadcast),
///   and a unique per-chunk `MeshPacket.id` so Meshtastic duplicate filtering
///   never drops chunks 2..N of a multi-chunk packet.
/// - Inbound `FromRadio` (field 2: `MeshPacket`, field 7: `config_complete_id`).
enum MeshtasticBLEFrameCodec {
    static let privateAppPortnum: UInt64 = 256
    static let broadcastNodeAddress: UInt32 = 0xFFFF_FFFF
    static let maxPayloadBytes = 237 // Meshtastic DATA_PAYLOAD_LEN

    /// Encodes a `ToRadio.want_config_id` (field 3, varint) handshake request
    /// so a freshly connected Meshtastic BLE radio dumps config and enters
    /// `STATE_SEND_PACKETS` for live inbound packet delivery.
    static func encodeWantConfig(nonce: UInt32) -> Data {
        let nonZeroNonce = nonce == 0 ? 1 : nonce
        var toRadio = Data(capacity: 8)
        appendVarintField(fieldNumber: 3, value: UInt64(nonZeroNonce), to: &toRadio)
        return toRadio
    }

    /// Wraps a bitchat LoRa chunk inside a Meshtastic `ToRadio` protobuf message.
    /// `packetID` is the outer Meshtastic `MeshPacket.id` and MUST be distinct
    /// for every transmitted chunk to avoid Meshtastic `PacketHistory` dedup.
    static func encodeToRadio(
        payload: Data,
        packetID: UInt32,
        channel: UInt32 = 0,
        hopLimit: UInt32 = 3
    ) -> Data? {
        guard !payload.isEmpty, payload.count <= maxPayloadBytes else { return nil }
        let nonZeroID = packetID == 0 ? 1 : packetID

        // Meshtastic `Data` submessage:
        //   field 1 (varint): portnum = 256 (PRIVATE_APP)
        //   field 2 (bytes):  payload
        var dataMsg = Data(capacity: payload.count + 16)
        appendVarintField(fieldNumber: 1, value: privateAppPortnum, to: &dataMsg)
        appendBytesField(fieldNumber: 2, value: payload, to: &dataMsg)

        // Meshtastic `MeshPacket`:
        //   field 2 (fixed32): to = 0xFFFFFFFF (broadcast)
        //   field 3 (varint):  channel
        //   field 4 (bytes):   decoded (`Data`)
        //   field 6 (fixed32): id
        //   field 9 (varint):  hop_limit
        var meshPacket = Data(capacity: dataMsg.count + 32)
        appendFixed32Field(fieldNumber: 2, value: broadcastNodeAddress, to: &meshPacket)
        if channel > 0 {
            appendVarintField(fieldNumber: 3, value: UInt64(channel), to: &meshPacket)
        }
        appendBytesField(fieldNumber: 4, value: dataMsg, to: &meshPacket)
        appendFixed32Field(fieldNumber: 6, value: nonZeroID, to: &meshPacket)
        appendVarintField(fieldNumber: 9, value: UInt64(min(hopLimit, 7)), to: &meshPacket)

        // Meshtastic `ToRadio`:
        //   field 1 (bytes): packet (`MeshPacket`)
        var toRadio = Data(capacity: meshPacket.count + 8)
        appendBytesField(fieldNumber: 1, value: meshPacket, to: &toRadio)
        return toRadio
    }

    /// Classifies an inbound Meshtastic `FromRadio` message into either a
    /// bitchat `PRIVATE_APP` chunk, a `config_complete_id` handshake marker,
    /// or `.other` (my_info/node_info/config/non-bitchat packets). Returns
    /// `nil` only for empty, oversized, or wire-malformed frames.
    static func decodeFromRadioMessage(_ bytes: Data) -> MeshtasticFromRadioMessage? {
        guard !bytes.isEmpty, bytes.count <= 1024 else { return nil }

        var meshPacket: Data?
        var configCompleteID: UInt32?
        var cursor = bytes.startIndex
        while cursor < bytes.endIndex {
            guard let tag = readVarint(from: bytes, cursor: &cursor) else { return nil }
            let fieldNumber = tag >> 3
            let wireType = tag & 0x07
            switch (fieldNumber, wireType) {
            case (2, 2):
                guard let slice = readLengthDelimited(from: bytes, cursor: &cursor) else { return nil }
                meshPacket = slice
            case (7, 0):
                guard let value = readVarint(from: bytes, cursor: &cursor) else { return nil }
                configCompleteID = UInt32(truncatingIfNeeded: value)
            default:
                guard skipField(wireType: wireType, in: bytes, cursor: &cursor) else { return nil }
            }
        }

        if let configCompleteID {
            return .configComplete(id: configCompleteID)
        }
        if let meshPacket, let payload = decodePrivateAppPayload(fromMeshPacket: meshPacket) {
            return .privateAppPayload(payload)
        }
        return .other
    }

    /// Extracts a `PRIVATE_APP` (256) payload from an inbound Meshtastic `FromRadio` message.
    /// Returns `nil` for non-bitchat Meshtastic frames (nodeinfo, telemetry, config, text, etc.).
    static func decodeFromRadio(_ bytes: Data) -> Data? {
        if case .privateAppPayload(let payload) = decodeFromRadioMessage(bytes) {
            return payload
        }
        return nil
    }

    private static func decodePrivateAppPayload(fromMeshPacket meshPacket: Data) -> Data? {
        guard let dataMsg = findLengthDelimitedField(fieldNumber: 4, in: meshPacket) else {
            return nil
        }

        var portnum: UInt64?
        var payload: Data?
        var cursor = dataMsg.startIndex
        while cursor < dataMsg.endIndex {
            guard let tag = readVarint(from: dataMsg, cursor: &cursor) else { return nil }
            let fieldNumber = tag >> 3
            let wireType = tag & 0x07
            switch (fieldNumber, wireType) {
            case (1, 0):
                guard let value = readVarint(from: dataMsg, cursor: &cursor) else { return nil }
                portnum = value
            case (2, 2):
                guard let slice = readLengthDelimited(from: dataMsg, cursor: &cursor) else { return nil }
                payload = slice
            default:
                guard skipField(wireType: wireType, in: dataMsg, cursor: &cursor) else { return nil }
            }
        }

        guard portnum == privateAppPortnum,
              let payload,
              !payload.isEmpty,
              payload.count <= maxPayloadBytes else {
            return nil
        }
        return payload
    }

    // MARK: - Minimal Protobuf Wire Helpers

    private static func appendVarint(_ value: UInt64, to out: inout Data) {
        var v = value
        while v >= 0x80 {
            out.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
        out.append(UInt8(v))
    }

    private static func appendVarintField(fieldNumber: UInt64, value: UInt64, to out: inout Data) {
        appendVarint((fieldNumber << 3) | 0, to: &out)
        appendVarint(value, to: &out)
    }

    private static func appendFixed32Field(fieldNumber: UInt64, value: UInt32, to out: inout Data) {
        appendVarint((fieldNumber << 3) | 5, to: &out)
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
    }

    private static func appendBytesField(fieldNumber: UInt64, value: Data, to out: inout Data) {
        appendVarint((fieldNumber << 3) | 2, to: &out)
        appendVarint(UInt64(value.count), to: &out)
        out.append(value)
    }

    private static func readVarint(from data: Data, cursor: inout Data.Index) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while cursor < data.endIndex {
            let byte = data[cursor]
            cursor = data.index(after: cursor)
            result |= UInt64(byte & 0x7F) << shift
            if (byte & 0x80) == 0 {
                return result
            }
            shift += 7
            if shift >= 64 { return nil }
        }
        return nil
    }

    private static func readLengthDelimited(from data: Data, cursor: inout Data.Index) -> Data? {
        guard let lengthU64 = readVarint(from: data, cursor: &cursor),
              lengthU64 <= 4096 else {
            return nil
        }
        let length = Int(lengthU64)
        guard data.distance(from: cursor, to: data.endIndex) >= length else { return nil }
        let end = data.index(cursor, offsetBy: length)
        let slice = Data(data[cursor..<end])
        cursor = end
        return slice
    }

    private static func skipField(wireType: UInt64, in data: Data, cursor: inout Data.Index) -> Bool {
        switch wireType {
        case 0: // varint
            return readVarint(from: data, cursor: &cursor) != nil
        case 1: // 64-bit
            guard data.distance(from: cursor, to: data.endIndex) >= 8 else { return false }
            cursor = data.index(cursor, offsetBy: 8)
            return true
        case 2: // length-delimited
            return readLengthDelimited(from: data, cursor: &cursor) != nil
        case 5: // 32-bit
            guard data.distance(from: cursor, to: data.endIndex) >= 4 else { return false }
            cursor = data.index(cursor, offsetBy: 4)
            return true
        default:
            return false
        }
    }

    private static func findLengthDelimitedField(fieldNumber target: UInt64, in data: Data) -> Data? {
        var cursor = data.startIndex
        while cursor < data.endIndex {
            guard let tag = readVarint(from: data, cursor: &cursor) else { return nil }
            let fieldNumber = tag >> 3
            let wireType = tag & 0x07
            if fieldNumber == target && wireType == 2 {
                return readLengthDelimited(from: data, cursor: &cursor)
            }
            guard skipField(wireType: wireType, in: data, cursor: &cursor) else { return nil }
        }
        return nil
    }
}
