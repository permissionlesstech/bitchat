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
    private(set) var activeRunningPeers: Set<PeerID> = []
    private(set) var invalidateAllCount = 0

    private weak var coupledPeerBackend: MockUWBBackend?
    private var localIdentityForCoupledPeer: PeerID?

    private var updateHandlers: [PeerID: @MainActor @Sendable (Float?, UWBDirectionVector?) -> Void] = [:]
    private var invalidationHandlers: [PeerID: @MainActor @Sendable (String) -> Void] = [:]

    /// Simulates real iOS `NISession` two-way UWB physics where neither phone
    /// receives ranging updates once either peer invalidates its `NISession`.
    func coupleRanging(with other: MockUWBBackend, localPeerID: PeerID, remotePeerID: PeerID) {
        self.coupledPeerBackend = other
        self.localIdentityForCoupledPeer = localPeerID
        other.coupledPeerBackend = self
        other.localIdentityForCoupledPeer = remotePeerID
    }

    func createSession(
        for peerID: PeerID,
        onUpdate: @escaping @MainActor @Sendable (Float?, UWBDirectionVector?) -> Void,
        onInvalidated: @escaping @MainActor @Sendable (String) -> Void
    ) -> Data? {
        guard isHardwareSupported else { return nil }
        activeRunningPeers.remove(peerID)
        createdPeers.append(peerID)
        updateHandlers[peerID] = onUpdate
        invalidationHandlers[peerID] = onInvalidated
        return tokenToReturn
    }

    @discardableResult
    func runSession(for peerID: PeerID, remoteTokenData: Data) -> Bool {
        ranPeers.append((peerID, remoteTokenData))
        if runSessionSucceeds {
            activeRunningPeers.insert(peerID)
        }
        return runSessionSucceeds
    }

    func invalidateSession(for peerID: PeerID) {
        invalidatedPeers.append(peerID)
        activeRunningPeers.remove(peerID)
        updateHandlers.removeValue(forKey: peerID)
        invalidationHandlers.removeValue(forKey: peerID)
    }

    func invalidateAll() {
        invalidateAllCount += 1
        activeRunningPeers.removeAll()
        updateHandlers.removeAll()
        invalidationHandlers.removeAll()
    }

    func emitSample(for peerID: PeerID, distance: Float?, direction: UWBDirectionVector? = nil) {
        if let coupled = coupledPeerBackend, let myPeerID = localIdentityForCoupledPeer {
            guard activeRunningPeers.contains(peerID),
                  coupled.activeRunningPeers.contains(myPeerID) else {
                return
            }
        }
        updateHandlers[peerID]?(distance, direction)
    }
}

/// Deterministic continuation gate for pausing `LoopbackWiFiBulkBackend.startSenderListener`
/// on specific transfer IDs until a test finishes asserting or mutating state mid-startup.
private final class ListenerStartGate: @unchecked Sendable {
    private let lock = NSLock()
    private var pausedTransferIDs: Set<String>
    private var enteredTransferIDs: Set<String> = []
    private var continuations: [String: CheckedContinuation<Void, Never>] = [:]

    init(pausing transferIDs: Set<String>) {
        self.pausedTransferIDs = transferIDs
    }

    func waitIfPaused(transferID: String) async {
        let shouldPause = lock.withLock { pausedTransferIDs.contains(transferID) }
        guard shouldPause else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadyReleased = lock.withLock { () -> Bool in
                enteredTransferIDs.insert(transferID)
                guard pausedTransferIDs.contains(transferID) else {
                    return true
                }
                continuations[transferID] = continuation
                return false
            }
            if alreadyReleased {
                continuation.resume()
            }
        }
    }

    func hasEntered(_ transferID: String) -> Bool {
        lock.withLock { enteredTransferIDs.contains(transferID) }
    }

    func release(_ transferID: String) {
        let cont = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            pausedTransferIDs.remove(transferID)
            return continuations.removeValue(forKey: transferID)
        }
        cont?.resume()
    }

    func releaseAll() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            pausedTransferIDs.removeAll()
            let all = Array(continuations.values)
            continuations.removeAll()
            return all
        }
        pending.forEach { $0.resume() }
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
    /// Optional deterministic async gate invoked inside `startSenderListener`
    /// before returning, allowing tests to exercise cancellation/blocking/teardown
    /// while listener startup is suspended in flight without wall-clock races.
    var beforeListenerStartReturn: (@Sendable (_ transferID: String) async -> Void)?
    /// When true, `receiveFromPeer` throws before connecting (e.g. Local Network TCC denied).
    var failReceiveImmediately = false
    /// When true, `receiveFromPeer` suspends before connecting (e.g. awaiting TCC prompt / mDNS).
    var stallBeforeConnectForever = false
    /// When true, `receiveFromPeer` suspends until cancelled to simulate a
    /// peer that opens TCP and stops sending without closing the socket.
    var stallReceiveForever = false
    /// Optional async hook invoked right before `receiveFromPeer` returns a
    /// completed stream, allowing tests to flip block state mid-flight.
    var beforeReceiveReturn: (@Sendable (_ transferID: String) async -> Void)?

    func startSenderListener(
        transferID: String,
        serviceToken: String,
        expectedReceiverAuth: Data,
        sealedStream: Data,
        onProgress: @escaping @Sendable (Double) -> Void,
        onTransferCompleted: @escaping @Sendable (Result<Void, Error>) -> Void
    ) async throws -> UInt16 {
        let startHook = lock.withLock { () -> (@Sendable (_ transferID: String) async -> Void)? in
            startedListenerTransferIDs.append(transferID)
            return beforeListenerStartReturn
        }
        if let startHook {
            await startHook(transferID)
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
        onConnected: @escaping @Sendable () -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Data {
        if failReceiveImmediately {
            throw WiFiBulkLinkError.connectionFailed
        }
        if stallBeforeConnectForever {
            while !Task.isCancelled {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            throw WiFiBulkLinkError.cancelled
        }
        if stallReceiveForever {
            onConnected()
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
        onConnected()
        guard stream.count <= maxEncryptedBytes else {
            completion?(.failure(WiFiBulkLinkError.payloadTooLarge))
            throw WiFiBulkLinkError.payloadTooLarge
        }
        let hook = lock.withLock { beforeReceiveReturn }
        if let hook {
            await hook(transferID)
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
    var cancelledPendingPayloads: [PeerID] = []
    var deliveredFiles: [(BitchatFilePacket, PeerID, String)] = []
    var injectedPackets: [BitchatPacket] = []
    var onOutboundMeshPacketForBridge: (
        @MainActor @Sendable (
            BitchatPacket,
            Bool,
            (@MainActor @Sendable () -> Bool)?,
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

    func cancelPendingTriBandPayloads(for peerID: PeerID) {
        cancelledPendingPayloads.append(peerID)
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

/// The peer's answer to the Point-to-Verify commitment carried by `commitData`.
private func proximityVerifyAnswer(toCommit commitData: Data, discoveryTokenData: Data, nonce: Data) -> Data {
    guard case let .commit(commitment)? = UWBHandshakePayload.decode(commitData)?.proximityVerifyStep,
          let answer = UWBHandshakePayload(
              proximityVerify: .answer(nonce: nonce, inReplyToCommitment: commitment),
              discoveryTokenData: discoveryTokenData,
              timestampMs: 1_765_000_000_000
          ) else {
        Issue.record("Expected a Point-to-Verify commitment to answer")
        return Data()
    }
    return answer.encode()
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

    @Test func meshtasticBluetoothUUIDsMatchClientAPI() {
        // The mock radio skips GATT discovery. Keep these expectations independent of the bridge.
        // https://meshtastic.org/docs/development/device/client-api/#bluetooth-meshbluetoothservice
        #expect(LoRaHardwareUUIDs.meshtasticService.uppercased() == "6BA1B218-15A8-461F-9FA8-5DCAE273EAFD")
        #expect(LoRaHardwareUUIDs.meshtasticToRadio.uppercased() == "F75C76D2-129E-4DAD-A1DD-7866124401E7")
        #expect(LoRaHardwareUUIDs.meshtasticFromRadio.uppercased() == "2C55E69E-4993-11ED-B878-0242AC120002")
        #expect(LoRaHardwareUUIDs.meshtasticFromNum.uppercased() == "ED9DA18C-A800-4F66-A670-AA7547E34453")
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

        // Peer answers our commitment with its UWB discovery token + fresh 16-byte nonce over Noise
        let peerNonce = Data(repeating: 0x55, count: 16)
        let reply = proximityVerifyAnswer(
            toCommit: sentHandshakes[0],
            discoveryTokenData: Data("remote-peer-token".utf8),
            nonce: peerNonce
        )
        service.handleInboundHandshakePayload(reply, from: peer)
        #expect(backend.ranPeers.count == 1)
        // The answer is followed by one message only: the reveal of our nonce
        #expect(sentHandshakes.count == 2)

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
        alice.isPeerAuthorizedForCrewRanging = { _, _ in true }
        bob.localFingerprintProvider = { bobFP }
        bob.peerFingerprintProvider = { _ in aliceFP }
        bob.hasEstablishedNoiseSession = { _ in true }
        bob.isPeerAuthorizedForCrewRanging = { _, _ in true }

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
        // Alice MUST call runSession on her replacement NISession and then reveal her nonce!
        #expect(aToBCount == 3)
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
        let observation = ObservationToken.observe({ store.uwbSamplesByFingerprint }) { snapshot in
            publishedSnapshots.append(snapshot)
        }
        defer { observation.cancel() }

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
        #expect(await TestHelpers.waitUntil {
            stateLock.withLock { $0.continuation != nil }
        })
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

        #expect(await TestHelpers.waitUntil {
            store.uwbSamplesByFingerprint.isEmpty && publishedSnapshots.last?.isEmpty == true
        })
        #expect(store.uwbSamplesByFingerprint.isEmpty)
        #expect(store.activeUWBSample(forFingerprint: memberFP) == nil)
        #expect(store.nextOverallExpiryDate() == nil)
        #expect(store.nextExpiryDate(for: groupID, memberFingerprints: [memberFP]) == nil)
        #expect(publishedSnapshots.last?.isEmpty == true)
    }

    @Test func disabledResponderDeclinesImmediatelyAndStealthResponderTimesOutCleanly() async throws {
        let aliceID = PeerID(str: "aaaaaaaaaaaaaaaa")
        let bobID = PeerID(str: "bbbbbbbbbbbbbbbb")
        let aliceFP = String(repeating: "a", count: 64)
        let bobFP = String(repeating: "b", count: 64)

        // Case 1: Responder in Everyday Mode has UWB disabled (default) -> sends immediate `.stop`
        // so initiator transitions out of `.awaitingToken` without waiting for timeout.
        let defaultsA1 = makeIsolatedDefaults()
        let defaultsB1 = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaultsA1)
        PrivacyModeSettings.setMode(.everyday, in: defaultsB1)

        let alice1 = UWBRangingService(
            backend: MockUWBBackend(),
            userDefaults: defaultsA1,
            tokenExchangeTimeoutSeconds: 10.0
        )
        let bob1 = UWBRangingService(
            backend: MockUWBBackend(),
            userDefaults: defaultsB1,
            tokenExchangeTimeoutSeconds: 10.0
        )
        alice1.setEnabled(true)
        bob1.setEnabled(false)

        alice1.localFingerprintProvider = { aliceFP }
        alice1.peerFingerprintProvider = { _ in bobFP }
        alice1.hasEstablishedNoiseSession = { _ in true }

        alice1.sendHandshakePayload = { payload, _ in
            bob1.handleInboundHandshakePayload(payload, from: aliceID)
        }
        bob1.sendHandshakePayload = { payload, _ in
            alice1.handleInboundHandshakePayload(payload, from: bobID)
        }

        #expect(alice1.startProximityVerification(with: bobID))
        if case .failed = alice1.verificationState {
            #expect(alice1.activeSessionPeers.isEmpty)
        } else {
            Issue.record("Expected immediate .failed when Everyday responder has UWB disabled, got \(alice1.verificationState)")
        }

        // Case 2: Responder in Stealth Mode stays silent -> initiator's bounded token-exchange
        // timeout clears `.awaitingToken` and stops the local NISession.
        let defaultsA2 = makeIsolatedDefaults()
        let defaultsB2 = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaultsA2)
        PrivacyModeSettings.setMode(.stealth, in: defaultsB2)

        let backendA2 = MockUWBBackend()
        let alice2 = UWBRangingService(
            backend: backendA2,
            userDefaults: defaultsA2,
            tokenExchangeTimeoutSeconds: 0.05
        )
        let bob2 = UWBRangingService(
            backend: MockUWBBackend(),
            userDefaults: defaultsB2,
            tokenExchangeTimeoutSeconds: 0.05
        )
        alice2.setEnabled(true)

        alice2.localFingerprintProvider = { aliceFP }
        alice2.peerFingerprintProvider = { _ in bobFP }
        alice2.hasEstablishedNoiseSession = { _ in true }

        var bobSentPayloads = 0
        alice2.sendHandshakePayload = { payload, _ in
            bob2.handleInboundHandshakePayload(payload, from: aliceID)
        }
        bob2.sendHandshakePayload = { _, _ in
            bobSentPayloads += 1
        }

        #expect(alice2.startProximityVerification(with: bobID))
        #expect(bobSentPayloads == 0)
        #expect(alice2.verificationState == .awaitingToken(peerID: bobID))

        _ = await TestHelpers.waitUntil {
            if case .failed = alice2.verificationState { return true }
            return false
        }
        if case .failed = alice2.verificationState {
            #expect(alice2.activeSessionPeers.isEmpty)
            #expect(backendA2.invalidatedPeers.contains(bobID))
        } else {
            Issue.record("Expected .awaitingToken timeout failure, got \(alice2.verificationState)")
        }
    }

    @Test func delayedReplyAfterTokenTimeoutDoesNotReopenOrLoopHandshakes() async throws {
        let defaultsA = makeIsolatedDefaults()
        let defaultsB = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaultsA)
        PrivacyModeSettings.setMode(.everyday, in: defaultsB)

        let aliceID = PeerID(str: "aaaaaaaaaaaaaaaa")
        let bobID = PeerID(str: "bbbbbbbbbbbbbbbb")
        let aliceFP = String(repeating: "a", count: 64)
        let bobFP = String(repeating: "b", count: 64)

        let backendA = MockUWBBackend()
        let backendB = MockUWBBackend()
        backendA.tokenToReturn = Data("alice-timeout-token".utf8)
        backendB.tokenToReturn = Data("bob-delayed-token".utf8)

        let alice = UWBRangingService(
            backend: backendA,
            userDefaults: defaultsA,
            tokenExchangeTimeoutSeconds: 0.04
        )
        // Bob waits for Alice's reveal with the same kind of timeout. Only
        // Alice's is under test here, so his must not run out first.
        let bob = UWBRangingService(
            backend: backendB,
            userDefaults: defaultsB,
            tokenExchangeTimeoutSeconds: 3_600
        )
        alice.setEnabled(true)
        bob.setEnabled(true)

        alice.localFingerprintProvider = { aliceFP }
        alice.peerFingerprintProvider = { _ in bobFP }
        alice.hasEstablishedNoiseSession = { _ in true }
        alice.isPeerAuthorizedForProximityVerify = { _ in true }
        bob.localFingerprintProvider = { bobFP }
        bob.peerFingerprintProvider = { _ in aliceFP }
        bob.hasEstablishedNoiseSession = { _ in true }
        bob.isPeerAuthorizedForProximityVerify = { _ in true }

        enum DirectedPacket {
            case toBob(Data)
            case toAlice(Data)
        }
        var queue: [DirectedPacket] = []
        alice.sendHandshakePayload = { payload, _ in queue.append(.toBob(payload)) }
        bob.sendHandshakePayload = { payload, _ in queue.append(.toAlice(payload)) }

        // 1. Alice initiates; Bob receives the request immediately, starts his responder
        //    session, and queues his reciprocal reply — which is delayed on BLE past Alice's timeout.
        #expect(alice.startProximityVerification(with: bobID))
        #expect(queue.count == 1)
        if case let .toBob(initialRequest) = queue.removeFirst() {
            bob.handleInboundHandshakePayload(initialRequest, from: aliceID)
        }
        #expect(queue.count == 1) // Bob's reply is now sitting in flight

        // 2. Wait for Alice's token-exchange timeout to fire before Bob's reply arrives.
        _ = await TestHelpers.waitUntil {
            if case .failed = alice.verificationState { return true }
            return false
        }
        guard case .failed = alice.verificationState else {
            Issue.record("Expected Alice to time out into .failed, got \(alice.verificationState)")
            return
        }

        // Put Bob's delayed in-flight reply AHEAD of Alice's timeout `.stop` to exercise
        // the crossing-messages race where the stale reply lands on Alice first.
        if queue.count == 2 {
            queue.swapAt(0, 1)
        }

        var deliveries = 0
        while !queue.isEmpty && deliveries < 20 {
            deliveries += 1
            switch queue.removeFirst() {
            case .toAlice(let data):
                alice.handleInboundHandshakePayload(data, from: bobID)
            case .toBob(let data):
                bob.handleInboundHandshakePayload(data, from: aliceID)
            }
        }

        #expect(queue.isEmpty)
        #expect(deliveries <= 4)
        if case .failed = alice.verificationState {
            #expect(alice.activeSessionPeers.isEmpty)
        } else {
            Issue.record("Delayed reply must not reopen Alice out of .failed, got \(alice.verificationState)")
        }
        #expect(bob.activeSessionPeers.isEmpty)
        #expect(bob.verificationState == .idle)

        // 3. Bidirectional FIFO race: Alice times out and her timeout `.stop` reaches Bob
        //    before Bob's stale reply reaches Alice. Bob then starts a brand-new attempt
        //    (`bToA = [staleReply, freshReq]`). Alice MUST drop `staleReply` without sending
        //    a second uncorrelated `.stop` that would kill Bob's fresh attempt!
        var aToB: [Data] = []
        var bToA: [Data] = []
        var now = Date(timeIntervalSince1970: 1_766_000_000)
        let aliceFIFO = UWBRangingService(
            backend: backendA,
            now: { now },
            userDefaults: defaultsA,
            tokenExchangeTimeoutSeconds: 0.04
        )
        let bobFIFO = UWBRangingService(
            backend: backendB,
            now: { now },
            userDefaults: defaultsB,
            tokenExchangeTimeoutSeconds: 3_600
        )
        aliceFIFO.setEnabled(true)
        bobFIFO.setEnabled(true)
        aliceFIFO.localFingerprintProvider = { aliceFP }
        aliceFIFO.peerFingerprintProvider = { _ in bobFP }
        aliceFIFO.hasEstablishedNoiseSession = { _ in true }
        aliceFIFO.isPeerAuthorizedForProximityVerify = { _ in true }
        bobFIFO.localFingerprintProvider = { bobFP }
        bobFIFO.peerFingerprintProvider = { _ in aliceFP }
        bobFIFO.hasEstablishedNoiseSession = { _ in true }
        bobFIFO.isPeerAuthorizedForProximityVerify = { _ in true }
        aliceFIFO.sendHandshakePayload = { payload, _ in aToB.append(payload) }
        bobFIFO.sendHandshakePayload = { payload, _ in bToA.append(payload) }

        #expect(aliceFIFO.startProximityVerification(with: bobID))
        bobFIFO.handleInboundHandshakePayload(aToB.removeFirst(), from: aliceID)
        #expect(bToA.count == 1) // Bob's stale reply queued in FIFO channel

        #expect(await TestHelpers.waitUntil {
            if case .failed = aliceFIFO.verificationState { return true }
            return false
        })
        #expect(aToB.count == 1) // Alice's timeout `.stop`
        bobFIFO.handleInboundHandshakePayload(aToB.removeFirst(), from: aliceID)
        #expect(bobFIFO.activeSessionPeers.isEmpty)

        // Bob now initiates a fresh attempt while `staleReply` is still ahead of `freshReq` in `bToA`.
        backendB.tokenToReturn = Data("bob-fresh-token".utf8)
        backendA.tokenToReturn = Data("alice-fresh-token".utf8)
        #expect(bobFIFO.startProximityVerification(with: aliceID))
        #expect(bToA.count == 2)

        // Bob's commitment, Alice's answer, Bob's reveal.
        while !bToA.isEmpty || !aToB.isEmpty {
            while !bToA.isEmpty {
                aliceFIFO.handleInboundHandshakePayload(bToA.removeFirst(), from: bobID)
            }
            while !aToB.isEmpty {
                bobFIFO.handleInboundHandshakePayload(aToB.removeFirst(), from: aliceID)
            }
        }

        for _ in 0..<3 {
            backendA.emitSample(for: bobID, distance: 0.18)
            backendB.emitSample(for: aliceID, distance: 0.18)
            now = now.addingTimeInterval(0.3)
        }
        guard case let .readyToConfirm(_, _, _, sasA) = aliceFIFO.verificationState,
              case let .readyToConfirm(_, _, _, sasB) = bobFIFO.verificationState else {
            Issue.record("Expected both FIFO peers readyToConfirm, got A=\(aliceFIFO.verificationState) B=\(bobFIFO.verificationState)")
            return
        }
        #expect(sasA == sasB)
    }

    @Test func fasterPhoneConfirmingSASDoesNotAbortSlowerPhoneBeforeThirdSample() async throws {
        let defaultsA = makeIsolatedDefaults()
        let defaultsB = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaultsA)
        PrivacyModeSettings.setMode(.everyday, in: defaultsB)

        let aliceID = PeerID(str: "aaaaaaaaaaaaaaaa")
        let bobID = PeerID(str: "bbbbbbbbbbbbbbbb")
        let aliceFP = String(repeating: "a", count: 64)
        let bobFP = String(repeating: "b", count: 64)

        var currentTime = Date(timeIntervalSince1970: 1_765_500_000)
        let backendA = MockUWBBackend()
        let backendB = MockUWBBackend()
        backendA.tokenToReturn = Data("alice-token".utf8)
        backendB.tokenToReturn = Data("bob-token".utf8)
        // Enforce real iOS NISession two-way ranging coupling: neither phone can
        // receive a new UWB distance reading if the other phone invalidated its NISession.
        backendA.coupleRanging(with: backendB, localPeerID: aliceID, remotePeerID: bobID)

        let alice = UWBRangingService(
            backend: backendA,
            now: { currentTime },
            userDefaults: defaultsA,
            postConfirmSessionGraceSeconds: 0.08
        )
        let bob = UWBRangingService(
            backend: backendB,
            now: { currentTime },
            userDefaults: defaultsB,
            postConfirmSessionGraceSeconds: 0.08
        )
        alice.setEnabled(true)
        bob.setEnabled(true)

        alice.localFingerprintProvider = { aliceFP }
        alice.peerFingerprintProvider = { _ in bobFP }
        alice.hasEstablishedNoiseSession = { _ in true }
        alice.isPeerAuthorizedForProximityVerify = { _ in true }
        bob.localFingerprintProvider = { bobFP }
        bob.peerFingerprintProvider = { _ in aliceFP }
        bob.hasEstablishedNoiseSession = { _ in true }
        bob.isPeerAuthorizedForProximityVerify = { _ in true }

        alice.sendHandshakePayload = { payload, _ in
            bob.handleInboundHandshakePayload(payload, from: aliceID)
        }
        bob.sendHandshakePayload = { payload, _ in
            alice.handleInboundHandshakePayload(payload, from: bobID)
        }

        #expect(alice.startProximityVerification(with: bobID))

        // Responder opened Verify Identity from #mesh (`selectedPeerID == nil`) ->
        // VerificationSheetView MUST still surface the active incoming UWB session!
        #expect(VerificationSheetView.resolvedUWBVerificationPeerID(
            selectedPeerID: nil,
            verificationState: bob.verificationState,
            isHardwareActive: bob.shouldAdvertiseCapability,
            isPeerVerified: { _ in false }
        ) == aliceID)

        // Alice receives 3 sub-35cm readings while Bob only has 2 so far.
        for i in 0..<3 {
            backendA.emitSample(for: bobID, distance: 0.18)
            if i < 2 {
                backendB.emitSample(for: aliceID, distance: 0.19)
            }
            currentTime = currentTime.addingTimeInterval(0.3)
        }

        guard case let .readyToConfirm(_, _, _, sasAlice) = alice.verificationState else {
            Issue.record("Expected Alice readyToConfirm, got \(alice.verificationState)")
            return
        }
        if case let .ranging(_, _, bobCount, _) = bob.verificationState {
            #expect(bobCount == 2)
        } else {
            Issue.record("Expected Bob still ranging at 2/3 samples, got \(bob.verificationState)")
        }

        // Alice confirms first -> MUST keep Alice's underlying NISession alive during
        // the post-confirm grace window so Bob's U1/U2 chip can complete its 3rd sample!
        let aliceConfirmed = alice.consumeConfirmedProximityVerification(confirmedSASCode: sasAlice)
        #expect(aliceConfirmed?.fingerprint == bobFP)
        #expect(alice.verificationState == .idle)
        #expect(backendA.activeRunningPeers.contains(bobID))
        if case let .ranging(_, _, bobCountAfterAliceConfirm, _) = bob.verificationState {
            #expect(bobCountAfterAliceConfirm == 2)
        } else {
            Issue.record("Alice confirming reset Bob prematurely: \(bob.verificationState)")
        }

        // Because Alice's NISession is still alive on the coupled backend, Bob receives
        // his 3rd close sample and converges on the identical SAS!
        backendB.emitSample(for: aliceID, distance: 0.17)
        guard case let .readyToConfirm(_, _, _, sasBob) = bob.verificationState else {
            Issue.record("Expected Bob readyToConfirm after 3rd sample, got \(bob.verificationState)")
            return
        }
        #expect(sasBob == sasAlice)
        #expect(VerificationSheetView.resolvedUWBVerificationPeerID(
            selectedPeerID: nil,
            verificationState: bob.verificationState,
            isHardwareActive: bob.shouldAdvertiseCapability,
            isPeerVerified: { _ in false }
        ) == aliceID)

        // Even after Alice's bounded grace timer fires and cleans up both NISessions,
        // Bob's `.readyToConfirm` confirmation card stays intact until Bob taps confirm!
        #expect(await TestHelpers.waitUntil {
            backendA.activeRunningPeers.isEmpty && backendB.activeRunningPeers.isEmpty
        })
        #expect(backendA.activeRunningPeers.isEmpty)
        #expect(backendB.activeRunningPeers.isEmpty)
        let bobConfirmed = bob.consumeConfirmedProximityVerification(confirmedSASCode: sasBob)
        #expect(bobConfirmed?.fingerprint == aliceFP)
    }

    @Test func blockingPeerStopsSessionSilentlyDropsLateMeasurementsAndClearsVerification() {
        let defaults = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaults)
        var currentTime = Date(timeIntervalSince1970: 1_765_000_000)

        let backend = MockUWBBackend()
        let service = UWBRangingService(backend: backend, now: { currentTime }, userDefaults: defaults)
        service.setEnabled(true)

        let bob = PeerID(str: "bbbbbbbbbbbbbbbb")
        let carol = PeerID(str: "cccccccccccccccc")
        let localFP = String(repeating: "1", count: 64)
        let bobFP = String(repeating: "b", count: 64)
        let carolFP = String(repeating: "c", count: 64)

        var blockedPeers: Set<PeerID> = []
        var sentHandshakes: [(Data, PeerID)] = []
        var emittedSamples: [UWBRangingSample] = []

        service.isPeerBlocked = { blockedPeers.contains($0.toShort()) }
        service.hasEstablishedNoiseSession = { _ in true }
        service.localFingerprintProvider = { localFP }
        service.peerFingerprintProvider = { peerID in
            peerID.toShort() == bob ? bobFP : carolFP
        }
        service.sendHandshakePayload = { payload, peerID in
            sentHandshakes.append((payload, peerID))
        }
        service.onRangingSampleUpdated = { sample in
            emittedSamples.append(sample)
        }

        // Start Crew Radar sessions for both peers and emit initial samples.
        let groupID = Data(repeating: 0x12, count: 16)
        #expect(service.startCrewRanging(with: bob, groupID: groupID))
        #expect(service.startCrewRanging(with: carol, groupID: groupID))
        backend.emitSample(for: bob, distance: 1.8)
        backend.emitSample(for: carol, distance: 2.4)
        #expect(service.activeSessionPeers == [bob, carol])
        #expect(service.activeSamples[bob] != nil)
        #expect(service.activeSamples[carol] != nil)
        #expect(emittedSamples.count == 2)

        // Block Bob: active session stops silently (no `.stop` handshake sent),
        // while Carol's session and updates keep working normally.
        let handshakesBeforeBlock = sentHandshakes.count
        blockedPeers.insert(bob)
        service.handlePeerBlocked(bob)

        #expect(!service.activeSessionPeers.contains(bob))
        #expect(service.activeSamples[bob] == nil)
        #expect(backend.invalidatedPeers.contains(bob))
        #expect(sentHandshakes.count == handshakesBeforeBlock)

        currentTime = currentTime.addingTimeInterval(0.2)
        backend.emitSample(for: carol, distance: 2.1)
        #expect(service.activeSessionPeers == [carol])
        #expect(service.activeSamples[carol]?.distanceMeters == 2.1)
        #expect(emittedSamples.count == 3)

        // Unblock Bob, start a session, then flip `isPeerBlocked` before calling `handlePeerBlocked`
        // to simulate a late/in-flight NISession update after block: `handleMeasurement` MUST
        // re-check `isPeerBlocked`, drop the measurement, and tear down the session silently.
        blockedPeers.remove(bob)
        #expect(service.startCrewRanging(with: bob, groupID: groupID))
        let countBeforeLateMeasurement = sentHandshakes.count
        let emittedBeforeLateMeasurement = emittedSamples.count
        blockedPeers.insert(bob)
        backend.emitSample(for: bob, distance: 1.2)
        #expect(!service.activeSessionPeers.contains(bob))
        #expect(service.activeSamples[bob] == nil)
        #expect(emittedSamples.count == emittedBeforeLateMeasurement)
        #expect(sentHandshakes.count == countBeforeLateMeasurement)

        // Unblock Bob, drive Point-to-Verify to `.readyToConfirm`, then block Bob:
        // `.readyToConfirm` MUST be cleared and SAS confirmation MUST fail silently.
        blockedPeers.remove(bob)
        #expect(service.startProximityVerification(with: bob))
        let reply = proximityVerifyAnswer(
            toCommit: sentHandshakes[sentHandshakes.count - 1].0,
            discoveryTokenData: Data("bob-verify-token".utf8),
            nonce: Data(repeating: 0x44, count: 16)
        )
        service.handleInboundHandshakePayload(reply, from: bob)
        for _ in 0..<3 {
            backend.emitSample(for: bob, distance: 0.20)
            currentTime = currentTime.addingTimeInterval(0.3)
        }
        guard case let .readyToConfirm(_, _, _, sasCode) = service.verificationState else {
            Issue.record("Expected readyToConfirm before block, got \(service.verificationState)")
            return
        }

        let handshakesBeforeVerifyBlock = sentHandshakes.count
        blockedPeers.insert(bob)
        #expect(service.consumeConfirmedProximityVerification(confirmedSASCode: sasCode) == nil)
        #expect(service.verificationState == .idle)
        #expect(sentHandshakes.count == handshakesBeforeVerifyBlock)

        // Also confirm `handlePeerBlocked` clears `.readyToConfirm` directly.
        blockedPeers.remove(bob)
        #expect(service.startProximityVerification(with: bob))
        let reply2 = proximityVerifyAnswer(
            toCommit: sentHandshakes[sentHandshakes.count - 1].0,
            discoveryTokenData: Data("bob-verify-token-2".utf8),
            nonce: Data(repeating: 0x45, count: 16)
        )
        service.handleInboundHandshakePayload(reply2, from: bob)
        for _ in 0..<3 {
            backend.emitSample(for: bob, distance: 0.20)
            currentTime = currentTime.addingTimeInterval(0.3)
        }
        guard case let .readyToConfirm(_, _, _, sasCode2) = service.verificationState else {
            Issue.record("Expected readyToConfirm before handlePeerBlocked, got \(service.verificationState)")
            return
        }
        let handshakesBeforeDirectVerifyBlock = sentHandshakes.count
        blockedPeers.insert(bob)
        service.handlePeerBlocked(bob)
        #expect(service.verificationState == .idle)
        #expect(service.consumeConfirmedProximityVerification(confirmedSASCode: sasCode2) == nil)
        #expect(sentHandshakes.count == handshakesBeforeDirectVerifyBlock)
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
        receiver.isPeerAuthorizedForAutoAccept = { _ in true }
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
        #expect(await TestHelpers.waitUntil {
            receivedFile != nil && succeeded
        })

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
        let startedDecline = sender.startBulkSend(file, to: bob, transferID: "tx-decline", onFallbackToBLE: { declinedFallback = true })
        #expect(startedDecline)
        #expect(await TestHelpers.waitUntil { declinedFallback })

        // Case 2: Peer never responds -> timeout triggers BLE fallback
        sender.sendOfferPayload = { _, _ in }
        var timeoutFallback = false
        let startedTimeout = sender.startBulkSend(file, to: bob, transferID: "tx-timeout", onFallbackToBLE: { timeoutFallback = true })
        #expect(startedTimeout)
        #expect(await TestHelpers.waitUntil { timeoutFallback })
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
        receiver.isPeerAuthorizedForAutoAccept = { _ in true }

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
        #expect(await TestHelpers.waitUntil { receiver.activeTransferCount == 0 })
        #expect(receiver.activeTransferCount == 0)
        #expect(backend.cancelledTransferIDs.contains("stall-0"))

        // Peer disconnect must also immediately cancel an active inbound transfer.
        let longReceiver = WiFiBulkTransferService(
            backend: backend,
            userDefaults: defaults,
            transferTimeoutSeconds: 30.0
        )
        longReceiver.isPeerAuthorizedForAutoAccept = { _ in true }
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

        let startedPreExec = senderA.startBulkSend(packet, to: bob, transferID: "pre-exec-panic", onFallbackToBLE: {})
        #expect(startedPreExec)
        senderA.resetForPanic()

        for _ in 0..<4 { await Task.yield() }
        await TestHelpers.waitForMainQueueTurn()
        #expect(!backendA.startedListenerTransferIDs.contains("pre-exec-panic"))
        #expect(sentOffersA.isEmpty)
        #expect(senderA.activeTransferCount == 0)

        // Case B: Stealth Mode teardown runs while `startSenderListener` is suspended in flight
        // -> once the listener returns, the service MUST explicitly cancel it and send no offer.
        let defaultsB = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaultsB)
        let backendB = LoopbackWiFiBulkBackend()
        let stealthGate = ListenerStartGate(pausing: ["in-flight-stealth"])
        defer { stealthGate.releaseAll() }
        backendB.beforeListenerStartReturn = { await stealthGate.waitIfPaused(transferID: $0) }
        let senderB = WiFiBulkTransferService(backend: backendB, userDefaults: defaultsB)
        senderB.setEnabled(true)

        var sentOffersB: [Data] = []
        senderB.sendOfferPayload = { data, _ in sentOffersB.append(data) }

        var fallbackCalledB = false
        let startedInFlight = senderB.startBulkSend(
            packet,
            to: bob,
            transferID: "in-flight-stealth",
            onFallbackToBLE: { fallbackCalledB = true }
        )
        #expect(startedInFlight)

        // Wait until `startSenderListener` has entered and is deterministically suspended.
        #expect(await TestHelpers.waitUntil {
            stealthGate.hasEntered("in-flight-stealth")
        })

        // Switch to Stealth Mode mid-startup, then release the listener.
        PrivacyModeSettings.setMode(.stealth, in: defaultsB)
        senderB.refreshForPrivacyMode()
        #expect(fallbackCalledB)
        stealthGate.release("in-flight-stealth")

        // Once the listener returns, Gate 2 MUST cancel it and emit no offer.
        #expect(await TestHelpers.waitUntil {
            backendB.cancelledTransferIDs.contains("in-flight-stealth")
        })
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
        let startedAuthBurst = sender.startBulkSend(
            packet,
            to: bob,
            transferID: "auth-burst-1",
            onSucceeded: { senderSucceeded = true },
            onFallbackToBLE: { Issue.record("Unexpected BLE fallback") }
        )
        #expect(startedAuthBurst)

        #expect(await TestHelpers.waitUntil { capturedOfferData != nil })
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
                onConnected: {},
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
        receiver.isPeerAuthorizedForAutoAccept = { _ in true }
        receiver.handleInboundOfferPayload(offerData, from: alice)
        #expect(await TestHelpers.waitUntil {
            receivedFile != nil && senderSucceeded
        })
        #expect(senderSucceeded)
        #expect(receivedFile?.content == imageBytes)
    }

    @Test func liveNetworkBackendReportsAWDLRatherThanWiFiAware() {
        let defaults = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaults)
        let backend = LiveNetworkWiFiBulkBackend()
        let service = WiFiBulkTransferService(backend: backend, userDefaults: defaults)
        let coordinator = TriBandRadioCoordinator(
            uwbService: UWBRangingService(backend: MockUWBBackend(), userDefaults: defaults),
            wifiBulkService: service,
            loraBridgeService: LoRaBridgeService(backend: MockLoRaBackend(), userDefaults: defaults)
        )

        #expect(!backend.isWiFiAwareSupported)
        #expect(backend.preferredTransportKind == .awdlBonjour)
        #expect(!service.isWiFiAwareSupported)
        let summary = TriBandRadioSheetView.activeBandsSummary(for: coordinator)
        #expect(summary.contains("P2P Wi-Fi"))
        #expect(!summary.contains("Wi-Fi Aware"))
    }

    @Test func oversizedOfferIsDeclinedWithPayloadTooLargeAndAggregateInboundBudgetIsEnforced() {
        let defaults = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaults)
        let backend = LoopbackWiFiBulkBackend()
        backend.stallReceiveForever = true
        let receiver = WiFiBulkTransferService(
            backend: backend,
            userDefaults: defaults,
            transferTimeoutSeconds: 30.0
        )
        receiver.isPeerAuthorizedForAutoAccept = { _ in true }
        defer { receiver.resetForPanic() }

        var replies: [WiFiBulkAcceptPayload] = []
        receiver.sendAcceptPayload = { raw, _ in
            if let decoded = WiFiBulkAcceptPayload.decode(raw) {
                replies.append(decoded)
            }
        }

        let alice = PeerID(str: "1111111111111111")
        let key = Data(repeating: 0x11, count: 32)
        let digest = Data(repeating: 0x22, count: 32)

        // 1. Offer larger than `FileTransferLimits.maxFramedFileBytes` (e.g. 2 MiB)
        // must be declined immediately with `.payloadTooLarge` and allocate no slot.
        let oversizedOffer = WiFiBulkOfferPayload(
            transferID: "oversized-2mb",
            serviceToken: "bc-0102030405060708",
            transportKind: .awdlBonjour,
            payloadSize: UInt32(WiFiBulkTransferService.Limits.maxInboundPayloadBytes + 1),
            payloadSHA256: digest,
            transferKey: key
        )!.encode()
        receiver.handleInboundOfferPayload(oversizedOffer, from: alice)
        #expect(receiver.activeTransferCount == 0)
        #expect(replies.last?.accepted == false)
        #expect(replies.last?.declineReason == .payloadTooLarge)

        // 2. Sender preflight rejects payloads exceeding `FileTransferLimits.maxPayloadBytes`.
        receiver.peerSupportsWiFiBulk = { _ in true }
        receiver.hasEstablishedNoiseSession = { _ in true }
        let tooLargePacket = BitchatFilePacket(
            fileName: "huge.bin",
            fileSize: UInt64(FileTransferLimits.maxPayloadBytes + 1),
            mimeType: "application/octet-stream",
            content: Data(repeating: 0x55, count: FileTransferLimits.maxPayloadBytes + 1)
        )
        #expect(!receiver.shouldAttemptBulkUpgrade(for: tooLargePacket, to: alice))

        // 3. Aggregate inbound budget (4 MiB) rejects a 4th ~1.1 MiB offer with `.busy`
        // even though `maxConcurrentTransfers == 4`.
        let nearCapBytes = UInt32(1_100_000) // 3 * 1.1M = 3.3M <= 4 MiB; 4th = 4.4M > 4 MiB
        for i in 0..<3 {
            let offer = WiFiBulkOfferPayload(
                transferID: "budget-\(i)",
                serviceToken: "bc-100000000000000\(i)",
                transportKind: .awdlBonjour,
                payloadSize: nearCapBytes,
                payloadSHA256: digest,
                transferKey: key
            )!.encode()
            receiver.handleInboundOfferPayload(offer, from: alice)
            #expect(receiver.activeTransferCount == i + 1)
        }
        #expect(receiver.activeTransferCount == 3)

        let fourthOffer = WiFiBulkOfferPayload(
            transferID: "budget-overflow",
            serviceToken: "bc-1000000000000009",
            transportKind: .awdlBonjour,
            payloadSize: nearCapBytes,
            payloadSHA256: digest,
            transferKey: key
        )!.encode()
        receiver.handleInboundOfferPayload(fourthOffer, from: alice)
        #expect(receiver.activeTransferCount == 3)
        #expect(replies.last?.accepted == false)
        #expect(replies.last?.declineReason == .busy)
    }

    @Test func blockingPeerCancelsOutboundAndInboundWithoutBLEFallbackAndDropsBlockedDelivery() async throws {
        // Part A: Outbound transfer cancelled on block without BLE fallback, while another peer stays active.
        let senderDefaults = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: senderDefaults)
        let senderBackend = LoopbackWiFiBulkBackend()
        let outboundGate = ListenerStartGate(pausing: ["outbound-bob", "outbound-dave-gate2"])
        defer { outboundGate.releaseAll() }
        senderBackend.beforeListenerStartReturn = { await outboundGate.waitIfPaused(transferID: $0) }
        let progressManager = TransferProgressManager()
        let sender = WiFiBulkTransferService(
            backend: senderBackend,
            userDefaults: senderDefaults,
            offerTimeoutSeconds: 30.0,
            transferTimeoutSeconds: 30.0,
            transferProgressManager: progressManager
        )
        sender.setEnabled(true)

        let cancelledProgressLock = OSAllocatedUnfairLock(initialState: [String]())
        let progressCancellable = progressManager.publisher
            .receive(on: DispatchQueue.main)
            .sink { event in
                if case .cancelled(let id, _, _) = event {
                    cancelledProgressLock.withLock { $0.append(id) }
                }
            }
        defer { progressCancellable.cancel() }

        let bob = PeerID(str: "2222222222222222")
        let carol = PeerID(str: "3333333333333333")
        var blockedPeers: Set<PeerID> = []
        sender.isPeerBlocked = { blockedPeers.contains($0.toShort()) }
        sender.peerSupportsWiFiBulk = { _ in true }
        sender.hasEstablishedNoiseSession = { _ in true }

        var sentOffers: [(Data, PeerID)] = []
        sender.sendOfferPayload = { data, peerID in
            sentOffers.append((data, peerID))
        }
        var blockedCancelledCallbackIDs: [String] = []
        sender.onBlockedOutboundTransferCancelled = { transferID in
            blockedCancelledCallbackIDs.append(transferID)
        }

        let payload = Data(repeating: 0x5A, count: 24_000)
        let packet = BitchatFilePacket(
            fileName: "burst.bin",
            fileSize: UInt64(payload.count),
            mimeType: "application/octet-stream",
            content: payload
        )

        var bobFallback = false
        var carolFallback = false
        let startedBob = sender.startBulkSend(
            packet,
            to: bob,
            transferID: "outbound-bob",
            onFallbackToBLE: { bobFallback = true }
        )
        #expect(startedBob)
        let startedCarol = sender.startBulkSend(
            packet,
            to: carol,
            transferID: "outbound-carol",
            onFallbackToBLE: { carolFallback = true }
        )
        #expect(startedCarol)
        #expect(progressManager.snapshot(id: "outbound-bob") != nil)
        #expect(progressManager.snapshot(id: "outbound-carol") != nil)

        let bobListenerStarted = await TestHelpers.waitUntil({
            outboundGate.hasEntered("outbound-bob")
        })
        #expect(bobListenerStarted)

        blockedPeers.insert(bob)
        let cancelledIDs = sender.handlePeerBlocked(bob)
        outboundGate.release("outbound-bob")

        #expect(cancelledIDs == ["outbound-bob"])
        #expect(blockedCancelledCallbackIDs == ["outbound-bob"])
        #expect(sender.activeTransferCount == 1)
        #expect(senderBackend.cancelledTransferIDs.contains("outbound-bob"))

        let bobProgressCancelled = await TestHelpers.waitUntil({
            progressManager.snapshot(id: "outbound-bob") == nil
                && cancelledProgressLock.withLock { $0.contains("outbound-bob") }
        })
        #expect(bobProgressCancelled)
        #expect(progressManager.snapshot(id: "outbound-carol") != nil)

        let carolOfferSent = await TestHelpers.waitUntil({
            sentOffers.contains { $0.1 == carol }
        })
        #expect(carolOfferSent)
        #expect(!bobFallback)
        #expect(!carolFallback)
        #expect(!sentOffers.contains { $0.1 == bob })
        #expect(!cancelledProgressLock.withLock { $0.contains("outbound-carol") })

        // Verify Gate 2 async `isPeerBlocked` check cancels without BLE fallback and notifies callback.
        let dave = PeerID(str: "4444444444444444")
        var daveFallback = false
        let startedDave = sender.startBulkSend(
            packet,
            to: dave,
            transferID: "outbound-dave-gate2",
            onFallbackToBLE: { daveFallback = true }
        )
        #expect(startedDave)
        let daveListenerStarted = await TestHelpers.waitUntil({
            outboundGate.hasEntered("outbound-dave-gate2")
        })
        #expect(daveListenerStarted)
        blockedPeers.insert(dave)
        outboundGate.release("outbound-dave-gate2")
        let daveCancelledAtGate2 = await TestHelpers.waitUntil({
            blockedCancelledCallbackIDs.contains("outbound-dave-gate2")
                && progressManager.snapshot(id: "outbound-dave-gate2") == nil
        })
        #expect(daveCancelledAtGate2)
        #expect(!daveFallback)
        #expect(!sentOffers.contains { $0.1 == dave })

        // Verify startBulkSend fails closed synchronously once peer is blocked.
        let startedAfterBlock = sender.startBulkSend(
            packet,
            to: dave,
            transferID: "outbound-dave-after-block",
            onFallbackToBLE: { daveFallback = true }
        )
        #expect(!startedAfterBlock)

        // Late decline from already-blocked Bob must NOT trigger BLE fallback.
        if let decline = WiFiBulkAcceptPayload(transferID: "outbound-bob", accepted: false, declineReason: .busy) {
            sender.handleInboundAcceptPayload(decline.encode(), from: bob)
        }
        #expect(!bobFallback)

        // Part B: In-flight inbound transfer re-checks `isPeerBlocked` before delivering `onReceivedPrivateFile`.
        let senderDefaultsB = makeIsolatedDefaults()
        let receiverDefaultsB = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: senderDefaultsB)
        PrivacyModeSettings.setMode(.everyday, in: receiverDefaultsB)

        let sharedBackend = LoopbackWiFiBulkBackend()
        let senderB = WiFiBulkTransferService(
            backend: sharedBackend,
            userDefaults: senderDefaultsB,
            offerTimeoutSeconds: 30.0,
            transferTimeoutSeconds: 30.0
        )
        let receiverB = WiFiBulkTransferService(
            backend: sharedBackend,
            userDefaults: receiverDefaultsB,
            offerTimeoutSeconds: 30.0,
            transferTimeoutSeconds: 30.0
        )
        senderB.setEnabled(true)
        receiverB.setEnabled(true)

        let alice = PeerID(str: "1111111111111111")
        var blockedInboundPeers: Set<PeerID> = []
        receiverB.isPeerBlocked = { blockedInboundPeers.contains($0.toShort()) }
        receiverB.isPeerAuthorizedForAutoAccept = { _ in true }
        senderB.peerSupportsWiFiBulk = { _ in true }
        senderB.hasEstablishedNoiseSession = { _ in true }

        struct ReceiveGateState: Sendable {
            var entered = false
            var continuation: CheckedContinuation<Void, Never>?
        }
        let gateLock = OSAllocatedUnfairLock(initialState: ReceiveGateState())
        sharedBackend.beforeReceiveReturn = { transferID in
            guard transferID == "inbound-race-tx" else { return }
            await withCheckedContinuation { continuation in
                gateLock.withLock {
                    $0.entered = true
                    $0.continuation = continuation
                }
            }
        }

        var deliveredFiles: [(BitchatFilePacket, PeerID, String)] = []
        receiverB.onReceivedPrivateFile = { file, from, id in
            deliveredFiles.append((file, from, id))
        }
        senderB.sendOfferPayload = { offerData, _ in
            receiverB.handleInboundOfferPayload(offerData, from: alice)
        }
        receiverB.sendAcceptPayload = { acceptData, _ in
            senderB.handleInboundAcceptPayload(acceptData, from: bob)
        }

        let startedRace = senderB.startBulkSend(
            packet,
            to: bob,
            transferID: "inbound-race-tx",
            onFallbackToBLE: {}
        )
        #expect(startedRace)

        let reachedReturnGate = await TestHelpers.waitUntil({
            gateLock.withLock { $0.entered && $0.continuation != nil }
        })
        #expect(reachedReturnGate)

        // Block Alice right as the encrypted stream finishes downloading, before decryption/delivery.
        blockedInboundPeers.insert(alice)
        let resumeContinuation = gateLock.withLock { state -> CheckedContinuation<Void, Never>? in
            let cont = state.continuation
            state.continuation = nil
            return cont
        }
        resumeContinuation?.resume()

        let inboundFinished = await TestHelpers.waitUntil({ receiverB.activeTransferCount == 0 })
        #expect(inboundFinished)
        #expect(deliveredFiles.isEmpty)
        #expect(receiverB.completedBurstCount == 0)
        #expect(receiverB.lastTransferStats == nil)
        #expect(sharedBackend.cancelledTransferIDs.contains("inbound-race-tx"))
        #expect(receiverB.shouldAttemptBulkUpgrade(for: packet, to: alice) == false)

        // Part C: `handlePeerBlocked` also immediately cancels a stalled inbound transfer and frees its slot.
        let stalledBackend = LoopbackWiFiBulkBackend()
        stalledBackend.stallReceiveForever = true
        let stalledReceiver = WiFiBulkTransferService(
            backend: stalledBackend,
            userDefaults: makeIsolatedDefaults(),
            transferTimeoutSeconds: 30.0
        )
        stalledReceiver.isPeerAuthorizedForAutoAccept = { _ in true }
        let stalledOffer = WiFiBulkOfferPayload(
            transferID: "stalled-inbound-alice",
            serviceToken: "bc-stalled-alice",
            transportKind: .awdlBonjour,
            payloadSize: 32_768,
            payloadSHA256: Data(repeating: 0xBB, count: 32),
            transferKey: Data(repeating: 0xAA, count: 32)
        )!.encode()
        stalledReceiver.handleInboundOfferPayload(stalledOffer, from: alice)
        #expect(stalledReceiver.activeTransferCount == 1)
        stalledReceiver.handlePeerBlocked(alice)
        #expect(stalledReceiver.activeTransferCount == 0)
        #expect(stalledBackend.cancelledTransferIDs.contains("stalled-inbound-alice"))
    }


    @Test func receiverPreConnectFailureAndHangFallBackFastWithoutThirtySecondStall() async throws {
        let alice = PeerID(str: "1111111111111111")
        let bob = PeerID(str: "2222222222222222")
        let file = BitchatFilePacket(
            fileName: "clip.jpg",
            fileSize: 32_768,
            mimeType: "image/jpeg",
            content: Data(repeating: 0x5A, count: 32_768)
        )

        // Case 1: Receiver socket fails before connecting (e.g. Local Network TCC denied).
        // Even with long 5s offer / 30s transfer deadlines, receiver declines with
        // `.transportUnavailable` and sender falls back to BLE immediately.
        let senderDefaults1 = makeIsolatedDefaults()
        let receiverDefaults1 = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: senderDefaults1)
        PrivacyModeSettings.setMode(.everyday, in: receiverDefaults1)

        let senderBackend1 = LoopbackWiFiBulkBackend()
        let receiverBackend1 = LoopbackWiFiBulkBackend()
        receiverBackend1.failReceiveImmediately = true

        let sender1 = WiFiBulkTransferService(
            backend: senderBackend1,
            userDefaults: senderDefaults1,
            offerTimeoutSeconds: 5.0,
            transferTimeoutSeconds: 30.0
        )
        let receiver1 = WiFiBulkTransferService(
            backend: receiverBackend1,
            userDefaults: receiverDefaults1,
            offerTimeoutSeconds: 5.0,
            transferTimeoutSeconds: 30.0
        )
        receiver1.isPeerAuthorizedForAutoAccept = { _ in true }

        var receivedAccepts1: [WiFiBulkAcceptPayload] = []
        sender1.sendOfferPayload = { data, _ in
            receiver1.handleInboundOfferPayload(data, from: alice)
        }
        receiver1.sendAcceptPayload = { data, _ in
            if let decoded = WiFiBulkAcceptPayload.decode(data) {
                receivedAccepts1.append(decoded)
            }
            sender1.handleInboundAcceptPayload(data, from: bob)
        }

        var fellBack1 = false
        let startedDenied = sender1.startBulkSend(file, to: bob, transferID: "tcc-denied", onFallbackToBLE: { fellBack1 = true })
        #expect(startedDenied)
        #expect(await TestHelpers.waitUntil { fellBack1 })
        #expect(receivedAccepts1.count == 1)
        #expect(receivedAccepts1.first?.accepted == false)
        #expect(receivedAccepts1.first?.declineReason == .transportUnavailable)
        #expect(sender1.activeTransferCount == 0)
        #expect(receiver1.activeTransferCount == 0)

        // Case 2: Receiver hangs before connection setup (e.g. user staring at TCC prompt
        // or mDNS browse hanging). Receiver MUST NOT emit `accepted: true` prematurely, so
        // sender falls back on the short offer timeout rather than the 30s transfer timeout.
        let senderDefaults2 = makeIsolatedDefaults()
        let receiverDefaults2 = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: senderDefaults2)
        PrivacyModeSettings.setMode(.everyday, in: receiverDefaults2)

        let senderBackend2 = LoopbackWiFiBulkBackend()
        let receiverBackend2 = LoopbackWiFiBulkBackend()
        receiverBackend2.stallBeforeConnectForever = true

        let sender2 = WiFiBulkTransferService(
            backend: senderBackend2,
            userDefaults: senderDefaults2,
            offerTimeoutSeconds: 0.08,
            transferTimeoutSeconds: 30.0
        )
        let receiver2 = WiFiBulkTransferService(
            backend: receiverBackend2,
            userDefaults: receiverDefaults2,
            offerTimeoutSeconds: 0.08,
            transferTimeoutSeconds: 30.0
        )
        receiver2.isPeerAuthorizedForAutoAccept = { _ in true }

        var prematureAcceptSent = false
        sender2.sendOfferPayload = { data, _ in
            receiver2.handleInboundOfferPayload(data, from: alice)
        }
        receiver2.sendAcceptPayload = { data, _ in
            if WiFiBulkAcceptPayload.decode(data)?.accepted == true {
                prematureAcceptSent = true
            }
            sender2.handleInboundAcceptPayload(data, from: bob)
        }

        var fellBack2 = false
        let startedHang = sender2.startBulkSend(file, to: bob, transferID: "tcc-hang", onFallbackToBLE: { fellBack2 = true })
        #expect(startedHang)
        #expect(await TestHelpers.waitUntil { fellBack2 })
        #expect(!prematureAcceptSent)
        #expect(sender2.activeTransferCount == 0)
        receiver2.cancelTransfer("tcc-hang")
    }

    @Test func duplicateAcceptWithoutConnectionPreservesTransferDeadlineAndFallsBackToBLE() async throws {
        let defaults = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaults)
        let backend = LoopbackWiFiBulkBackend()
        let sender = WiFiBulkTransferService(
            backend: backend,
            userDefaults: defaults,
            offerTimeoutSeconds: 0.25,
            transferTimeoutSeconds: 0.08
        )
        sender.setEnabled(true)

        let bob = PeerID(str: "2222222222222222")
        let file = BitchatFilePacket(
            fileName: "stalled-peer.jpg",
            fileSize: 32_768,
            mimeType: "image/jpeg",
            content: Data(repeating: 0x42, count: 32_768)
        )

        let acceptBytes = try #require(
            WiFiBulkAcceptPayload(
                transferID: "dup-accept-1",
                accepted: true,
                selectedTransportKind: .awdlBonjour
            )?.encode()
        )

        // Deliver two back-to-back `accepted: true` frames without ever opening a
        // receiver socket (covering both synchronous-during-sendOffer and post-offer
        // duplicate delivery). The transfer deadline MUST stay armed and fall back to BLE.
        var offerSent = false
        sender.sendOfferPayload = { _, _ in
            offerSent = true
            sender.handleInboundAcceptPayload(acceptBytes, from: bob)
        }

        var fallbackCount = 0
        let startedDup = sender.startBulkSend(
            file,
            to: bob,
            transferID: "dup-accept-1",
            onFallbackToBLE: { fallbackCount += 1 }
        )
        #expect(startedDup)

        #expect(await TestHelpers.waitUntil { offerSent })
        // Second duplicate `accepted: true` after `armOfferTimeout` has completed.
        sender.handleInboundAcceptPayload(acceptBytes, from: bob)
        #expect(sender.activeTransferCount == 1)

        #expect(await TestHelpers.waitUntil { fallbackCount > 0 })
        #expect(fallbackCount == 1)
        #expect(sender.activeTransferCount == 0)
        #expect(backend.cancelledTransferIDs.contains("dup-accept-1"))
    }

    @Test func liveNetworkBackendReportsAWDLBonjourTransport() {
        let liveBackend = LiveNetworkWiFiBulkBackend()
        #expect(!liveBackend.isWiFiAwareSupported)
        #expect(liveBackend.preferredTransportKind == .awdlBonjour)

        let defaults = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaults)
        let coordinator = TriBandRadioCoordinator(
            uwbService: UWBRangingService(backend: MockUWBBackend(), userDefaults: defaults),
            wifiBulkService: WiFiBulkTransferService(backend: liveBackend, userDefaults: defaults),
            loraBridgeService: LoRaBridgeService(backend: MockLoRaBackend(), userDefaults: defaults)
        )
        #expect(TriBandRadioSheetView.activeBandsSummary(for: coordinator) == "BLE · P2P Wi-Fi")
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

        @MainActor
        final class SyncCounter {
            private var cancelled = false
            private let track: @MainActor () -> Void
            var count = 0

            init(_ track: @escaping @MainActor () -> Void) {
                self.track = track
                arm()
            }

            func cancel() { cancelled = true }

            private func arm() {
                guard !cancelled else { return }
                withObservationTracking {
                    track()
                } onChange: { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, !self.cancelled else { return }
                        self.count += 1
                        self.arm()
                    }
                }
            }
        }

        let bridgeCounter = SyncCounter {
            _ = bridge.isEnabled
            _ = bridge.regionPreset
            _ = bridge.connectionState
            _ = bridge.discoveredDevices
            _ = bridge.packetsBridgedOutbound
            _ = bridge.packetsBridgedInbound
            _ = bridge.pendingOutboundCount
            _ = bridge.recentFramesInLastMinute
        }
        let coordinatorCounter = SyncCounter {
            _ = coordinator.advertisedCapabilities
        }
        defer {
            bridgeCounter.cancel()
            coordinatorCounter.cancel()
        }

        // Reading view-facing computed properties must NEVER mutate observed state
        // (doing so inside SwiftUI `body` causes an infinite redraw freeze).
        #expect(bridge.airtimeUtilizationFraction == 0.0)
        #expect(TriBandRadioSheetView.activeBandsSummary(for: coordinator).contains("LoRa"))
        #expect(bridgeCounter.count == 0)
        #expect(coordinatorCounter.count == 0)

        // Send a packet, then reset counters and verify repeated reads + clock expiry
        // still do NOT mutate observed state during reads.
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
        bridgeCounter.count = 0
        coordinatorCounter.count = 0

        #expect(bridge.airtimeUtilizationFraction > 0.0)
        currentNow = currentNow.addingTimeInterval(65.0)
        #expect(bridge.airtimeUtilizationFraction == 0.0)
        #expect(bridgeCounter.count == 0)
        #expect(coordinatorCounter.count == 0)

        // Explicit lifecycle refresh (e.g. `.onAppear`) updates the observed count once.
        bridge.refreshAirtimeWindow()
        #expect(bridge.recentFramesInLastMinute == 0)
        #expect(bridgeCounter.count == 1)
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
        aliceBLE.onOutboundMeshPacketForBridge = { [weak bridgeA] packet, allowEviction, _, onCompletion in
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
        aliceBLE.onOutboundMeshPacketForBridge = { [weak bridgeA] packet, allowEviction, _, onCompletion in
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
        senderEvict.onOutboundMeshPacketForBridge = { [weak bridgeEvict] packet, allowEviction, _, onCompletion in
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

        let pkt1 = try #require(aliceBLE.engine.makeExternalLoRaCourierPacket(validEnvelope))
        let pkt2 = try #require(aliceBLE.engine.makeExternalLoRaCourierPacket(validEnvelope))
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
        #expect(gatewayBLE.engine.handleCourierEnvelope(prekeyBroadcast, from: PeerID(str: "5555555555555555")))
    }

    enum DMWithdrawal: CaseIterable {
        case block
        case blockWithOpenRelayAnswer
        case clearChat
    }

    @Test("A withdrawn DM that waits for the radio is not sent", arguments: DMWithdrawal.allCases)
    func withdrawnDMNeverLeavesTheRadioQueue(_ withdrawal: DMWithdrawal) {
        func makeIsolatedBLEService() -> BLEService {
            let keychain = MockKeychain()
            return BLEService(
                keychain: keychain,
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                identityManager: MockIdentityManager(keychain),
                initializeBluetoothManagers: false
            )
        }

        let sender = makeIsolatedBLEService()
        sender.courierStore = CourierStore(persistsToDisk: false)
        let backend = MockLoRaBackend()
        backend.transmitSucceeds = false
        let bridge = LoRaBridgeService(backend: backend, userDefaults: makeIsolatedDefaults())
        bridge.scheduleDrain = { _, _ in }
        bridge.onAvailabilityChanged = { enabled in
            sender.setLocalCapability(.loraBridge, enabled: enabled)
        }
        sender.onOutboundMeshPacketForBridge = { [weak bridge] packet, allowEviction, isWithdrawn, onCompletion in
            bridge?.enqueuePacketForLoRaBridge(
                packet,
                allowEviction: allowEviction,
                isWithdrawn: isWithdrawn,
                onCompletion: onCompletion
            ) ?? .queueFullOrUnavailable
        }
        bridge.setEnabled(true)
        bridge.connectToRadio(deviceID: "lora-withdraw")

        let malloryKey = makeIsolatedBLEService().noiseStaticPublicKeyData()
        let bobKey = makeIsolatedBLEService().noiseStaticPublicKeyData()
        let mallory = PeerID(publicKey: malloryKey)
        let bob = PeerID(publicKey: bobKey)
        let router = MessageRouter(
            transports: [sender],
            courierDirectory: CourierDirectory(
                noiseKey: { [mallory: malloryKey, bob: bobKey][$0] },
                isTrustedCourier: { _ in false }
            )
        )
        var isBlocked = false
        router.isRecipientBlocked = { isBlocked && $0 == mallory }
        if withdrawal == .blockWithOpenRelayAnswer {
            // The relay never answers, so the DM stays in the outbox after the block.
            router.bridgeCourierDeposit = { _, _, _, _ in }
        }
        var carried: [String] = []
        router.onMessageCarried = { id, _ in carried.append(id) }

        router.sendPrivate("withdrawn", to: mallory, recipientNickname: "mallory", messageID: "pm-withdrawn")
        router.sendPrivate("kept", to: bob, recipientNickname: "bob", messageID: "pm-kept")
        #expect(bridge.pendingOutboundCount == 2)

        switch withdrawal {
        case .block, .blockWithOpenRelayAnswer:
            isBlocked = true
            router.dropMessagesToBlockedPeers()
        case .clearChat:
            router.markDelivered(["pm-withdrawn"], for: [mallory])
        }

        backend.transmitSucceeds = true
        bridge.drainOutboundQueue()
        router.retryBridgeCourierDeposits()
        #expect(bridge.packetsBridgedOutbound == 1)
        #expect(bridge.pendingOutboundCount == 0)
        #expect(carried == ["pm-kept"])
    }

    @Test("A packet withdrawn between two airtime windows sends no more chunks", arguments: [true, false])
    func withdrawalStopsAPartlySentPacket(withdraws: Bool) throws {
        var clock = Date(timeIntervalSince1970: 1_765_000_000)
        let backend = MockLoRaBackend()
        let receiverBackend = MockLoRaBackend()
        backend.airPeer = receiverBackend
        let bridge = LoRaBridgeService(backend: backend, now: { clock }, userDefaults: makeIsolatedDefaults())
        let receiver = LoRaBridgeService(backend: receiverBackend, now: { clock }, userDefaults: makeIsolatedDefaults())
        for service in [bridge, receiver] {
            service.scheduleDrain = { _, _ in }
            service.setEnabled(true)
            service.setRegionPreset(.longFast)
            service.connectToRadio(deviceID: "lora-chunks")
        }
        // One chunk more than an airtime window can send.
        let ciphertext = Data((0..<1250).map { (pos: Int) -> UInt8 in
            UInt8(truncatingIfNeeded: (pos * 151) ^ (pos >> 3))
        })
        let envelope = CourierEnvelope(
            recipientTag: CourierEnvelope.recipientTag(
                noiseStaticKey: Data(repeating: 0x42, count: 32),
                epochDay: CourierEnvelope.epochDay(for: clock)
            ),
            expiry: UInt64(clock.addingTimeInterval(3600).timeIntervalSince1970 * 1000),
            ciphertext: ciphertext,
            copies: 1
        )
        let packet = BitchatPacket(
            type: MessageType.courierEnvelope.rawValue,
            senderID: Data([1, 2, 3, 4, 5, 6, 7, 8]),
            recipientID: nil,
            timestamp: UInt64(clock.timeIntervalSince1970 * 1000),
            payload: try #require(envelope.encode()),
            signature: nil,
            ttl: LoRaRelayPolicy.maxBridgedInboundTTL
        )
        var isWithdrawn = false
        var results: [Bool] = []
        #expect(bridge.enqueuePacketForLoRaBridge(
            packet,
            isWithdrawn: { isWithdrawn },
            onCompletion: { results.append($0) }
        ) == .enqueued)
        let sentBefore = backend.transmittedFrames.count
        #expect(sentBefore == LoRaRegionPreset.longFast.maxFramesPerMinute)
        #expect(bridge.pendingOutboundCount == 1)

        isWithdrawn = withdraws
        clock = clock.addingTimeInterval(61)
        bridge.drainOutboundQueue()
        #expect(backend.transmittedFrames.count == sentBefore + (withdraws ? 0 : 1))
        #expect(bridge.pendingOutboundCount == 0)
        #expect(results == [!withdraws])
        #expect(receiver.packetsBridgedInbound == (withdraws ? 0 : 1))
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
        let wrappedByGateway = try #require(gatewayBLE.engine.makeExternalLoRaCourierPacket(agedEnvelope))
        let wrappedByCarol = try #require(carolBLE.engine.makeExternalLoRaCourierPacket(agedEnvelope.withCopies(1)))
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
        // The six windows below move this clock 366 s ahead. It starts that far in the
        // past, because the receiver drops packets with a future timestamp.
        var clock = Date().addingTimeInterval(-6 * 61)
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
        gatewayBLE.onOutboundMeshPacketForBridge = { [weak bridgeGateway] packet, allowEviction, _, onCompletion in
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
        let unsignedBroadcast = try #require(aliceBLE.engine.makeExternalLoRaCourierPacket(envelope))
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
        gatewayBLE.onOutboundMeshPacketForBridge = { [weak bridgeGateway] packet, allowEviction, _, onCompletion in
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
        var verifiedPeers: [(PeerID, String)] = []
        var allowVerificationCommit = true
        let expectedPeerFP = String(repeating: "f", count: 64)
        coordinator.configure(
            transport: transport,
            localFingerprint: { String(repeating: "a", count: 64) },
            isPeerBlocked: { _ in false },
            hasEstablishedNoiseSession: { _ in true },
            peerFingerprint: { _ in expectedPeerFP },
            onPeerVerifiedByUWB: { peerID, confirmedFP in
                guard allowVerificationCommit else { return false }
                verifiedPeers.append((peerID, confirmedFP))
                return true
            }
        )

        // Enable all three bands
        uwb.setEnabled(true)
        wifi.setEnabled(true)
        lora.setEnabled(true)
        lora.connectToRadio(deviceID: "lora-42")

        #expect(transport.advertised.contains(.uwbRanging))
        #expect(transport.advertised.contains(.wifiBulk))
        #expect(transport.advertised.contains(.loraBridge))

        // Drive UWB Point-to-Verify through coordinator commit and confirm exact SAS-bound fingerprint passes through
        let peer = PeerID(str: "0102030405060708")
        #expect(uwb.startProximityVerification(with: peer))
        let reply = proximityVerifyAnswer(
            toCommit: transport.sentUWB[transport.sentUWB.count - 1].0,
            discoveryTokenData: Data("peer-token".utf8),
            nonce: Data(repeating: 0x33, count: 16)
        )
        uwb.handleInboundHandshakePayload(reply, from: peer)
        uwbBackend.emitSample(for: peer, distance: 0.20)
        uwbBackend.emitSample(for: peer, distance: 0.20)
        uwbBackend.emitSample(for: peer, distance: 0.20)
        if case let .readyToConfirm(_, _, _, sasCode) = uwb.verificationState {
            #expect(coordinator.confirmUWBProximityVerification(confirmedSASCode: sasCode))
            #expect(verifiedPeers.count == 1)
            #expect(verifiedPeers.first?.0 == peer)
            #expect(verifiedPeers.first?.1 == expectedPeerFP)
        } else {
            Issue.record("Expected readyToConfirm before panic test")
        }

        // If the live-session check rejects commit (e.g. rotated/disconnected session), coordinator returns false
        allowVerificationCommit = false
        #expect(uwb.startProximityVerification(with: peer))
        let secondReply = proximityVerifyAnswer(
            toCommit: transport.sentUWB[transport.sentUWB.count - 1].0,
            discoveryTokenData: Data("peer-token".utf8),
            nonce: Data(repeating: 0x34, count: 16)
        )
        uwb.handleInboundHandshakePayload(secondReply, from: peer)
        uwbBackend.emitSample(for: peer, distance: 0.20)
        uwbBackend.emitSample(for: peer, distance: 0.20)
        uwbBackend.emitSample(for: peer, distance: 0.20)
        if case let .readyToConfirm(_, _, _, sasCode2) = uwb.verificationState {
            #expect(!coordinator.confirmUWBProximityVerification(confirmedSASCode: sasCode2))
            #expect(verifiedPeers.count == 1)
        } else {
            Issue.record("Expected second readyToConfirm")
        }

        // Panic wipe tears down all three bands and withdraws every capability bit
        coordinator.resetForPanic()
        #expect(transport.advertised.isEmpty)
        #expect(loraBackend.didDisconnect)
        #expect(uwbBackend.invalidateAllCount >= 1)
        #expect(!uwb.isEnabled)
        #expect(!wifi.isEnabled)
        #expect(!lora.isEnabled)
    }

    @Test func stealthModeDisablesLoRaDisconnectsRadioClearsQueuesAndWithdrawsCapability() {
        let defaults = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaults)

        var now = Date(timeIntervalSince1970: 1_800_800_000)
        let uwbBackend = MockUWBBackend()
        let wifiBackend = LoopbackWiFiBulkBackend()
        let loraBackend = MockLoRaBackend()

        let uwb = UWBRangingService(backend: uwbBackend, now: { now }, userDefaults: defaults)
        let wifi = WiFiBulkTransferService(backend: wifiBackend, now: { now }, userDefaults: defaults)
        let lora = LoRaBridgeService(backend: loraBackend, now: { now }, userDefaults: defaults)
        lora.scheduleDrain = { _, _ in }
        let coordinator = TriBandRadioCoordinator(uwbService: uwb, wifiBulkService: wifi, loraBridgeService: lora)

        let transport = MockTriBandTransport()
        coordinator.configure(
            transport: transport,
            localFingerprint: { String(repeating: "a", count: 64) },
            isPeerBlocked: { _ in false },
            hasEstablishedNoiseSession: { _ in true },
            peerFingerprint: { _ in String(repeating: "b", count: 64) },
            onPeerVerifiedByUWB: { _, _ in true }
        )

        lora.setEnabled(true)
        lora.setRegionPreset(.longFast) // 6 frames/min budget
        lora.connectToRadio(deviceID: "radio-stealth")
        #expect(lora.shouldAdvertiseCapability)
        #expect(transport.advertised.contains(.loraBridge))

        // Fill the 6-frame/min budget and leave a 7th packet queued in RAM.
        for i in 0..<7 {
            let pkt = BitchatPacket(
                type: MessageType.groupMessage.rawValue,
                senderID: Data([1, 2, 3, 4, 5, 6, 7, 8]),
                recipientID: nil,
                timestamp: UInt64(1_800_800_000_000 + i),
                payload: Data("crew-sos-\(i)".utf8),
                signature: nil,
                ttl: 5
            )
            #expect(lora.enqueueForLoRaBridge(pkt))
        }
        #expect(lora.pendingOutboundCount == 1)

        // Enter Stealth Mode -> LoRa MUST disable, disconnect, clear queued traffic,
        // and withdraw `.loraBridge` from BLE capability advertisements.
        PrivacyModeSettings.setMode(.stealth, in: defaults)
        coordinator.refreshForPrivacyMode()

        #expect(!TriBandRadioSettings.isLoRaBridgeEnabled(in: defaults))
        #expect(TriBandRadioSettings.storedLoRaBridgeEnabled(in: defaults))
        #expect(!lora.isEnabled)
        #expect(!lora.shouldAdvertiseCapability)
        #expect(!transport.advertised.contains(.loraBridge))
        #expect(loraBackend.didDisconnect)
        #expect(lora.pendingOutboundCount == 0)

        // Attempting to re-enable while in Stealth Mode stays suppressed.
        lora.setEnabled(true)
        #expect(!lora.isEnabled)
        #expect(!transport.advertised.contains(.loraBridge))

        // Returning to Everyday Mode restores the stored preference without re-connecting
        // or transmitting pre-Stealth queued packets.
        now = now.addingTimeInterval(120)
        PrivacyModeSettings.setMode(.everyday, in: defaults)
        coordinator.refreshForPrivacyMode()
        #expect(lora.isEnabled)
        #expect(!lora.connectionState.isConnected)
        #expect(!transport.advertised.contains(.loraBridge))
        #expect(lora.pendingOutboundCount == 0)
    }

    @Test func reloadIdentityAfterRestoreTearsDownActiveTriBandSessionsWhilePreservingPreferences() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let defaults = makeIsolatedDefaults()
            PrivacyModeSettings.setMode(.everyday, in: defaults)

            let uwbBackend = MockUWBBackend()
            let wifiBackend = LoopbackWiFiBulkBackend()
            wifiBackend.stallReceiveForever = true
            let loraBackend = MockLoRaBackend()

            let uwb = UWBRangingService(backend: uwbBackend, userDefaults: defaults)
            let wifi = WiFiBulkTransferService(backend: wifiBackend, userDefaults: defaults)
            let lora = LoRaBridgeService(backend: loraBackend, userDefaults: defaults)
            lora.scheduleDrain = { _, _ in }
            let coordinator = TriBandRadioCoordinator(uwbService: uwb, wifiBulkService: wifi, loraBridgeService: lora)

            let transport = MockTriBandTransport()
            coordinator.configure(
                transport: transport,
                localFingerprint: { String(repeating: "1", count: 64) },
                isPeerBlocked: { _ in false },
                isPeerAuthorizedForWiFiBulk: { _ in true },
                hasEstablishedNoiseSession: { _ in true },
                peerFingerprint: { _ in String(repeating: "2", count: 64) },
                onPeerVerifiedByUWB: { _, _ in true }
            )

            uwb.setEnabled(true)
            wifi.setEnabled(true)
            lora.setEnabled(true)
            lora.connectToRadio(deviceID: "radio-restore")

            let peer = PeerID(str: "0102030405060708")
            #expect(uwb.startCrewRanging(with: peer, groupID: Data(repeating: 0x05, count: 16)))
            #expect(!uwb.activeSessionPeers.isEmpty)

            // Start an in-flight inbound P2P Wi-Fi transfer and saturate LoRa + 1 queued frame.
            let offer = try #require(WiFiBulkOfferPayload(
                transferID: "restore-wifi-tx",
                serviceToken: "bc-restore01020304",
                transportKind: .awdlBonjour,
                payloadSize: 32_768,
                payloadSHA256: Data(repeating: 0xAA, count: 32),
                transferKey: Data(repeating: 0xBB, count: 32)
            ))
            wifi.handleInboundOfferPayload(offer.encode(), from: peer)
            #expect(wifi.activeTransferCount == 1)

            for i in 0..<7 {
                let pkt = BitchatPacket(
                    type: MessageType.groupMessage.rawValue,
                    senderID: Data([9, 9, 9, 9, 9, 9, 9, 9]),
                    recipientID: nil,
                    timestamp: UInt64(1_800_900_000_000 + i),
                    payload: Data("old-persona-\(i)".utf8),
                    signature: nil,
                    ttl: 5
                )
                #expect(lora.enqueueForLoRaBridge(pkt))
            }
            #expect(lora.pendingOutboundCount == 1)
            #expect(lora.packetsBridgedOutbound == 6)

            // Wire PrivateConversationModel with this isolated TriBandRadioCoordinator and replace identity.
            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityManager = MockIdentityManager(keychain)
            let mockMesh = MockTransport()
            let locationManager = LocationChannelManager(storage: defaults)

            let identityA = try NostrIdentity.generate()
            let identityB = try NostrIdentity.generate()
            _ = try idBridge.importNostrIdentity(identityA)

            let viewModel = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: identityManager,
                transport: mockMesh,
                locationManager: locationManager,
                userDefaults: defaults,
                panicNetworkLifecycle: .noop
            )
            let model = PrivateConversationModel(
                chatViewModel: viewModel,
                conversations: viewModel.conversations,
                nostrIdentityBridge: idBridge,
                triBandRadioCoordinator: coordinator,
                hasLinkedDevicesProvider: { false }
            )

            // Re-importing the SAME identity leaves active Tri-Band sessions intact.
            model.reloadIdentityAfterRestore(previousNostrIdentity: identityA)
            #expect(!uwb.activeSessionPeers.isEmpty)
            #expect(wifi.activeTransferCount == 1)
            #expect(lora.pendingOutboundCount == 1)

            // Replacing with a DIFFERENT identity clears active UWB/Wi-Fi sessions and queued LoRa traffic
            // from the old persona while preserving the user's radio enablement preferences.
            _ = try idBridge.importNostrIdentity(identityB)
            model.reloadIdentityAfterRestore(previousNostrIdentity: identityA)

            #expect(uwb.activeSessionPeers.isEmpty)
            #expect(uwb.activeSamples.isEmpty)
            #expect(wifi.activeTransferCount == 0)
            #expect(lora.pendingOutboundCount == 0)
            #expect(lora.packetsBridgedOutbound == 0)
            #expect(uwb.isEnabled)
            #expect(wifi.isEnabled)
            #expect(lora.isEnabled)
        }
    }

    @Test func handlePeerBlockedStopsUWBCancelsWiFiBulkAndClearsBlockedCrewRadarSample() async {
        let defaults = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaults)

        let uwbBackend = MockUWBBackend()
        let wifiBackend = LoopbackWiFiBulkBackend()
        let coordGate = ListenerStartGate(pausing: ["coord-bob-tx"])
        defer { coordGate.releaseAll() }
        wifiBackend.beforeListenerStartReturn = { await coordGate.waitIfPaused(transferID: $0) }
        let loraBackend = MockLoRaBackend()

        let fixedNow = Date(timeIntervalSince1970: 1_765_000_000)
        let uwb = UWBRangingService(backend: uwbBackend, now: { fixedNow }, userDefaults: defaults)
        let wifi = WiFiBulkTransferService(
            backend: wifiBackend,
            now: { fixedNow },
            userDefaults: defaults,
            offerTimeoutSeconds: 30.0,
            transferTimeoutSeconds: 30.0
        )
        let lora = LoRaBridgeService(backend: loraBackend, userDefaults: defaults)
        let radarStore = CrewRadarStore(now: { fixedNow })
        let coordinator = TriBandRadioCoordinator(
            uwbService: uwb,
            wifiBulkService: wifi,
            loraBridgeService: lora,
            crewRadarStore: radarStore
        )

        let bobKey = Data(repeating: 0xBB, count: 32)
        let carolKey = Data(repeating: 0xCC, count: 32)
        let bobFull = PeerID(hexData: bobKey)
        let bobShort = bobFull.toShort()
        let carolShort = PeerID(hexData: carolKey).toShort()
        let bobFP = bobKey.sha256Fingerprint()
        let carolFP = carolKey.sha256Fingerprint()

        var blockedPeers: Set<PeerID> = []
        let transport = MockTriBandTransport()
        transport.peerCapabilities[bobShort] = [.uwbRanging, .wifiBulk]
        transport.peerCapabilities[carolShort] = [.uwbRanging, .wifiBulk]

        var blockedCancelledIDs: [String] = []
        coordinator.configure(
            transport: transport,
            localFingerprint: { String(repeating: "a", count: 64) },
            isPeerBlocked: { blockedPeers.contains($0.toShort()) },
            hasEstablishedNoiseSession: { _ in true },
            peerFingerprint: { peerID in
                switch peerID.toShort() {
                case bobShort: return bobFP
                case carolShort: return carolFP
                default: return nil
                }
            },
            onPeerVerifiedByUWB: { _, _ in true },
            onBlockedOutboundTransferCancelled: { transferID in
                blockedCancelledIDs.append(transferID)
            }
        )

        uwb.setEnabled(true)
        wifi.setEnabled(true)

        let groupID = Data(repeating: 0x77, count: 16)
        #expect(uwb.startCrewRanging(with: bobShort, groupID: groupID))
        #expect(uwb.startCrewRanging(with: carolShort, groupID: groupID))
        uwbBackend.emitSample(for: bobShort, distance: 1.5)
        uwbBackend.emitSample(for: carolShort, distance: 3.0)
        #expect(radarStore.activeUWBSample(forFingerprint: bobFP)?.distanceMeters == 1.5)
        #expect(radarStore.activeUWBSample(forFingerprint: carolFP)?.distanceMeters == 3.0)

        let filePacket = BitchatFilePacket(
            fileName: "photo.jpg",
            fileSize: 24_000,
            mimeType: "image/jpeg",
            content: Data(repeating: 0x2A, count: 24_000)
        )
        var bobFallback = false
        let startedCoord = wifi.startBulkSend(
            filePacket,
            to: bobShort,
            transferID: "coord-bob-tx",
            onFallbackToBLE: { bobFallback = true }
        )
        #expect(startedCoord)
        let listenerStarted = await TestHelpers.waitUntil({
            coordGate.hasEntered("coord-bob-tx")
        })
        #expect(listenerStarted)

        let uwbCountBeforeBlock = transport.sentUWB.count
        blockedPeers.insert(bobShort)
        // Call with full 64-hex PeerID to verify alias normalization clears short-keyed sessions and radar samples.
        let returnedCancelledIDs = coordinator.handlePeerBlocked(bobFull)
        coordGate.release("coord-bob-tx")

        #expect(returnedCancelledIDs == ["coord-bob-tx"])
        #expect(blockedCancelledIDs == ["coord-bob-tx"])

        #expect(!uwb.activeSessionPeers.contains(bobShort))
        #expect(uwb.activeSessionPeers.contains(carolShort))
        #expect(transport.sentUWB.count == uwbCountBeforeBlock)
        #expect(transport.cancelledPendingPayloads == [bobShort])
        #expect(wifi.activeTransferCount == 0)
        #expect(wifiBackend.cancelledTransferIDs.contains("coord-bob-tx"))
        #expect(!bobFallback)
        #expect(radarStore.activeUWBSample(forFingerprint: bobFP) == nil)
        #expect(radarStore.activeUWBSample(forFingerprint: carolFP)?.distanceMeters == 3.0)

        // Verify `BLENoiseSessionQueues.removeTriBandPayloads` strips Tri-Band control payloads
        // for the blocked peer without dropping unrelated peers or non-Tri-Band control messages.
        var queues = BLENoiseSessionQueues()
        queues.appendTypedPayload(NoisePayload(type: .uwbHandshake, data: Data([0x01])).encode(), for: bobShort)
        queues.appendTypedPayload(NoisePayload(type: .wifiBulkOffer, data: Data([0x02])).encode(), for: bobShort)
        queues.appendTypedPayload(NoisePayload(type: .wifiBulkAccept, data: Data([0x03])).encode(), for: bobShort)
        queues.appendTypedPayload(NoisePayload(type: .readReceipt, data: Data([0x04])).encode(), for: bobShort)
        queues.appendTypedPayload(NoisePayload(type: .uwbHandshake, data: Data([0x05])).encode(), for: carolShort)

        queues.removeTriBandPayloads(for: bobFull)
        let remainingBob = queues.takeTypedPayloads(for: bobShort)
        #expect(remainingBob.count == 1)
        #expect(remainingBob.first?.payload.first == NoisePayloadType.readReceipt.rawValue)
        #expect(queues.takeTypedPayloads(for: carolShort).count == 1)
    }

    @Test func chatViewModelMeshBlockAndCommandBlockTriggerTriBandTeardown() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let suite = "chat.triband.block.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defaults.removePersistentDomain(forName: suite)
            defer {
                TriBandRadioCoordinator.shared.resetForPanic()
                TransferProgressManager.shared.resetForPanic()
                CrewRadarStore.shared.wipe()
                defaults.removePersistentDomain(forName: suite)
            }

            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityManager = MockIdentityManager(keychain)
            let transport = MockTransport()
            let viewModel = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: identityManager,
                transport: transport,
                locationManager: LocationChannelManager(storage: defaults),
                userDefaults: defaults,
                panicMediaWipe: {}
            )

            let bobID = PeerID(str: "bbbbbbbbbbbbbbbb")
            let carolID = PeerID(str: "cccccccccccccccc")
            let bobFP = String(repeating: "b", count: 64)
            let carolFP = String(repeating: "c", count: 64)

            transport.peerFingerprints[bobID] = bobFP
            transport.peerFingerprints[carolID] = carolFP
            transport.privateMediaPolicies[bobID] = .encrypted
            transport.privateMediaPolicies[carolID] = .encrypted
            transport.privateMediaReceiptSessionGenerations[bobID] = UUID()
            transport.privateMediaReceiptSessionGenerations[carolID] = UUID()
            transport.simulateConnect(bobID, nickname: "bob")
            transport.simulateConnect(carolID, nickname: "carol")

            let peersLoaded = await TestHelpers.waitUntil({
                viewModel.getPeerIDForNickname("bob") == bobID
                    && viewModel.getPeerIDForNickname("carol") == carolID
            })
            #expect(peersLoaded)

            let triBandTransport = MockTriBandTransport()
            triBandTransport.peerCapabilities[bobID] = [.wifiBulk]
            triBandTransport.peerCapabilities[carolID] = [.wifiBulk]
            TriBandRadioCoordinator.shared.configure(
                transport: triBandTransport,
                localFingerprint: { String(repeating: "a", count: 64) },
                isPeerBlocked: { [weak viewModel] peerID in
                    viewModel?.isPeerBlocked(peerID) ?? false
                },
                hasEstablishedNoiseSession: { [weak viewModel] peerID in
                    viewModel?.hasEstablishedNoiseSession(with: peerID) ?? false
                },
                peerFingerprint: { [weak viewModel] peerID in
                    viewModel?.getFingerprint(for: peerID)
                },
                onPeerVerifiedByUWB: { [weak viewModel] peerID, confirmedFingerprint in
                    viewModel?.verificationCoordinator.verifyAuthenticatedFingerprint(
                        confirmedFingerprint,
                        for: peerID
                    ) ?? false
                },
                onBlockedOutboundTransferCancelled: { [weak viewModel] transferID in
                    viewModel?.failBlockedWiFiMediaTransfers([transferID])
                }
            )

            let t1 = Date()
            CrewRadarStore.shared.recordUWBSample(
                UWBRangingSample(peerID: bobID, distanceMeters: 1.4, direction: nil, timestamp: t1),
                forFingerprint: bobFP
            )
            CrewRadarStore.shared.recordUWBSample(
                UWBRangingSample(peerID: carolID, distanceMeters: 2.8, direction: nil, timestamp: t1),
                forFingerprint: carolFP
            )

            // 1. UI mesh block (`setMeshPeerBlocked(..., blocked: true, ...)`) clears Bob's UWB radar sample
            //    and queued Tri-Band control payloads without disturbing Carol.
            viewModel.blockMeshPeer(peerID: bobID, displayName: "bob")
            #expect(identityManager.isBlocked(fingerprint: bobFP))
            #expect(CrewRadarStore.shared.activeUWBSample(forFingerprint: bobFP) == nil)
            #expect(CrewRadarStore.shared.activeUWBSample(forFingerprint: carolFP) != nil)
            #expect(triBandTransport.cancelledPendingPayloads.contains(bobID))

            // 2. Unblocking Bob does not disturb Carol's radar sample, and `/block @bob`
            //    via CommandProcessor (`blockUser`) also triggers Tri-Band teardown.
            viewModel.unblockMeshPeer(peerID: bobID, displayName: "bob")
            #expect(!identityManager.isBlocked(fingerprint: bobFP))
            #expect(CrewRadarStore.shared.activeUWBSample(forFingerprint: carolFP) != nil)

            let t2 = Date()
            CrewRadarStore.shared.recordUWBSample(
                UWBRangingSample(peerID: bobID, distanceMeters: 1.9, direction: nil, timestamp: t2),
                forFingerprint: bobFP
            )
            CrewRadarStore.shared.recordUWBSample(
                UWBRangingSample(peerID: carolID, distanceMeters: 2.8, direction: nil, timestamp: t2),
                forFingerprint: carolFP
            )
            let result = viewModel.commandProcessor.process("/block @bob")
            if case .success = result {
            } else {
                Issue.record("Expected /block @bob to succeed, got \(result)")
            }
            #expect(identityManager.isBlocked(fingerprint: bobFP))
            #expect(CrewRadarStore.shared.activeUWBSample(forFingerprint: bobFP) == nil)
            #expect(CrewRadarStore.shared.activeUWBSample(forFingerprint: carolFP) != nil)

            // 3. Outbound Wi-Fi Bulk transfers (both retained `<= 4 MiB` and unretained) fail cleanly
            //    on peer block: unretained bubbles are NOT deleted, retained retry records do NOT fire
            //    over BLE on reconnect/re-auth (while blocked OR after unblock), and Carol stays active.
            viewModel.unblockMeshPeer(peerID: bobID, displayName: "bob")
            let wifiDefaults = makeIsolatedDefaults()
            PrivacyModeSettings.setMode(.everyday, in: wifiDefaults)
            let wifiBackend = LoopbackWiFiBulkBackend()
            let vmBlockGate = ListenerStartGate(pausing: [
                "tx-bob-wifi-retained",
                "tx-bob-wifi-unretained",
                "tx-carol-wifi-retained"
            ])
            defer { vmBlockGate.releaseAll() }
            wifiBackend.beforeListenerStartReturn = { await vmBlockGate.waitIfPaused(transferID: $0) }
            let wifi = WiFiBulkTransferService(
                backend: wifiBackend,
                userDefaults: wifiDefaults,
                offerTimeoutSeconds: 30.0,
                transferTimeoutSeconds: 30.0,
                transferProgressManager: .shared
            )
            wifi.setEnabled(true)
            let coordinator = TriBandRadioCoordinator(
                uwbService: UWBRangingService(backend: MockUWBBackend(), userDefaults: wifiDefaults),
                wifiBulkService: wifi,
                loraBridgeService: LoRaBridgeService(backend: MockLoRaBackend(), userDefaults: wifiDefaults),
                crewRadarStore: CrewRadarStore()
            )
            coordinator.configure(
                transport: triBandTransport,
                localFingerprint: { String(repeating: "a", count: 64) },
                isPeerBlocked: { [weak viewModel] peerID in
                    viewModel?.isPeerBlocked(peerID) ?? false
                },
                hasEstablishedNoiseSession: { [weak viewModel] peerID in
                    viewModel?.hasEstablishedNoiseSession(with: peerID) ?? false
                },
                peerFingerprint: { [weak viewModel] peerID in
                    viewModel?.getFingerprint(for: peerID)
                },
                onPeerVerifiedByUWB: { _, _ in true },
                onBlockedOutboundTransferCancelled: { [weak viewModel] transferID in
                    viewModel?.failBlockedWiFiMediaTransfers([transferID])
                }
            )

            let bobRetainedFile = "img_\(UUID().uuidString).jpg"
            let carolRetainedFile = "img_\(UUID().uuidString).jpg"
            let bobRetainedPacket = BitchatFilePacket(
                fileName: bobRetainedFile,
                fileSize: 20_000,
                mimeType: "image/jpeg",
                content: Data(repeating: 0x7E, count: 20_000)
            )
            let bobUnretainedPacket = BitchatFilePacket(
                fileName: "unretained.bin",
                fileSize: 20_000,
                mimeType: "application/octet-stream",
                content: Data(repeating: 0x7C, count: 20_000)
            )
            let carolPacket = BitchatFilePacket(
                fileName: carolRetainedFile,
                fileSize: 20_000,
                mimeType: "image/jpeg",
                content: Data(repeating: 0x7F, count: 20_000)
            )
            let bobRetainedMsgID = try #require(PrivateMediaMessageIdentity.stableID(
                for: bobRetainedPacket,
                senderPeerID: viewModel.myPeerID,
                recipientPeerID: bobID
            ))
            let carolMsgID = try #require(PrivateMediaMessageIdentity.stableID(
                for: carolPacket,
                senderPeerID: viewModel.myPeerID,
                recipientPeerID: carolID
            ))
            let bobUnretainedMsgID = "msg-bob-wifi-unretained"
            let bobRetainedTxID = "tx-bob-wifi-retained"
            let bobUnretainedTxID = "tx-bob-wifi-unretained"
            let carolTxID = "tx-carol-wifi-retained"

            viewModel.seedPrivateChat([
                BitchatMessage(
                    id: bobRetainedMsgID,
                    sender: viewModel.nickname,
                    content: "[IMAGE] \(bobRetainedFile)",
                    timestamp: Date(),
                    isRelay: false,
                    isPrivate: true,
                    recipientNickname: "bob",
                    senderPeerID: viewModel.myPeerID,
                    deliveryStatus: .sending
                ),
                BitchatMessage(
                    id: bobUnretainedMsgID,
                    sender: viewModel.nickname,
                    content: "[FILE] unretained.bin",
                    timestamp: Date(),
                    isRelay: false,
                    isPrivate: true,
                    recipientNickname: "bob",
                    senderPeerID: viewModel.myPeerID,
                    deliveryStatus: .sending
                )
            ], for: bobID)
            viewModel.seedPrivateChat([
                BitchatMessage(
                    id: carolMsgID,
                    sender: viewModel.nickname,
                    content: "[IMAGE] \(carolRetainedFile)",
                    timestamp: Date(),
                    isRelay: false,
                    isPrivate: true,
                    recipientNickname: "carol",
                    senderPeerID: viewModel.myPeerID,
                    deliveryStatus: .sending
                )
            ], for: carolID)

            viewModel.mediaTransferCoordinator.registerTransfer(transferId: bobRetainedTxID, messageID: bobRetainedMsgID)
            viewModel.mediaTransferCoordinator.retainForReconnectRetryIfEligible(
                bobRetainedPacket,
                peerID: bobID,
                messageID: bobRetainedMsgID,
                activeTransferID: bobRetainedTxID
            )
            viewModel.mediaTransferCoordinator.registerTransfer(transferId: bobUnretainedTxID, messageID: bobUnretainedMsgID)
            viewModel.mediaTransferCoordinator.registerTransfer(transferId: carolTxID, messageID: carolMsgID)
            viewModel.mediaTransferCoordinator.retainForReconnectRetryIfEligible(
                carolPacket,
                peerID: carolID,
                messageID: carolMsgID,
                activeTransferID: carolTxID
            )

            var bobFallback = false
            let startedRetained = wifi.startBulkSend(bobRetainedPacket, to: bobID, transferID: bobRetainedTxID, onFallbackToBLE: { bobFallback = true })
            let startedUnretained = wifi.startBulkSend(bobUnretainedPacket, to: bobID, transferID: bobUnretainedTxID, onFallbackToBLE: { bobFallback = true })
            let startedCarolPeer = wifi.startBulkSend(carolPacket, to: carolID, transferID: carolTxID, onFallbackToBLE: {})
            #expect(startedRetained)
            #expect(startedUnretained)
            #expect(startedCarolPeer)

            let progressActive = await TestHelpers.waitUntil({
                if case .partiallyDelivered = viewModel.privateChats[bobID]?.first(where: { $0.id == bobRetainedMsgID })?.deliveryStatus,
                   case .partiallyDelivered = viewModel.privateChats[bobID]?.first(where: { $0.id == bobUnretainedMsgID })?.deliveryStatus {
                    return TransferProgressManager.shared.snapshot(id: bobRetainedTxID) != nil
                        && TransferProgressManager.shared.snapshot(id: bobUnretainedTxID) != nil
                        && TransferProgressManager.shared.snapshot(id: carolTxID) != nil
                }
                return false
            })
            #expect(progressActive)

            let cancelledLock = OSAllocatedUnfairLock(initialState: Set<String>())
            let cancelSink = TransferProgressManager.shared.publisher
                .receive(on: DispatchQueue.main)
                .sink { event in
                    if case .cancelled(let id, _, _) = event {
                        cancelledLock.withLock { _ = $0.insert(id) }
                    }
                }
            defer { cancelSink.cancel() }

            viewModel.blockMeshPeer(peerID: bobID, displayName: "bob")
            let cancelledFromCoordinator = coordinator.handlePeerBlocked(bobID)
            #expect(Set(cancelledFromCoordinator) == [bobRetainedTxID, bobUnretainedTxID])
            #expect(!bobFallback)

            // Wait for TransferProgressManager's async `.cancelled` events to drain through DispatchQueue.main.
            let cancelledDrained = await TestHelpers.waitUntil({
                cancelledLock.withLock {
                    $0.contains(bobRetainedTxID) && $0.contains(bobUnretainedTxID)
                }
                    && TransferProgressManager.shared.snapshot(id: bobRetainedTxID) == nil
                    && TransferProgressManager.shared.snapshot(id: bobUnretainedTxID) == nil
            })
            #expect(cancelledDrained)
            await Task.yield()

            #expect(viewModel.mediaTransferCoordinator.reconnectRetryRecords[bobRetainedMsgID] == nil)
            #expect(viewModel.mediaTransferCoordinator.messageIDToTransferId[bobRetainedMsgID] == nil)
            #expect(viewModel.mediaTransferCoordinator.messageIDToTransferId[bobUnretainedMsgID] == nil)
            if case .failed = viewModel.privateChats[bobID]?.first(where: { $0.id == bobRetainedMsgID })?.deliveryStatus {
            } else {
                Issue.record("Expected retained Wi-Fi bulk transfer to become .failed on block")
            }
            if case .failed = viewModel.privateChats[bobID]?.first(where: { $0.id == bobUnretainedMsgID })?.deliveryStatus {
            } else {
                Issue.record("Expected unretained Wi-Fi bulk transfer to remain visible as .failed on block")
            }

            // Reconnect/reauth while STILL blocked, and after unblock within 120s, must NOT re-send via BLE.
            transport.privateMediaReceiptSessionGenerations[bobID] = UUID()
            viewModel.mediaTransferCoordinator.peerDidReconnect(bobID)
            viewModel.mediaTransferCoordinator.peerDidAuthenticate(bobID)
            let settledBlocked = await TestHelpers.waitUntil({
                viewModel.mediaTransferCoordinator.peersResolvingReconnectRetry[bobID] == nil
            })
            #expect(settledBlocked)
            #expect(transport.sentPrivateFiles.isEmpty)

            viewModel.unblockMeshPeer(peerID: bobID, displayName: "bob")
            transport.privateMediaReceiptSessionGenerations[bobID] = UUID()
            viewModel.mediaTransferCoordinator.peerDidReconnect(bobID)
            viewModel.mediaTransferCoordinator.peerDidAuthenticate(bobID)
            let settledUnblocked = await TestHelpers.waitUntil({
                viewModel.mediaTransferCoordinator.peersResolvingReconnectRetry[bobID] == nil
            })
            #expect(settledUnblocked)
            #expect(transport.sentPrivateFiles.isEmpty)

            // Carol's Wi-Fi bulk transfer and retained retry state stay intact.
            #expect(viewModel.mediaTransferCoordinator.reconnectRetryRecords[carolMsgID] != nil)
            #expect(viewModel.mediaTransferCoordinator.messageIDToTransferId[carolMsgID] == carolTxID)
            #expect(TransferProgressManager.shared.snapshot(id: carolTxID) != nil)
        }
    }
}
