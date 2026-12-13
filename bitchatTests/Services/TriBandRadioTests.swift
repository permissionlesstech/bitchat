//
// TriBandRadioTests.swift
// bitchatTests
//
// End-to-end and unit coverage for the Tri-Band Radio Fabric:
// - Wire codecs & AEAD streaming crypto (`TriBandRadioPayloads`, `LoRaFrameCodec`)
// - Band 1: Ultra Wideband ranging, Crew Radar precision, and Point-to-Verify
// - Band 2: P2P Wi-Fi bulk burst upgrade, AEAD verification, and BLE fallback
// - Band 3: LoRa Meshtastic / KISS bridging, priority admission, duty-cycle
//           limits, and BLE <-> LoRa loop prevention
// - Coordinator capability sync, Stealth Mode gating, and Panic Wipe
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Combine
import CryptoKit
import Foundation
import os
import Testing
@testable import bitchat

// MARK: - Test Doubles

@MainActor
private final class MockUWBBackend: UWBSessionBackend {
    var isHardwareSupported: Bool = true
    var supportsDirectionMeasurement: Bool = true
    var tokenToReturn = Data("mock-uwb-token-bytes-0123456789".utf8)
    var runSessionSucceeds: Bool = true

    private(set) var createdPeers: [PeerID] = []
    private(set) var ranPeers: [(PeerID, Data)] = []
    private(set) var invalidatedPeers: [PeerID] = []
    private(set) var invalidateAllCount = 0

    private var updateHandlers: [PeerID: @MainActor @Sendable (Float?, UWBDirectionVector?) -> Void] = [:]
    private var invalidationHandlers: [PeerID: @MainActor @Sendable (String) -> Void] = [:]

    func createSession(
        for peerID: PeerID,
        onUpdate: @escaping @MainActor @Sendable (Float?, UWBDirectionVector?) -> Void,
        onInvalidated: @escaping @MainActor @Sendable (String) -> Void
    ) -> Data? {
        guard isHardwareSupported else { return nil }
        createdPeers.append(peerID)
        updateHandlers[peerID] = onUpdate
        invalidationHandlers[peerID] = onInvalidated
        return tokenToReturn
    }

    @discardableResult
    func runSession(for peerID: PeerID, remoteTokenData: Data) -> Bool {
        ranPeers.append((peerID, remoteTokenData))
        return runSessionSucceeds
    }

    func invalidateSession(for peerID: PeerID) {
        invalidatedPeers.append(peerID)
        updateHandlers.removeValue(forKey: peerID)
        invalidationHandlers.removeValue(forKey: peerID)
    }

    func invalidateAll() {
        invalidateAllCount += 1
        updateHandlers.removeAll()
        invalidationHandlers.removeAll()
    }

    func emitSample(for peerID: PeerID, distance: Float?, direction: UWBDirectionVector? = nil) {
        updateHandlers[peerID]?(distance, direction)
    }
}

private final class LoopbackWiFiBulkBackend: WiFiBulkLinkBackend, @unchecked Sendable {
    var isWiFiAwareSupported: Bool = true
    var preferredTransportKind: WiFiBulkTransportKind { isWiFiAwareSupported ? .wifiAware : .awdlBonjour }

    private let lock = NSLock()
    private var streamsByToken: [String: Data] = [:]
    private var expectedAuthByToken: [String: Data] = [:]
    private var senderCompletionByToken: [String: @Sendable (Result<Void, Error>) -> Void] = [:]
    private(set) var startedListenerTransferIDs: [String] = []
    private(set) var cancelledTransferIDs: [String] = []
    var failListener = false
    /// Optional artificial delay inside `startSenderListener` to exercise
    /// cancellation/teardown while listener startup is suspended in flight.
    var delayListenerStartNanoseconds: UInt64 = 0
    /// When true, `receiveFromPeer` suspends until cancelled to simulate a
    /// peer that opens TCP and stops sending without closing the socket.
    var stallReceiveForever = false

    func startSenderListener(
        transferID: String,
        serviceToken: String,
        expectedReceiverAuth: Data,
        sealedStream: Data,
        onProgress: @escaping @Sendable (Double) -> Void,
        onTransferCompleted: @escaping @Sendable (Result<Void, Error>) -> Void
    ) async throws -> UInt16 {
        lock.withLock {
            startedListenerTransferIDs.append(transferID)
        }
        if delayListenerStartNanoseconds > 0 {
            // Deliberately ignore Task cancellation here to simulate a backend
            // whose listener finishes registering right as teardown runs.
            let end = Date().addingTimeInterval(Double(delayListenerStartNanoseconds) / 1_000_000_000.0)
            while Date() < end {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        if failListener {
            throw WiFiBulkLinkError.listenerFailed
        }
        lock.withLock {
            streamsByToken[serviceToken] = sealedStream
            expectedAuthByToken[serviceToken] = expectedReceiverAuth
            senderCompletionByToken[serviceToken] = { result in
                onProgress(1.0)
                onTransferCompleted(result)
            }
        }
        return 42420
    }

    func receiveFromPeer(
        transferID: String,
        serviceToken: String,
        receiverAuth: Data,
        maxEncryptedBytes: Int,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Data {
        if stallReceiveForever {
            while !Task.isCancelled {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            throw WiFiBulkLinkError.cancelled
        }
        let outcome: Result<(Data, (@Sendable (Result<Void, Error>) -> Void)?), WiFiBulkLinkError> = lock.withLock {
            guard let expected = expectedAuthByToken[serviceToken] else {
                return .failure(.connectionFailed)
            }
            guard WiFiBulkFrameCrypto.verifyReceiverAuthProof(receiverAuth, expected: expected) else {
                // Reject unauthenticated probes WITHOUT consuming the single-use listener!
                return .failure(.authenticationFailed)
            }
            expectedAuthByToken.removeValue(forKey: serviceToken)
            guard let stream = streamsByToken.removeValue(forKey: serviceToken) else {
                return .failure(.connectionFailed)
            }
            let completion = senderCompletionByToken.removeValue(forKey: serviceToken)
            return .success((stream, completion))
        }

        let (stream, completion): (Data, (@Sendable (Result<Void, Error>) -> Void)?)
        switch outcome {
        case .success(let pair):
            (stream, completion) = pair
        case .failure(let error):
            throw error
        }
        guard stream.count <= maxEncryptedBytes else {
            completion?(.failure(WiFiBulkLinkError.payloadTooLarge))
            throw WiFiBulkLinkError.payloadTooLarge
        }
        onProgress(1.0)
        completion?(.success(()))
        return stream
    }

    func cancel(transferID: String) {
        lock.lock()
        cancelledTransferIDs.append(transferID)
        lock.unlock()
    }

    func cancelAll() {
        lock.lock()
        streamsByToken.removeAll()
        expectedAuthByToken.removeAll()
        senderCompletionByToken.removeAll()
        lock.unlock()
    }
}

@MainActor
private final class MockLoRaBackend: LoRaRadioBackend {
    var onDiscoveredDevice: (@MainActor (LoRaHardwareDevice) -> Void)?
    var onConnectionStateChanged: (@MainActor (LoRaConnectionState) -> Void)?
    var onReceivedAirPayload: (@MainActor (Data, LoRaRadioProtocol) -> Void)?

    private(set) var transmittedFrames: [(chunk: Data, packetID: UInt32, proto: LoRaRadioProtocol)] = []
    private(set) var didDisconnect = false
    var transmitSucceeds = true
    /// Simulates Meshtastic `PacketHistory` duplicate filtering by outer `MeshPacket.id`.
    var enforceMeshtasticPacketDedup = false
    private var seenMeshtasticOuterIDs: Set<UInt32> = []
    /// Optional remote peer backend to simulate 20 km over-the-air LoRa propagation.
    weak var airPeer: MockLoRaBackend?

    func startScanning() {
        onConnectionStateChanged?(.scanning)
    }

    func stopScanning() {
        onConnectionStateChanged?(.disconnected)
    }

    func connect(deviceID: String) {
        let device = LoRaHardwareDevice(
            id: deviceID,
            name: "Heltec-V3-\(deviceID)",
            radioProtocol: .meshtastic,
            rssi: -62
        )
        onConnectionStateChanged?(.connected(device: device))
    }

    func disconnect() {
        didDisconnect = true
        onConnectionStateChanged?(.disconnected)
    }

    @discardableResult
    func transmitAirPayload(
        _ chunkBytes: Data,
        packetID: UInt32,
        protocolUsed: LoRaRadioProtocol
    ) -> Bool {
        guard transmitSucceeds else { return false }
        transmittedFrames.append((chunkBytes, packetID, protocolUsed))
        if let airPeer {
            // Round-trip through the real protocol framing (Meshtastic protobuf or KISS)!
            switch protocolUsed {
            case .meshtastic:
                if enforceMeshtasticPacketDedup && !seenMeshtasticOuterIDs.insert(packetID).inserted {
                    // Meshtastic firmware discards duplicate outer MeshPacket.id values.
                    return true
                }
                if let fromRadio = Self.encodeTestFromRadio(payload: chunkBytes, packetID: packetID),
                   let decoded = MeshtasticBLEFrameCodec.decodeFromRadio(fromRadio) {
                    airPeer.onReceivedAirPayload?(decoded, .meshtastic)
                }
            case .rnodeKISS:
                let kiss = KISSFrameCodec.encode(chunkBytes)
                var decoder = KISSFrameCodec.StreamDecoder()
                for frame in decoder.append(kiss) {
                    airPeer.onReceivedAirPayload?(frame, .rnodeKISS)
                }
            }
        }
        return true
    }

    /// Encodes a Meshtastic `FromRadio` protobuf wrapping a `PRIVATE_APP` (256) payload for tests.
    nonisolated static func encodeTestFromRadio(payload: Data, packetID: UInt32) -> Data? {
        guard !payload.isEmpty, payload.count <= MeshtasticBLEFrameCodec.maxPayloadBytes else { return nil }
        func appendVarint(_ value: UInt64, to out: inout Data) {
            var v = value
            while v >= 0x80 {
                out.append(UInt8((v & 0x7F) | 0x80))
                v >>= 7
            }
            out.append(UInt8(v))
        }
        func appendBytes(field: UInt64, _ bytes: Data, to out: inout Data) {
            appendVarint((field << 3) | 2, to: &out)
            appendVarint(UInt64(bytes.count), to: &out)
            out.append(bytes)
        }
        var dataMsg = Data()
        appendVarint((1 << 3) | 0, to: &dataMsg)
        appendVarint(MeshtasticBLEFrameCodec.privateAppPortnum, to: &dataMsg)
        appendBytes(field: 2, payload, to: &dataMsg)

        var meshPacket = Data()
        appendVarint((2 << 3) | 5, to: &meshPacket)
        var bcast = MeshtasticBLEFrameCodec.broadcastNodeAddress.littleEndian
        withUnsafeBytes(of: &bcast) { meshPacket.append(contentsOf: $0) }
        appendBytes(field: 4, dataMsg, to: &meshPacket)
        appendVarint((6 << 3) | 5, to: &meshPacket)
        var idLE = packetID.littleEndian
        withUnsafeBytes(of: &idLE) { meshPacket.append(contentsOf: $0) }

        var fromRadio = Data()
        appendBytes(field: 2, meshPacket, to: &fromRadio)
        return fromRadio
    }
}

private final class MockTriBandTransport: MeshTriBandTransporting, @unchecked Sendable {
    var advertised: PeerCapabilities = []
    var peerCapabilities: [PeerID: PeerCapabilities] = [:]
    var sentUWB: [(Data, PeerID)] = []
    var sentWiFiOffers: [(Data, PeerID)] = []
    var sentWiFiAccepts: [(Data, PeerID)] = []
    var deliveredFiles: [(BitchatFilePacket, PeerID, String)] = []
    var injectedPackets: [BitchatPacket] = []
    var onOutboundMeshPacketForBridge: (
        @MainActor @Sendable (
            BitchatPacket,
            Bool,
            (@MainActor @Sendable (Bool) -> Void)?
        ) -> LoRaBridgeEnqueueResult
    )?

    func setLocalCapability(_ capability: PeerCapabilities, enabled: Bool) {
        if enabled {
            advertised.insert(capability)
        } else {
            advertised.remove(capability)
        }
    }

    func peerAdvertisesCapability(_ capability: PeerCapabilities, peerID: PeerID) -> Bool {
        peerCapabilities[peerID.toShort()]?.contains(capability) ?? false
    }

    func reachablePeers(advertising capability: PeerCapabilities) -> [PeerID] {
        peerCapabilities.compactMap { $0.value.contains(capability) ? $0.key : nil }
    }

    func sendUWBHandshake(_ payload: Data, to peerID: PeerID) {
        sentUWB.append((payload, peerID))
    }

    func sendWiFiBulkOffer(_ payload: Data, to peerID: PeerID) {
        sentWiFiOffers.append((payload, peerID))
    }

    func sendWiFiBulkAccept(_ payload: Data, to peerID: PeerID) {
        sentWiFiAccepts.append((payload, peerID))
    }

    func deliverExternalPrivateFile(_ filePacket: BitchatFilePacket, from peerID: PeerID, transferID: String) {
        deliveredFiles.append((filePacket, peerID, transferID))
    }

    func injectExternalMeshPacket(_ packet: BitchatPacket) {
        injectedPackets.append(packet)
    }

    @MainActor
    func flushCarriedCourierEnvelopesToExternalRadio() {}
}

private func makeIsolatedDefaults() -> UserDefaults {
    let suite = "chat.bitchat.triband.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    return defaults
}

// MARK: - Protocol & Crypto Tests

@Suite("TriBandRadioPayloads & LoRaFrameCodec")
struct TriBandWireProtocolTests {
    @Test func uwbHandshakeRoundTripsAndRejectsInvalidTokens() throws {
        let nonce = Data(repeating: 0xAB, count: 16)
        let groupID = Data(repeating: 0xCD, count: 16)
        let token = Data("opaque-ni-discovery-token".utf8)

        let payload = try #require(UWBHandshakePayload(
            purpose: .proximityVerify,
            discoveryTokenData: token,
            challengeNonce: nonce,
            groupID: groupID,
            timestampMs: 1_765_000_000_000
        ))
        var encoded = payload.encode()
        // Append an unknown TLV tag (0x7F) to confirm forward-compatible skipping.
        encoded.append(0x7F)
        encoded.appendBigEndian(UInt16(3))
        encoded.append(contentsOf: [0x01, 0x02, 0x03])

        let decoded = try #require(UWBHandshakePayload.decode(encoded))
        #expect(decoded == payload)

        // Non-stop handshake without a discovery token must be rejected.
        #expect(UWBHandshakePayload(purpose: .crewRadar, discoveryTokenData: Data()) == nil)
        // Stop handshake allows empty discovery token.
        let stop = try #require(UWBHandshakePayload(purpose: .stop, discoveryTokenData: Data(), timestampMs: 42))
        #expect(UWBHandshakePayload.decode(stop.encode()) == stop)
    }

    @Test func wifiBulkOfferAcceptAndAEADStreamRoundTripAndDetectTampering() throws {
        let key = Data((0..<32).map { UInt8($0) })
        let plaintext = Data((0..<70_000).map { UInt8($0 % 251) }) // > 2 chunks (32 KiB each)
        let digest = Data(SHA256.hash(data: plaintext))

        let offer = try #require(WiFiBulkOfferPayload(
            transferID: "tx-bulk-01",
            serviceToken: "bc-deadbeef01020304",
            port: 55123,
            transportKind: .wifiAware,
            payloadSize: UInt32(plaintext.count),
            payloadSHA256: digest,
            transferKey: key,
            filenameHint: "photo.jpg"
        ))
        #expect(WiFiBulkOfferPayload.decode(offer.encode()) == offer)

        let accept = try #require(WiFiBulkAcceptPayload(
            transferID: "tx-bulk-01",
            accepted: true,
            selectedTransportKind: .wifiAware
        ))
        #expect(WiFiBulkAcceptPayload.decode(accept.encode()) == accept)

        // Seal & open multi-chunk AEAD stream
        let sealed = try WiFiBulkFrameCrypto.sealStream(
            payload: plaintext,
            transferKey: key,
            transferID: "tx-bulk-01",
            payloadSHA256: digest
        )
        let opened = try WiFiBulkFrameCrypto.openStream(
            sealed,
            transferKey: key,
            transferID: "tx-bulk-01",
            expectedSHA256: digest,
            expectedSize: plaintext.count
        )
        #expect(opened == plaintext)

        // Flip a ciphertext byte -> must fail AEAD authentication
        var tampered = sealed
        tampered[25] ^= 0xFF
        #expect(throws: WiFiBulkCryptoError.authenticationFailed) {
            _ = try WiFiBulkFrameCrypto.openStream(
                tampered,
                transferKey: key,
                transferID: "tx-bulk-01",
                expectedSHA256: digest,
                expectedSize: plaintext.count
            )
        }

        // Wrong transferID AAD -> must fail AEAD authentication
        #expect(throws: WiFiBulkCryptoError.authenticationFailed) {
            _ = try WiFiBulkFrameCrypto.openStream(
                sealed,
                transferKey: key,
                transferID: "tx-other-id",
                expectedSHA256: digest,
                expectedSize: plaintext.count
            )
        }
    }

    @Test func loraChunkingCompressionCRCAndOutOfOrderReassembly() throws {
        // 1. Repetitive payload compresses cleanly into a compressed envelope
        let compressible = Data(String(repeating: "SOS meetup at north ridge 37.77,-122.41; ", count: 16).utf8)
        let compressedFrames = try #require(LoRaFrameCodec.encodeRawPayload(compressible, maxAirFrameBytes: 120))
        #expect(compressedFrames[0].isCompressed)
        let decodedCompressed = try #require(
            LoRaFrameCodec.decodeReassembledBody(compressedFrames[0].payload, isCompressed: true)
        )
        #expect(decodedCompressed == compressible)

        // 2. High-entropy 360-byte payload spans >= 3 chunks at 120-byte air MTU
        let body = Data((0..<360).map { i in UInt8((i * 73 ^ (i >> 2) ^ 0xA5) & 0xFF) })
        let frames = try #require(LoRaFrameCodec.encodeRawPayload(body, maxAirFrameBytes: 120))
        #expect(frames.count >= 3)

        // Corrupt a byte in encoded frame -> CRC16 must reject
        var corrupted = try #require(frames[0].encode())
        corrupted[corrupted.count - 1] ^= 0x01
        #expect(LoRaChunkFrame.decode(corrupted) == nil)

        // Deliver chunks out of order -> reassembles identically
        var reassembler = LoRaReassemblyBuffer()
        let t0 = Date(timeIntervalSince1970: 1_765_000_000)
        var reassembled: Data?
        for frame in frames.reversed() {
            let wire = try #require(frame.encode())
            let decoded = try #require(LoRaChunkFrame.decode(wire))
            reassembled = reassembler.insert(decoded, now: t0)
        }
        #expect(reassembled == body)
        #expect(reassembler.activeCount == 0)
    }

    @Test func kissAndMeshtasticFramingRoundTrip() throws {
        let rawWithSpecials = Data([0x42, 0x43, KISSFrameCodec.fend, 0x01, KISSFrameCodec.fesc, 0xFF])
        let kissWire = KISSFrameCodec.encode(rawWithSpecials)
        var decoder = KISSFrameCodec.StreamDecoder()
        // Feed 2 bytes at a time like chunked BLE UART notifications
        var extracted: [Data] = []
        var offset = 0
        while offset < kissWire.count {
            let end = min(offset + 2, kissWire.count)
            extracted.append(contentsOf: decoder.append(kissWire.subdata(in: offset..<end)))
            offset = end
        }
        #expect(extracted == [rawWithSpecials])

        // Meshtastic FromRadio PRIVATE_APP (256) round-trip
        let meshFromRadio = try #require(MockLoRaBackend.encodeTestFromRadio(payload: rawWithSpecials, packetID: 0x12345678))
        #expect(MeshtasticBLEFrameCodec.decodeFromRadio(meshFromRadio) == rawWithSpecials)

        // Non-PRIVATE_APP Meshtastic packet (e.g. text portnum 1) must be ignored
        let nonPrivate = Data([0x12, 0x08, 0x22, 0x06, 0x08, 0x01, 0x12, 0x02, 0x68, 0x69])
        #expect(MeshtasticBLEFrameCodec.decodeFromRadio(nonPrivate) == nil)
    }
}

// MARK: - Band 1: UWB Tests

@Suite("Band 1 - UWBRangingService")
@MainActor
struct UWBRangingServiceTests {
    @Test func proximityVerificationRequiresThreeConsecutiveSub35cmSamplesAndResetsOnStepBack() {
        let defaults = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaults)
        var currentTime = Date(timeIntervalSince1970: 1_765_000_000)

        let backend = MockUWBBackend()
        let service = UWBRangingService(backend: backend, now: { currentTime }, userDefaults: defaults)
        service.setEnabled(true)

        let peer = PeerID(str: "0102030405060708")
        let localFP = String(repeating: "1", count: 64)
        let peerFP = String(repeating: "a", count: 64)
        var sentHandshakes: [Data] = []
        service.sendHandshakePayload = { payload, _ in sentHandshakes.append(payload) }
        service.localFingerprintProvider = { localFP }
        service.peerFingerprintProvider = { _ in peerFP }
        service.hasEstablishedNoiseSession = { _ in true }

        #expect(service.startProximityVerification(with: peer))
        #expect(sentHandshakes.count == 1)
        #expect(service.verificationState == .awaitingToken(peerID: peer))

        // Peer replies with its UWB discovery token + fresh 16-byte nonce over Noise
        let peerNonce = Data(repeating: 0x55, count: 16)
        let reply = UWBHandshakePayload(
            purpose: .proximityVerify,
            discoveryTokenData: Data("remote-peer-token".utf8),
            challengeNonce: peerNonce,
            timestampMs: 1_765_000_000_000
        )!
        service.handleInboundHandshakePayload(reply.encode(), from: peer)
        #expect(backend.ranPeers.count == 1)
        // Must not ping-pong a second handshake after receiving the reply
        #expect(sentHandshakes.count == 1)

        // Two close samples, then peer moves away (0.80 m) -> resets consecutive count
        backend.emitSample(for: peer, distance: 0.25)
        currentTime = currentTime.addingTimeInterval(0.5)
        backend.emitSample(for: peer, distance: 0.22)
        currentTime = currentTime.addingTimeInterval(0.5)
        backend.emitSample(for: peer, distance: 0.80)
        if case let .ranging(_, _, count, _) = service.verificationState {
            #expect(count == 0)
        } else {
            Issue.record("Expected ranging state with reset count, got \(service.verificationState)")
        }

        // Three consecutive close samples within 4s window -> readyToConfirm with SAS!
        currentTime = currentTime.addingTimeInterval(0.5)
        backend.emitSample(for: peer, distance: 0.30)
        currentTime = currentTime.addingTimeInterval(0.5)
        backend.emitSample(for: peer, distance: 0.24)
        currentTime = currentTime.addingTimeInterval(0.5)
        backend.emitSample(for: peer, distance: 0.19)

        if case let .readyToConfirm(confirmedPeer, fp, dist, sasCode) = service.verificationState {
            #expect(confirmedPeer == peer)
            #expect(fp == peerFP)
            #expect(dist <= 0.35)
            #expect(sasCode.count == 7) // "XXX XXX"
            // Wrong SAS code must be rejected
            let wrongSAS = sasCode == "000 000" ? "999 999" : "000 000"
            #expect(service.consumeConfirmedProximityVerification(confirmedSASCode: wrongSAS) == nil)
            // Exact matching SAS code succeeds
            let consumed = service.consumeConfirmedProximityVerification(confirmedSASCode: sasCode)
            #expect(consumed?.peerID == peer)
            #expect(consumed?.fingerprint == peerFP)
        } else {
            Issue.record("Expected readyToConfirm, got \(service.verificationState)")
        }

        #expect(service.verificationState == .idle)
    }

    @Test func proximityVerificationDefeatsTokenForwardingMITMWithNoiseBoundSAS() {
        // Direct honest pair (Alice <-> Bob) computes identical SAS codes.
        let aliceFP = String(repeating: "a", count: 64)
        let bobFP = String(repeating: "b", count: 64)
        let malloryFP = String(repeating: "e", count: 64)
        let nonceA = Data(repeating: 0x11, count: 16)
        let nonceB = Data(repeating: 0x22, count: 16)
        let tokenA = Data("alice-uwb-token".utf8)
        let tokenB = Data("bob-uwb-token".utf8)

        let honestAliceSAS = UWBProximityVerificationPolicy.deriveShortAuthCode(
            localFingerprint: aliceFP,
            remoteFingerprint: bobFP,
            localNonce: nonceA,
            remoteNonce: nonceB,
            localTokenData: tokenA,
            remoteTokenData: tokenB
        )
        let honestBobSAS = UWBProximityVerificationPolicy.deriveShortAuthCode(
            localFingerprint: bobFP,
            remoteFingerprint: aliceFP,
            localNonce: nonceB,
            remoteNonce: nonceA,
            localTokenData: tokenB,
            remoteTokenData: tokenA
        )
        #expect(honestAliceSAS == honestBobSAS)

        // Token-forwarding MITM: Mallory terminates separate Noise sessions with Alice
        // and Bob and forwards (tokenA, nonceA) and (tokenB, nonceB) unchanged.
        // Alice sees Mallory's Noise fingerprint; Bob also sees Mallory's Noise fingerprint.
        let mitmAliceSAS = UWBProximityVerificationPolicy.deriveShortAuthCode(
            localFingerprint: aliceFP,
            remoteFingerprint: malloryFP,
            localNonce: nonceA,
            remoteNonce: nonceB,
            localTokenData: tokenA,
            remoteTokenData: tokenB
        )
        let mitmBobSAS = UWBProximityVerificationPolicy.deriveShortAuthCode(
            localFingerprint: bobFP,
            remoteFingerprint: malloryFP,
            localNonce: nonceB,
            remoteNonce: nonceA,
            localTokenData: tokenB,
            remoteTokenData: tokenA
        )
        #expect(mitmAliceSAS != mitmBobSAS)
    }

    @Test func proximityVerificationReciprocatesWhenReplacingActiveCrewRadarSession() {
        let defaultsA = makeIsolatedDefaults()
        let defaultsB = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaultsA)
        PrivacyModeSettings.setMode(.everyday, in: defaultsB)

        var currentTime = Date(timeIntervalSince1970: 1_765_000_000)
        let backendA = MockUWBBackend()
        let backendB = MockUWBBackend()
        backendA.tokenToReturn = Data("alice-crew-token-v1".utf8)
        backendB.tokenToReturn = Data("bob-crew-token-v1".utf8)

        let alice = UWBRangingService(backend: backendA, now: { currentTime }, userDefaults: defaultsA)
        let bob = UWBRangingService(backend: backendB, now: { currentTime }, userDefaults: defaultsB)
        alice.setEnabled(true)
        bob.setEnabled(true)

        let aliceID = PeerID(str: "aaaaaaaaaaaaaaaa")
        let bobID = PeerID(str: "bbbbbbbbbbbbbbbb")
        let aliceFP = String(repeating: "a", count: 64)
        let bobFP = String(repeating: "b", count: 64)

        alice.localFingerprintProvider = { aliceFP }
        alice.peerFingerprintProvider = { _ in bobFP }
        alice.hasEstablishedNoiseSession = { _ in true }
        bob.localFingerprintProvider = { bobFP }
        bob.peerFingerprintProvider = { _ in aliceFP }
        bob.hasEstablishedNoiseSession = { _ in true }

        var aToBCount = 0
        var bToACount = 0
        alice.sendHandshakePayload = { payload, _ in
            aToBCount += 1
            bob.handleInboundHandshakePayload(payload, from: aliceID)
        }
        bob.sendHandshakePayload = { payload, _ in
            bToACount += 1
            alice.handleInboundHandshakePayload(payload, from: bobID)
        }

        // 1. Establish Crew Radar UWB session first.
        #expect(alice.startCrewRanging(with: bobID, groupID: Data(repeating: 0x09, count: 16)))
        #expect(aToBCount == 1)
        #expect(bToACount == 1)
        #expect(backendA.ranPeers.count == 1)
        #expect(backendB.ranPeers.count == 1)

        // 2. Alice now starts Point-to-Verify, creating a replacement NISession with a new token.
        backendA.tokenToReturn = Data("alice-verify-token-v2".utf8)
        #expect(alice.startProximityVerification(with: bobID))

        // Bob MUST reciprocate his existing token + fresh nonce exactly once (no loop),
        // and Alice MUST call runSession on her replacement NISession!
        #expect(aToBCount == 2)
        #expect(bToACount == 2)
        #expect(backendA.ranPeers.count == 2)
        #expect(backendB.ranPeers.count == 2)
        #expect(backendB.ranPeers.last?.1 == Data("alice-verify-token-v2".utf8))
        #expect(backendA.ranPeers.last?.1 == Data("bob-crew-token-v1".utf8))

        // 3. Emit 3 close samples on both sides -> both converge with the exact same SAS code!
        for _ in 0..<3 {
            backendA.emitSample(for: bobID, distance: 0.20)
            backendB.emitSample(for: aliceID, distance: 0.21)
            currentTime = currentTime.addingTimeInterval(0.4)
        }

        guard case let .readyToConfirm(_, _, _, sasAlice) = alice.verificationState,
              case let .readyToConfirm(_, _, _, sasBob) = bob.verificationState else {
            Issue.record("Expected both phones readyToConfirm, got A=\(alice.verificationState) B=\(bob.verificationState)")
            return
        }
        #expect(sasAlice == sasBob)
    }

    @Test func stealthModeAndPanicWipeDisableUWBAndClearSamples() {
        let defaults = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaults)
        let backend = MockUWBBackend()
        let service = UWBRangingService(backend: backend, userDefaults: defaults)
        service.setEnabled(true)
        #expect(service.shouldAdvertiseCapability)

        let peer = PeerID(str: "aabbccddeeff0011")
        #expect(service.startCrewRanging(with: peer, groupID: Data(repeating: 1, count: 16)))
        backend.emitSample(for: peer, distance: 2.5, direction: UWBDirectionVector(x: 0.5, z: -0.86))
        #expect(service.activeSamples[peer]?.formattedDistance == "2.5 m")

        // Flip to Stealth Mode -> immediately disables UWB & tears down sessions
        PrivacyModeSettings.setMode(.stealth, in: defaults)
        service.refreshForPrivacyMode()
        #expect(!service.shouldAdvertiseCapability)
        #expect(service.activeSamples.isEmpty)
        #expect(service.activeSessionPeers.isEmpty)

        // Panic wipe resets preference and invalidates backend
        service.resetForPanic()
        #expect(!TriBandRadioSettings.storedUWBEnabled(in: defaults))
        #expect(backend.invalidateAllCount >= 1)
    }

    @Test func crewRadarStoreAutonomouslyExpiresAndPublishesUWBSampleRemovalAfterTTL() async throws {
        struct ClockAndGateState: Sendable {
            var now: Date
            var requestedSleep: TimeInterval?
            var continuation: CheckedContinuation<Void, Never>?
        }

        let t0 = Date(timeIntervalSince1970: 1_800_600_000)
        let stateLock = OSAllocatedUnfairLock(initialState: ClockAndGateState(now: t0))

        let store = CrewRadarStore(
            now: { stateLock.withLock { $0.now } },
            sleepForInterval: { interval in
                await withCheckedContinuation { continuation in
                    stateLock.withLock {
                        $0.requestedSleep = interval
                        $0.continuation = continuation
                    }
                }
            }
        )

        let groupID = Data(repeating: 0x33, count: 16)
        let memberFP = String(repeating: "c", count: 64)
        var publishedSnapshots: [[String: UWBRangingSample]] = []
        let cancellable = store.$uwbSamplesByFingerprint.sink { snapshot in
            publishedSnapshots.append(snapshot)
        }
        defer { cancellable.cancel() }

        // Record UWB fix with ZERO GPS/check-in pins in the store.
        let sample = UWBRangingSample(
            peerID: PeerID(str: "cccccccccccccccc"),
            distanceMeters: 2.4,
            direction: UWBDirectionVector(x: 0.5, z: -0.866),
            timestamp: t0
        )
        store.recordUWBSample(sample, forFingerprint: memberFP)

        let expectedExpiry = t0.addingTimeInterval(UWBProximityVerificationPolicy.sampleTTLSeconds)
        #expect(store.nextOverallExpiryDate() == expectedExpiry)
        #expect(store.nextExpiryDate(for: groupID, memberFingerprints: [memberFP]) == expectedExpiry)
        #expect(store.activeUWBSample(forFingerprint: memberFP) == sample)

        // Wait until the store's autonomous expiry scheduler arms for the 10 s UWB TTL.
        for _ in 0..<40 {
            let armed = stateLock.withLock { $0.continuation != nil }
            if armed { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let armedSleep = stateLock.withLock { $0.requestedSleep }
        #expect(armedSleep == UWBProximityVerificationPolicy.sampleTTLSeconds)

        // Advance clock to exact TTL deadline and wake the scheduler:
        // stale UWB sample MUST be removed and published with no other UI event!
        let cont: CheckedContinuation<Void, Never>? = stateLock.withLock {
            $0.now = expectedExpiry
            let c = $0.continuation
            $0.continuation = nil
            return c
        }
        cont?.resume()

        for _ in 0..<40 where !store.uwbSamplesByFingerprint.isEmpty {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(store.uwbSamplesByFingerprint.isEmpty)
        #expect(store.activeUWBSample(forFingerprint: memberFP) == nil)
        #expect(store.nextOverallExpiryDate() == nil)
        #expect(store.nextExpiryDate(for: groupID, memberFingerprints: [memberFP]) == nil)
        #expect(publishedSnapshots.last?.isEmpty == true)
    }
}

// MARK: - Band 2: P2P Wi-Fi Bulk Tests

@Suite("Band 2 - WiFiBulkTransferService")
@MainActor
struct WiFiBulkTransferServiceTests {
    @Test func endToEndBulkBurstDeliversVerifiedPrivateMedia() async throws {
        let senderDefaults = makeIsolatedDefaults()
        let receiverDefaults = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: senderDefaults)
        PrivacyModeSettings.setMode(.everyday, in: receiverDefaults)

        let sharedBackend = LoopbackWiFiBulkBackend()
        let sender = WiFiBulkTransferService(backend: sharedBackend, userDefaults: senderDefaults)
        let receiver = WiFiBulkTransferService(backend: sharedBackend, userDefaults: receiverDefaults)

        let alice = PeerID(str: "1111111111111111")
        let bob = PeerID(str: "2222222222222222")

        // Wire simulated Noise XX signaling between Alice and Bob
        sender.peerSupportsWiFiBulk = { _ in true }
        sender.hasEstablishedNoiseSession = { _ in true }
        sender.sendOfferPayload = { offerBytes, _ in
            receiver.handleInboundOfferPayload(offerBytes, from: alice)
        }
        receiver.sendAcceptPayload = { acceptBytes, _ in
            sender.handleInboundAcceptPayload(acceptBytes, from: bob)
        }

        var receivedFile: BitchatFilePacket?
        var receivedTransferID: String?
        receiver.onReceivedPrivateFile = { packet, _, transferID in
            receivedFile = packet
            receivedTransferID = transferID
        }

        let payloadBytes = Data((0..<48_000).map { UInt8($0 & 0xFF) })
        let filePacket = BitchatFilePacket(
            fileName: "festival.jpg",
            fileSize: UInt64(payloadBytes.count),
            mimeType: "image/jpeg",
            content: payloadBytes
        )

        #expect(sender.shouldAttemptBulkUpgrade(for: filePacket, to: bob))

        var fellBackToBLE = false
        var succeeded = false
        let started = sender.startBulkSend(
            filePacket,
            to: bob,
            transferID: "img-burst-42",
            onSucceeded: { succeeded = true },
            onFallbackToBLE: { fellBackToBLE = true }
        )
        #expect(started)

        // Allow async listener + loopback stream tasks to complete
        for _ in 0..<50 where receivedFile == nil || !succeeded {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        #expect(!fellBackToBLE)
        #expect(succeeded)
        #expect(receivedTransferID == "img-burst-42")
        #expect(receivedFile?.fileName == "festival.jpg")
        #expect(receivedFile?.content == payloadBytes)
        #expect(sender.completedBurstCount == 1)
        #expect(receiver.completedBurstCount == 1)
        #expect(sender.lastTransferStats?.direction == .sent)
        #expect(receiver.lastTransferStats?.direction == .received)
    }

    @Test func declineAndOfferTimeoutFallBackCleanlyToBLE() async throws {
        let defaults = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaults)
        let backend = LoopbackWiFiBulkBackend()
        let sender = WiFiBulkTransferService(
            backend: backend,
            userDefaults: defaults,
            offerTimeoutSeconds: 0.08
        )
        let bob = PeerID(str: "2222222222222222")
        let file = BitchatFilePacket(
            fileName: "clip.m4a",
            fileSize: 24_000,
            mimeType: "audio/mp4",
            content: Data(repeating: 0x42, count: 24_000)
        )

        // Case 1: Peer declines immediately
        sender.sendOfferPayload = { offerBytes, _ in
            if let offer = WiFiBulkOfferPayload.decode(offerBytes),
               let decline = WiFiBulkAcceptPayload(transferID: offer.transferID, accepted: false, declineReason: .busy) {
                sender.handleInboundAcceptPayload(decline.encode(), from: bob)
            }
        }
        var declinedFallback = false
        #expect(sender.startBulkSend(file, to: bob, transferID: "tx-decline", onFallbackToBLE: { declinedFallback = true }))
        for _ in 0..<30 where !declinedFallback {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(declinedFallback)

        // Case 2: Peer never responds -> timeout triggers BLE fallback
        sender.sendOfferPayload = { _, _ in }
        var timeoutFallback = false
        #expect(sender.startBulkSend(file, to: bob, transferID: "tx-timeout", onFallbackToBLE: { timeoutFallback = true }))
        for _ in 0..<40 where !timeoutFallback {
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        #expect(timeoutFallback)
    }

    @Test func stalledInboundTransferTimesOutAndPeerDisconnectReleasesAdmissionSlot() async throws {
        let defaults = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaults)
        let backend = LoopbackWiFiBulkBackend()
        backend.stallReceiveForever = true

        let receiver = WiFiBulkTransferService(
            backend: backend,
            userDefaults: defaults,
            transferTimeoutSeconds: 0.08
        )

        var acceptReplies: [WiFiBulkAcceptPayload] = []
        receiver.sendAcceptPayload = { raw, _ in
            if let decoded = WiFiBulkAcceptPayload.decode(raw) {
                acceptReplies.append(decoded)
            }
        }

        let alice = PeerID(str: "1111111111111111")
        let key = Data(repeating: 0xAA, count: 32)
        let digest = Data(repeating: 0xBB, count: 32)

        func makeOffer(_ id: String) -> Data {
            WiFiBulkOfferPayload(
                transferID: id,
                serviceToken: "bc-\(id)",
                transportKind: .awdlBonjour,
                payloadSize: 32_768,
                payloadSHA256: digest,
                transferKey: key
            )!.encode()
        }

        // Fill all 4 inbound slots with stalled transfers -> 5th offer must be declined `.busy`.
        for i in 0..<WiFiBulkTransferService.Limits.maxConcurrentTransfers {
            receiver.handleInboundOfferPayload(makeOffer("stall-\(i)"), from: alice)
        }
        #expect(receiver.activeTransferCount == WiFiBulkTransferService.Limits.maxConcurrentTransfers)
        receiver.handleInboundOfferPayload(makeOffer("overflow"), from: alice)
        #expect(acceptReplies.last?.accepted == false)
        #expect(acceptReplies.last?.declineReason == .busy)

        // Wait for inbound deadline -> stalled transfers cancel and release all slots!
        for _ in 0..<40 where receiver.activeTransferCount > 0 {
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        #expect(receiver.activeTransferCount == 0)
        #expect(backend.cancelledTransferIDs.contains("stall-0"))

        // Peer disconnect must also immediately cancel an active inbound transfer.
        let longReceiver = WiFiBulkTransferService(
            backend: backend,
            userDefaults: defaults,
            transferTimeoutSeconds: 30.0
        )
        longReceiver.handleInboundOfferPayload(makeOffer("disconnect-inbound"), from: alice)
        #expect(longReceiver.activeTransferCount == 1)
        longReceiver.handlePeerDisconnected(alice)
        #expect(longReceiver.activeTransferCount == 0)
        #expect(backend.cancelledTransferIDs.contains("disconnect-inbound"))
    }

    @Test func fencesQueuedListenerStartupAgainstImmediatePanicAndInFlightStealthTeardown() async throws {
        // Case A: Panic teardown runs synchronously after `startBulkSend` queues its task
        // but before the task starts -> backend listener MUST never be created.
        let defaultsA = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaultsA)
        let backendA = LoopbackWiFiBulkBackend()
        let senderA = WiFiBulkTransferService(backend: backendA, userDefaults: defaultsA)
        senderA.setEnabled(true)

        var sentOffersA: [Data] = []
        senderA.sendOfferPayload = { data, _ in sentOffersA.append(data) }

        let bob = PeerID(str: "2222222222222222")
        let packet = BitchatFilePacket(
            fileName: "photo.jpg",
            fileSize: 32_768,
            mimeType: "image/jpeg",
            content: Data(repeating: 0x3C, count: 32_768)
        )

        #expect(senderA.startBulkSend(packet, to: bob, transferID: "pre-exec-panic", onFallbackToBLE: {}))
        senderA.resetForPanic()

        try await Task.sleep(nanoseconds: 40_000_000)
        #expect(!backendA.startedListenerTransferIDs.contains("pre-exec-panic"))
        #expect(sentOffersA.isEmpty)
        #expect(senderA.activeTransferCount == 0)

        // Case B: Stealth Mode teardown runs while `startSenderListener` is suspended in flight
        // -> once the listener returns, the service MUST explicitly cancel it and send no offer.
        let defaultsB = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaultsB)
        let backendB = LoopbackWiFiBulkBackend()
        backendB.delayListenerStartNanoseconds = 60_000_000
        let senderB = WiFiBulkTransferService(backend: backendB, userDefaults: defaultsB)
        senderB.setEnabled(true)

        var sentOffersB: [Data] = []
        senderB.sendOfferPayload = { data, _ in sentOffersB.append(data) }

        var fallbackCalledB = false
        #expect(senderB.startBulkSend(
            packet,
            to: bob,
            transferID: "in-flight-stealth",
            onFallbackToBLE: { fallbackCalledB = true }
        ))

        // Wait until `startSenderListener` has entered and is suspended.
        for _ in 0..<20 where !backendB.startedListenerTransferIDs.contains("in-flight-stealth") {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(backendB.startedListenerTransferIDs.contains("in-flight-stealth"))

        // Switch to Stealth Mode mid-startup.
        PrivacyModeSettings.setMode(.stealth, in: defaultsB)
        senderB.refreshForPrivacyMode()
        #expect(fallbackCalledB)

        // Let the delayed listener return -> Gate 2 MUST cancel it and emit no offer.
        try await Task.sleep(nanoseconds: 90_000_000)
        #expect(backendB.cancelledTransferIDs.contains("in-flight-stealth"))
        #expect(sentOffersB.isEmpty)
        #expect(senderB.activeTransferCount == 0)
    }

    @Test func unauthenticatedLANProbeDoesNotConsumeSingleUseListenerBeforeLegitimatePeer() async throws {
        let defaultsA = makeIsolatedDefaults()
        let defaultsB = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaultsA)
        PrivacyModeSettings.setMode(.everyday, in: defaultsB)

        let sharedBackend = LoopbackWiFiBulkBackend()
        let sender = WiFiBulkTransferService(backend: sharedBackend, userDefaults: defaultsA)
        let receiver = WiFiBulkTransferService(backend: sharedBackend, userDefaults: defaultsB)
        sender.setEnabled(true)
        receiver.setEnabled(true)

        let alice = PeerID(str: "1111111111111111")
        let bob = PeerID(str: "2222222222222222")

        var capturedOfferData: Data?
        sender.sendOfferPayload = { data, _ in capturedOfferData = data }
        receiver.sendAcceptPayload = { data, _ in sender.handleInboundAcceptPayload(data, from: bob) }

        var senderSucceeded = false
        var receivedFile: BitchatFilePacket?
        receiver.onReceivedPrivateFile = { file, _, _ in receivedFile = file }

        let imageBytes = Data((0..<40_000).map { UInt8(($0 * 17) & 0xFF) })
        let packet = BitchatFilePacket(
            fileName: "evidence.jpg",
            fileSize: UInt64(imageBytes.count),
            mimeType: "image/jpeg",
            content: imageBytes
        )
        #expect(sender.startBulkSend(
            packet,
            to: bob,
            transferID: "auth-burst-1",
            onSucceeded: { senderSucceeded = true },
            onFallbackToBLE: { Issue.record("Unexpected BLE fallback") }
        ))

        for _ in 0..<20 where capturedOfferData == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let offerData = try #require(capturedOfferData)
        let offer = try #require(WiFiBulkOfferPayload.decode(offerData))

        // Rogue LAN peer discovers the Bonjour service token and connects first
        // without the Noise-negotiated transferKey -> MUST fail auth without
        // consuming the listener or reporting false completion on the sender!
        do {
            _ = try await sharedBackend.receiveFromPeer(
                transferID: "rogue-probe",
                serviceToken: offer.serviceToken,
                receiverAuth: Data(repeating: 0xEE, count: WiFiBulkFrameCrypto.receiverAuthTagBytes),
                maxEncryptedBytes: 64_000,
                onProgress: { _ in }
            )
            Issue.record("Expected rogue probe to be rejected with authenticationFailed")
        } catch let error as WiFiBulkLinkError {
            #expect(error == .authenticationFailed)
        }
        #expect(!senderSucceeded)
        #expect(sender.activeTransferCount == 1)

        // Legitimate Noise-authenticated peer now connects with the valid HMAC proof
        // and receives the intact media burst cleanly.
        receiver.handleInboundOfferPayload(offerData, from: alice)
        for _ in 0..<30 where receivedFile == nil || !senderSucceeded {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(senderSucceeded)
        #expect(receivedFile?.content == imageBytes)
    }
}

// MARK: - Band 3: LoRa Bridge Tests

@Suite("Band 3 - LoRaBridgeService")
@MainActor
struct LoRaBridgeServiceTests {
    @Test func bridgesEligiblePacketsAcrossTwoIsolatedMeshesWithoutLooping() {
        let defaultsA = makeIsolatedDefaults()
        let defaultsB = makeIsolatedDefaults()
        let backendA = MockLoRaBackend()
        let backendB = MockLoRaBackend()
        backendA.airPeer = backendB
        backendB.airPeer = backendA

        let bridgeA = LoRaBridgeService(backend: backendA, userDefaults: defaultsA)
        let bridgeB = LoRaBridgeService(backend: backendB, userDefaults: defaultsB)

        bridgeA.setEnabled(true)
        bridgeB.setEnabled(true)
        bridgeA.connectToRadio(deviceID: "radio-A")
        bridgeB.connectToRadio(deviceID: "radio-B")

        #expect(bridgeA.shouldAdvertiseCapability)
        #expect(bridgeB.shouldAdvertiseCapability)

        var meshBReceived: [BitchatPacket] = []
        bridgeB.onInboundMeshPacket = { packet in
            meshBReceived.append(packet)
            // Simulate Mesh B re-flooding locally and notifying its own LoRa bridge:
            // loop prevention MUST stop Bridge B from re-transmitting it back to A!
            _ = bridgeB.enqueueForLoRaBridge(packet)
        }

        // Send a critical encrypted group SOS packet (TTL 7) from Mesh A
        let groupSOS = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data([1, 2, 3, 4, 5, 6, 7, 8]),
            recipientID: nil,
            timestamp: 1_765_000_000_000,
            payload: Data("encrypted-crew-sos-payload".utf8),
            signature: nil,
            ttl: 7
        )
        #expect(bridgeA.enqueueForLoRaBridge(groupSOS))
        #expect(bridgeA.packetsBridgedOutbound == 1)
        #expect(bridgeB.packetsBridgedInbound == 1)
        #expect(meshBReceived.count == 1)
        #expect(meshBReceived[0].payload == groupSOS.payload)
        // Inbound LoRa packet TTL must be clamped to <= 3
        #expect(meshBReceived[0].ttl == LoRaRelayPolicy.maxBridgedInboundTTL)
        // Loop prevention: Bridge B must NOT echo the packet back over LoRa!
        #expect(backendB.transmittedFrames.isEmpty)

        // Ineligible high-bandwidth / local-only / session-handshake-bound packet types must be rejected
        for blockedType in [
            MessageType.voiceFrame,
            .fileTransfer,
            .announce,
            .requestSync,
            .fragment,
            .noiseHandshake,
            .noiseEncrypted
        ] {
            let blocked = BitchatPacket(
                type: blockedType.rawValue,
                senderID: Data([1, 2, 3, 4, 5, 6, 7, 8]),
                recipientID: nil,
                timestamp: 1_765_000_000_001,
                payload: Data("high-bandwidth-payload".utf8),
                signature: nil,
                ttl: 5
            )
            #expect(!bridgeA.enqueueForLoRaBridge(blocked))
        }
    }

    @Test func enforcesRollingAirtimeCapAndPrioritizesGroupSOSOverNormalChat() {
        let defaults = makeIsolatedDefaults()
        var now = Date(timeIntervalSince1970: 1_765_000_000)
        let backend = MockLoRaBackend()
        let bridge = LoRaBridgeService(backend: backend, now: { now }, userDefaults: defaults)
        bridge.scheduleDrain = { _, _ in } // manual drain in deterministic test
        bridge.setEnabled(true)
        bridge.setRegionPreset(.longFast) // 6 frames / 60s budget
        bridge.connectToRadio(deviceID: "radio-1")

        // Saturate the 6-frame/min LongFast budget with 6 normal messages
        for i in 0..<6 {
            let msg = BitchatPacket(
                type: MessageType.message.rawValue,
                senderID: Data([1, 2, 3, 4, 5, 6, 7, 8]),
                recipientID: nil,
                timestamp: UInt64(1_765_000_000_000 + i),
                payload: Data("chat-\(i)".utf8),
                signature: nil,
                ttl: 5
            )
            #expect(bridge.enqueueForLoRaBridge(msg))
        }
        #expect(backend.transmittedFrames.count == 6)
        #expect(bridge.pendingOutboundCount == 0)

        // Enqueue a normal message and then a CRITICAL group SOS while saturated
        let queuedChat = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data([1, 2, 3, 4, 5, 6, 7, 8]),
            recipientID: nil,
            timestamp: 1_765_000_000_100,
            payload: Data("normal-queued-chat".utf8),
            signature: nil,
            ttl: 5
        )
        let urgentSOS = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data([1, 2, 3, 4, 5, 6, 7, 8]),
            recipientID: nil,
            timestamp: 1_765_000_000_101,
            payload: Data("CRITICAL-SOS".utf8),
            signature: nil,
            ttl: 7
        )
        #expect(bridge.enqueueForLoRaBridge(queuedChat))
        #expect(bridge.enqueueForLoRaBridge(urgentSOS))
        // Still capped at 6 frames within the same 60s window
        #expect(backend.transmittedFrames.count == 6)
        #expect(bridge.pendingOutboundCount == 2)

        // Advance clock past 60s window and drain -> CRITICAL SOS must transmit BEFORE queuedChat!
        now = now.addingTimeInterval(61.0)
        bridge.drainOutboundQueue()
        #expect(backend.transmittedFrames.count == 8)

        let seventhChunk = LoRaChunkFrame.decode(backend.transmittedFrames[6].chunk)!
        let seventhRaw = LoRaFrameCodec.decodeReassembledBody(seventhChunk.payload, isCompressed: seventhChunk.isCompressed)!
        let seventhPacket = BitchatPacket.from(seventhRaw)!
        #expect(seventhPacket.type == MessageType.groupMessage.rawValue)
        #expect(seventhPacket.payload == Data("CRITICAL-SOS".utf8))
    }

    @Test func loraReassemblySurvivesMultiWindowLongFastAirtimeSchedule() throws {
        // High-entropy 1,250-byte courier payload requires 7 LongFast chunks (6 sent at t=0,
        // 7th sent after the 60s rolling airtime window at t=61s).
        let payload = Data((0..<1250).map { i in UInt8((i * 131 ^ (i >> 3) ^ 0x5A) & 0xFF) })
        let courierPacket = BitchatPacket(
            type: MessageType.courierEnvelope.rawValue,
            senderID: Data([1, 2, 3, 4, 5, 6, 7, 8]),
            recipientID: Data([8, 7, 6, 5, 4, 3, 2, 1]),
            timestamp: 1_765_000_000_000,
            payload: payload,
            signature: nil,
            ttl: 5
        )
        let frames = try #require(LoRaFrameCodec.encodePacket(courierPacket, preset: .longFast))
        #expect(frames.count >= 7)

        var reassembler = LoRaReassemblyBuffer()
        let t0 = Date(timeIntervalSince1970: 1_765_000_000)

        // First 6 chunks arrive in window 1 (t = 0)
        for frame in frames.prefix(6) {
            #expect(reassembler.insert(frame, now: t0) == nil)
        }
        // Remaining chunks arrive in window 2 (t = 61 s) — MUST still reassemble!
        let t1 = t0.addingTimeInterval(61.0)
        var completed: Data?
        for frame in frames.dropFirst(6) {
            completed = reassembler.insert(frame, now: t1)
        }
        let reassembledRaw = try #require(completed)
        let decodedPacket = try #require(BitchatPacket.from(reassembledRaw))
        #expect(decodedPacket.payload == payload)
    }

    @Test func multiChunkPacketUsesUniqueOuterMeshtasticIDsWhilePreservingInnerReassemblyID() throws {
        let defaultsA = makeIsolatedDefaults()
        let defaultsB = makeIsolatedDefaults()
        let backendA = MockLoRaBackend()
        let backendB = MockLoRaBackend()
        backendA.enforceMeshtasticPacketDedup = true
        backendA.airPeer = backendB
        backendB.airPeer = backendA

        let bridgeA = LoRaBridgeService(backend: backendA, userDefaults: defaultsA)
        let bridgeB = LoRaBridgeService(backend: backendB, userDefaults: defaultsB)
        bridgeA.setEnabled(true)
        bridgeB.setEnabled(true)
        bridgeA.setRegionPreset(.shortFast)
        bridgeB.setRegionPreset(.shortFast)
        bridgeA.connectToRadio(deviceID: "radio-A")
        bridgeB.connectToRadio(deviceID: "radio-B")

        var receivedByB: [BitchatPacket] = []
        bridgeB.onInboundMeshPacket = { receivedByB.append($0) }

        // High-entropy 700-byte encrypted group message spans >= 4 LoRa chunks.
        let payload = Data((0..<700).map { i in UInt8((i * 197 ^ (i >> 2) ^ 0x3D) & 0xFF) })
        let packet = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data([1, 2, 3, 4, 5, 6, 7, 8]),
            recipientID: nil,
            timestamp: 1_765_000_000_555,
            payload: payload,
            signature: nil,
            ttl: 5
        )
        #expect(bridgeA.enqueueForLoRaBridge(packet))
        #expect(backendA.transmittedFrames.count >= 4)

        // Every chunk MUST have a distinct, non-zero outer Meshtastic MeshPacket.id
        // so Meshtastic PacketHistory never drops chunks 2..N as duplicates.
        let outerIDs = backendA.transmittedFrames.map(\.packetID)
        #expect(!outerIDs.contains(0))
        #expect(Set(outerIDs).count == outerIDs.count)

        // Meanwhile, every inner LoRaChunkFrame MUST preserve the same stable reassembly ID.
        let innerIDs = try backendA.transmittedFrames.map { frame in
            try #require(LoRaChunkFrame.decode(frame.chunk)).packetID
        }
        #expect(Set(innerIDs).count == 1)

        // With Meshtastic dedup enforced, Bridge B must reassemble the full packet cleanly.
        #expect(receivedByB.count == 1)
        #expect(receivedByB.first?.payload == payload)
    }

    @Test func meshtasticHandshakeSendsWantConfigAndDrainsUntilConfigComplete() {
        var handshake = MeshtasticSessionHandshake()
        let device = LoRaHardwareDevice(
            id: "mesh-1",
            name: "Heltec-V3",
            radioProtocol: .meshtastic,
            rssi: -58
        )
        let nonce: UInt32 = 0x1234_5678
        let wantConfigBytes = handshake.begin(for: device, nonce: nonce)
        #expect(handshake.isAwaitingConfig)
        // Protobuf ToRadio field 3 (want_config_id), wire type 0 (varint) => tag byte 0x18.
        #expect(wantConfigBytes.first == 0x18)

        // Helper to encode a FromRadio varint field (e.g. field 7 = config_complete_id).
        func encodeVarint(_ value: UInt64) -> Data {
            var out = Data()
            var v = value
            while v >= 0x80 {
                out.append(UInt8((v & 0x7F) | 0x80))
                v >>= 7
            }
            out.append(UInt8(v))
            return out
        }

        // 1. Non-completion FromRadio frame (e.g. field 3 MyInfo length-delimited) keeps draining.
        let myInfoFrame = Data([0x1A, 0x02, 0x08, 0x01])
        let infoAction = handshake.processFromRadio(myInfoFrame)
        #expect(infoAction.shouldContinueDraining)
        #expect(infoAction.completedDevice == nil)
        #expect(infoAction.privateAppPayload == nil)
        #expect(handshake.isAwaitingConfig)

        // 2. Mismatched config_complete_id (field 7, tag 0x38) must NOT declare connected.
        var wrongComplete = Data([0x38])
        wrongComplete.append(encodeVarint(0x0000_9999))
        let wrongAction = handshake.processFromRadio(wrongComplete)
        #expect(wrongAction.shouldContinueDraining)
        #expect(wrongAction.completedDevice == nil)
        #expect(handshake.isAwaitingConfig)

        // 3. Matching config_complete_id completes handshake and promotes device to connected.
        var matchingComplete = Data([0x38])
        matchingComplete.append(encodeVarint(UInt64(nonce)))
        let doneAction = handshake.processFromRadio(matchingComplete)
        #expect(doneAction.shouldContinueDraining)
        #expect(doneAction.completedDevice == device)
        #expect(!handshake.isAwaitingConfig)

        // 4. Live PRIVATE_APP FromRadio packet after config_complete delivers payload.
        let airChunk = Data("BC-live-lora-chunk".utf8)
        let liveFromRadio = MockLoRaBackend.encodeTestFromRadio(payload: airChunk, packetID: 77)!
        let liveAction = handshake.processFromRadio(liveFromRadio)
        #expect(liveAction.shouldContinueDraining)
        #expect(liveAction.privateAppPayload == airChunk)

        // 5. Empty FromRadio read terminates drain loop cleanly.
        let emptyAction = handshake.processFromRadio(Data())
        #expect(!emptyAction.shouldContinueDraining)
        #expect(emptyAction.completedDevice == nil)
        #expect(emptyAction.privateAppPayload == nil)
    }

    @Test func pendingLoRaConnectionCancelledDuringDisconnectAndLateDidConnectRejected() {
        // 1. Connection gate tracks pending `manager.connect` peripheral before `didConnect`,
        // returns it for cancellation on teardown, and rejects any late `didConnect`.
        var gate = LoRaBLEConnectionGate()
        let firstID = UUID()
        let secondID = UUID()

        #expect(gate.beginConnect(firstID).isEmpty)
        #expect(gate.pendingID == firstID)
        #expect(gate.activeID == nil)
        #expect(gate.owns(firstID))

        // Disconnect / panic wipe while still pending -> must cancel `firstID`.
        let cancelledOnDisconnect = gate.cancelAll()
        #expect(cancelledOnDisconnect == [firstID])
        #expect(gate.pendingID == nil)
        #expect(gate.activeID == nil)
        #expect(!gate.owns(firstID))

        // Late `didConnect` for the cancelled peripheral MUST be rejected!
        let acceptedCancelled = gate.acceptDidConnect(firstID)
        #expect(!acceptedCancelled)
        #expect(gate.activeID == nil)

        // Switching connect target cancels the previous pending attempt and accepts only the new one.
        let initialCancel = gate.beginConnect(firstID)
        #expect(initialCancel.isEmpty)
        let switchedCancel = gate.beginConnect(secondID)
        #expect(switchedCancel == [firstID])
        let acceptedStale = gate.acceptDidConnect(firstID)
        #expect(!acceptedStale)
        let acceptedCurrent = gate.acceptDidConnect(secondID)
        #expect(acceptedCurrent)
        #expect(gate.activeID == secondID)
        #expect(gate.owns(secondID))

        // 2. Service layer also refuses late `.connected` after panic wipe and invokes `disconnect()`.
        let defaults = makeIsolatedDefaults()
        let backend = MockLoRaBackend()
        let bridge = LoRaBridgeService(backend: backend, userDefaults: defaults)
        bridge.setEnabled(true)
        bridge.resetForPanic()

        let lateDevice = LoRaHardwareDevice(
            id: "late-radio",
            name: "Heltec-Late",
            radioProtocol: .meshtastic,
            rssi: -65
        )
        backend.onConnectionStateChanged?(.connected(device: lateDevice))
        #expect(bridge.connectionState == .disconnected)
        #expect(!bridge.shouldAdvertiseCapability)
        #expect(backend.didDisconnect)
    }

    @Test func readingAirtimeUtilizationNeverPublishesObjectWillChange() {
        let defaults = makeIsolatedDefaults()
        var currentNow = Date(timeIntervalSince1970: 1_800_700_000)
        let backend = MockLoRaBackend()
        let bridge = LoRaBridgeService(backend: backend, now: { currentNow }, userDefaults: defaults)
        let coordinator = TriBandRadioCoordinator(
            uwbService: UWBRangingService(backend: MockUWBBackend(), userDefaults: defaults),
            wifiBulkService: WiFiBulkTransferService(backend: LoopbackWiFiBulkBackend(), userDefaults: defaults),
            loraBridgeService: bridge
        )

        bridge.setEnabled(true)
        bridge.connectToRadio(deviceID: "radio-1")

        var bridgeEmissions = 0
        var coordinatorEmissions = 0
        let c1 = bridge.objectWillChange.sink { _ in bridgeEmissions += 1 }
        let c2 = coordinator.objectWillChange.sink { _ in coordinatorEmissions += 1 }
        defer {
            c1.cancel()
            c2.cancel()
        }

        // Reading view-facing computed properties must NEVER publish objectWillChange
        // (doing so inside SwiftUI `body` causes an infinite redraw freeze).
        #expect(bridge.airtimeUtilizationFraction == 0.0)
        #expect(TriBandRadioSheetView.activeBandsSummary(for: coordinator).contains("LoRa"))
        #expect(bridgeEmissions == 0)
        #expect(coordinatorEmissions == 0)

        // Send a packet, then reset counters and verify repeated reads + clock expiry
        // still do NOT publish during reads.
        let msg = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data([1, 2, 3, 4, 5, 6, 7, 8]),
            recipientID: nil,
            timestamp: 1_800_700_000_000,
            payload: Data("hello-lora".utf8),
            signature: nil,
            ttl: 5
        )
        #expect(bridge.enqueueForLoRaBridge(msg))
        bridgeEmissions = 0
        coordinatorEmissions = 0

        #expect(bridge.airtimeUtilizationFraction > 0.0)
        currentNow = currentNow.addingTimeInterval(65.0)
        #expect(bridge.airtimeUtilizationFraction == 0.0)
        #expect(bridgeEmissions == 0)
        #expect(coordinatorEmissions == 0)

        // Explicit lifecycle refresh (e.g. `.onAppear`) updates the published count once.
        bridge.refreshAirtimeWindow()
        #expect(bridge.recentFramesInLastMinute == 0)
        #expect(bridgeEmissions == 1)
    }

    @Test func bridgesCourierEnvelopeAcrossRealBLEServiceIslandsWithoutPollutingLocalPeerLastSeen() async throws {
        final class LoRaNoiseCaptureDelegate: TransportEventDelegate, @unchecked Sendable {
            private let lock = NSLock()
            private var payloads: [(peerID: PeerID, type: NoisePayloadType, payload: Data)] = []

            @MainActor
            func didReceiveTransportEvent(_ event: TransportEvent) {
                guard case let .noisePayloadReceived(peerID, type, payload, _) = event else { return }
                lock.withLock {
                    payloads.append((peerID, type, payload))
                }
            }

            func snapshot() -> [(peerID: PeerID, type: NoisePayloadType, payload: Data)] {
                lock.withLock { payloads }
            }
        }

        func makeIsolatedBLEService() -> BLEService {
            let keychain = MockKeychain()
            let identityManager = MockIdentityManager(keychain)
            let idBridge = NostrIdentityBridge(keychain: MockKeychainHelper())
            let service = BLEService(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: identityManager,
                initializeBluetoothManagers: false
            )
            service.courierStore = CourierStore(persistsToDisk: false)
            return service
        }

        let aliceBLE = makeIsolatedBLEService()
        let bobBLE = makeIsolatedBLEService()
        let bobCapture = LoRaNoiseCaptureDelegate()
        bobBLE.eventDelegate = bobCapture

        // Seed a stale offline BLE peer record for Alice in Bob's registry so we can
        // prove external LoRa packet injection never refreshes local BLE `lastSeen`.
        let staleLastSeen = Date().addingTimeInterval(-300)
        bobBLE.peerRegistry.mutate { registry in
            registry.upsert(BLEPeerInfo(
                peerID: aliceBLE.myPeerID,
                nickname: "alice",
                isConnected: false,
                noisePublicKey: aliceBLE.noiseStaticPublicKeyData(),
                signingPublicKey: aliceBLE.noiseSigningPublicKeyData(),
                isVerifiedNickname: true,
                lastSeen: staleLastSeen
            ))
        }

        let defaultsA = makeIsolatedDefaults()
        let defaultsB = makeIsolatedDefaults()
        let backendA = MockLoRaBackend()
        let backendB = MockLoRaBackend()
        backendA.airPeer = backendB
        backendB.airPeer = backendA

        let bridgeA = LoRaBridgeService(backend: backendA, userDefaults: defaultsA)
        let bridgeB = LoRaBridgeService(backend: backendB, userDefaults: defaultsB)

        bridgeA.onAvailabilityChanged = { enabled in
            aliceBLE.setLocalCapability(.loraBridge, enabled: enabled)
        }
        bridgeB.onAvailabilityChanged = { enabled in
            bobBLE.setLocalCapability(.loraBridge, enabled: enabled)
        }
        aliceBLE.onOutboundMeshPacketForBridge = { [weak bridgeA] packet, allowEviction, onCompletion in
            bridgeA?.enqueuePacketForLoRaBridge(packet, allowEviction: allowEviction, onCompletion: onCompletion) ?? .queueFullOrUnavailable
        }
        bridgeB.onInboundMeshPacket = { [weak bobBLE] packet in
            bobBLE?.injectExternalMeshPacket(packet)
        }

        bridgeA.setEnabled(true)
        bridgeB.setEnabled(true)
        bridgeA.connectToRadio(deviceID: "island-A")
        bridgeB.connectToRadio(deviceID: "island-B")

        let bobKey = bobBLE.noiseStaticPublicKeyData()
        let bobShortID = PeerID(publicKey: bobKey)
        let directory = CourierDirectory(
            noiseKey: { peerID in peerID == bobShortID ? bobKey : nil },
            isTrustedCourier: { _ in false }
        )
        let routerA = MessageRouter(transports: [aliceBLE], courierDirectory: directory)
        var carriedMessageIDs: [String] = []
        routerA.onMessageCarried = { messageID, _ in carriedMessageIDs.append(messageID) }

        // Alice is alone on Island A (zero BLE couriers connected) and sends a DM to Bob on Island B.
        routerA.sendPrivate(
            "ridge rendezvous at 18:00",
            to: bobShortID,
            recipientNickname: "bob",
            messageID: "lora-dm-01"
        )
        #expect(carriedMessageIDs == ["lora-dm-01"])

        let delivered = await TestHelpers.waitUntil(
            { !bobCapture.snapshot().isEmpty },
            timeout: TestConstants.settleTimeout
        )
        #expect(delivered)
        #expect(bridgeA.packetsBridgedOutbound == 1)
        #expect(bridgeB.packetsBridgedInbound == 1)

        let received = try #require(bobCapture.snapshot().first)
        #expect(received.type == .privateMessage)
        let decodedPM = try #require(PrivateMessagePacket.decode(from: received.payload))
        #expect(decodedPM.messageID == "lora-dm-01")
        #expect(decodedPM.content == "ridge rendezvous at 18:00")

        // Remote LoRa sender MUST NOT refresh local BLE `lastSeen` or consume depositor carry quotas.
        let bobObservedAliceLastSeen = bobBLE.peerRegistry.read { $0.info(for: aliceBLE.myPeerID)?.lastSeen }
        #expect(bobObservedAliceLastSeen == staleLastSeen)
        #expect(bobBLE.courierStore.isEmpty)
    }

    @Test func loraCourierBridgePropagatesQueueRejectionDeduplicatesWithBLECourierAndIsolatesGatewayQuotaOnForgedRF() async throws {
        final class PacketBox: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [BitchatPacket] = []
            func append(_ packet: BitchatPacket) {
                lock.withLock { items.append(packet) }
            }
            func directedCourierPackets(to recipient: PeerID) -> [BitchatPacket] {
                let target = Data(hexString: recipient.id)
                return lock.withLock {
                    items.filter { $0.type == MessageType.courierEnvelope.rawValue && $0.recipientID == target }
                }
            }
            func courierPackets() -> [BitchatPacket] {
                lock.withLock { items.filter { $0.type == MessageType.courierEnvelope.rawValue } }
            }
        }

        final class CaptureDelegate: TransportEventDelegate, @unchecked Sendable {
            private let lock = NSLock()
            private var payloads: [(peerID: PeerID, type: NoisePayloadType, payload: Data)] = []
            @MainActor
            func didReceiveTransportEvent(_ event: TransportEvent) {
                guard case let .noisePayloadReceived(peerID, type, payload, _) = event else { return }
                lock.withLock { payloads.append((peerID, type, payload)) }
            }
            func count() -> Int { lock.withLock { payloads.count } }
        }

        func makeIsolatedBLEService() -> BLEService {
            let keychain = MockKeychain()
            let identityManager = MockIdentityManager(keychain)
            let idBridge = NostrIdentityBridge(keychain: MockKeychainHelper())
            let service = BLEService(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: identityManager,
                initializeBluetoothManagers: false
            )
            service.courierStore = CourierStore(persistsToDisk: false)
            return service
        }

        // 1. Queue-full propagation + BLE courier deduplication:
        //    Fill all 24 LoRa outbound slots with critical group SOS packets so the
        //    radio rejects a new courier packet. With zero BLE couriers, `onMessageCarried`
        //    MUST NOT fire prematurely. Once the radio queue clears (or when a BLE courier
        //    is also present), each DM submits at most ONE envelope to LoRa.
        let aliceBLE = makeIsolatedBLEService()
        let carolBLE = makeIsolatedBLEService()
        let bobBLE = makeIsolatedBLEService()

        let defaultsA = makeIsolatedDefaults()
        let backendA = MockLoRaBackend()
        // Keep TX backpressured (`transmitSucceeds = false`) so the 24-slot outbound queue stays full.
        backendA.transmitSucceeds = false
        let bridgeA = LoRaBridgeService(backend: backendA, userDefaults: defaultsA)
        bridgeA.onAvailabilityChanged = { enabled in
            aliceBLE.setLocalCapability(.loraBridge, enabled: enabled)
        }
        aliceBLE.onOutboundMeshPacketForBridge = { [weak bridgeA] packet, allowEviction, onCompletion in
            bridgeA?.enqueuePacketForLoRaBridge(packet, allowEviction: allowEviction, onCompletion: onCompletion) ?? .queueFullOrUnavailable
        }
        bridgeA.setEnabled(true)
        bridgeA.connectToRadio(deviceID: "lora-queue-gate")

        for idx in 0..<LoRaBridgeService.Limits.maxPendingOutboundPackets {
            let sos = BitchatPacket(
                type: MessageType.groupMessage.rawValue,
                senderID: Data(repeating: 0x11, count: 8),
                recipientID: nil,
                timestamp: UInt64(1_800_000_000_000 + idx),
                payload: Data("sos-\(idx)".utf8),
                signature: nil,
                ttl: 4
            )
            #expect(bridgeA.enqueueForLoRaBridge(sos))
        }
        #expect(bridgeA.pendingOutboundCount == LoRaBridgeService.Limits.maxPendingOutboundPackets)

        let bobKey = bobBLE.noiseStaticPublicKeyData()
        let bobShortID = PeerID(publicKey: bobKey)
        let carolKey = carolBLE.noiseStaticPublicKeyData()
        let directory = CourierDirectory(
            noiseKey: { peerID in peerID == bobShortID ? bobKey : nil },
            isTrustedCourier: { key in key == carolKey }
        )
        let router = MessageRouter(transports: [aliceBLE], courierDirectory: directory)
        var carriedIDs: [String] = []
        router.onMessageCarried = { id, _ in carriedIDs.append(id) }

        // Queue full + zero BLE couriers -> MUST NOT falsely report carried!
        router.sendPrivate("held until queue drains", to: bobShortID, recipientNickname: "bob", messageID: "pm-full-1")
        #expect(carriedIDs.isEmpty)

        // Clear the backpressured radio queue and run periodic sweep -> bridges ONCE,
        // fires `onMessageCarried`, and a second sweep MUST NOT submit a duplicate!
        bridgeA.setEnabled(false)
        backendA.transmitSucceeds = true
        bridgeA.setEnabled(true)
        bridgeA.connectToRadio(deviceID: "lora-queue-gate")
        #expect(bridgeA.pendingOutboundCount == 0)
        let baselineBridged = bridgeA.packetsBridgedOutbound

        router.retryBridgeCourierDeposits()
        #expect(carriedIDs == ["pm-full-1"])
        #expect(bridgeA.packetsBridgedOutbound == baselineBridged + 1)

        router.retryBridgeCourierDeposits()
        #expect(bridgeA.packetsBridgedOutbound == baselineBridged + 1)

        // Now connect a trusted BLE courier (Carol) alongside the active LoRa bridge ->
        // sending a second DM MUST submit only ONE copy to LoRa (not two) while also
        // depositing a BLE courier copy with Carol!
        let aliceOut = PacketBox()
        aliceBLE._test_onOutboundPacket = aliceOut.append
        aliceBLE._test_seedConnectedPeer(
            carolBLE.myPeerID,
            nickname: "carol",
            noisePublicKey: carolKey
        )

        router.sendPrivate("dual-path dm", to: bobShortID, recipientNickname: "bob", messageID: "pm-dual-2")
        let bleDeposited = await TestHelpers.waitUntil(
            { !aliceOut.courierPackets().isEmpty },
            timeout: TestConstants.settleTimeout
        )
        #expect(bleDeposited)
        #expect(bridgeA.packetsBridgedOutbound == baselineBridged + 2) // +1 for pm-dual-2, never +2!
        #expect(carriedIDs == ["pm-full-1", "pm-dual-2"])

        // 2. Forged RF broadcast courier envelope with Bob's matching `recipientTag`
        //    handed over by a gateway to Bob MUST stay unsigned (delivery-only) so
        //    undecryptable ciphertext NEVER consumes the gateway's carry quota on Bob!
        let gatewayBLE = makeIsolatedBLEService()
        let gatewayOut = PacketBox()
        gatewayBLE._test_onOutboundPacket = gatewayOut.append

        let bobLinkOnGateway = "central-bob-on-gateway"
        gatewayBLE._test_seedConnectedPeer(
            bobBLE.myPeerID,
            nickname: "bob",
            noisePublicKey: bobKey
        )
        gatewayBLE._test_bindCentral(bobLinkOnGateway, to: bobBLE.myPeerID)
        gatewayBLE._test_markNoiseAuthenticatedCentral(bobLinkOnGateway, to: bobBLE.myPeerID)

        // Bob trusts Gateway as a favorite depositor — so a gateway-signed packet WOULD
        // consume quota if `deliverBridgedEnvelope` signed its handover packet.
        bobBLE.courierDepositPolicy = { _, _ in .favorite }
        let bobCapture = CaptureDelegate()
        bobBLE.eventDelegate = bobCapture

        let matchingTag = CourierEnvelope.recipientTag(
            noiseStaticKey: bobKey,
            epochDay: CourierEnvelope.epochDay(for: Date())
        )
        let forgedEnvelope = CourierEnvelope(
            recipientTag: matchingTag,
            expiry: UInt64(Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000),
            ciphertext: Data(repeating: 0xDE, count: 140),
            copies: 1
        )
        let forgedRFPacket = BitchatPacket(
            type: MessageType.courierEnvelope.rawValue,
            senderID: Data(repeating: 0x99, count: 8),
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: try #require(forgedEnvelope.encode()),
            signature: nil,
            ttl: 2
        )

        gatewayBLE.injectExternalMeshPacket(forgedRFPacket)
        let handedOverForged = await TestHelpers.waitUntil(
            { gatewayOut.directedCourierPackets(to: bobBLE.myPeerID).count == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(handedOverForged)
        let forgedHandover = try #require(gatewayOut.directedCourierPackets(to: bobBLE.myPeerID).first)
        #expect(forgedHandover.signature == nil)

        bobBLE._test_handlePacket(
            forgedHandover,
            fromPeerID: gatewayBLE.myPeerID,
            signingPublicKey: gatewayBLE.noiseSigningPublicKeyData()
        )
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(bobBLE.courierStore.isEmpty)
        #expect(bobCapture.count() == 0)

        // Legitimate sealed RF envelope handed over through the exact same unsigned
        // gateway delivery path still opens and delivers cleanly on Bob!
        let validEnvelope = try #require(
            aliceBLE.sealBridgeCourierEnvelope(
                "authentic bridged message",
                messageID: "rf-valid-1",
                recipientNoiseKey: bobKey
            )
        )
        let validRFPacket = BitchatPacket(
            type: MessageType.courierEnvelope.rawValue,
            senderID: Data(repeating: 0x77, count: 8),
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000) + 1,
            payload: try #require(validEnvelope.encode()),
            signature: nil,
            ttl: 2
        )
        gatewayBLE.injectExternalMeshPacket(validRFPacket)
        let handedOverValid = await TestHelpers.waitUntil(
            { gatewayOut.directedCourierPackets(to: bobBLE.myPeerID).count == 2 },
            timeout: TestConstants.settleTimeout
        )
        #expect(handedOverValid)
        let validHandover = try #require(gatewayOut.directedCourierPackets(to: bobBLE.myPeerID).last)
        #expect(validHandover.signature == nil)

        bobBLE._test_handlePacket(
            validHandover,
            fromPeerID: gatewayBLE.myPeerID,
            signingPublicKey: gatewayBLE.noiseSigningPublicKeyData()
        )
        let bobReceivedValid = await TestHelpers.waitUntil(
            { bobCapture.count() == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(bobReceivedValid)
        #expect(bobBLE.courierStore.isEmpty)

        // 3. Accepted-then-evicted radio packet becomes retryable on subsequent sweeps:
        let defaultsEvict = makeIsolatedDefaults()
        let backendEvict = MockLoRaBackend()
        backendEvict.transmitSucceeds = false
        let bridgeEvict = LoRaBridgeService(backend: backendEvict, userDefaults: defaultsEvict)
        let senderEvict = makeIsolatedBLEService()
        bridgeEvict.onAvailabilityChanged = { enabled in
            senderEvict.setLocalCapability(.loraBridge, enabled: enabled)
        }
        senderEvict.onOutboundMeshPacketForBridge = { [weak bridgeEvict] packet, allowEviction, onCompletion in
            bridgeEvict?.enqueuePacketForLoRaBridge(packet, allowEviction: allowEviction, onCompletion: onCompletion) ?? .queueFullOrUnavailable
        }
        bridgeEvict.setEnabled(true)
        bridgeEvict.connectToRadio(deviceID: "lora-evict")

        let evictRouter = MessageRouter(
            transports: [senderEvict],
            courierDirectory: CourierDirectory(
                noiseKey: { $0 == bobShortID ? bobKey : nil },
                isTrustedCourier: { _ in false }
            )
        )
        var evictCarried: [String] = []
        evictRouter.onMessageCarried = { id, _ in evictCarried.append(id) }

        // Accepted into queue while TX stalled -> not yet transmitted over air.
        evictRouter.sendPrivate("evictable dm", to: bobShortID, recipientNickname: "bob", messageID: "pm-evict-1")
        #expect(bridgeEvict.pendingOutboundCount == 1)
        #expect(evictCarried.isEmpty)

        // 24 critical SOS packets evict the queued courier packet before transmission.
        for idx in 0..<LoRaBridgeService.Limits.maxPendingOutboundPackets {
            let sos = BitchatPacket(
                type: MessageType.groupMessage.rawValue,
                senderID: Data(repeating: 0x22, count: 8),
                recipientID: nil,
                timestamp: UInt64(1_800_500_000_000 + idx),
                payload: Data("urgent-\(idx)".utf8),
                signature: nil,
                ttl: 4
            )
            #expect(bridgeEvict.enqueueForLoRaBridge(sos))
        }

        // Clear queue & restore TX -> next courier sweep MUST retry and transmit `pm-evict-1`!
        bridgeEvict.setEnabled(false)
        backendEvict.transmitSucceeds = true
        bridgeEvict.setEnabled(true)
        bridgeEvict.connectToRadio(deviceID: "lora-evict")
        evictRouter.retryBridgeCourierDeposits()
        #expect(bridgeEvict.packetsBridgedOutbound == 1)
        #expect(evictCarried == ["pm-evict-1"])

        // 4. Duplicate store deposit dedup & prekey broadcast relay preservation:
        let storeCheck = CourierStore(persistsToDisk: false)
        #expect(storeCheck.deposit(validEnvelope, from: aliceBLE.noiseStaticPublicKeyData(), tier: .verified))
        #expect(storeCheck.deposit(validEnvelope, from: aliceBLE.noiseStaticPublicKeyData(), tier: .verified))
        let firstClaim = try #require(storeCheck.claimNextEnvelopeForExternalRadioBridge())
        // In-flight claim blocks duplicate bridging while queued:
        #expect(storeCheck.claimNextEnvelopeForExternalRadioBridge() == nil)
        // Rejection/eviction releases the claim so a subsequent drain retries:
        storeCheck.completeExternalRadioBridge(
            ciphertext: firstClaim.envelope.ciphertext,
            token: firstClaim.token,
            transmitted: false
        )
        let retryClaim = try #require(storeCheck.claimNextEnvelopeForExternalRadioBridge())
        // Confirmed air transmission marks the envelope bridged permanently:
        storeCheck.completeExternalRadioBridge(
            ciphertext: retryClaim.envelope.ciphertext,
            token: retryClaim.token,
            transmitted: true
        )
        #expect(storeCheck.claimNextEnvelopeForExternalRadioBridge() == nil)

        let pkt1 = try #require(aliceBLE.makeExternalLoRaCourierPacket(validEnvelope))
        let pkt2 = try #require(aliceBLE.makeExternalLoRaCourierPacket(validEnvelope))
        let id1 = LoRaFrameCodec.stablePacketID(for: pkt1)
        let id2 = LoRaFrameCodec.stablePacketID(for: pkt2)
        #expect(id1 == id2)

        let prekeyEnvelope = CourierEnvelope(
            recipientTag: matchingTag,
            expiry: UInt64(Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000),
            ciphertext: Data(repeating: 0xAB, count: 140),
            copies: 1,
            prekeyID: 42
        )
        let prekeyBroadcast = BitchatPacket(
            type: MessageType.courierEnvelope.rawValue,
            senderID: Data(repeating: 0x55, count: 8),
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000) + 5,
            payload: try #require(prekeyEnvelope.encode()),
            signature: nil,
            ttl: 3
        )
        #expect(gatewayBLE.handleCourierEnvelope(prekeyBroadcast, from: PeerID(str: "5555555555555555")))
    }

    @Test func carriedCourierEnvelopesKeepFreshBLETimestampAndRetryLoRaForwardAfterQueueSaturation() async throws {
        final class PacketCapture: @unchecked Sendable {
            private let lock = NSLock()
            private var packets: [BitchatPacket] = []
            func append(_ packet: BitchatPacket) {
                lock.withLock { packets.append(packet) }
            }
            func courierPackets() -> [BitchatPacket] {
                lock.withLock { packets.filter { $0.type == MessageType.courierEnvelope.rawValue } }
            }
        }

        final class NoiseCapture: TransportEventDelegate, @unchecked Sendable {
            private let lock = NSLock()
            private var items: [(peerID: PeerID, type: NoisePayloadType, payload: Data)] = []
            @MainActor
            func didReceiveTransportEvent(_ event: TransportEvent) {
                guard case let .noisePayloadReceived(peerID, type, payload, _) = event else { return }
                lock.withLock { items.append((peerID, type, payload)) }
            }
            func snapshot() -> [(peerID: PeerID, type: NoisePayloadType, payload: Data)] {
                lock.withLock { items }
            }
        }

        func makeIsolatedBLEService() -> BLEService {
            let keychain = MockKeychain()
            let identityManager = MockIdentityManager(keychain)
            let idBridge = NostrIdentityBridge(keychain: MockKeychainHelper())
            let service = BLEService(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: identityManager,
                initializeBluetoothManagers: false
            )
            service.courierStore = CourierStore(persistsToDisk: false)
            return service
        }

        let carolBLE = makeIsolatedBLEService()
        let gatewayBLE = makeIsolatedBLEService()
        let bobBLE = makeIsolatedBLEService()
        let bobKey = bobBLE.noiseStaticPublicKeyData()

        // Part 1: An envelope carried for 30 minutes (well past the 2-minute
        // `bleMaxTimestampSkewMs`) MUST still receive a fresh outer BLE hop
        // timestamp so multi-hop local BLE relays on the receiving island pass
        // `BLEIngressPacketGuard.validatePayload`, while deriving one stable
        // envelope-based `LoRaChunkFrame.packetID` across retries and gateways.
        let thirtyMinutesAgo = Date().addingTimeInterval(-30 * 60)
        let carriedTag = CourierEnvelope.recipientTag(
            noiseStaticKey: bobKey,
            epochDay: CourierEnvelope.epochDay(for: thirtyMinutesAgo)
        )
        let agedEnvelope = CourierEnvelope(
            recipientTag: carriedTag,
            expiry: UInt64(thirtyMinutesAgo.addingTimeInterval(CourierEnvelope.maxLifetimeSeconds).timeIntervalSince1970 * 1000),
            ciphertext: Data((0..<120).map { UInt8(($0 * 37 + 11) & 0xFF) }),
            copies: 4
        )
        let wrappedByGateway = try #require(gatewayBLE.makeExternalLoRaCourierPacket(agedEnvelope))
        let wrappedByCarol = try #require(carolBLE.makeExternalLoRaCourierPacket(agedEnvelope.withCopies(1)))
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)

        let hopValidation = BLEIngressPacketGuard.validatePayload(
            wrappedByGateway,
            from: gatewayBLE.myPeerID,
            nowMs: nowMs,
            isValidSyncResponse: { _ in false }
        )
        try hopValidation.get()

        let gatewayLoRaID = LoRaFrameCodec.stablePacketID(for: wrappedByGateway)
        let carolLoRaID = LoRaFrameCodec.stablePacketID(for: wrappedByCarol)
        #expect(gatewayLoRaID == carolLoRaID)

        // Part 2: End-to-end BLE neighbor courier deposit into `gatewayBLE` while
        // `LoRaBridgeService`'s 24-slot outbound queue is 100% saturated with
        // critical SOS packets MUST automatically retry and bridge across LoRa
        // as soon as queue capacity drains, and still arrive with a fresh BLE
        // timestamp even after 4+ minutes of airtime-window queuing.
        var clock = Date()
        let defaultsGateway = makeIsolatedDefaults()
        let defaultsBob = makeIsolatedDefaults()
        let backendGateway = MockLoRaBackend()
        let backendBob = MockLoRaBackend()
        backendGateway.airPeer = backendBob
        backendBob.airPeer = backendGateway

        let bridgeGateway = LoRaBridgeService(backend: backendGateway, now: { clock }, userDefaults: defaultsGateway)
        let bridgeBob = LoRaBridgeService(backend: backendBob, now: { clock }, userDefaults: defaultsBob)
        bridgeGateway.scheduleDrain = { _, _ in }
        bridgeBob.scheduleDrain = { _, _ in }

        bridgeGateway.onAvailabilityChanged = { [weak gatewayBLE] enabled in
            gatewayBLE?.setLocalCapability(.loraBridge, enabled: enabled)
        }
        bridgeGateway.onOutboundCapacityAvailable = { [weak gatewayBLE] in
            gatewayBLE?.flushCarriedCourierEnvelopesToExternalRadio()
        }
        gatewayBLE.onOutboundMeshPacketForBridge = { [weak bridgeGateway] packet, allowEviction, onCompletion in
            bridgeGateway?.enqueuePacketForLoRaBridge(packet, allowEviction: allowEviction, onCompletion: onCompletion) ?? .queueFullOrUnavailable
        }

        var bobInboundPackets: [BitchatPacket] = []
        bridgeBob.onInboundMeshPacket = { [weak bobBLE] packet in
            bobInboundPackets.append(packet)
            bobBLE?.injectExternalMeshPacket(packet)
        }

        let bobNoise = NoiseCapture()
        bobBLE.eventDelegate = bobNoise

        bridgeGateway.setEnabled(true)
        bridgeBob.setEnabled(true)
        bridgeGateway.setRegionPreset(.longFast) // 6 frames / 60 s
        bridgeBob.setRegionPreset(.longFast)
        bridgeGateway.connectToRadio(deviceID: "gw-radio")
        bridgeBob.connectToRadio(deviceID: "bob-radio")

        // Consume all 6 frames of the current 60 s window + fill all 24 pending queue slots
        // with critical SOS packets (`6 + 24 = 30` SOS packets).
        let totalSOS = LoRaRegionPreset.longFast.maxFramesPerMinute + LoRaBridgeService.Limits.maxPendingOutboundPackets
        for idx in 0..<totalSOS {
            let sos = BitchatPacket(
                type: MessageType.groupMessage.rawValue,
                senderID: Data(repeating: 0x33, count: 8),
                recipientID: nil,
                timestamp: UInt64(clock.timeIntervalSince1970 * 1000) + UInt64(idx),
                payload: Data("sos-fill-\(idx)".utf8),
                signature: nil,
                ttl: 4
            )
            #expect(bridgeGateway.enqueueForLoRaBridge(sos))
        }
        #expect(bridgeGateway.pendingOutboundCount == LoRaBridgeService.Limits.maxPendingOutboundPackets)

        // Trusted BLE neighbor Carol seals and signs a real courier deposit for Bob and
        // hands it to `gatewayBLE` while `bridgeGateway`'s queue is completely full.
        gatewayBLE.courierDepositPolicy = { _, _ in .favorite }
        gatewayBLE._test_seedConnectedPeer(
            carolBLE.myPeerID,
            nickname: "carol",
            noisePublicKey: carolBLE.noiseStaticPublicKeyData()
        )
        let carolOutbound = PacketCapture()
        carolBLE._test_onOutboundPacket = carolOutbound.append
        carolBLE._test_seedConnectedPeer(
            gatewayBLE.myPeerID,
            nickname: "gateway",
            noisePublicKey: gatewayBLE.noiseStaticPublicKeyData()
        )
        #expect(carolBLE.sendCourierMessage(
            "carried-across-full-lora-queue",
            messageID: "pm-stored-retry-1",
            recipientNoiseKey: bobKey,
            via: [gatewayBLE.myPeerID]
        ))
        let depositBuilt = await TestHelpers.waitUntil(
            { !carolOutbound.courierPackets().isEmpty },
            timeout: TestConstants.settleTimeout
        )
        #expect(depositBuilt)
        let signedDeposit = try #require(carolOutbound.courierPackets().first)

        gatewayBLE._test_handlePacket(
            signedDeposit,
            fromPeerID: carolBLE.myPeerID,
            signingPublicKey: carolBLE.noiseSigningPublicKeyData()
        )
        let storedInGateway = await TestHelpers.waitUntil(
            { !gatewayBLE.courierStore.isEmpty },
            timeout: TestConstants.settleTimeout
        )
        #expect(storedInGateway)
        await gatewayBLE._test_drainAllPipelines()

        // Queue is still full of 24 critical SOS packets -> courier envelope could NOT
        // enter `bridgeGateway` yet, and Bob has received nothing.
        #expect(bridgeGateway.pendingOutboundCount == LoRaBridgeService.Limits.maxPendingOutboundPackets)
        #expect(bobNoise.snapshot().isEmpty)

        // Drain across rolling 60 s airtime windows (`24` SOS + `1` courier = 5 windows = >300 s):
        // window 1 frees 6 slots, triggering `onOutboundCapacityAvailable` to automatically
        // enqueue Carol's stored courier envelope; subsequent windows transmit it to Island B!
        for _ in 0..<6 {
            clock = clock.addingTimeInterval(61.0)
            bridgeGateway.drainOutboundQueue()
        }
        #expect(bridgeGateway.pendingOutboundCount == 0)

        let deliveredToBob = await TestHelpers.waitUntil(
            { !bobNoise.snapshot().isEmpty },
            timeout: TestConstants.settleTimeout
        )
        #expect(deliveredToBob)
        let firstBobEvent = try #require(bobNoise.snapshot().first)
        let receivedPM = try #require(PrivateMessagePacket.decode(from: firstBobEvent.payload))
        #expect(receivedPM.messageID == "pm-stored-retry-1")
        #expect(receivedPM.content == "carried-across-full-lora-queue")

        // Even after >300 s of multi-window queuing, the inbound bridged courier packet on
        // Island B carries a fresh outer BLE timestamp so 2nd-hop BLE relays accept it.
        let bridgedCourierOnBob = try #require(
            bobInboundPackets.last(where: { $0.type == MessageType.courierEnvelope.rawValue })
        )
        let secondHopCheck = BLEIngressPacketGuard.validatePayload(
            bridgedCourierOnBob,
            from: bobBLE.myPeerID,
            nowMs: UInt64(clock.timeIntervalSince1970 * 1000),
            isValidSyncResponse: { _ in false }
        )
        try secondHopCheck.get()

        // Re-depositing the exact same envelope ciphertext via a fresh signed packet
        // from another trusted BLE neighbor (Dave) or flushing again MUST NOT re-bridge!
        let bridgedBeforeReplay = bridgeGateway.packetsBridgedOutbound
        let daveBLE = makeIsolatedBLEService()
        gatewayBLE._test_seedConnectedPeer(
            daveBLE.myPeerID,
            nickname: "dave",
            noisePublicKey: daveBLE.noiseStaticPublicKeyData()
        )
        let unsignedDaveDeposit = BitchatPacket(
            type: MessageType.courierEnvelope.rawValue,
            senderID: daveBLE.myPeerID.routingData ?? Data(),
            recipientID: Data(hexString: gatewayBLE.myPeerID.id),
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000) + 50,
            payload: signedDeposit.payload,
            signature: nil,
            ttl: 5
        )
        let signedDaveDeposit = try #require(daveBLE.noiseService.signPacket(unsignedDaveDeposit))
        gatewayBLE._test_handlePacket(
            signedDaveDeposit,
            fromPeerID: daveBLE.myPeerID,
            signingPublicKey: daveBLE.noiseSigningPublicKeyData()
        )
        await gatewayBLE._test_drainAllPipelines()
        clock = clock.addingTimeInterval(61.0)
        gatewayBLE.flushCarriedCourierEnvelopesToExternalRadio()
        bridgeGateway.drainOutboundQueue()
        #expect(bridgeGateway.packetsBridgedOutbound == bridgedBeforeReplay)
    }

    @Test func partialBroadcastChunkNeverBlocksRedundantDirectedHandoverAndRelayPrekeyHandoverRetainsDurableSiblingCopy() async throws {
        final class OutboundCapture: @unchecked Sendable {
            private let lock = NSLock()
            private var packets: [BitchatPacket] = []
            func append(_ packet: BitchatPacket) { lock.withLock { packets.append(packet) } }
            func directedCourierPackets(to recipient: PeerID) -> [BitchatPacket] {
                let target = Data(hexString: recipient.id)
                return lock.withLock {
                    packets.filter { $0.type == MessageType.courierEnvelope.rawValue && $0.recipientID == target }
                }
            }
        }

        final class NoiseCapture: TransportEventDelegate, @unchecked Sendable {
            private let lock = NSLock()
            private var payloads: [Data] = []
            @MainActor
            func didReceiveTransportEvent(_ event: TransportEvent) {
                guard case let .noisePayloadReceived(_, type, payload, _) = event,
                      type == .privateMessage else { return }
                lock.withLock { payloads.append(payload) }
            }
            func messages() -> [PrivateMessagePacket] {
                lock.withLock { payloads.compactMap(PrivateMessagePacket.decode(from:)) }
            }
        }

        func makeIsolatedBLEService(keychain: KeychainManagerProtocol = MockKeychain()) -> BLEService {
            let identityManager = MockIdentityManager(keychain)
            let idBridge = NostrIdentityBridge(keychain: MockKeychainHelper())
            let service = BLEService(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: identityManager,
                initializeBluetoothManagers: false
            )
            service.courierStore = CourierStore(persistsToDisk: false)
            return service
        }

        // Part 1: Separate wire-chunk reassembly ID from semantic envelope dedup ID:
        // An incomplete multi-chunk unsigned broadcast wrapper sitting in `reassembler`
        // MUST NOT collide with or splice into a multi-chunk signed directed remote-handover
        // wrapper carrying the exact same `CourierEnvelope`, while completed delivery still
        // suppresses later duplicate wrappers via semantic `stablePacketID`.
        let aliceBLE = makeIsolatedBLEService()
        let bobBLE = makeIsolatedBLEService()
        let bobCapture = NoiseCapture()
        bobBLE.eventDelegate = bobCapture

        // High-entropy 220-char message fits PrivateMessagePacket's 255-byte TLV
        // while producing >= 2 incompressible LongFast chunks (> 189 bytes).
        let largeText = Data((0..<165).map { UInt8(($0 * 131 ^ ($0 >> 2) ^ 0x5A) & 0xFF) }).base64EncodedString()
        let envelope = try #require(
            aliceBLE.sealBridgeCourierEnvelope(
                largeText,
                messageID: "pm-split-reassembly-1",
                recipientNoiseKey: bobBLE.noiseStaticPublicKeyData()
            )
        )
        let unsignedBroadcast = try #require(aliceBLE.makeExternalLoRaCourierPacket(envelope))
        let rawDirected = BitchatPacket(
            type: MessageType.courierEnvelope.rawValue,
            senderID: aliceBLE.myPeerID.routingData ?? Data(),
            recipientID: Data(hexString: bobBLE.myPeerID.id),
            timestamp: unsignedBroadcast.timestamp + 25,
            payload: try #require(envelope.encode()),
            signature: nil,
            ttl: 5
        )
        let signedDirected = try #require(aliceBLE.noiseService.signPacket(rawDirected))

        let broadcastChunks = try #require(LoRaFrameCodec.encodePacket(unsignedBroadcast, preset: .longFast))
        let directedChunks = try #require(LoRaFrameCodec.encodePacket(signedDirected, preset: .longFast))
        #expect(broadcastChunks.count >= 2)
        #expect(directedChunks.count >= 2)
        // Wire reassembly IDs MUST differ because outer packet wrappers/bytes differ:
        #expect(broadcastChunks[0].packetID != directedChunks[0].packetID)
        // Semantic envelope loop-prevention IDs MUST match:
        #expect(LoRaFrameCodec.stablePacketID(for: unsignedBroadcast) == LoRaFrameCodec.stablePacketID(for: signedDirected))

        let bridgeBob = LoRaBridgeService(backend: MockLoRaBackend(), userDefaults: makeIsolatedDefaults())
        bridgeBob.onInboundMeshPacket = { [weak bobBLE] packet in
            bobBLE?.injectExternalMeshPacket(packet)
        }
        bridgeBob.setEnabled(true)

        // Feed ONLY partial chunks (drop last chunk) of `unsignedBroadcast` into `bridgeBob`:
        for partial in broadcastChunks.dropLast() {
            bridgeBob.handleInboundAirPayload(try #require(partial.encode()))
        }
        #expect(bridgeBob.packetsBridgedInbound == 0)

        // Now feed all chunks of `signedDirected` -> MUST reassemble cleanly without colliding!
        for chunk in directedChunks {
            bridgeBob.handleInboundAirPayload(try #require(chunk.encode()))
        }
        #expect(bridgeBob.packetsBridgedInbound == 1)

        let deliveredDirected = await TestHelpers.waitUntil(
            { !bobCapture.messages().isEmpty },
            timeout: TestConstants.settleTimeout
        )
        #expect(deliveredDirected)
        #expect(bobCapture.messages().first?.messageID == "pm-split-reassembly-1")
        #expect(bobCapture.messages().first?.content == largeText)

        // Trailing missing chunk of `unsignedBroadcast` arriving late is suppressed by semantic dedup!
        if let finalChunk = broadcastChunks.last {
            bridgeBob.handleInboundAirPayload(try #require(finalChunk.encode()))
        }
        #expect(bridgeBob.packetsBridgedInbound == 1)

        // Part 2: Relay-fetched prekey drops (`deliverBridgedEnvelope`) handed to a linked
        // sibling lacking the rotated prekey carry the Nostr gateway's signature so the
        // sibling's `acceptCourierDeposit` fallback retains a durable copy for the primary
        // device, while untrusted RF mail (`injectExternalMeshPacket`) stays unsigned!
        let keychainPrimary = MockKeychain()
        let primaryA = makeIsolatedBLEService(keychain: keychainPrimary)
        let sharedNoisePriv = try #require(keychainPrimary.getIdentityKey(forKey: "noiseStaticKey"))
        let sharedSignPriv = try #require(keychainPrimary.getIdentityKey(forKey: "ed25519SigningKey"))

        let keychainSibling = MockKeychain()
        _ = keychainSibling.saveIdentityKey(sharedNoisePriv, forKey: "noiseStaticKey")
        _ = keychainSibling.saveIdentityKey(sharedSignPriv, forKey: "ed25519SigningKey")
        let siblingB = makeIsolatedBLEService(keychain: keychainSibling)
        _ = siblingB.noiseService.currentPrekeyBundle()

        let primaryBundle = try #require(primaryA.noiseService.currentPrekeyBundle())
        #expect(aliceBLE.prekeyBundleStore.ingest(primaryBundle, signingPublicKey: primaryA.noiseSigningPublicKeyData()))
        let prekeyDrop = try #require(
            aliceBLE.sealBridgeCourierEnvelope(
                "relay-prekey-sibling-safe",
                messageID: "pm-relay-prekey-1",
                recipientNoiseKey: primaryA.noiseStaticPublicKeyData()
            )
        )
        #expect(prekeyDrop.prekeyID != nil)

        let nostrGateway = makeIsolatedBLEService()
        let gatewayOut = OutboundCapture()
        nostrGateway._test_onOutboundPacket = gatewayOut.append
        let siblingLink = "central-sibling-b"
        nostrGateway._test_seedConnectedPeer(
            siblingB.myPeerID,
            nickname: "sibling-b",
            noisePublicKey: siblingB.noiseStaticPublicKeyData()
        )
        nostrGateway._test_bindCentral(siblingLink, to: siblingB.myPeerID)
        nostrGateway._test_markNoiseAuthenticatedCentral(siblingLink, to: siblingB.myPeerID)

        // `sendPacketDirected` without a live CoreBluetooth peripheral returns `false` after
        // emitting into `_test_onOutboundPacket`, so inspect the emitted packet directly.
        _ = nostrGateway.deliverBridgedEnvelope(prekeyDrop, to: siblingB.myPeerID)
        let relayHandover = try #require(gatewayOut.directedCourierPackets(to: siblingB.myPeerID).first)
        #expect(relayHandover.signature != nil)

        siblingB.courierDepositPolicy = { _, _ in .verified }
        siblingB._test_seedConnectedPeer(
            nostrGateway.myPeerID,
            nickname: "nostr-gw",
            noisePublicKey: nostrGateway.noiseStaticPublicKeyData()
        )
        siblingB._test_handlePacket(
            relayHandover,
            fromPeerID: nostrGateway.myPeerID,
            signingPublicKey: nostrGateway.noiseSigningPublicKeyData()
        )
        let retainedBySibling = await TestHelpers.waitUntil(
            { !siblingB.courierStore.isEmpty },
            timeout: TestConstants.settleTimeout
        )
        #expect(retainedBySibling)

        // Sibling B hands the retained prekey envelope to Primary A, which opens it cleanly!
        let primaryCapture = NoiseCapture()
        primaryA.eventDelegate = primaryCapture
        let handedEnvelopes = siblingB.courierStore.takeEnvelopes(for: primaryA.noiseStaticPublicKeyData())
        #expect(handedEnvelopes.count == 1)
        #expect(primaryA.openBridgedCourierEnvelope(handedEnvelopes[0]))
        let openedOnPrimary = await TestHelpers.waitUntil(
            { !primaryCapture.messages().isEmpty },
            timeout: TestConstants.settleTimeout
        )
        #expect(openedOnPrimary)
        #expect(primaryCapture.messages().first?.content == "relay-prekey-sibling-safe")
    }

    @Test func fortyCarriedEnvelopesRefillOnlyFreeQueueSlotsWithoutEvictingPartiallyTransmittedMultiWindowMail() throws {
        func makeIsolatedBLEService() -> BLEService {
            let keychain = MockKeychain()
            let identityManager = MockIdentityManager(keychain)
            let idBridge = NostrIdentityBridge(keychain: MockKeychainHelper())
            let service = BLEService(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: identityManager,
                initializeBluetoothManagers: false
            )
            service.courierStore = CourierStore(persistsToDisk: false)
            return service
        }

        var clock = Date()
        let gatewayBLE = makeIsolatedBLEService()
        gatewayBLE.courierStore = CourierStore(persistsToDisk: false, now: { clock })
        let bobKey = Data((0..<32).map { UInt8(($0 * 13 + 7) & 0xFF) })
        let recipientTag = CourierEnvelope.recipientTag(
            noiseStaticKey: bobKey,
            epochDay: CourierEnvelope.epochDay(for: clock)
        )

        let backendGateway = MockLoRaBackend()
        let backendBob = MockLoRaBackend()
        backendGateway.airPeer = backendBob
        backendBob.airPeer = backendGateway

        let bridgeGateway = LoRaBridgeService(backend: backendGateway, now: { clock }, userDefaults: makeIsolatedDefaults())
        let bridgeBob = LoRaBridgeService(backend: backendBob, now: { clock }, userDefaults: makeIsolatedDefaults())
        bridgeGateway.scheduleDrain = { _, _ in }
        bridgeBob.scheduleDrain = { _, _ in }

        var bobReassembledPayloads: [Data] = []
        bridgeBob.onInboundMeshPacket = { packet in
            bobReassembledPayloads.append(packet.payload)
        }

        bridgeGateway.onAvailabilityChanged = { [weak gatewayBLE] enabled in
            gatewayBLE?.setLocalCapability(.loraBridge, enabled: enabled)
        }
        bridgeGateway.onOutboundCapacityAvailable = { [weak gatewayBLE] in
            gatewayBLE?.flushCarriedCourierEnvelopesToExternalRadio()
        }
        gatewayBLE.onOutboundMeshPacketForBridge = { [weak bridgeGateway] packet, allowEviction, onCompletion in
            bridgeGateway?.enqueuePacketForLoRaBridge(
                packet,
                allowEviction: allowEviction,
                onCompletion: onCompletion
            ) ?? .queueFullOrUnavailable
        }

        // Fill all 40 slots of `gatewayBLE.courierStore` BEFORE the LoRa radio connects,
        // starting with a 1,250-byte high-entropy envelope that spans 7 LongFast frames
        // (> 1 rolling 60 s airtime window) followed by 39 compact envelopes.
        var expectedPayloads: [Data] = []
        for idx in 0..<CourierStore.Limits.maxEnvelopes {
            let depositorKey = Data((0..<32).map { byte in UInt8(((idx / 5) * 41 + byte * 7 + 3) & 0xFF) })
            let cipherLength = (idx == 0) ? 1250 : 96
            let ciphertext = Data((0..<cipherLength).map { pos in
                UInt8(((idx + 1) * 73 ^ (pos * 151) ^ (pos >> 3) ^ 0x4B) & 0xFF)
            })
            let env = CourierEnvelope(
                recipientTag: recipientTag,
                expiry: UInt64(clock.addingTimeInterval(3600).timeIntervalSince1970 * 1000),
                ciphertext: ciphertext,
                copies: 1
            )
            #expect(gatewayBLE.courierStore.deposit(env, from: depositorKey, tier: .favorite))
            expectedPayloads.append(try #require(env.encode()))
        }
        #expect(!gatewayBLE.courierStore.isEmpty)

        // Connect LoRa radios on LongFast (6 frames / 60 s):
        // Window 0 transmits chunks 0..5 of Envelope #0 (1 chunk remaining at queue head)
        // and fills slots 1..23 with Envelopes #1..#23 — Envelopes #24..#39 MUST stay in
        // `courierStore` without evicting Envelope #0 or wasting its 6 transmitted frames!
        bridgeBob.setEnabled(true)
        bridgeBob.setRegionPreset(.longFast)
        bridgeBob.connectToRadio(deviceID: "bob-40")

        bridgeGateway.setEnabled(true)
        bridgeGateway.setRegionPreset(.longFast)
        bridgeGateway.connectToRadio(deviceID: "gw-40")
        gatewayBLE.flushCarriedCourierEnvelopesToExternalRadio()

        #expect(bridgeGateway.pendingOutboundCount == LoRaBridgeService.Limits.maxPendingOutboundPackets)
        #expect(backendGateway.transmittedFrames.count == LoRaRegionPreset.longFast.maxFramesPerMinute)
        #expect(bobReassembledPayloads.isEmpty) // Envelope #0 still awaits chunk 7 in Window 1

        // Compute exact expected frame total across all 40 envelopes (zero wasted frames!):
        let expectedTotalFrames = try expectedPayloads.reduce(0) { sum, payload in
            let pkt = BitchatPacket(
                type: MessageType.courierEnvelope.rawValue,
                senderID: gatewayBLE.myPeerID.routingData ?? Data(count: 8),
                recipientID: nil,
                timestamp: UInt64(clock.timeIntervalSince1970 * 1000),
                payload: payload,
                signature: nil,
                ttl: LoRaRelayPolicy.maxBridgedInboundTTL
            )
            let chunkCount = try #require(LoRaFrameCodec.encodePacket(pkt, preset: .longFast)).count
            return sum + chunkCount
        }

        // Drain across rolling 60 s windows until all 40 carried envelopes finish bridging.
        for _ in 0..<12 where bridgeGateway.packetsBridgedOutbound < CourierStore.Limits.maxEnvelopes {
            clock = clock.addingTimeInterval(61.0)
            bridgeGateway.drainOutboundQueue()
        }

        #expect(bridgeGateway.pendingOutboundCount == 0)
        #expect(bridgeGateway.packetsBridgedOutbound == CourierStore.Limits.maxEnvelopes)
        #expect(bridgeBob.packetsBridgedInbound == CourierStore.Limits.maxEnvelopes)
        #expect(bobReassembledPayloads == expectedPayloads)
        // Zero evictions => exact frame count transmitted with not a single wasted chunk!
        #expect(backendGateway.transmittedFrames.count == expectedTotalFrames)
    }

    @Test func misdirectedOrSignedRFCourierWrapperNormalizesToTagRoutedBroadcastWithoutBlackholingDelivery() async throws {
        final class OutboundBox: @unchecked Sendable {
            private let lock = NSLock()
            private var packets: [BitchatPacket] = []
            func append(_ packet: BitchatPacket) { lock.withLock { packets.append(packet) } }
            func broadcastCourierRelays() -> [BitchatPacket] {
                lock.withLock {
                    packets.filter {
                        $0.type == MessageType.courierEnvelope.rawValue
                            && BLEPacketFreshnessPolicy.isBroadcastRecipient($0.recipientID)
                    }
                }
            }
        }

        final class NoiseCapture: TransportEventDelegate, @unchecked Sendable {
            private let lock = NSLock()
            private var payloads: [Data] = []
            @MainActor
            func didReceiveTransportEvent(_ event: TransportEvent) {
                guard case let .noisePayloadReceived(_, type, payload, _) = event,
                      type == .privateMessage else { return }
                lock.withLock { payloads.append(payload) }
            }
            func messages() -> [PrivateMessagePacket] {
                lock.withLock { payloads.compactMap(PrivateMessagePacket.decode(from:)) }
            }
        }

        func makeIsolatedBLEService() -> BLEService {
            let keychain = MockKeychain()
            let identityManager = MockIdentityManager(keychain)
            let idBridge = NostrIdentityBridge(keychain: MockKeychainHelper())
            let service = BLEService(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: identityManager,
                initializeBluetoothManagers: false
            )
            service.courierStore = CourierStore(persistsToDisk: false)
            return service
        }

        let aliceBLE = makeIsolatedBLEService()
        let attackerBLE = makeIsolatedBLEService()
        let gatewayBLE = makeIsolatedBLEService()
        let relayHopBLE = makeIsolatedBLEService()
        let bobBLE = makeIsolatedBLEService()

        let gatewayRelays = OutboundBox()
        gatewayBLE._test_onOutboundPacket = gatewayRelays.append
        // Give `gatewayBLE` an active connected BLE relay neighbor so `RelayController`
        // schedules a local BLE broadcast relay toward 2-hop recipient `bobBLE`.
        gatewayBLE._test_seedConnectedPeer(
            relayHopBLE.myPeerID,
            nickname: "relay-hop",
            noisePublicKey: relayHopBLE.noiseStaticPublicKeyData()
        )

        let bobCapture = NoiseCapture()
        bobBLE.eventDelegate = bobCapture
        bobBLE.courierDepositPolicy = { _, _ in .favorite }

        let legitimateEnvelope = try #require(
            aliceBLE.sealBridgeCourierEnvelope(
                "survives-forged-sender-and-recipient-rf-wrapper",
                messageID: "pm-rf-norm-1",
                recipientNoiseKey: bobBLE.noiseStaticPublicKeyData()
            )
        )

        // RF attacker wraps Alice's copied envelope with:
        // - `senderID = gatewayBLE.myPeerID` (trying to trigger `senderIsSelf` relay drop!),
        // - `recipientID = 0xEE..EE` (nonexistent directed recipient!),
        // - `ttl = 1` and stale `timestamp = 1_000` (trying to block 2nd-hop BLE relay!),
        // - a signature and inflated `copies = 8`.
        let forgedWrapper = BitchatPacket(
            type: MessageType.courierEnvelope.rawValue,
            senderID: try #require(gatewayBLE.myPeerID.routingData),
            recipientID: Data(repeating: 0xEE, count: 8),
            timestamp: 1_000,
            payload: try #require(legitimateEnvelope.withCopies(8).encode()),
            signature: nil,
            ttl: 1
        )
        let signedForged = try #require(attackerBLE.noiseService.signPacket(forgedWrapper))
        let forgedChunks = try #require(LoRaFrameCodec.encodePacket(signedForged, preset: .longFast))

        var injectedOnGateway: [BitchatPacket] = []
        let bridgeGateway = LoRaBridgeService(backend: MockLoRaBackend(), userDefaults: makeIsolatedDefaults())
        bridgeGateway.onInboundMeshPacket = { [weak gatewayBLE] packet in
            injectedOnGateway.append(packet)
            gatewayBLE?.injectExternalMeshPacket(packet)
        }
        bridgeGateway.setEnabled(true)

        for chunk in forgedChunks {
            bridgeGateway.handleInboundAirPayload(try #require(chunk.encode()))
        }
        #expect(bridgeGateway.packetsBridgedInbound == 1)
        let normalizedPacket = try #require(injectedOnGateway.first)
        #expect(normalizedPacket.recipientID == nil)
        #expect(normalizedPacket.signature == nil)
        #expect(normalizedPacket.ttl == LoRaRelayPolicy.maxBridgedInboundTTL)
        #expect(PeerID(hexData: normalizedPacket.senderID) != gatewayBLE.myPeerID)
        #expect(PeerID(hexData: normalizedPacket.senderID) != bobBLE.myPeerID)

        // `gatewayBLE` MUST schedule and emit the local BLE relay broadcast (not suppressed
        // by the attacker's forged `senderID == gatewayBLE.myPeerID` or `ttl == 1`)!
        let relayedOverBLE = await TestHelpers.waitUntil(
            { !gatewayRelays.broadcastCourierRelays().isEmpty },
            timeout: TestConstants.settleTimeout
        )
        #expect(relayedOverBLE)
        let bleRelayPacket = try #require(gatewayRelays.broadcastCourierRelays().first)
        try BLEIngressPacketGuard.validatePayload(
            bleRelayPacket,
            from: gatewayBLE.myPeerID,
            isValidSyncResponse: { _ in false }
        ).get()

        // 2-hop recipient `bobBLE` receives the relayed BLE broadcast and opens Alice's DM!
        bobBLE._test_handlePacket(bleRelayPacket, fromPeerID: relayHopBLE.myPeerID)
        let delivered = await TestHelpers.waitUntil(
            { !bobCapture.messages().isEmpty },
            timeout: TestConstants.settleTimeout
        )
        #expect(delivered)
        #expect(bobCapture.messages().count == 1)
        #expect(bobCapture.messages().first?.content == "survives-forged-sender-and-recipient-rf-wrapper")
        #expect(bobBLE.courierStore.isEmpty)
    }
}

// MARK: - Coordinator & Panic Wipe Tests

@Suite("TriBandRadioCoordinator")
@MainActor
struct TriBandRadioCoordinatorTests {
    @Test func synchronizesCapabilitiesAndWipesAllBandsOnPanic() {
        let defaults = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaults)

        let uwbBackend = MockUWBBackend()
        let wifiBackend = LoopbackWiFiBulkBackend()
        let loraBackend = MockLoRaBackend()

        let uwb = UWBRangingService(backend: uwbBackend, userDefaults: defaults)
        let wifi = WiFiBulkTransferService(backend: wifiBackend, userDefaults: defaults)
        let lora = LoRaBridgeService(backend: loraBackend, userDefaults: defaults)
        let coordinator = TriBandRadioCoordinator(uwbService: uwb, wifiBulkService: wifi, loraBridgeService: lora)

        let transport = MockTriBandTransport()
        var verifiedPeers: [PeerID] = []
        coordinator.configure(
            transport: transport,
            localFingerprint: { String(repeating: "a", count: 64) },
            isPeerBlocked: { _ in false },
            hasEstablishedNoiseSession: { _ in true },
            peerFingerprint: { _ in String(repeating: "f", count: 64) },
            onPeerVerifiedByUWB: { verifiedPeers.append($0) }
        )

        // Enable all three bands
        uwb.setEnabled(true)
        wifi.setEnabled(true)
        lora.setEnabled(true)
        lora.connectToRadio(deviceID: "lora-42")

        #expect(transport.advertised.contains(.uwbRanging))
        #expect(transport.advertised.contains(.wifiBulk))
        #expect(transport.advertised.contains(.loraBridge))

        // Panic wipe tears down all three bands and withdraws every capability bit
        coordinator.resetForPanic()
        #expect(transport.advertised.isEmpty)
        #expect(loraBackend.didDisconnect)
        #expect(uwbBackend.invalidateAllCount >= 1)
        #expect(!uwb.isEnabled)
        #expect(!wifi.isEnabled)
        #expect(!lora.isEnabled)
        #expect(verifiedPeers.isEmpty)
    }
}
