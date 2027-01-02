//
// TriBandRadioPayloads.swift
// bitchat
//
// Authenticated wire payloads carried inside an established Noise XX session
// for Tri-Band Radio orchestration:
// - 0x23 (`uwbHandshake`): NearbyInteraction discovery token + ranging purpose
// - 0x24 (`wifiBulkOffer`): ephemeral P2P Wi-Fi burst rendezvous + ChaChaPoly key
// - 0x25 (`wifiBulkAccept`): responder acceptance / decline for P2P Wi-Fi burst
//
// Also implements per-chunk ChaCha20-Poly1305 AEAD framing for P2P Wi-Fi bulk
// streams so every transferred chunk is cryptographically bound to the Noise-
// negotiated session key, transfer ID, and committed SHA-256 digest.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CryptoKit
import Foundation

// MARK: - UWB Handshake (Noise payload 0x23)

enum UWBRangingPurpose: UInt8, Equatable, Sendable {
    /// Centimeter-precision indoor bearing & distance for Offline Crew Radar.
    case crewRadar = 0x01
    /// Speed-of-light physical proximity proof for MITM-resistant verification.
    case proximityVerify = 0x02
    /// Explicit teardown signal when one side closes ranging.
    case stop = 0x03
}

/// The three messages of a Point-to-Verify exchange (payload version 2).
///
/// The side that starts sends only a commitment to its nonce. The other side
/// answers with its own nonce in the clear, and only then does the first side
/// show the nonce it committed to. Neither side can pick its nonce after it
/// has seen the other's, so neither can steer the 6-digit code.
enum UWBProximityVerifyStep: Equatable, Sendable {
    case commit(nonceCommitment: Data)
    case answer(nonce: Data, inReplyToCommitment: Data)
    case reveal(nonce: Data, inReplyToNonce: Data)
}

struct UWBHandshakePayload: Equatable, Sendable {
    /// Crew Radar and stop payloads, and the Point-to-Verify handshake of
    /// earlier builds, which sent its nonce without committing to it first.
    static let currentVersion: UInt8 = 1
    /// Point-to-Verify handshakes that commit to the nonce before showing it.
    /// A build that only knows version 1 fails to decode these and drops them.
    static let committedVerifyVersion: UInt8 = 2
    static let maxDiscoveryTokenBytes = 1024
    static let nonceBytes = 16
    static let nonceCommitmentBytes = 32
    static let maxGroupIDBytes = 32

    let version: UInt8
    let purpose: UWBRangingPurpose
    /// Archived `NIDiscoveryToken` bytes (empty when `purpose == .stop`).
    let discoveryTokenData: Data
    /// Random 16-byte nonce binding a `.proximityVerify` session to this Noise peer.
    /// Version 2 carries it in the answer and in the reveal, never in the commit.
    let challengeNonce: Data?
    /// The 16-byte nonce of the message this one replies to. In version 2 a
    /// reveal names the answer's nonce, so a reveal for a timed-out or
    /// replaced attempt is not taken for the live one.
    let inReplyToNonce: Data?
    /// SHA-256 commitment to the sender's nonce and discovery token
    /// (`UWBProximityVerificationPolicy.nonceCommitment`), sent in place of the nonce.
    let nonceCommitment: Data?
    /// The commitment a Point-to-Verify answer replies to.
    let inReplyToCommitment: Data?
    /// Optional 16-byte private group ID when `purpose == .crewRadar`.
    let groupID: Data?
    let timestampMs: UInt64

    private enum TLVType: UInt8 {
        case version = 0x01
        case purpose = 0x02
        case discoveryToken = 0x03
        case challengeNonce = 0x04
        case groupID = 0x05
        case timestampMs = 0x06
        case inReplyToNonce = 0x07
        case nonceCommitment = 0x08
        case inReplyToCommitment = 0x09
    }

    init?(
        version: UInt8 = Self.currentVersion,
        purpose: UWBRangingPurpose,
        discoveryTokenData: Data,
        challengeNonce: Data? = nil,
        inReplyToNonce: Data? = nil,
        nonceCommitment: Data? = nil,
        inReplyToCommitment: Data? = nil,
        groupID: Data? = nil,
        timestampMs: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000)
    ) {
        guard discoveryTokenData.count <= Self.maxDiscoveryTokenBytes else { return nil }
        if let challengeNonce, challengeNonce.count != Self.nonceBytes { return nil }
        if let inReplyToNonce, inReplyToNonce.count != Self.nonceBytes { return nil }
        if let nonceCommitment, nonceCommitment.count != Self.nonceCommitmentBytes { return nil }
        if let inReplyToCommitment, inReplyToCommitment.count != Self.nonceCommitmentBytes { return nil }
        if let groupID, groupID.isEmpty || groupID.count > Self.maxGroupIDBytes { return nil }

        var requiresDiscoveryToken = purpose != .stop
        switch version {
        case Self.currentVersion:
            guard nonceCommitment == nil, inReplyToCommitment == nil else { return nil }
        case Self.committedVerifyVersion:
            // Exactly one of the three `UWBProximityVerifyStep` shapes.
            guard purpose == .proximityVerify else { return nil }
            switch (nonceCommitment, challengeNonce, inReplyToCommitment, inReplyToNonce) {
            case (_?, nil, nil, nil), (nil, _?, _?, nil):
                break
            case (nil, _?, nil, _?):
                // The reveal's token already travelled with the commitment that binds it.
                guard discoveryTokenData.isEmpty else { return nil }
                requiresDiscoveryToken = false
            default:
                return nil
            }
        default:
            return nil
        }
        if requiresDiscoveryToken, discoveryTokenData.isEmpty { return nil }

        self.version = version
        self.purpose = purpose
        self.discoveryTokenData = discoveryTokenData
        self.challengeNonce = challengeNonce
        self.inReplyToNonce = inReplyToNonce
        self.nonceCommitment = nonceCommitment
        self.inReplyToCommitment = inReplyToCommitment
        self.groupID = groupID
        self.timestampMs = timestampMs
    }

    /// Builds one message of a version 2 Point-to-Verify exchange.
    init?(
        proximityVerify step: UWBProximityVerifyStep,
        discoveryTokenData: Data = Data(),
        timestampMs: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000)
    ) {
        var challengeNonce: Data?
        var inReplyToNonce: Data?
        var nonceCommitment: Data?
        var inReplyToCommitment: Data?
        switch step {
        case .commit(let commitment):
            nonceCommitment = commitment
        case .answer(let nonce, let commitment):
            challengeNonce = nonce
            inReplyToCommitment = commitment
        case .reveal(let nonce, let answeredNonce):
            challengeNonce = nonce
            inReplyToNonce = answeredNonce
        }
        self.init(
            version: Self.committedVerifyVersion,
            purpose: .proximityVerify,
            discoveryTokenData: discoveryTokenData,
            challengeNonce: challengeNonce,
            inReplyToNonce: inReplyToNonce,
            nonceCommitment: nonceCommitment,
            inReplyToCommitment: inReplyToCommitment,
            timestampMs: timestampMs
        )
    }

    /// The step of a version 2 Point-to-Verify exchange this payload carries.
    /// `nil` for every other payload, including a version 1 Point-to-Verify
    /// handshake, which shows its nonce without committing to it first.
    var proximityVerifyStep: UWBProximityVerifyStep? {
        guard version == Self.committedVerifyVersion else { return nil }
        if let nonceCommitment {
            return .commit(nonceCommitment: nonceCommitment)
        }
        guard let challengeNonce else { return nil }
        if let inReplyToCommitment {
            return .answer(nonce: challengeNonce, inReplyToCommitment: inReplyToCommitment)
        }
        if let inReplyToNonce {
            return .reveal(nonce: challengeNonce, inReplyToNonce: inReplyToNonce)
        }
        return nil
    }

    func encode() -> Data {
        var writer = TLVWriter(
            lengthWidth: .twoBytes,
            capacity: discoveryTokenData.count + 84
        )
        writer.append(TLVType.version.rawValue, byte: version)
        writer.append(TLVType.purpose.rawValue, byte: purpose.rawValue)
        if !discoveryTokenData.isEmpty {
            writer.append(TLVType.discoveryToken.rawValue, discoveryTokenData)
        }
        if let challengeNonce {
            writer.append(TLVType.challengeNonce.rawValue, challengeNonce)
        }
        if let groupID {
            writer.append(TLVType.groupID.rawValue, groupID)
        }
        writer.append(TLVType.timestampMs.rawValue, bigEndian: timestampMs)
        if let inReplyToNonce {
            writer.append(TLVType.inReplyToNonce.rawValue, inReplyToNonce)
        }
        if let nonceCommitment {
            writer.append(TLVType.nonceCommitment.rawValue, nonceCommitment)
        }
        if let inReplyToCommitment {
            writer.append(TLVType.inReplyToCommitment.rawValue, inReplyToCommitment)
        }
        return writer.data
    }

    static func decode(_ data: Data) -> UWBHandshakePayload? {
        guard !data.isEmpty, data.count <= maxDiscoveryTokenBytes + 256 else { return nil }
        var reader = TLVReader(data, lengthWidth: .twoBytes)

        var version: UInt8?
        var purpose: UWBRangingPurpose?
        var tokenData = Data()
        var challengeNonce: Data?
        var inReplyToNonce: Data?
        var nonceCommitment: Data?
        var inReplyToCommitment: Data?
        var groupID: Data?
        var timestampMs: UInt64?

        loop: while true {
            switch reader.next() {
            case .end:
                break loop
            case .malformed:
                return nil
            case .entry(let tag, let value):
                switch TLVType(rawValue: tag) {
                case .version:
                    guard value.count == 1 else { return nil }
                    version = value[value.startIndex]
                case .purpose:
                    guard value.count == 1,
                          let parsed = UWBRangingPurpose(rawValue: value[value.startIndex]) else {
                        return nil
                    }
                    purpose = parsed
                case .discoveryToken:
                    guard value.count <= maxDiscoveryTokenBytes else { return nil }
                    tokenData = Data(value)
                case .challengeNonce:
                    guard value.count == nonceBytes else { return nil }
                    challengeNonce = Data(value)
                case .inReplyToNonce:
                    guard value.count == nonceBytes else { return nil }
                    inReplyToNonce = Data(value)
                case .nonceCommitment:
                    guard value.count == nonceCommitmentBytes else { return nil }
                    nonceCommitment = Data(value)
                case .inReplyToCommitment:
                    guard value.count == nonceCommitmentBytes else { return nil }
                    inReplyToCommitment = Data(value)
                case .groupID:
                    guard !value.isEmpty, value.count <= maxGroupIDBytes else { return nil }
                    groupID = Data(value)
                case .timestampMs:
                    guard let ts = value.readBigEndian(UInt64.self) else { return nil }
                    timestampMs = ts
                case nil:
                    // Forward-compatible: skip unknown TLVs.
                    continue
                }
            }
        }

        guard let version, let purpose, let timestampMs else { return nil }
        return UWBHandshakePayload(
            version: version,
            purpose: purpose,
            discoveryTokenData: tokenData,
            challengeNonce: challengeNonce,
            inReplyToNonce: inReplyToNonce,
            nonceCommitment: nonceCommitment,
            inReplyToCommitment: inReplyToCommitment,
            groupID: groupID,
            timestampMs: timestampMs
        )
    }
}

// MARK: - P2P Wi-Fi Bulk Transfer Signaling (Noise payloads 0x24 / 0x25)

enum WiFiBulkTransportKind: UInt8, Equatable, Sendable {
    /// Reserved wire value for future Wi-Fi Aware (NAN) peer-to-peer links.
    case wifiAware = 0x01
    /// Apple Peer-to-Peer Wi-Fi (AWDL) via Network.framework Bonjour listener.
    case awdlBonjour = 0x02
}

enum WiFiBulkDeclineReason: UInt8, Equatable, Sendable {
    case disabled = 0x01
    case busy = 0x02
    case payloadTooLarge = 0x03
    case transportUnavailable = 0x04
    case rejectedByPolicy = 0x05
}

struct WiFiBulkOfferPayload: Equatable, Sendable {
    static let currentVersion: UInt8 = 1
    static let maxTransferIDBytes = 96
    static let maxServiceTokenBytes = 64
    static let transferKeyBytes = 32
    static let sha256Bytes = 32
    /// Wire framing upper bound for offer payloads (16 MiB). Current local
    /// `BitchatFilePacket` bursts are further capped at `FileTransferLimits.maxFramedFileBytes`
    /// (~1.13 MiB for a 1 MiB file + TLV metadata) by `WiFiBulkTransferService`,
    /// which declines larger offers with `.payloadTooLarge`.
    static let maxBulkPayloadBytes: UInt32 = 16 * 1024 * 1024
    static let maxFilenameHintBytes = 128

    let version: UInt8
    let transferID: String
    /// Single-use random service token advertised over P2P Wi-Fi (never a stable peer ID).
    let serviceToken: String
    /// Optional direct TCP port when using an already-bound listener (0 if Bonjour-resolved).
    let port: UInt16
    let transportKind: WiFiBulkTransportKind
    let payloadSize: UInt32
    let payloadSHA256: Data
    /// Ephemeral 256-bit ChaCha20-Poly1305 key negotiated inside the Noise XX session.
    let transferKey: Data
    let filenameHint: String?

    private enum TLVType: UInt8 {
        case version = 0x01
        case transferID = 0x02
        case serviceToken = 0x03
        case port = 0x04
        case transportKind = 0x05
        case payloadSize = 0x06
        case payloadSHA256 = 0x07
        case transferKey = 0x08
        case filenameHint = 0x09
    }

    init?(
        version: UInt8 = Self.currentVersion,
        transferID: String,
        serviceToken: String,
        port: UInt16 = 0,
        transportKind: WiFiBulkTransportKind,
        payloadSize: UInt32,
        payloadSHA256: Data,
        transferKey: Data,
        filenameHint: String? = nil
    ) {
        let idBytes = Data(transferID.utf8)
        let tokenBytes = Data(serviceToken.utf8)
        guard version == Self.currentVersion,
              !idBytes.isEmpty, idBytes.count <= Self.maxTransferIDBytes,
              !tokenBytes.isEmpty, tokenBytes.count <= Self.maxServiceTokenBytes,
              payloadSize > 0, payloadSize <= Self.maxBulkPayloadBytes,
              payloadSHA256.count == Self.sha256Bytes,
              transferKey.count == Self.transferKeyBytes else {
            return nil
        }
        if let filenameHint, filenameHint.utf8.count > Self.maxFilenameHintBytes {
            return nil
        }

        self.version = version
        self.transferID = transferID
        self.serviceToken = serviceToken
        self.port = port
        self.transportKind = transportKind
        self.payloadSize = payloadSize
        self.payloadSHA256 = payloadSHA256
        self.transferKey = transferKey
        self.filenameHint = filenameHint
    }

    func encode() -> Data {
        var writer = TLVWriter(lengthWidth: .twoBytes, capacity: 256)
        writer.append(TLVType.version.rawValue, byte: version)
        writer.append(TLVType.transferID.rawValue, Data(transferID.utf8))
        writer.append(TLVType.serviceToken.rawValue, Data(serviceToken.utf8))
        writer.append(TLVType.port.rawValue, bigEndian: port)
        writer.append(TLVType.transportKind.rawValue, byte: transportKind.rawValue)
        writer.append(TLVType.payloadSize.rawValue, bigEndian: payloadSize)
        writer.append(TLVType.payloadSHA256.rawValue, payloadSHA256)
        writer.append(TLVType.transferKey.rawValue, transferKey)
        if let filenameHint, !filenameHint.isEmpty {
            writer.append(TLVType.filenameHint.rawValue, Data(filenameHint.utf8))
        }
        return writer.data
    }

    static func decode(_ data: Data) -> WiFiBulkOfferPayload? {
        guard !data.isEmpty, data.count <= 1024 else { return nil }
        var reader = TLVReader(data, lengthWidth: .twoBytes)

        var version: UInt8?
        var transferID: String?
        var serviceToken: String?
        var port: UInt16 = 0
        var transportKind: WiFiBulkTransportKind?
        var payloadSize: UInt32?
        var payloadSHA256: Data?
        var transferKey: Data?
        var filenameHint: String?

        loop: while true {
            switch reader.next() {
            case .end:
                break loop
            case .malformed:
                return nil
            case .entry(let tag, let value):
                switch TLVType(rawValue: tag) {
                case .version:
                    guard value.count == 1 else { return nil }
                    version = value[value.startIndex]
                case .transferID:
                    guard let s = String(data: value, encoding: .utf8) else { return nil }
                    transferID = s
                case .serviceToken:
                    guard let s = String(data: value, encoding: .utf8) else { return nil }
                    serviceToken = s
                case .port:
                    guard let p = value.readBigEndian(UInt16.self) else { return nil }
                    port = p
                case .transportKind:
                    guard value.count == 1,
                          let kind = WiFiBulkTransportKind(rawValue: value[value.startIndex]) else {
                        return nil
                    }
                    transportKind = kind
                case .payloadSize:
                    guard let size = value.readBigEndian(UInt32.self) else { return nil }
                    payloadSize = size
                case .payloadSHA256:
                    payloadSHA256 = Data(value)
                case .transferKey:
                    transferKey = Data(value)
                case .filenameHint:
                    guard let hint = String(data: value, encoding: .utf8) else { return nil }
                    filenameHint = hint
                case nil:
                    continue
                }
            }
        }

        guard let version,
              let transferID,
              let serviceToken,
              let transportKind,
              let payloadSize,
              let payloadSHA256,
              let transferKey else {
            return nil
        }

        return WiFiBulkOfferPayload(
            version: version,
            transferID: transferID,
            serviceToken: serviceToken,
            port: port,
            transportKind: transportKind,
            payloadSize: payloadSize,
            payloadSHA256: payloadSHA256,
            transferKey: transferKey,
            filenameHint: filenameHint
        )
    }
}

struct WiFiBulkAcceptPayload: Equatable, Sendable {
    static let currentVersion: UInt8 = 1

    let version: UInt8
    let transferID: String
    let accepted: Bool
    let selectedTransportKind: WiFiBulkTransportKind?
    let declineReason: WiFiBulkDeclineReason?

    private enum TLVType: UInt8 {
        case version = 0x01
        case transferID = 0x02
        case accepted = 0x03
        case selectedTransportKind = 0x04
        case declineReason = 0x05
    }

    init?(
        version: UInt8 = Self.currentVersion,
        transferID: String,
        accepted: Bool,
        selectedTransportKind: WiFiBulkTransportKind? = nil,
        declineReason: WiFiBulkDeclineReason? = nil
    ) {
        let idBytes = Data(transferID.utf8)
        guard version == Self.currentVersion,
              !idBytes.isEmpty, idBytes.count <= WiFiBulkOfferPayload.maxTransferIDBytes else {
            return nil
        }
        self.version = version
        self.transferID = transferID
        self.accepted = accepted
        self.selectedTransportKind = selectedTransportKind
        self.declineReason = declineReason
    }

    func encode() -> Data {
        var writer = TLVWriter(lengthWidth: .twoBytes, capacity: 128)
        writer.append(TLVType.version.rawValue, byte: version)
        writer.append(TLVType.transferID.rawValue, Data(transferID.utf8))
        writer.append(TLVType.accepted.rawValue, byte: accepted ? 1 : 0)
        if let selectedTransportKind {
            writer.append(TLVType.selectedTransportKind.rawValue, byte: selectedTransportKind.rawValue)
        }
        if let declineReason {
            writer.append(TLVType.declineReason.rawValue, byte: declineReason.rawValue)
        }
        return writer.data
    }

    static func decode(_ data: Data) -> WiFiBulkAcceptPayload? {
        guard !data.isEmpty, data.count <= 256 else { return nil }
        var reader = TLVReader(data, lengthWidth: .twoBytes)

        var version: UInt8?
        var transferID: String?
        var accepted: Bool?
        var selectedKind: WiFiBulkTransportKind?
        var declineReason: WiFiBulkDeclineReason?

        loop: while true {
            switch reader.next() {
            case .end:
                break loop
            case .malformed:
                return nil
            case .entry(let tag, let value):
                switch TLVType(rawValue: tag) {
                case .version:
                    guard value.count == 1 else { return nil }
                    version = value[value.startIndex]
                case .transferID:
                    guard let s = String(data: value, encoding: .utf8) else { return nil }
                    transferID = s
                case .accepted:
                    guard value.count == 1, value[value.startIndex] <= 1 else { return nil }
                    accepted = value[value.startIndex] == 1
                case .selectedTransportKind:
                    guard value.count == 1,
                          let kind = WiFiBulkTransportKind(rawValue: value[value.startIndex]) else {
                        return nil
                    }
                    selectedKind = kind
                case .declineReason:
                    guard value.count == 1,
                          let reason = WiFiBulkDeclineReason(rawValue: value[value.startIndex]) else {
                        return nil
                    }
                    declineReason = reason
                case nil:
                    continue
                }
            }
        }

        guard let version, let transferID, let accepted else { return nil }
        return WiFiBulkAcceptPayload(
            version: version,
            transferID: transferID,
            accepted: accepted,
            selectedTransportKind: selectedKind,
            declineReason: declineReason
        )
    }
}

// MARK: - Per-Chunk ChaCha20-Poly1305 AEAD Stream Framing

enum WiFiBulkCryptoError: Error, Equatable {
    case invalidKeyLength
    case invalidDigestLength
    case emptyPayload
    case payloadTooLarge
    case malformedFrame
    case sequenceMismatch
    case authenticationFailed
    case digestMismatch
}

/// Authenticated streaming framing for P2P Wi-Fi bulk bursts.
///
/// Wire frame layout per chunk:
/// `[frameLen: UInt32 BE][chunkIndex: UInt32 BE][flags: UInt8][ciphertext + 16B Poly1305 tag]`
///
/// Nonce (12 bytes): `[0x42, 0x57, 0x31, 0x00] || uint64be(chunkIndex)` (unique per chunk under ephemeral key).
/// AAD: `"bitchat-wifi-bulk-v1" || transferID || payloadSHA256 || uint32be(chunkIndex) || flags`.
enum WiFiBulkFrameCrypto {
    static let defaultChunkSize = 32 * 1024 // 32 KiB chunks over P2P Wi-Fi
    static let maxChunkCiphertextBytes = 128 * 1024
    static let receiverAuthTagBytes = 32
    private static let finalFlag: UInt8 = 0x01
    private static let noncePrefix: [UInt8] = [0x42, 0x57, 0x31, 0x00] // "BW1\0"
    private static let aadContext = Data("bitchat-wifi-bulk-v1".utf8)
    private static let receiverAuthContext = Data("bitchat-wifi-bulk-auth-v1".utf8)

    /// Computes a 32-byte HMAC-SHA256 proof sent by the connecting receiver
    /// before the sender consumes its single-use listener or streams bytes,
    /// proving possession of the Noise-negotiated `transferKey` against LAN
    /// connection-hijacking DoS.
    static func receiverAuthProof(
        transferKey: Data,
        transferID: String,
        serviceToken: String
    ) -> Data {
        let key = SymmetricKey(data: transferKey)
        var message = Data()
        message.append(receiverAuthContext)
        message.append(0x00)
        message.append(Data(transferID.utf8))
        message.append(0x00)
        message.append(Data(serviceToken.utf8))
        return Data(HMAC<SHA256>.authenticationCode(for: message, using: key))
    }

    /// Constant-time comparison for the 32-byte receiver authentication proof.
    static func verifyReceiverAuthProof(_ candidate: Data, expected: Data) -> Bool {
        guard candidate.count == receiverAuthTagBytes,
              expected.count == receiverAuthTagBytes else {
            return false
        }
        var diff: UInt8 = 0
        for index in 0..<receiverAuthTagBytes {
            diff |= candidate[candidate.startIndex + index] ^ expected[expected.startIndex + index]
        }
        return diff == 0
    }

    static func sealStream(
        payload: Data,
        transferKey: Data,
        transferID: String,
        payloadSHA256: Data,
        chunkSize: Int = defaultChunkSize
    ) throws -> Data {
        guard transferKey.count == WiFiBulkOfferPayload.transferKeyBytes else {
            throw WiFiBulkCryptoError.invalidKeyLength
        }
        guard payloadSHA256.count == WiFiBulkOfferPayload.sha256Bytes else {
            throw WiFiBulkCryptoError.invalidDigestLength
        }
        guard !payload.isEmpty else {
            throw WiFiBulkCryptoError.emptyPayload
        }
        guard payload.count <= Int(WiFiBulkOfferPayload.maxBulkPayloadBytes) else {
            throw WiFiBulkCryptoError.payloadTooLarge
        }

        let key = SymmetricKey(data: transferKey)
        let effectiveChunk = max(1024, min(chunkSize, maxChunkCiphertextBytes - 32))
        var stream = Data()
        stream.reserveCapacity(payload.count + ((payload.count / effectiveChunk) + 1) * 32)

        var offset = payload.startIndex
        var chunkIndex: UInt32 = 0
        while offset < payload.endIndex {
            let end = payload.index(offset, offsetBy: min(effectiveChunk, payload.distance(from: offset, to: payload.endIndex)))
            let isFinal = end == payload.endIndex
            let flags: UInt8 = isFinal ? finalFlag : 0
            let chunk = payload[offset..<end]
            let nonce = try makeNonce(chunkIndex: chunkIndex)
            let aad = makeAAD(
                transferID: transferID,
                payloadSHA256: payloadSHA256,
                chunkIndex: chunkIndex,
                flags: flags
            )
            let sealed = try ChaChaPoly.seal(chunk, using: key, nonce: nonce, authenticating: aad)
            let bodyCount = 4 + 1 + sealed.ciphertext.count + sealed.tag.count
            stream.appendBigEndian(UInt32(bodyCount))
            stream.appendBigEndian(chunkIndex)
            stream.append(flags)
            stream.append(sealed.ciphertext)
            stream.append(sealed.tag)

            offset = end
            chunkIndex &+= 1
        }
        return stream
    }

    static func openStream(
        _ stream: Data,
        transferKey: Data,
        transferID: String,
        expectedSHA256: Data,
        expectedSize: Int
    ) throws -> Data {
        guard transferKey.count == WiFiBulkOfferPayload.transferKeyBytes else {
            throw WiFiBulkCryptoError.invalidKeyLength
        }
        guard expectedSHA256.count == WiFiBulkOfferPayload.sha256Bytes else {
            throw WiFiBulkCryptoError.invalidDigestLength
        }
        guard expectedSize > 0, expectedSize <= Int(WiFiBulkOfferPayload.maxBulkPayloadBytes) else {
            throw WiFiBulkCryptoError.payloadTooLarge
        }

        let key = SymmetricKey(data: transferKey)
        var plaintext = Data()
        plaintext.reserveCapacity(expectedSize)

        var offset = stream.startIndex
        var expectedIndex: UInt32 = 0
        var sawFinal = false

        while offset < stream.endIndex {
            guard !sawFinal else { throw WiFiBulkCryptoError.malformedFrame }
            guard stream.distance(from: offset, to: stream.endIndex) >= 4 else {
                throw WiFiBulkCryptoError.malformedFrame
            }
            let lenEnd = stream.index(offset, offsetBy: 4)
            guard let bodyLenU32 = stream[offset..<lenEnd].readBigEndian(UInt32.self) else {
                throw WiFiBulkCryptoError.malformedFrame
            }
            let bodyLen = Int(bodyLenU32)
            // Minimum body: 4B index + 1B flags + 1B plaintext + 16B Poly1305 tag = 22B
            guard bodyLen >= 22, bodyLen <= maxChunkCiphertextBytes + 21 else {
                throw WiFiBulkCryptoError.malformedFrame
            }
            guard stream.distance(from: lenEnd, to: stream.endIndex) >= bodyLen else {
                throw WiFiBulkCryptoError.malformedFrame
            }

            let idxEnd = stream.index(lenEnd, offsetBy: 4)
            guard let chunkIndex = stream[lenEnd..<idxEnd].readBigEndian(UInt32.self) else {
                throw WiFiBulkCryptoError.malformedFrame
            }
            guard chunkIndex == expectedIndex else {
                throw WiFiBulkCryptoError.sequenceMismatch
            }

            let flags = stream[idxEnd]
            let ctStart = stream.index(after: idxEnd)
            let frameEnd = stream.index(lenEnd, offsetBy: bodyLen)
            let tagStart = stream.index(frameEnd, offsetBy: -16)

            let ciphertext = stream[ctStart..<tagStart]
            let tag = stream[tagStart..<frameEnd]
            let nonce = try makeNonce(chunkIndex: chunkIndex)
            let aad = makeAAD(
                transferID: transferID,
                payloadSHA256: expectedSHA256,
                chunkIndex: chunkIndex,
                flags: flags
            )

            let box = try ChaChaPoly.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            let chunk: Data
            do {
                chunk = try ChaChaPoly.open(box, using: key, authenticating: aad)
            } catch {
                throw WiFiBulkCryptoError.authenticationFailed
            }

            guard plaintext.count + chunk.count <= expectedSize else {
                throw WiFiBulkCryptoError.payloadTooLarge
            }
            plaintext.append(chunk)
            if (flags & finalFlag) != 0 {
                sawFinal = true
            }
            offset = frameEnd
            expectedIndex &+= 1
        }

        guard sawFinal, plaintext.count == expectedSize else {
            throw WiFiBulkCryptoError.malformedFrame
        }
        let actualDigest = Data(SHA256.hash(data: plaintext))
        guard actualDigest == expectedSHA256 else {
            throw WiFiBulkCryptoError.digestMismatch
        }
        return plaintext
    }

    private static func makeNonce(chunkIndex: UInt32) throws -> ChaChaPoly.Nonce {
        var bytes = Data(noncePrefix)
        bytes.appendBigEndian(UInt64(chunkIndex))
        return try ChaChaPoly.Nonce(data: bytes)
    }

    private static func makeAAD(
        transferID: String,
        payloadSHA256: Data,
        chunkIndex: UInt32,
        flags: UInt8
    ) -> Data {
        var aad = Data(capacity: aadContext.count + transferID.utf8.count + payloadSHA256.count + 5)
        aad.append(aadContext)
        aad.append(Data(transferID.utf8))
        aad.append(payloadSHA256)
        aad.appendBigEndian(chunkIndex)
        aad.append(flags)
        return aad
    }
}
