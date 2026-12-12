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
import Observation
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
    var onOutboundMeshPacketForBridge: (@MainActor @Sendable (BitchatPacket) -> Void)?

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
        service.peerSupportsUWB = { _ in true }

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

        let crewGroupID = Data(repeating: 0x09, count: 16)
        alice.localFingerprintProvider = { aliceFP }
        alice.peerFingerprintProvider = { _ in bobFP }
        alice.hasEstablishedNoiseSession = { _ in true }
        alice.peerSupportsUWB = { _ in true }
        alice.isAuthorizedCrewRangingPeer = { peer, groupID in peer == bobID && groupID == crewGroupID }
        bob.localFingerprintProvider = { bobFP }
        bob.peerFingerprintProvider = { _ in aliceFP }
        bob.hasEstablishedNoiseSession = { _ in true }
        bob.peerSupportsUWB = { _ in true }
        bob.isAuthorizedCrewRangingPeer = { peer, groupID in peer == aliceID && groupID == crewGroupID }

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
        #expect(alice.startCrewRanging(with: bobID, groupID: crewGroupID))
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
        service.peerSupportsUWB = { _ in true }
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

    @Test func startProximityVerificationAndCrewRangingFailClosedWhenPeerLacksUWBCapability() {
        let defaults = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaults)
        let backend = MockUWBBackend()
        let service = UWBRangingService(backend: backend, userDefaults: defaults)
        service.setEnabled(true)

        let androidPeer = PeerID(str: "0102030405060708")
        var sentHandshakes: [Data] = []
        service.sendHandshakePayload = { payload, _ in sentHandshakes.append(payload) }
        service.localFingerprintProvider = { String(repeating: "1", count: 64) }
        service.peerFingerprintProvider = { _ in String(repeating: "2", count: 64) }
        service.hasEstablishedNoiseSession = { _ in true }

        // Unwired peerSupportsUWB must fail closed for both verify and crew ranging.
        #expect(!service.startProximityVerification(with: androidPeer))
        if case let .failed(reason) = service.verificationState {
            #expect(!reason.isEmpty)
        } else {
            Issue.record("Expected failed state when peerSupportsUWB is unwired, got \(service.verificationState)")
        }
        #expect(!service.startCrewRanging(with: androidPeer, groupID: Data(repeating: 0xAA, count: 16)))
        #expect(sentHandshakes.isEmpty)
        #expect(backend.createdPeers.isEmpty)
        #expect(service.activeSessionPeers.isEmpty)

        // Explicitly false peerSupportsUWB must also fail closed without sending 0x23.
        service.peerSupportsUWB = { _ in false }
        #expect(!service.startProximityVerification(with: androidPeer))
        if case let .failed(reason) = service.verificationState {
            #expect(!reason.isEmpty)
        } else {
            Issue.record("Expected failed state when peer lacks .uwbRanging, got \(service.verificationState)")
        }
        #expect(!service.startCrewRanging(with: androidPeer, groupID: Data(repeating: 0xAA, count: 16)))
        #expect(sentHandshakes.isEmpty)
        #expect(backend.createdPeers.isEmpty)
        #expect(service.activeSessionPeers.isEmpty)
    }

    @Test func inboundCrewRadarHandshakeRequiresAuthorizedGroupMembership() {
        let defaults = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaults)
        let backend = MockUWBBackend()
        let service = UWBRangingService(backend: backend, userDefaults: defaults)
        service.setEnabled(true)

        let stranger = PeerID(str: "1111222233334444")
        let crewMember = PeerID(str: "5555666677778888")
        let crewGroupID = Data(repeating: 0x42, count: 16)
        let otherGroupID = Data(repeating: 0x99, count: 16)
        var replies: [(Data, PeerID)] = []
        service.sendHandshakePayload = { payload, peer in replies.append((payload, peer)) }

        // 1. Unwired authorization fails closed even with a groupID present.
        let crewPayload = UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("stranger-token".utf8),
            groupID: crewGroupID,
            timestampMs: 1_765_000_000_000
        )!
        service.handleInboundHandshakePayload(crewPayload.encode(), from: crewMember)
        #expect(replies.isEmpty)
        #expect(backend.createdPeers.isEmpty)
        #expect(backend.ranPeers.isEmpty)

        // Wire authorization for `crewMember` in `crewGroupID` only.
        service.isAuthorizedCrewRangingPeer = { peer, groupID in
            peer == crewMember && groupID == crewGroupID
        }

        // 2. Crew Radar payload with missing groupID is rejected even from a crew member.
        let missingGroupPayload = UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("missing-group-token".utf8),
            groupID: nil,
            timestampMs: 1_765_000_000_000
        )!
        service.handleInboundHandshakePayload(missingGroupPayload.encode(), from: crewMember)
        #expect(replies.isEmpty)
        #expect(backend.ranPeers.isEmpty)

        // 3. Non-member Noise peer claiming our real groupID is rejected.
        service.handleInboundHandshakePayload(crewPayload.encode(), from: stranger)
        #expect(replies.isEmpty)
        #expect(backend.ranPeers.isEmpty)

        // 4. Member claiming a different groupID they are not in is rejected.
        let wrongGroupPayload = UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("wrong-group-token".utf8),
            groupID: otherGroupID,
            timestampMs: 1_765_000_000_000
        )!
        service.handleInboundHandshakePayload(wrongGroupPayload.encode(), from: crewMember)
        #expect(replies.isEmpty)
        #expect(backend.ranPeers.isEmpty)

        // 5. Authorized member for the matching groupID starts ranging and gets a reciprocal token.
        service.handleInboundHandshakePayload(crewPayload.encode(), from: crewMember)
        #expect(replies.count == 1)
        #expect(replies.first?.1 == crewMember)
        #expect(backend.ranPeers.count == 1)
        #expect(service.activeSessionPeers.contains(crewMember))
    }

    @Test func unauthorizedCrewRadarCannotPivotExistingProximityVerifySession() {
        let defaults = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaults)
        let backend = MockUWBBackend()
        let service = UWBRangingService(backend: backend, userDefaults: defaults)
        service.setEnabled(true)

        let peer = PeerID(str: "1234567890abcdef")
        var sent: [Data] = []
        service.sendHandshakePayload = { payload, _ in sent.append(payload) }
        service.localFingerprintProvider = { String(repeating: "a", count: 64) }
        service.peerFingerprintProvider = { _ in String(repeating: "b", count: 64) }
        service.hasEstablishedNoiseSession = { _ in true }
        service.peerSupportsUWB = { _ in true }
        service.isAuthorizedCrewRangingPeer = { _, _ in false }

        // Establish a Point-to-Verify session so `sessions[peer]` has `remoteTokenData != nil`.
        #expect(service.startProximityVerification(with: peer))
        let verifyReply = UWBHandshakePayload(
            purpose: .proximityVerify,
            discoveryTokenData: Data("peer-verify-token".utf8),
            challengeNonce: Data(repeating: 0x33, count: 16),
            timestampMs: 1_765_000_000_000
        )!
        service.handleInboundHandshakePayload(verifyReply.encode(), from: peer)
        #expect(sent.count == 1)
        #expect(backend.ranPeers.count == 1)
        let stateBeforePivot = service.verificationState

        // Attempt to pivot the established session into unauthorized Crew Radar (Subcase B).
        let pivotWithGroup = UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("pivot-crew-token-1".utf8),
            groupID: Data(repeating: 0x77, count: 16),
            timestampMs: 1_765_000_001_000
        )!
        let pivotWithoutGroup = UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("pivot-crew-token-2".utf8),
            groupID: nil,
            timestampMs: 1_765_000_002_000
        )!
        service.handleInboundHandshakePayload(pivotWithGroup.encode(), from: peer)
        service.handleInboundHandshakePayload(pivotWithoutGroup.encode(), from: peer)

        #expect(sent.count == 1)
        #expect(backend.ranPeers.count == 1)
        #expect(service.verificationState == stateBeforePivot)
    }

    @Test func inboundCrewRadarDoesNotClobberInFlightProximityVerification() {
        let defaults = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaults)
        let backend = MockUWBBackend()
        let service = UWBRangingService(backend: backend, userDefaults: defaults)
        service.setEnabled(true)

        let peer = PeerID(str: "fedcba9876543210")
        let crewGroupID = Data(repeating: 0x51, count: 16)
        var sent: [Data] = []
        service.sendHandshakePayload = { payload, _ in sent.append(payload) }
        service.localFingerprintProvider = { String(repeating: "c", count: 64) }
        service.peerFingerprintProvider = { _ in String(repeating: "d", count: 64) }
        service.hasEstablishedNoiseSession = { _ in true }
        service.peerSupportsUWB = { _ in true }
        service.isAuthorizedCrewRangingPeer = { incomingPeer, gid in
            incomingPeer == peer && gid == crewGroupID
        }

        // Start Point-to-Verify (awaiting token).
        #expect(service.startProximityVerification(with: peer))
        #expect(service.verificationState == .awaitingToken(peerID: peer))
        #expect(sent.count == 1)

        // An authorized Crew Radar handshake arriving before the verify reply must not hijack Subcase A.
        let crewHandshake = UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("crew-token".utf8),
            groupID: crewGroupID,
            timestampMs: 1_765_000_000_000
        )!
        service.handleInboundHandshakePayload(crewHandshake.encode(), from: peer)
        #expect(service.verificationState == .awaitingToken(peerID: peer))
        #expect(backend.ranPeers.isEmpty)
        #expect(sent.count == 1)

        // The actual proximityVerify reply still converges normally.
        let verifyReply = UWBHandshakePayload(
            purpose: .proximityVerify,
            discoveryTokenData: Data("verify-token".utf8),
            challengeNonce: Data(repeating: 0x44, count: 16),
            timestampMs: 1_765_000_001_000
        )!
        service.handleInboundHandshakePayload(verifyReply.encode(), from: peer)
        #expect(backend.ranPeers.count == 1)
        if case .ranging(peerID: peer, _, _, _) = service.verificationState {
            // Expected
        } else {
            Issue.record("Expected ranging state after verify reply, got \(service.verificationState)")
        }
    }

    @Test func simultaneousCrossGroupCrewRadarExchangesTerminateInTwoMessages() {
        let defaultsA = makeIsolatedDefaults()
        let defaultsB = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaultsA)
        PrivacyModeSettings.setMode(.everyday, in: defaultsB)

        let backendA = MockUWBBackend()
        let backendB = MockUWBBackend()
        backendA.tokenToReturn = Data("alice-crew-token".utf8)
        backendB.tokenToReturn = Data("bob-crew-token".utf8)

        let alice = UWBRangingService(backend: backendA, userDefaults: defaultsA)
        let bob = UWBRangingService(backend: backendB, userDefaults: defaultsB)
        alice.setEnabled(true)
        bob.setEnabled(true)

        let aliceID = PeerID(str: "aaaaaaaaaaaaaaaa")
        let bobID = PeerID(str: "bbbbbbbbbbbbbbbb")
        let group1 = Data(repeating: 0x11, count: 16)
        let group2 = Data(repeating: 0x22, count: 16)
        let sharedGroups: Set<Data> = [group1, group2]

        alice.hasEstablishedNoiseSession = { _ in true }
        alice.peerSupportsUWB = { _ in true }
        alice.isAuthorizedCrewRangingPeer = { peer, gid in peer == bobID && sharedGroups.contains(gid) }
        bob.hasEstablishedNoiseSession = { _ in true }
        bob.peerSupportsUWB = { _ in true }
        bob.isAuthorizedCrewRangingPeer = { peer, gid in peer == aliceID && sharedGroups.contains(gid) }

        // Queue deliveries rather than delivering re-entrantly so the two initial
        // cross-group handshakes cross in flight.
        enum Recipient { case alice, bob }
        var queue: [(Recipient, Data)] = []
        var aToBCount = 0
        var bToACount = 0
        alice.sendHandshakePayload = { payload, _ in
            aToBCount += 1
            queue.append((.bob, payload))
        }
        bob.sendHandshakePayload = { payload, _ in
            bToACount += 1
            queue.append((.alice, payload))
        }

        #expect(alice.startCrewRanging(with: bobID, groupID: group1))
        #expect(bob.startCrewRanging(with: aliceID, groupID: group2))
        #expect(queue.count == 2)

        var deliveries = 0
        while !queue.isEmpty && deliveries < 20 {
            let (recipient, payload) = queue.removeFirst()
            deliveries += 1
            switch recipient {
            case .alice:
                alice.handleInboundHandshakePayload(payload, from: bobID)
            case .bob:
                bob.handleInboundHandshakePayload(payload, from: aliceID)
            }
        }

        #expect(queue.isEmpty)
        #expect(deliveries == 2)
        #expect(aToBCount == 1)
        #expect(bToACount == 1)
        #expect(backendA.ranPeers.count == 1)
        #expect(backendB.ranPeers.count == 1)
        #expect(backendA.ranPeers.first?.1 == Data("bob-crew-token".utf8))
        #expect(backendB.ranPeers.first?.1 == Data("alice-crew-token".utf8))

        // A follow-up group-only Crew Radar message reusing the same token must not echo.
        let sameTokenOtherGroup = UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("bob-crew-token".utf8),
            groupID: group1,
            timestampMs: 1_765_000_005_000
        )!
        alice.handleInboundHandshakePayload(sameTokenOtherGroup.encode(), from: bobID)
        #expect(queue.isEmpty)
        #expect(aToBCount == 1)
        #expect(backendA.ranPeers.count == 1)
    }

    @Test func staleOrConflictingCrewRadarRespectsActiveProximityVerifyWhileNewerRecoversFromDroppedStop() {
        let defaults = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaults)
        var currentTime = Date(timeIntervalSince1970: 1_765_000_010)
        let backend = MockUWBBackend()
        let service = UWBRangingService(backend: backend, now: { currentTime }, userDefaults: defaults)
        service.setEnabled(true)

        let peer = PeerID(str: "1122334455667788")
        let crewGroupID = Data(repeating: 0x55, count: 16)
        let sharedPeerToken = Data("peer-upgraded-token".utf8)
        var sent: [Data] = []
        service.sendHandshakePayload = { payload, _ in sent.append(payload) }
        service.localFingerprintProvider = { String(repeating: "a", count: 64) }
        service.peerFingerprintProvider = { _ in String(repeating: "b", count: 64) }
        service.hasEstablishedNoiseSession = { _ in true }
        service.peerSupportsUWB = { _ in true }
        service.isAuthorizedCrewRangingPeer = { incoming, gid in incoming == peer && gid == crewGroupID }

        // Establish Point-to-Verify with `sharedPeerToken` at ts = 1_765_000_010_000.
        #expect(service.startProximityVerification(with: peer))
        let verifyReply = UWBHandshakePayload(
            purpose: .proximityVerify,
            discoveryTokenData: sharedPeerToken,
            challengeNonce: Data(repeating: 0x77, count: 16),
            timestampMs: 1_765_000_010_000
        )!
        service.handleInboundHandshakePayload(verifyReply.encode(), from: peer)
        #expect(sent.count == 1)
        #expect(backend.ranPeers.count == 1)
        let verifyState = service.verificationState

        // 1. Delayed/reordered Crew Radar carrying the same discoveryTokenData is ignored.
        let staleSameTokenCrew = UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: sharedPeerToken,
            groupID: crewGroupID,
            timestampMs: 1_765_000_010_000
        )!
        service.handleInboundHandshakePayload(staleSameTokenCrew.encode(), from: peer)
        #expect(sent.count == 1)
        #expect(backend.ranPeers.count == 1)
        #expect(service.verificationState == verifyState)

        // 2. Delayed/reordered Crew Radar with an older token & older sender timestamp is ignored.
        let staleOlderTokenCrew = UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("peer-old-crew-token".utf8),
            groupID: crewGroupID,
            timestampMs: 1_765_000_009_000
        )!
        service.handleInboundHandshakePayload(staleOlderTokenCrew.encode(), from: peer)
        #expect(sent.count == 1)
        #expect(backend.ranPeers.count == 1)
        #expect(service.verificationState == verifyState)

        // 3. Once converged to `.readyToConfirm`, even a newer Crew Radar must not wipe the SAS prompt.
        for _ in 0..<3 {
            backend.emitSample(for: peer, distance: 0.20)
            currentTime = currentTime.addingTimeInterval(0.4)
        }
        guard case .readyToConfirm(peerID: peer, _, _, _) = service.verificationState else {
            Issue.record("Expected readyToConfirm, got \(service.verificationState)")
            return
        }
        let readyState = service.verificationState
        let newerCrewWhileReady = UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("peer-new-crew-token-1".utf8),
            groupID: crewGroupID,
            timestampMs: 1_765_000_020_000
        )!
        service.handleInboundHandshakePayload(newerCrewWhileReady.encode(), from: peer)
        #expect(sent.count == 1)
        #expect(backend.ranPeers.count == 1)
        #expect(service.verificationState == readyState)

        // 4. While still `.ranging` (not `.readyToConfirm`), a genuinely newer Crew Radar token
        // recovers cleanly if the peer's `.stop` packet was lost over BLE.
        service.cancelProximityVerification()
        sent.removeAll()
        #expect(service.startProximityVerification(with: peer))
        service.handleInboundHandshakePayload(verifyReply.encode(), from: peer)
        #expect(sent.count == 1)
        let ranBeforeRecovery = backend.ranPeers.count
        let newerCrewRecovery = UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("peer-new-crew-token-2".utf8),
            groupID: crewGroupID,
            timestampMs: 1_765_000_025_000
        )!
        service.handleInboundHandshakePayload(newerCrewRecovery.encode(), from: peer)
        #expect(sent.count == 2)
        #expect(backend.ranPeers.count == ranBeforeRecovery + 1)
        #expect(service.verificationState == .idle)
    }

    @Test func verificationCardHidesWhenPeerLacksUWBUnlessSessionIsAlreadyActive() {
        let noiseKey = Data((0..<32).map { UInt8($0 + 1) })
        let fullPeer = PeerID(hexData: noiseKey)
        let shortPeer = fullPeer.toShort()
        let otherPeer = PeerID(str: "0011223344556677")

        #expect(!VerificationSheetView.shouldShowUWBVerificationCard(
            for: shortPeer,
            peerSupportsUWB: false,
            verificationState: .idle
        ))
        #expect(!VerificationSheetView.shouldShowUWBVerificationCard(
            for: shortPeer,
            peerSupportsUWB: false,
            verificationState: .failed(reason: "UWB is disabled or unsupported for this peer.")
        ))
        #expect(VerificationSheetView.shouldShowUWBVerificationCard(
            for: shortPeer,
            peerSupportsUWB: true,
            verificationState: .idle
        ))

        let rangingState: UWBProximityVerificationState = .ranging(
            peerID: shortPeer,
            distanceMeters: 0.25,
            consecutiveCloseSamples: 1,
            requiredSamples: 3
        )
        #expect(VerificationSheetView.shouldShowUWBVerificationCard(
            for: shortPeer,
            peerSupportsUWB: false,
            verificationState: rangingState
        ))
        #expect(VerificationSheetView.shouldShowUWBVerificationCard(
            for: fullPeer,
            peerSupportsUWB: false,
            verificationState: rangingState
        ))
        #expect(!VerificationSheetView.shouldShowUWBVerificationCard(
            for: otherPeer,
            peerSupportsUWB: false,
            verificationState: rangingState
        ))

        let readyState: UWBProximityVerificationState = .readyToConfirm(
            peerID: shortPeer,
            fingerprint: String(repeating: "a", count: 64),
            measuredDistanceMeters: 0.18,
            sasCode: "123 456"
        )
        #expect(VerificationSheetView.shouldShowUWBVerificationCard(
            for: shortPeer,
            peerSupportsUWB: false,
            verificationState: readyState
        ))
        #expect(!VerificationSheetView.shouldShowUWBVerificationCard(
            for: otherPeer,
            peerSupportsUWB: false,
            verificationState: readyState
        ))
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

        // Ineligible high-bandwidth / local-only packet types must be rejected
        for blockedType in [MessageType.voiceFrame, .fileTransfer, .announce, .requestSync, .fragment] {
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

    @Test func coordinatorEnforcesPeerUWBCapabilityAndCrewGroupAuthorization() {
        let defaults = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaults)

        let uwbBackend = MockUWBBackend()
        let uwb = UWBRangingService(backend: uwbBackend, userDefaults: defaults)
        let wifi = WiFiBulkTransferService(backend: LoopbackWiFiBulkBackend(), userDefaults: defaults)
        let lora = LoRaBridgeService(backend: MockLoRaBackend(), userDefaults: defaults)
        let coordinator = TriBandRadioCoordinator(uwbService: uwb, wifiBulkService: wifi, loraBridgeService: lora)

        let transport = MockTriBandTransport()
        let memberPeer = PeerID(str: "aaaaaaaaaaaaaaaa")
        let nonMemberPeer = PeerID(str: "bbbbbbbbbbbbbbbb")
        let myFP = String(repeating: "1", count: 64)
        let memberFP = String(repeating: "2", count: 64)
        let nonMemberFP = String(repeating: "3", count: 64)
        let groupID = Data(repeating: 0x31, count: 16)

        let expectedToken = UUID()
        var activeToken: UUID? = expectedToken
        var recordedInitiations: [(PeerID, Data, UUID?)] = []
        coordinator.configure(
            transport: transport,
            localFingerprint: { myFP },
            isPeerBlocked: { _ in false },
            hasEstablishedNoiseSession: { _ in true },
            peerFingerprint: { peer in
                peer.toShort() == memberPeer ? memberFP : nonMemberFP
            },
            onPeerVerifiedByUWB: { _ in },
            groupMembershipToken: { gid in
                gid == groupID ? activeToken : nil
            },
            isCrewGroupMember: { peer, gid, initiatedMembershipToken in
                recordedInitiations.append((peer, gid, initiatedMembershipToken))
                return peer.toShort() == memberPeer && gid == groupID
            }
        )
        uwb.setEnabled(true)

        // 1. Point-to-Verify fails when the peer does not advertise .uwbRanging.
        #expect(!uwb.startProximityVerification(with: nonMemberPeer))
        #expect(transport.sentUWB.isEmpty)

        // Advertising .uwbRanging allows Point-to-Verify to proceed.
        transport.peerCapabilities[nonMemberPeer] = [.uwbRanging]
        #expect(uwb.startProximityVerification(with: nonMemberPeer))
        #expect(transport.sentUWB.count == 1)
        uwb.cancelProximityVerification()
        transport.sentUWB.removeAll()

        // 2. Inbound Crew Radar from a non-member is dropped; from a member is answered.
        let crewHandshake = UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("remote-crew-token".utf8),
            groupID: groupID,
            timestampMs: 1_765_000_000_000
        )!
        coordinator.handleUWBHandshakePayload(crewHandshake.encode(), from: nonMemberPeer)
        #expect(transport.sentUWB.isEmpty)
        #expect(recordedInitiations.last?.2 == nil)

        coordinator.handleUWBHandshakePayload(crewHandshake.encode(), from: memberPeer)
        #expect(transport.sentUWB.count == 1)
        #expect(transport.sentUWB.first?.1 == memberPeer)
        #expect(recordedInitiations.last?.2 == nil)

        // 3. Starting Crew Radar records provenance; teardown pruning, UWB disable, and panic wipe clear it.
        uwb.stopAllSessions(notifyPeers: false)
        transport.sentUWB.removeAll()
        transport.peerCapabilities[memberPeer] = [.uwbRanging]
        let group = BitchatGroup(
            groupID: groupID,
            name: "crew",
            epoch: 1,
            members: [
                GroupMember(fingerprint: myFP, signingKey: Data(repeating: 0x01, count: 32), nickname: "me"),
                GroupMember(fingerprint: memberFP, signingKey: Data(repeating: 0x02, count: 32), nickname: "alice")
            ],
            creatorFingerprint: memberFP
        )
        #expect(coordinator.startCrewUWBRanging(for: group) == 1)
        #expect(transport.sentUWB.count == 1)
        coordinator.handleUWBHandshakePayload(crewHandshake.encode(), from: memberPeer)
        #expect(recordedInitiations.last?.2 == expectedToken)

        // Pruning removed groups immediately revokes remembered initiation.
        coordinator.pruneInitiatedCrewGroups(activeGroupIDs: [])
        uwb.stopAllSessions(notifyPeers: false)
        coordinator.handleUWBHandshakePayload(crewHandshake.encode(), from: memberPeer)
        #expect(recordedInitiations.last?.2 == nil)

        // Disabling UWB also clears remembered initiation when later re-enabled.
        uwb.stopAllSessions(notifyPeers: false)
        #expect(coordinator.startCrewUWBRanging(for: group) == 1)
        uwb.setEnabled(false)
        uwb.setEnabled(true)
        coordinator.handleUWBHandshakePayload(crewHandshake.encode(), from: memberPeer)
        #expect(recordedInitiations.last?.2 == nil)

        // Panic wipe clears remembered initiation as well.
        uwb.stopAllSessions(notifyPeers: false)
        #expect(coordinator.startCrewUWBRanging(for: group) == 1)
        coordinator.resetForPanic()
        uwb.setEnabled(true)
        coordinator.handleUWBHandshakePayload(crewHandshake.encode(), from: memberPeer)
        #expect(recordedInitiations.last?.2 == nil)

        // Starting Crew Radar for a stale/removed group (membership token == nil) fails closed.
        activeToken = nil
        transport.sentUWB.removeAll()
        #expect(coordinator.startCrewUWBRanging(for: group) == 0)
        #expect(transport.sentUWB.isEmpty)
    }

    @Test func chatViewModelAuthorizesCrewRadarOnlyForTrustedActiveMembersAndVerificationModelTracksPeerUWB() {
        let keychain = MockKeychain()
        let keychainHelper = MockKeychainHelper()
        let idBridge = NostrIdentityBridge(keychain: keychainHelper)
        let identityManager = MockIdentityManager(keychain)
        let locationDefaults = makeIsolatedDefaults()
        let locationManager = LocationChannelManager(storage: locationDefaults)
        let defaults = makeIsolatedDefaults()
        let transport = MockTransport()

        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: identityManager,
            transport: transport,
            locationManager: locationManager,
            userDefaults: defaults,
            panicMediaWipe: {}
        )
        let locationChannelsModel = LocationChannelsModel(manager: locationManager)
        let privateConversationModel = PrivateConversationModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            locationChannelsModel: locationChannelsModel
        )
        let verificationModel = VerificationModel(
            chatViewModel: viewModel,
            privateConversationModel: privateConversationModel
        )

        let myFP = viewModel.myNoiseFingerprint()
        let aliceNoiseKey = Data((0..<32).map { UInt8($0 + 0x10) })
        let aliceFullPeer = PeerID(hexData: aliceNoiseKey)
        let aliceShortPeer = aliceFullPeer.toShort()
        let aliceFP = aliceNoiseKey.sha256Fingerprint()

        let malloryNoiseKey = Data((0..<32).map { UInt8($0 + 0x40) })
        let malloryPeer = PeerID(hexData: malloryNoiseKey).toShort()
        let malloryFP = malloryNoiseKey.sha256Fingerprint()

        transport.peerNoiseStates[aliceShortPeer] = .established
        transport.peerNoiseStates[malloryPeer] = .established
        transport.noiseSessionPublicKeysByID[aliceShortPeer] = aliceNoiseKey
        transport.noiseSessionPublicKeysByID[malloryPeer] = malloryNoiseKey

        // VerificationModel reflects peer .uwbRanging capability for short, 64-hex, and ephemeral-mapped IDs.
        #expect(!verificationModel.peerSupportsUWB(for: aliceShortPeer))
        #expect(!verificationModel.peerSupportsUWB(for: aliceFullPeer))
        transport.peerCapabilitiesByID[aliceShortPeer] = [.uwbRanging]
        #expect(verificationModel.peerSupportsUWB(for: aliceShortPeer))
        #expect(verificationModel.peerSupportsUWB(for: aliceFullPeer))
        #expect(verificationModel.uwbPeerID(for: aliceFullPeer) == aliceShortPeer)
        #expect(!verificationModel.peerSupportsUWB(for: malloryPeer))

        let rotatedEphemeralPeer = PeerID(str: "0123456789fedcba")
        viewModel.cacheStablePeerID(aliceFullPeer, for: rotatedEphemeralPeer)
        transport.peerCapabilitiesByID[rotatedEphemeralPeer] = [.uwbRanging]
        #expect(verificationModel.uwbPeerID(for: aliceFullPeer) == rotatedEphemeralPeer)
        #expect(verificationModel.peerSupportsUWB(for: aliceFullPeer))
        transport.peerCapabilitiesByID[rotatedEphemeralPeer] = []
        #expect(!verificationModel.peerSupportsUWB(for: aliceFullPeer))
        viewModel.cacheStablePeerID(aliceFullPeer, for: aliceShortPeer)

        // Unknown group -> rejected.
        let groupID = Data(repeating: 0x61, count: 16)
        #expect(!viewModel.isAuthorizedCrewRangingPeer(aliceShortPeer, inGroupID: groupID))

        // Unsolicited zero-click group invite from untrusted peer -> rejected until trusted/participated/initiated.
        let aliceSigningKey = Data(repeating: 0x0A, count: 32)
        let unsolicitedGroup = BitchatGroup(
            groupID: groupID,
            name: "unsolicited",
            epoch: 1,
            members: [
                GroupMember(fingerprint: aliceFP, signingKey: aliceSigningKey, nickname: "alice"),
                GroupMember(fingerprint: myFP, signingKey: Data(repeating: 0x0B, count: 32), nickname: "me")
            ],
            creatorFingerprint: aliceFP
        )
        #expect(viewModel.groupStore.upsert(unsolicitedGroup, key: Data(repeating: 0x22, count: 32)))
        let initiatedToken = viewModel.groupStore.membershipToken(for: groupID)
        #expect(initiatedToken != nil)
        #expect(!viewModel.isAuthorizedCrewRangingPeer(aliceShortPeer, inGroupID: groupID))
        #expect(!viewModel.isAuthorizedCrewRangingPeer(malloryPeer, inGroupID: groupID))

        // Explicitly opening Crew Radar for that membership allows the member (still rejects non-member Mallory),
        // and survives a legitimate in-place epoch rotation of that same membership.
        #expect(viewModel.isAuthorizedCrewRangingPeer(aliceShortPeer, inGroupID: groupID, initiatedMembershipToken: initiatedToken))
        #expect(!viewModel.isAuthorizedCrewRangingPeer(malloryPeer, inGroupID: groupID, initiatedMembershipToken: initiatedToken))
        let inPlaceRotated = BitchatGroup(
            groupID: groupID,
            name: "unsolicited",
            epoch: 2,
            members: unsolicitedGroup.members,
            creatorFingerprint: aliceFP
        )
        #expect(viewModel.groupStore.upsert(inPlaceRotated, key: Data(repeating: 0x29, count: 32)))
        #expect(viewModel.groupStore.membershipToken(for: groupID) == initiatedToken)
        #expect(viewModel.isAuthorizedCrewRangingPeer(aliceShortPeer, inGroupID: groupID, initiatedMembershipToken: initiatedToken))

        // Participating in the group authorizes inbound Crew Radar from group members, never non-members.
        viewModel.groupStore.markLocallyParticipated(groupID: groupID)
        #expect(viewModel.isAuthorizedCrewRangingPeer(aliceShortPeer, inGroupID: groupID))
        #expect(!viewModel.isAuthorizedCrewRangingPeer(malloryPeer, inGroupID: groupID))

        // Blocking the member's fingerprint immediately revokes authorization.
        identityManager.setBlocked(aliceFP, isBlocked: true)
        #expect(!viewModel.isAuthorizedCrewRangingPeer(aliceShortPeer, inGroupID: groupID))
        identityManager.setBlocked(aliceFP, isBlocked: false)
        #expect(viewModel.isAuthorizedCrewRangingPeer(aliceShortPeer, inGroupID: groupID))

        // Removing the group revokes the membership token, so a former untrusted member
        // reusing the same groupID at a higher epoch (same or different creator) gets a
        // fresh token and cannot inherit pre-leave Crew Radar initiation consent.
        viewModel.groupStore.removeGroup(withID: groupID)
        #expect(viewModel.groupStore.membershipToken(for: groupID) == nil)
        #expect(!viewModel.isAuthorizedCrewRangingPeer(aliceShortPeer, inGroupID: groupID, initiatedMembershipToken: initiatedToken))

        let reinvitedSameCreator = BitchatGroup(
            groupID: groupID,
            name: "reinvited",
            epoch: 3,
            members: [
                GroupMember(fingerprint: aliceFP, signingKey: aliceSigningKey, nickname: "alice"),
                GroupMember(fingerprint: myFP, signingKey: Data(repeating: 0x0B, count: 32), nickname: "me")
            ],
            creatorFingerprint: aliceFP
        )
        #expect(viewModel.groupStore.upsert(reinvitedSameCreator, key: Data(repeating: 0x23, count: 32)))
        let reinvitedToken = viewModel.groupStore.membershipToken(for: groupID)
        #expect(reinvitedToken != nil)
        #expect(reinvitedToken != initiatedToken)
        #expect(!viewModel.isAuthorizedCrewRangingPeer(aliceShortPeer, inGroupID: groupID, initiatedMembershipToken: initiatedToken))

        // Explicitly re-initiating Crew Radar on the new membership works again.
        #expect(viewModel.isAuthorizedCrewRangingPeer(aliceShortPeer, inGroupID: groupID, initiatedMembershipToken: reinvitedToken))

        // A replacement group reusing the same ID with a different creator is also rejected.
        viewModel.groupStore.removeGroup(withID: groupID)
        let hijackedGroup = BitchatGroup(
            groupID: groupID,
            name: "hijacked",
            epoch: 4,
            members: [
                GroupMember(fingerprint: malloryFP, signingKey: Data(repeating: 0x0C, count: 32), nickname: "mallory"),
                GroupMember(fingerprint: myFP, signingKey: Data(repeating: 0x0B, count: 32), nickname: "me")
            ],
            creatorFingerprint: malloryFP
        )
        #expect(viewModel.groupStore.upsert(hijackedGroup, key: Data(repeating: 0x24, count: 32)))
        #expect(!viewModel.isAuthorizedCrewRangingPeer(malloryPeer, inGroupID: groupID, initiatedMembershipToken: reinvitedToken))

        // A group actually created locally via GroupStore.createGroup records local
        // participation and authorizes its members, never non-members.
        let meMember = GroupMember(fingerprint: myFP, signingKey: Data(repeating: 0x0B, count: 32), nickname: "me")
        let aliceMember = GroupMember(fingerprint: aliceFP, signingKey: Data(repeating: 0x0A, count: 32), nickname: "alice")
        let malloryMember = GroupMember(fingerprint: malloryFP, signingKey: Data(repeating: 0x0C, count: 32), nickname: "mallory")
        let created = viewModel.groupStore.createGroup(named: "my-crew", creator: meMember)
        #expect(created != nil)
        let ownedGroupID = created!.groupID
        let rotated = viewModel.groupStore.rotateKey(groupID: ownedGroupID, members: [meMember, aliceMember])
        #expect(rotated != nil)
        #expect(viewModel.isAuthorizedCrewRangingPeer(aliceShortPeer, inGroupID: ownedGroupID))
        #expect(!viewModel.isAuthorizedCrewRangingPeer(malloryPeer, inGroupID: ownedGroupID))

        // Live Noise-session key is required: no fallback to announce-registry fingerprints
        // when the Noise session is not established or its static key is unavailable.
        transport.peerFingerprints[malloryPeer] = aliceFP
        #expect(!viewModel.isAuthorizedCrewRangingPeer(malloryPeer, inGroupID: ownedGroupID))
        transport.peerFingerprints.removeValue(forKey: malloryPeer)

        transport.peerFingerprints[aliceShortPeer] = aliceFP
        transport.peerNoiseStates[aliceShortPeer] = .handshaking
        #expect(!viewModel.isAuthorizedCrewRangingPeer(aliceShortPeer, inGroupID: ownedGroupID))
        transport.peerNoiseStates[aliceShortPeer] = .established
        transport.noiseSessionPublicKeysByID.removeValue(forKey: aliceShortPeer)
        #expect(!viewModel.isAuthorizedCrewRangingPeer(aliceShortPeer, inGroupID: ownedGroupID))
        transport.noiseSessionPublicKeysByID[aliceShortPeer] = aliceNoiseKey
        #expect(viewModel.isAuthorizedCrewRangingPeer(aliceShortPeer, inGroupID: ownedGroupID))
        transport.peerFingerprints.removeValue(forKey: aliceShortPeer)

        // Spoofed co-admin invite from stranger claiming OUR fingerprint as creatorFingerprint
        // must NOT authorize the stranger when the group was never locally created/participated.
        let spoofedSelfCreatorGroupID = Data(repeating: 0x64, count: 16)
        let spoofedSelfCreatorGroup = BitchatGroup(
            groupID: spoofedSelfCreatorGroupID,
            name: "spoofed-self",
            epoch: 1,
            members: [meMember, malloryMember],
            creatorFingerprint: myFP,
            adminFingerprints: [myFP, malloryFP]
        )
        #expect(viewModel.groupStore.upsert(spoofedSelfCreatorGroup, key: Data(repeating: 0x55, count: 32)))
        #expect(!viewModel.isAuthorizedCrewRangingPeer(malloryPeer, inGroupID: spoofedSelfCreatorGroupID))

        // Verified live sender on a non-participated group is authorized, and unverifying
        // revokes authorization; a stranger spoofing a verified peer as creatorFingerprint
        // in a co-admin invite is still rejected.
        let verifiedSenderGroupID = Data(repeating: 0x63, count: 16)
        let verifiedSenderGroup = BitchatGroup(
            groupID: verifiedSenderGroupID,
            name: "friends",
            epoch: 1,
            members: [aliceMember, meMember, malloryMember],
            creatorFingerprint: aliceFP,
            adminFingerprints: [aliceFP, malloryFP]
        )
        #expect(viewModel.groupStore.upsert(verifiedSenderGroup, key: Data(repeating: 0x44, count: 32)))
        #expect(!viewModel.isAuthorizedCrewRangingPeer(aliceShortPeer, inGroupID: verifiedSenderGroupID))
        #expect(!viewModel.isAuthorizedCrewRangingPeer(malloryPeer, inGroupID: verifiedSenderGroupID))
        transport.peerFingerprints[aliceShortPeer] = aliceFP
        viewModel.verifyFingerprint(for: aliceShortPeer)
        #expect(viewModel.isAuthorizedCrewRangingPeer(aliceShortPeer, inGroupID: verifiedSenderGroupID))
        #expect(!viewModel.isAuthorizedCrewRangingPeer(malloryPeer, inGroupID: verifiedSenderGroupID))
        viewModel.unverifyFingerprint(for: aliceShortPeer)
        #expect(!viewModel.isAuthorizedCrewRangingPeer(aliceShortPeer, inGroupID: verifiedSenderGroupID))
    }

    @Test func verificationModelInvalidatesOnCapabilityOnlyAnnounceForConnectedPeer() async {
        let keychain = MockKeychain()
        let keychainHelper = MockKeychainHelper()
        let idBridge = NostrIdentityBridge(keychain: keychainHelper)
        let identityManager = MockIdentityManager(keychain)
        let locationDefaults = makeIsolatedDefaults()
        let locationManager = LocationChannelManager(storage: locationDefaults)
        let defaults = makeIsolatedDefaults()
        let transport = MockTransport()

        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: identityManager,
            transport: transport,
            locationManager: locationManager,
            userDefaults: defaults,
            panicMediaWipe: {}
        )
        let locationChannelsModel = LocationChannelsModel(manager: locationManager)
        var privateConversationModel: PrivateConversationModel? = PrivateConversationModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            locationChannelsModel: locationChannelsModel
        )
        let verificationModel = VerificationModel(
            chatViewModel: viewModel,
            privateConversationModel: privateConversationModel!
        )

        let peerNoiseKey = Data((0..<32).map { UInt8($0 + 0x20) })
        let peerID = PeerID(hexData: peerNoiseKey).toShort()
        transport.connectedPeers.insert(peerID)
        transport.peerNicknames[peerID] = "alice"
        transport.peerFingerprints[peerID] = peerNoiseKey.sha256Fingerprint()
        viewModel.didReceiveTransportEvent(.peerListUpdated([peerID]))
        #expect(!verificationModel.peerSupportsUWB(for: peerID))

        // Release PrivateConversationModel so this test pins VerificationModel's own
        // capability-change subscription without incidental selection updates.
        privateConversationModel = nil
        try? await Task.sleep(nanoseconds: 100_000_000)

        var capabilitySignalCount = 0
        let capabilityCancellable = viewModel.peerCapabilitiesDidChange.sink {
            capabilitySignalCount += 1
        }
        defer { capabilityCancellable.cancel() }

        let enableChanges = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = verificationModel.peerSupportsUWB(for: peerID)
        } onChange: {
            enableChanges.withLock { $0 += 1 }
        }

        // Peer enables UWB while staying connected (no nickname, roster, or encryption change).
        transport.peerCapabilitiesByID[peerID] = [.uwbRanging]
        viewModel.didReceiveTransportEvent(.peerListUpdated([peerID]))
        #expect(capabilitySignalCount == 1)
        let enableDeadline = Date().addingTimeInterval(2.0)
        while enableChanges.withLock({ $0 }) == 0 && Date() < enableDeadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(enableChanges.withLock { $0 } >= 1)
        #expect(verificationModel.peerSupportsUWB(for: peerID))

        // Unchanged keepalive announce must not emit another capability-change signal.
        // Assert directly on this isolated ViewModel's publisher (VerificationModel also
        // observes process-global `peerStatusUpdated` notifications from parallel tests).
        viewModel.didReceiveTransportEvent(.peerListUpdated([peerID]))
        #expect(capabilitySignalCount == 1)

        // Peer disabling UWB while still connected emits again and invalidates the model.
        let disableChanges = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = verificationModel.peerSupportsUWB(for: peerID)
        } onChange: {
            disableChanges.withLock { $0 += 1 }
        }
        transport.peerCapabilitiesByID[peerID] = []
        viewModel.didReceiveTransportEvent(.peerListUpdated([peerID]))
        #expect(capabilitySignalCount == 2)
        let disableDeadline = Date().addingTimeInterval(2.0)
        while disableChanges.withLock({ $0 }) == 0 && Date() < disableDeadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(disableChanges.withLock { $0 } >= 1)
        #expect(!verificationModel.peerSupportsUWB(for: peerID))
    }

    @Test func chatViewModelSeedsPreExistingPeerCapabilitiesSoFirstDowngradeInvalidatesVerificationModel() {
        let keychain = MockKeychain()
        let keychainHelper = MockKeychainHelper()
        let idBridge = NostrIdentityBridge(keychain: keychainHelper)
        let identityManager = MockIdentityManager(keychain)
        let locationDefaults = makeIsolatedDefaults()
        let locationManager = LocationChannelManager(storage: locationDefaults)
        let defaults = makeIsolatedDefaults()
        let transport = MockTransport()

        let peerNoiseKey = Data((0..<32).map { UInt8($0 + 0x30) })
        let peerID = PeerID(hexData: peerNoiseKey).toShort()
        transport.connectedPeers.insert(peerID)
        transport.peerNicknames[peerID] = "bob"
        transport.peerFingerprints[peerID] = peerNoiseKey.sha256Fingerprint()
        transport.peerCapabilitiesByID[peerID] = [.uwbRanging]
        transport.updatePeerSnapshots([
            TransportPeerSnapshot(
                peerID: peerID,
                nickname: "bob",
                isConnected: true,
                noisePublicKey: peerNoiseKey,
                lastSeen: Date(),
                isVerified: true
            )
        ])

        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: identityManager,
            transport: transport,
            locationManager: locationManager,
            userDefaults: defaults,
            panicMediaWipe: {}
        )

        var capabilitySignalCount = 0
        let cancellable = viewModel.peerCapabilitiesDidChange.sink {
            capabilitySignalCount += 1
        }
        defer { cancellable.cancel() }

        // Peer already advertised UWB at init time; first announce dropping UWB must still emit.
        transport.peerCapabilitiesByID[peerID] = []
        viewModel.didReceiveTransportEvent(.peerListUpdated([peerID]))
        #expect(capabilitySignalCount == 1)
    }

    @Test func groupStoreMintsMembershipTokensAcrossDiskReloadAndRevokesOnRemove() throws {
        let keychain = MockKeychain()
        let defaults = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaults)
        let storageDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("group-store-uwb-token-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storageDir) }
        let fileURL = storageDir.appendingPathComponent("groups.bin")

        let creator = GroupMember(
            fingerprint: String(repeating: "a", count: 64),
            signingKey: Data(repeating: 0x01, count: 32),
            nickname: "me"
        )
        let store1 = GroupStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            defaults: defaults,
            loadSynchronously: true
        )
        let created = try #require(store1.createGroup(named: "persisted-crew", creator: creator))
        let token1 = try #require(store1.membershipToken(for: created.groupID))
        AppSupportFileStore.drainPendingWrites()

        let store2 = GroupStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            defaults: defaults,
            loadSynchronously: true
        )
        let token2 = try #require(store2.membershipToken(for: created.groupID))
        #expect(token2 != token1)

        store2.removeGroup(withID: created.groupID)
        #expect(store2.membershipToken(for: created.groupID) == nil)
    }
}
