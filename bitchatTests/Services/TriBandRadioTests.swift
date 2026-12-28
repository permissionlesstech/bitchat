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
    var tokenGenerator: (() -> Data)?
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
        return tokenGenerator?() ?? tokenToReturn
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
    var cancelledPendingPayloads: [PeerID] = []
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

    func cancelPendingTriBandPayloads(for peerID: PeerID) {
        cancelledPendingPayloads.append(peerID)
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

        alice.localFingerprintProvider = { aliceFP }
        alice.peerFingerprintProvider = { _ in bobFP }
        alice.hasEstablishedNoiseSession = { _ in true }
        alice.peerSupportsUWB = { _ in true }
        alice.isPeerAuthorizedForCrewRanging = { _, _ in true }
        bob.localFingerprintProvider = { bobFP }
        bob.peerFingerprintProvider = { _ in aliceFP }
        bob.hasEstablishedNoiseSession = { _ in true }
        bob.peerSupportsUWB = { _ in true }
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
        alice1.peerSupportsUWB = { _ in true }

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
        alice2.peerSupportsUWB = { _ in true }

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
        let bob = UWBRangingService(
            backend: backendB,
            userDefaults: defaultsB,
            tokenExchangeTimeoutSeconds: 0.04
        )
        alice.setEnabled(true)
        bob.setEnabled(true)

        alice.localFingerprintProvider = { aliceFP }
        alice.peerFingerprintProvider = { _ in bobFP }
        alice.hasEstablishedNoiseSession = { _ in true }
        alice.peerSupportsUWB = { _ in true }
        alice.isPeerAuthorizedForProximityVerify = { _ in true }
        bob.localFingerprintProvider = { bobFP }
        bob.peerFingerprintProvider = { _ in aliceFP }
        bob.hasEstablishedNoiseSession = { _ in true }
        bob.peerSupportsUWB = { _ in true }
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
            tokenExchangeTimeoutSeconds: 1.0
        )
        aliceFIFO.setEnabled(true)
        bobFIFO.setEnabled(true)
        aliceFIFO.localFingerprintProvider = { aliceFP }
        aliceFIFO.peerFingerprintProvider = { _ in bobFP }
        aliceFIFO.hasEstablishedNoiseSession = { _ in true }
        aliceFIFO.peerSupportsUWB = { _ in true }
        aliceFIFO.isPeerAuthorizedForProximityVerify = { _ in true }
        bobFIFO.localFingerprintProvider = { bobFP }
        bobFIFO.peerFingerprintProvider = { _ in aliceFP }
        bobFIFO.hasEstablishedNoiseSession = { _ in true }
        bobFIFO.peerSupportsUWB = { _ in true }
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

        while !bToA.isEmpty {
            aliceFIFO.handleInboundHandshakePayload(bToA.removeFirst(), from: bobID)
        }
        while !aToB.isEmpty {
            bobFIFO.handleInboundHandshakePayload(aToB.removeFirst(), from: aliceID)
        }
        #expect(aToB.isEmpty && bToA.isEmpty)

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
        alice.peerSupportsUWB = { _ in true }
        alice.isPeerAuthorizedForProximityVerify = { _ in true }
        bob.localFingerprintProvider = { bobFP }
        bob.peerFingerprintProvider = { _ in aliceFP }
        bob.hasEstablishedNoiseSession = { _ in true }
        bob.peerSupportsUWB = { _ in true }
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
        service.peerSupportsUWB = { _ in true }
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
        let reply = UWBHandshakePayload(
            purpose: .proximityVerify,
            discoveryTokenData: Data("bob-verify-token".utf8),
            challengeNonce: Data(repeating: 0x44, count: 16),
            timestampMs: 1_765_000_000_000
        )!
        service.handleInboundHandshakePayload(reply.encode(), from: bob)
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
        let reply2 = UWBHandshakePayload(
            purpose: .proximityVerify,
            discoveryTokenData: Data("bob-verify-token-2".utf8),
            challengeNonce: Data(repeating: 0x45, count: 16),
            timestampMs: 1_765_000_000_000
        )!
        service.handleInboundHandshakePayload(reply2.encode(), from: bob)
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

    @Test func inboundCrewRadarHandshakeRequiresAuthorizedGroupMembership() throws {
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
        let crewPayload = try #require(UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("stranger-token".utf8),
            groupID: crewGroupID,
            timestampMs: 1_765_000_000_000
        ))
        service.handleInboundHandshakePayload(crewPayload.encode(), from: crewMember)
        #expect(replies.isEmpty)
        #expect(backend.createdPeers.isEmpty)
        #expect(backend.ranPeers.isEmpty)

        // Wire authorization for `crewMember` in `crewGroupID` only.
        service.isPeerAuthorizedForCrewRanging = { peer, groupID in
            peer == crewMember && groupID == crewGroupID
        }

        // 2. Crew Radar payload with missing groupID is rejected even from a crew member.
        let missingGroupPayload = try #require(UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("missing-group-token".utf8),
            groupID: nil,
            timestampMs: 1_765_000_000_000
        ))
        service.handleInboundHandshakePayload(missingGroupPayload.encode(), from: crewMember)
        #expect(replies.isEmpty)
        #expect(backend.ranPeers.isEmpty)

        // 3. Non-member Noise peer claiming our real groupID is rejected.
        service.handleInboundHandshakePayload(crewPayload.encode(), from: stranger)
        #expect(replies.isEmpty)
        #expect(backend.ranPeers.isEmpty)

        // 4. Member claiming a different groupID they are not in is rejected.
        let wrongGroupPayload = try #require(UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("wrong-group-token".utf8),
            groupID: otherGroupID,
            timestampMs: 1_765_000_000_000
        ))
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

    @Test func unauthorizedCrewRadarCannotPivotExistingProximityVerifySession() throws {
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
        service.isPeerAuthorizedForCrewRanging = { _, _ in false }

        #expect(service.startProximityVerification(with: peer))
        let verifyReply = try #require(UWBHandshakePayload(
            purpose: .proximityVerify,
            discoveryTokenData: Data("peer-verify-token".utf8),
            challengeNonce: Data(repeating: 0x33, count: 16),
            timestampMs: 1_765_000_000_000
        ))
        service.handleInboundHandshakePayload(verifyReply.encode(), from: peer)
        #expect(sent.count == 1)
        #expect(backend.ranPeers.count == 1)
        let stateBeforePivot = service.verificationState

        let pivotWithGroup = try #require(UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("pivot-crew-token-1".utf8),
            groupID: Data(repeating: 0x77, count: 16),
            timestampMs: 1_765_000_001_000
        ))
        let pivotWithoutGroup = try #require(UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("pivot-crew-token-2".utf8),
            groupID: nil,
            timestampMs: 1_765_000_002_000
        ))
        service.handleInboundHandshakePayload(pivotWithGroup.encode(), from: peer)
        service.handleInboundHandshakePayload(pivotWithoutGroup.encode(), from: peer)

        #expect(sent.count == 1)
        #expect(backend.ranPeers.count == 1)
        #expect(service.verificationState == stateBeforePivot)
    }

    @Test func subcaseAPurposeCheckProtectsAwaitingProximityVerifyAndUpgradesAwaitingCrewRadar() throws {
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
        service.isPeerAuthorizedForCrewRanging = { incomingPeer, gid in
            incomingPeer == peer && gid == crewGroupID
        }

        // Direction 1: Awaiting Point-to-Verify reply ignores authorized Crew Radar and converges on verify reply.
        #expect(service.startProximityVerification(with: peer))
        #expect(service.verificationState == .awaitingToken(peerID: peer))
        #expect(sent.count == 1)

        let crewHandshake = try #require(UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("crew-token".utf8),
            groupID: crewGroupID,
            timestampMs: 1_765_000_000_000
        ))
        service.handleInboundHandshakePayload(crewHandshake.encode(), from: peer)
        #expect(service.verificationState == .awaitingToken(peerID: peer))
        #expect(backend.ranPeers.isEmpty)
        #expect(sent.count == 1)

        let verifyReply = try #require(UWBHandshakePayload(
            purpose: .proximityVerify,
            discoveryTokenData: Data("verify-token".utf8),
            challengeNonce: Data(repeating: 0x44, count: 16),
            timestampMs: 1_765_000_001_000
        ))
        service.handleInboundHandshakePayload(verifyReply.encode(), from: peer)
        #expect(backend.ranPeers.count == 1)
        if case .ranging(peerID: peer, _, _, _) = service.verificationState {
            // Expected
        } else {
            Issue.record("Expected ranging state after verify reply, got \(service.verificationState)")
        }

        // Direction 2: Awaiting Crew Radar reply must upgrade to inbound Point-to-Verify and reciprocate
        // a responder nonce instead of swallowing it in Subcase A.
        service.stopAllSessions(notifyPeers: false)
        sent.removeAll()
        #expect(service.startCrewRanging(with: peer, groupID: crewGroupID))
        #expect(sent.count == 1)
        let peerNonce = Data(repeating: 0x88, count: 16)
        let inboundVerify = try #require(UWBHandshakePayload(
            purpose: .proximityVerify,
            discoveryTokenData: Data("peer-verify-upgrade".utf8),
            challengeNonce: peerNonce,
            timestampMs: 1_765_000_002_000
        ))
        service.handleInboundHandshakePayload(inboundVerify.encode(), from: peer)
        #expect(sent.count == 2)
        let decodedReply = try #require(UWBHandshakePayload.decode(sent[1]))
        #expect(decodedReply.purpose == .proximityVerify)
        #expect(decodedReply.challengeNonce != nil)
        #expect(decodedReply.inReplyToNonce == peerNonce)
        if case .ranging(peerID: peer, _, _, _) = service.verificationState {
            // Expected
        } else {
            Issue.record("Expected upgrade from awaiting crewRadar to proximityVerify .ranging, got \(service.verificationState)")
        }
    }

    @Test func simultaneousCrossGroupCrewRadarExchangesConvergeInBoundedMessages() throws {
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
        alice.isPeerAuthorizedForCrewRanging = { peer, gid in peer == bobID && sharedGroups.contains(gid) }
        bob.hasEstablishedNoiseSession = { _ in true }
        bob.peerSupportsUWB = { _ in true }
        bob.isPeerAuthorizedForCrewRanging = { peer, gid in peer == aliceID && sharedGroups.contains(gid) }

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

        // 1. Simultaneous crossing starts (different mutually authorized groups) converge cleanly:
        //    each side runs NISession once and sends one nonce-matched reply, which terminates
        //    without re-running or echoing (4 total messages, zero loop).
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
        #expect(deliveries == 4)
        #expect(aToBCount == 2)
        #expect(bToACount == 2)
        #expect(backendA.ranPeers.count == 1)
        #expect(backendB.ranPeers.count == 1)
        #expect(backendA.ranPeers.first?.1 == Data("bob-crew-token".utf8))
        #expect(backendB.ranPeers.first?.1 == Data("alice-crew-token".utf8))

        // Duplicate same-token follow-up (with or without challengeNonce) must not echo or re-run.
        let sameTokenOtherGroup = try #require(UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("bob-crew-token".utf8),
            challengeNonce: Data(repeating: 0xAA, count: 16),
            groupID: group1,
            timestampMs: 1_765_000_005_000
        ))
        alice.handleInboundHandshakePayload(sameTokenOtherGroup.encode(), from: bobID)
        #expect(queue.isEmpty)
        #expect(aToBCount == 2)
        #expect(backendA.ranPeers.count == 1)

        // 2. Normal one-sided start terminates in exactly two messages (initiation + nonce-matched reply).
        alice.stopAllSessions(notifyPeers: false)
        bob.stopAllSessions(notifyPeers: false)
        aToBCount = 0
        bToACount = 0
        #expect(alice.startCrewRanging(with: bobID, groupID: group1))
        deliveries = 0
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

        // 3. Legacy peer omitting challengeNonce while we are awaiting: we run its token and
        //    send one reciprocal reply (inReplyToNonce: nil) so late-opening legacy peers also
        //    converge; if the legacy peer already holds our token its Subcase B ignores duplicates.
        alice.stopAllSessions(notifyPeers: false)
        queue.removeAll()
        aToBCount = 0
        #expect(alice.startCrewRanging(with: bobID, groupID: group1))
        #expect(aToBCount == 1)
        queue.removeAll()
        let legacyInit = try #require(UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("legacy-bob-token".utf8),
            challengeNonce: nil,
            inReplyToNonce: nil,
            groupID: group1,
            timestampMs: 1_765_000_006_000
        ))
        alice.handleInboundHandshakePayload(legacyInit.encode(), from: bobID)
        #expect(queue.count == 1)
        #expect(aToBCount == 2)
        let legacyReply = try #require(UWBHandshakePayload.decode(queue[0].1))
        #expect(legacyReply.purpose == .crewRadar)
        #expect(legacyReply.discoveryTokenData == Data("alice-crew-token".utf8))
        #expect(legacyReply.groupID == group1)
        #expect(legacyReply.inReplyToNonce == nil)
        #expect(backendA.ranPeers.last?.1 == Data("legacy-bob-token".utf8))
    }

    @Test func mixedVersionLegacyCrewRadarConvergesInBothDirectionsAndCancelsRetryOnTeardown() async throws {
        // Faithfully simulates a pre-nonce-recovery peer (`18cfe41` behavior):
        // - outbound `.crewRadar` omits `challengeNonce`
        // - awaiting Subcase A (`remoteToken == nil`) consumes an inbound token without replying
        // - active Subcase B (`remoteToken != nil`) replies with `inReplyToNonce: payload.challengeNonce`
        //   when `discoveryTokenData` changes, and drops duplicate tokens.
        @MainActor
        final class LegacyCrewRadarPeer {
            let localToken: Data
            var remoteToken: Data?
            var hasSession = false
            var authorizedGroups: Set<Data>
            var ranTokens: [Data] = []
            var sentPayloads: [Data] = []
            var onSend: ((Data) -> Void)?

            init(localToken: Data, authorizedGroups: Set<Data>) {
                self.localToken = localToken
                self.authorizedGroups = authorizedGroups
            }

            func start(groupID: Data, timestampMs: UInt64) throws {
                hasSession = true
                remoteToken = nil
                let payload = try #require(UWBHandshakePayload(
                    purpose: .crewRadar,
                    discoveryTokenData: localToken,
                    challengeNonce: nil,
                    inReplyToNonce: nil,
                    groupID: groupID,
                    timestampMs: timestampMs
                ))
                let encoded = payload.encode()
                sentPayloads.append(encoded)
                onSend?(encoded)
            }

            func receive(_ raw: Data, timestampMs: UInt64) {
                guard let payload = UWBHandshakePayload.decode(raw),
                      payload.purpose == .crewRadar,
                      let groupID = payload.groupID,
                      authorizedGroups.contains(groupID) else {
                    return
                }
                if hasSession {
                    if remoteToken == nil {
                        // Legacy Subcase A: runs remote token without sending a reply.
                        remoteToken = payload.discoveryTokenData
                        ranTokens.append(payload.discoveryTokenData)
                        return
                    }
                    // Legacy Subcase B: reciprocates only on a fresh discovery token with inReplyToNonce == nil.
                    guard payload.inReplyToNonce == nil,
                          remoteToken != payload.discoveryTokenData else {
                        return
                    }
                    remoteToken = payload.discoveryTokenData
                    ranTokens.append(payload.discoveryTokenData)
                } else {
                    hasSession = true
                    remoteToken = payload.discoveryTokenData
                    ranTokens.append(payload.discoveryTokenData)
                }
                if let reply = UWBHandshakePayload(
                    purpose: .crewRadar,
                    discoveryTokenData: localToken,
                    challengeNonce: nil,
                    inReplyToNonce: payload.challengeNonce,
                    groupID: groupID,
                    timestampMs: timestampMs
                ) {
                    let encoded = reply.encode()
                    sentPayloads.append(encoded)
                    onSend?(encoded)
                }
            }
        }

        let legacyID = PeerID(str: "aaaaaaaaaaaaaaaa")
        let groupID = Data(repeating: 0x45, count: 16)

        // 1. Legacy peer opens first (updated peer refuses before consent); updated peer opens once
        //    later -> first initiation populates legacy Subcase A silently; bounded fresh-token retry
        //    hits legacy Subcase B, which replies echoing retryNonce so both sides converge automatically.
        let defaults = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaults)
        var tokenCounter = 0
        let updatedBackend = MockUWBBackend()
        updatedBackend.tokenGenerator = {
            tokenCounter += 1
            return Data("updated-token-\(tokenCounter)".utf8)
        }
        let updated = UWBRangingService(
            backend: updatedBackend,
            userDefaults: defaults,
            crewRadarRetryDelaySeconds: 0.03
        )
        updated.setEnabled(true)

        var updatedConsented = false
        updated.hasEstablishedNoiseSession = { _ in true }
        updated.peerSupportsUWB = { _ in true }
        updated.isPeerAuthorizedForCrewRanging = { peer, gid in
            updatedConsented && peer == legacyID && gid == groupID
        }

        let legacy = LegacyCrewRadarPeer(
            localToken: Data("legacy-token-1".utf8),
            authorizedGroups: [groupID]
        )

        var updatedSent: [Data] = []
        legacy.onSend = { payload in
            updated.handleInboundHandshakePayload(payload, from: legacyID)
        }
        updated.sendHandshakePayload = { payload, _ in
            updatedSent.append(payload)
            legacy.receive(payload, timestampMs: 1_765_000_100_000)
        }

        try legacy.start(groupID: groupID, timestampMs: 1_765_000_000_000)
        #expect(updatedBackend.ranPeers.isEmpty)
        #expect(legacy.ranTokens.isEmpty)

        updatedConsented = true
        #expect(updated.startCrewRanging(with: legacyID, groupID: groupID))
        // Immediately after first send: legacy consumed token-1 silently in Subcase A, updated still awaits.
        #expect(legacy.ranTokens == [Data("updated-token-1".utf8)])
        #expect(updatedBackend.ranPeers.isEmpty)

        let converged = await TestHelpers.waitUntil {
            updatedBackend.ranPeers.last?.1 == Data("legacy-token-1".utf8)
                && legacy.ranTokens.last == Data("updated-token-2".utf8)
        }
        #expect(converged)
        #expect(updatedSent.count == 2)
        #expect(legacy.sentPayloads.count == 2)

        // A delayed reply echoing the retired pre-retry nonce must be ignored.
        let firstInitNonce = try #require(UWBHandshakePayload.decode(updatedSent[0])?.challengeNonce)
        let staleReply = try #require(UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("stale-legacy-token".utf8),
            challengeNonce: nil,
            inReplyToNonce: firstInitNonce,
            groupID: groupID,
            timestampMs: 1_765_000_200_000
        ))
        let ranBeforeStale = updatedBackend.ranPeers.count
        updated.handleInboundHandshakePayload(staleReply.encode(), from: legacyID)
        #expect(updatedBackend.ranPeers.count == ranBeforeStale)

        // 2. Reverse direction: updated peer opens first (offer lost on BLE), then legacy peer opens
        //    later -> updated peer's Subcase A runs legacy token and immediately replies so legacy converges.
        updated.stopAllSessions(notifyPeers: false)
        updatedSent.removeAll()
        let legacy2 = LegacyCrewRadarPeer(
            localToken: Data("legacy-token-2".utf8),
            authorizedGroups: [groupID]
        )
        var dropFirstOffer = true
        legacy2.onSend = { payload in
            updated.handleInboundHandshakePayload(payload, from: legacyID)
        }
        updated.sendHandshakePayload = { payload, _ in
            updatedSent.append(payload)
            if dropFirstOffer {
                dropFirstOffer = false
                return
            }
            legacy2.receive(payload, timestampMs: 1_765_000_300_000)
        }
        #expect(updated.startCrewRanging(with: legacyID, groupID: groupID))
        #expect(legacy2.ranTokens.isEmpty)
        let ranBeforeReverse = updatedBackend.ranPeers.count
        try legacy2.start(groupID: groupID, timestampMs: 1_765_000_250_000)
        #expect(updatedBackend.ranPeers.count == ranBeforeReverse + 1)
        #expect(updatedBackend.ranPeers.last?.1 == Data("legacy-token-2".utf8))
        #expect(legacy2.ranTokens.count == 1)
        #expect(legacy2.ranTokens.first == Data("updated-token-3".utf8))

        // 3. Pending legacy retry is cancelled when authorization is revoked before delay,
        //    and sends at most one bounded retry when unanswered while still authorized.
        updated.stopAllSessions(notifyPeers: false)
        updatedSent.removeAll()
        updated.sendHandshakePayload = { payload, _ in updatedSent.append(payload) }
        #expect(updated.startCrewRanging(with: legacyID, groupID: groupID))
        #expect(updatedSent.count == 1)
        updatedConsented = false
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(updatedSent.count == 1)
        updated.stopAllSessions(notifyPeers: false)

        // Legacy peer remains tracked across UWB off/on toggles (only cleared on disconnect/block/reset).
        updated.setEnabled(false)
        updated.setEnabled(true)
        updatedConsented = true
        updatedSent.removeAll()
        #expect(updated.startCrewRanging(with: legacyID, groupID: groupID))
        let retriedOnce = await TestHelpers.waitUntil { updatedSent.count == 2 }
        #expect(retriedOnce)
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(updatedSent.count == 2)
        updated.stopAllSessions(notifyPeers: false)
    }

    @Test func outOfOrderRotatedCrewRadarInitiationConvergesAgainstUpdatedAndLegacyPeers() async throws {
        let aliceID = PeerID(str: "aaaaaaaaaaaaaaaa")
        let bobID = PeerID(str: "bbbbbbbbbbbbbbbb")
        let groupID = Data(repeating: 0x46, count: 16)
        let fixedDate = Date(timeIntervalSince1970: 1_765_000_000)

        // 1. Updated sender -> Updated receiver under Noise out-of-order delivery (rapid reopen A2
        //    arrives BEFORE obsolete A1, even on a frozen clock): monotonic outbound timestamps +
        //    Subcase B same-purpose timestamp fence drop obsolete A1 so both stay on A2 <-> B1,
        //    and updated peers do NOT schedule background legacy retries.
        let defaultsA = makeIsolatedDefaults()
        let defaultsB = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaultsA)
        PrivacyModeSettings.setMode(.everyday, in: defaultsB)

        var aCounter = 0
        let backendA = MockUWBBackend()
        backendA.tokenGenerator = {
            aCounter += 1
            return Data("alice-rot-\(aCounter)".utf8)
        }
        let backendB = MockUWBBackend()
        backendB.tokenToReturn = Data("bob-rot-1".utf8)

        let alice = UWBRangingService(
            backend: backendA,
            now: { fixedDate },
            userDefaults: defaultsA,
            crewRadarRetryDelaySeconds: 0.03
        )
        let bob = UWBRangingService(
            backend: backendB,
            now: { fixedDate },
            userDefaults: defaultsB
        )
        alice.setEnabled(true)
        bob.setEnabled(true)
        alice.hasEstablishedNoiseSession = { _ in true }
        alice.peerSupportsUWB = { _ in true }
        alice.isPeerAuthorizedForCrewRanging = { peer, gid in peer == bobID && gid == groupID }
        bob.hasEstablishedNoiseSession = { _ in true }
        bob.peerSupportsUWB = { _ in true }
        bob.isPeerAuthorizedForCrewRanging = { peer, gid in peer == aliceID && gid == groupID }

        var aToBQueue: [Data] = []
        var bToAQueue: [Data] = []
        alice.sendHandshakePayload = { payload, _ in aToBQueue.append(payload) }
        bob.sendHandshakePayload = { payload, _ in bToAQueue.append(payload) }

        #expect(alice.startCrewRanging(with: bobID, groupID: groupID))
        // Updated peers do not run automatic legacy retries.
        try? await Task.sleep(nanoseconds: 80_000_000)
        #expect(aToBQueue.count == 1)
        // User manually reopens Crew Radar -> rotates A1 -> A2 with strictly greater monotonic timestamp.
        #expect(alice.startCrewRanging(with: bobID, groupID: groupID))
        #expect(aToBQueue.count == 2)
        let initA1 = aToBQueue[0]
        let retryA2 = aToBQueue[1]
        let decodedA1 = try #require(UWBHandshakePayload.decode(initA1))
        let decodedA2 = try #require(UWBHandshakePayload.decode(retryA2))
        #expect(decodedA2.timestampMs > decodedA1.timestampMs)

        // Deliver newer A2 FIRST, then obsolete A1 SECOND.
        bob.handleInboundHandshakePayload(retryA2, from: aliceID)
        #expect(backendB.ranPeers.count == 1)
        #expect(backendB.ranPeers.last?.1 == Data("alice-rot-2".utf8))
        #expect(bToAQueue.count == 1)

        bob.handleInboundHandshakePayload(initA1, from: aliceID)
        #expect(backendB.ranPeers.count == 1)
        #expect(backendB.ranPeers.last?.1 == Data("alice-rot-2".utf8))
        #expect(bToAQueue.count == 1)

        alice.handleInboundHandshakePayload(bToAQueue.removeFirst(), from: bobID)
        #expect(backendA.ranPeers.count == 1)
        #expect(backendA.ranPeers.last?.1 == Data("bob-rot-1".utf8))

        // 2. Updated sender -> Legacy peer without timestamp fencing (both idle AND awaiting late-open)
        //    under out-of-order delivery (retry A2 arrives BEFORE obsolete A1): legacy overwrites with
        //    obsolete A1 and replies echoing retired n1 -> updated sender sends one single-use repair
        //    with active A2 so both converge cleanly on A2 <-> B1 with zero loop.
        for startLegacyAwaiting in [false, true] {
            let dA = makeIsolatedDefaults()
            PrivacyModeSettings.setMode(.everyday, in: dA)
            var tokIdx = 0
            let bA = MockUWBBackend()
            bA.tokenGenerator = {
                tokIdx += 1
                return Data("alice-leg-\(startLegacyAwaiting)-\(tokIdx)".utf8)
            }
            let sender = UWBRangingService(
                backend: bA,
                now: { fixedDate },
                userDefaults: dA,
                crewRadarRetryDelaySeconds: 0.03
            )
            sender.setEnabled(true)
            var senderConsented = false
            sender.hasEstablishedNoiseSession = { _ in true }
            sender.peerSupportsUWB = { _ in true }
            sender.isPeerAuthorizedForCrewRanging = { peer, gid in
                senderConsented && peer == bobID && gid == groupID
            }

            var legacyHasSession = startLegacyAwaiting
            var legacyRemoteToken: Data?
            let legacyLocalToken = Data("legacy-bob-\(startLegacyAwaiting)".utf8)
            var toLegacy: [Data] = []
            var toSender: [Data] = []
            sender.sendHandshakePayload = { payload, _ in toLegacy.append(payload) }

            // Legacy peer first sent a pre-nonce-recovery `.crewRadar` offer (refused before consent),
            // which registers it as a legacy peer needing bounded retry recovery.
            let legacyInitialOffer = try #require(UWBHandshakePayload(
                purpose: .crewRadar,
                discoveryTokenData: legacyLocalToken,
                challengeNonce: nil,
                inReplyToNonce: nil,
                groupID: groupID,
                timestampMs: 1_765_000_000_000
            ))
            sender.handleInboundHandshakePayload(legacyInitialOffer.encode(), from: bobID)
            senderConsented = true

            let deliverToLegacy: (Data) -> Void = { raw in
                guard let p = UWBHandshakePayload.decode(raw),
                      p.purpose == .crewRadar,
                      p.groupID == groupID else { return }
                if legacyHasSession {
                    if legacyRemoteToken == nil {
                        // Legacy awaiting Subcase A consumes token without replying.
                        legacyRemoteToken = p.discoveryTokenData
                        return
                    }
                    // Legacy Subcase B has no timestamp fence; any different token overwrites and replies.
                    guard p.inReplyToNonce == nil, legacyRemoteToken != p.discoveryTokenData else { return }
                    legacyRemoteToken = p.discoveryTokenData
                } else {
                    legacyHasSession = true
                    legacyRemoteToken = p.discoveryTokenData
                }
                if let reply = UWBHandshakePayload(
                    purpose: .crewRadar,
                    discoveryTokenData: legacyLocalToken,
                    challengeNonce: nil,
                    inReplyToNonce: p.challengeNonce,
                    groupID: groupID,
                    timestampMs: 1_765_000_500_000
                ) {
                    toSender.append(reply.encode())
                }
            }

            #expect(sender.startCrewRanging(with: bobID, groupID: groupID))
            let senderRotated = await TestHelpers.waitUntil { toLegacy.count == 2 }
            #expect(senderRotated)
            let obsoleteA1 = toLegacy.removeFirst()
            let freshA2 = toLegacy.removeFirst()

            // Deliver fresh A2 FIRST, then obsolete A1 SECOND (worst-case Noise reordering).
            deliverToLegacy(freshA2)
            deliverToLegacy(obsoleteA1)
            #expect(legacyRemoteToken == Data("alice-leg-\(startLegacyAwaiting)-1".utf8))

            // Drain all messages in bounded steps until quiescent.
            var steps = 0
            while (!toSender.isEmpty || !toLegacy.isEmpty) && steps < 10 {
                steps += 1
                if !toSender.isEmpty {
                    sender.handleInboundHandshakePayload(toSender.removeFirst(), from: bobID)
                }
                if !toLegacy.isEmpty {
                    deliverToLegacy(toLegacy.removeFirst())
                }
            }

            #expect(toSender.isEmpty && toLegacy.isEmpty)
            #expect(legacyRemoteToken == Data("alice-leg-\(startLegacyAwaiting)-2".utf8))
            #expect(bA.ranPeers.count == 1)
            #expect(bA.ranPeers.last?.1 == legacyLocalToken)
            sender.stopAllSessions(notifyPeers: false)
        }

        // 3. Legacy (`18cfe41`) peer without monotonic timestamps corrects its wall clock backwards
        //    while Noise stays established and reopens Crew Radar with a fresh token: updated
        //    receiver must NOT drop the replacement (since legacy `.crewRadar` omits challengeNonce).
        let clockDefaults = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: clockDefaults)
        let receiverBackend = MockUWBBackend()
        receiverBackend.tokenToReturn = Data("updated-receiver-tok".utf8)
        let receiver = UWBRangingService(backend: receiverBackend, now: { fixedDate }, userDefaults: clockDefaults)
        receiver.setEnabled(true)
        receiver.hasEstablishedNoiseSession = { _ in true }
        receiver.peerSupportsUWB = { _ in true }
        receiver.isPeerAuthorizedForCrewRanging = { peer, gid in peer == aliceID && gid == groupID }
        var repliesToLegacy: [Data] = []
        receiver.sendHandshakePayload = { payload, _ in repliesToLegacy.append(payload) }

        let legacyFirst = try #require(UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("legacy-clock-tok-1".utf8),
            challengeNonce: nil,
            inReplyToNonce: nil,
            groupID: groupID,
            timestampMs: 1_765_000_050_000
        ))
        receiver.handleInboundHandshakePayload(legacyFirst.encode(), from: aliceID)
        #expect(receiverBackend.ranPeers.count == 1)
        #expect(receiverBackend.ranPeers.last?.1 == Data("legacy-clock-tok-1".utf8))
        #expect(repliesToLegacy.count == 1)

        // Legacy peer's clock steps backwards 60 seconds and it reopens Crew Radar with a fresh NISession token.
        let legacyAfterClockStepBack = try #require(UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("legacy-clock-tok-2".utf8),
            challengeNonce: nil,
            inReplyToNonce: nil,
            groupID: groupID,
            timestampMs: 1_764_999_990_000
        ))
        receiver.handleInboundHandshakePayload(legacyAfterClockStepBack.encode(), from: aliceID)
        #expect(receiverBackend.ranPeers.count == 2)
        #expect(receiverBackend.ranPeers.last?.1 == Data("legacy-clock-tok-2".utf8))
        #expect(repliesToLegacy.count == 2)
    }

    @Test func mixedVersionPointToVerifyRecoversAfterRefusedLegacyCrewRadarOffer() async throws {
        // Simulates a legacy (`18cfe41`) peer that opened Crew Radar first (leaving its session
        // with `purpose == .crewRadar, remoteToken == nil`), where its awaiting Subcase A consumes
        // an inbound `.proximityVerify` token without replying and only Subcase B upgrades and replies.
        let legacyID = PeerID(str: "aaaaaaaaaaaaaaaa")
        let legacyFP = String(repeating: "a", count: 64)
        let updatedFP = String(repeating: "b", count: 64)
        let groupID = Data(repeating: 0x47, count: 16)

        for reverseDeliveryOrder in [false, true] {
            let defaults = makeIsolatedDefaults()
            PrivacyModeSettings.setMode(.everyday, in: defaults)
            var currentTime = Date(timeIntervalSince1970: 1_765_000_000)
            var tokIdx = 0
            let updatedBackend = MockUWBBackend()
            updatedBackend.tokenGenerator = {
                tokIdx += 1
                return Data("updated-pv-\(reverseDeliveryOrder)-\(tokIdx)".utf8)
            }
            let updated = UWBRangingService(
                backend: updatedBackend,
                now: { currentTime },
                userDefaults: defaults,
                tokenExchangeTimeoutSeconds: 10.0,
                crewRadarRetryDelaySeconds: 0.03
            )
            updated.setEnabled(true)
            updated.localFingerprintProvider = { updatedFP }
            updated.peerFingerprintProvider = { _ in legacyFP }
            updated.hasEstablishedNoiseSession = { _ in true }
            updated.peerSupportsUWB = { _ in true }
            // Updated user has no Crew Radar consent for this group -> refuses legacy Crew Radar offer.
            updated.isPeerAuthorizedForCrewRanging = { _, _ in false }

            let legacyLocalToken = Data("legacy-crew-pv-tok-\(reverseDeliveryOrder)".utf8)
            var legacyPurpose: UWBRangingPurpose = .crewRadar
            var legacyRemoteToken: Data?
            var legacyLocalNonce: Data?
            var legacyRemoteNonce: Data?
            var legacyReplySeq: UInt8 = 0
            var toLegacy: [Data] = []
            var toUpdated: [Data] = []

            let deliverToLegacy: (Data) -> Void = { raw in
                guard let payload = UWBHandshakePayload.decode(raw),
                      payload.purpose == .proximityVerify,
                      let remoteNonce = payload.challengeNonce else {
                    return
                }
                if legacyRemoteToken == nil {
                    // Legacy (`18cfe41`) awaiting Subcase A consumes `.proximityVerify` silently.
                    legacyRemoteToken = payload.discoveryTokenData
                    return
                }
                // Legacy Subcase B upgrades to `.proximityVerify` and replies echoing `challengeNonce`.
                guard payload.inReplyToNonce == nil,
                      legacyRemoteToken != payload.discoveryTokenData || legacyPurpose != payload.purpose else {
                    return
                }
                legacyReplySeq &+= 1
                let freshNonce = Data(repeating: legacyReplySeq, count: 16)
                legacyPurpose = .proximityVerify
                legacyLocalNonce = freshNonce
                legacyRemoteNonce = remoteNonce
                legacyRemoteToken = payload.discoveryTokenData
                if let reply = UWBHandshakePayload(
                    purpose: .proximityVerify,
                    discoveryTokenData: legacyLocalToken,
                    challengeNonce: freshNonce,
                    inReplyToNonce: remoteNonce,
                    groupID: nil,
                    timestampMs: 1_765_000_100_000
                ) {
                    toUpdated.append(reply.encode())
                }
            }

            updated.sendHandshakePayload = { payload, _ in
                if reverseDeliveryOrder {
                    toLegacy.append(payload)
                } else {
                    deliverToLegacy(payload)
                    while !toUpdated.isEmpty {
                        updated.handleInboundHandshakePayload(toUpdated.removeFirst(), from: legacyID)
                    }
                }
            }

            // 1. Legacy peer sends Crew Radar offer; updated peer refuses it.
            let legacyCrewOffer = try #require(UWBHandshakePayload(
                purpose: .crewRadar,
                discoveryTokenData: legacyLocalToken,
                challengeNonce: nil,
                groupID: groupID,
                timestampMs: 1_765_000_000_000
            ))
            updated.handleInboundHandshakePayload(legacyCrewOffer.encode(), from: legacyID)
            #expect(updatedBackend.ranPeers.isEmpty)

            // 2. Updated peer starts Point-to-Verify instead of Crew Radar.
            #expect(updated.startProximityVerification(with: legacyID))

            if reverseDeliveryOrder {
                let rotated = await TestHelpers.waitUntil { toLegacy.count == 2 }
                #expect(rotated)
                let obsoleteM1 = toLegacy.removeFirst()
                let freshM2 = toLegacy.removeFirst()
                // Deliver fresh M2 FIRST (swallowed by legacy Subcase A), then obsolete M1 SECOND
                // (upgrades legacy to obsolete token and replies echoing retired n1 -> triggers repair).
                deliverToLegacy(freshM2)
                deliverToLegacy(obsoleteM1)
                var steps = 0
                while (!toUpdated.isEmpty || !toLegacy.isEmpty) && steps < 10 {
                    steps += 1
                    if !toUpdated.isEmpty {
                        updated.handleInboundHandshakePayload(toUpdated.removeFirst(), from: legacyID)
                    }
                    if !toLegacy.isEmpty {
                        deliverToLegacy(toLegacy.removeFirst())
                    }
                }
                #expect(toUpdated.isEmpty && toLegacy.isEmpty)
            } else {
                let reachedRanging = await TestHelpers.waitUntil {
                    if case .ranging(peerID: legacyID, _, _, _) = updated.verificationState {
                        return true
                    }
                    return false
                }
                #expect(reachedRanging)
            }

            // Both sides are now in `.proximityVerify` ranging on matching live tokens & nonces.
            guard case .ranging(peerID: legacyID, _, _, _) = updated.verificationState else {
                Issue.record("Expected updated peer to reach .ranging (reverse=\(reverseDeliveryOrder)), got \(updated.verificationState)")
                return
            }
            #expect(legacyPurpose == .proximityVerify)
            let finalLegacyLocalNonce = try #require(legacyLocalNonce)
            let finalLegacyRemoteNonce = try #require(legacyRemoteNonce)
            let finalLegacyRemoteToken = try #require(legacyRemoteToken)
            let expectedFinalUpdatedToken = Data("updated-pv-\(reverseDeliveryOrder)-\(tokIdx)".utf8)
            #expect(finalLegacyRemoteToken == expectedFinalUpdatedToken)
            #expect(updatedBackend.ranPeers.last?.1 == legacyLocalToken)

            // 3 close samples yield the EXACT same Noise-bound 6-digit SAS code on both sides.
            for _ in 0..<3 {
                updatedBackend.emitSample(for: legacyID, distance: 0.20)
                currentTime = currentTime.addingTimeInterval(0.3)
            }
            guard case let .readyToConfirm(_, _, _, updatedSAS) = updated.verificationState else {
                Issue.record("Expected .readyToConfirm (reverse=\(reverseDeliveryOrder)), got \(updated.verificationState)")
                return
            }
            let legacySAS = UWBProximityVerificationPolicy.deriveShortAuthCode(
                localFingerprint: legacyFP,
                remoteFingerprint: updatedFP,
                localNonce: finalLegacyLocalNonce,
                remoteNonce: finalLegacyRemoteNonce,
                localTokenData: legacyLocalToken,
                remoteTokenData: finalLegacyRemoteToken
            )
            #expect(updatedSAS == legacySAS)
            updated.stopAllSessions(notifyPeers: false)
        }

        // 3. Delayed R1 arriving while M2 is still in flight to a legacy peer: re-sends M2
        //    verbatim (no 3rd token created), so delivering the repair ahead of the in-flight M2
        //    still converges on M2 with matching SAS codes and zero pending-retry race.
        do {
            let defaults = makeIsolatedDefaults()
            PrivacyModeSettings.setMode(.everyday, in: defaults)
            var currentTime = Date(timeIntervalSince1970: 1_765_000_000)
            var tokIdx = 0
            let updatedBackend = MockUWBBackend()
            updatedBackend.tokenGenerator = {
                tokIdx += 1
                return Data("updated-inflight-\(tokIdx)".utf8)
            }
            let updated = UWBRangingService(
                backend: updatedBackend,
                now: { currentTime },
                userDefaults: defaults,
                tokenExchangeTimeoutSeconds: 10.0,
                crewRadarRetryDelaySeconds: 0.03
            )
            updated.setEnabled(true)
            updated.localFingerprintProvider = { updatedFP }
            updated.peerFingerprintProvider = { _ in legacyFP }
            updated.hasEstablishedNoiseSession = { _ in true }
            updated.peerSupportsUWB = { _ in true }
            updated.isPeerAuthorizedForCrewRanging = { _, _ in false }

            let legacyToken = Data("legacy-inflight-tok".utf8)
            var legacyRemoteToken: Data?
            var legacyLocalNonce: Data?
            var legacyRemoteNonce: Data?
            var legacySeq: UInt8 = 0
            var toLegacy: [Data] = []
            var toUpdated: [Data] = []
            updated.sendHandshakePayload = { payload, _ in toLegacy.append(payload) }

            let deliverLegacyIdle: (Data) -> Void = { raw in
                guard let payload = UWBHandshakePayload.decode(raw),
                      payload.purpose == .proximityVerify,
                      let remoteNonce = payload.challengeNonce,
                      payload.inReplyToNonce == nil else {
                    return
                }
                if legacyRemoteToken == payload.discoveryTokenData {
                    return
                }
                legacySeq &+= 1
                let fresh = Data(repeating: legacySeq, count: 16)
                legacyRemoteToken = payload.discoveryTokenData
                legacyLocalNonce = fresh
                legacyRemoteNonce = remoteNonce
                if let reply = UWBHandshakePayload(
                    purpose: .proximityVerify,
                    discoveryTokenData: legacyToken,
                    challengeNonce: fresh,
                    inReplyToNonce: remoteNonce,
                    groupID: nil,
                    timestampMs: 1_765_000_200_000
                ) {
                    toUpdated.append(reply.encode())
                }
            }

            let legacyOffer = try #require(UWBHandshakePayload(
                purpose: .crewRadar,
                discoveryTokenData: legacyToken,
                challengeNonce: nil,
                groupID: groupID,
                timestampMs: 1_765_000_000_000
            ))
            updated.handleInboundHandshakePayload(legacyOffer.encode(), from: legacyID)
            #expect(updated.startProximityVerification(with: legacyID))
            // Legacy receives M1 immediately and replies R1 (delayed past retry timer).
            deliverLegacyIdle(toLegacy.removeFirst())
            #expect(toUpdated.count == 1)
            // Retry M2 fires while R1 has not yet arrived at updated.
            let retryFired = await TestHelpers.waitUntil { toLegacy.count == 1 }
            #expect(retryFired)
            let inFlightM2 = toLegacy.removeFirst()
            // Delayed R1 arrives while M2 is still in flight -> re-sends M2 verbatim (no M3 token!).
            updated.handleInboundHandshakePayload(toUpdated.removeFirst(), from: legacyID)
            #expect(tokIdx == 2)
            #expect(toLegacy.count == 1)
            let repairM2 = toLegacy.removeFirst()
            // Deliver repair BEFORE the original in-flight M2 -> duplicate M2 is ignored!
            deliverLegacyIdle(repairM2)
            deliverLegacyIdle(inFlightM2)
            #expect(toUpdated.count == 1)
            updated.handleInboundHandshakePayload(toUpdated.removeFirst(), from: legacyID)
            for _ in 0..<3 {
                updatedBackend.emitSample(for: legacyID, distance: 0.20)
                currentTime = currentTime.addingTimeInterval(0.3)
            }
            guard case let .readyToConfirm(_, _, _, updatedSAS) = updated.verificationState else {
                Issue.record("Expected .readyToConfirm after in-flight M2 repair, got \(updated.verificationState)")
                return
            }
            let expectedLegacySAS = UWBProximityVerificationPolicy.deriveShortAuthCode(
                localFingerprint: legacyFP,
                remoteFingerprint: updatedFP,
                localNonce: try #require(legacyLocalNonce),
                remoteNonce: try #require(legacyRemoteNonce),
                localTokenData: legacyToken,
                remoteTokenData: try #require(legacyRemoteToken)
            )
            #expect(updatedSAS == expectedLegacySAS)
            updated.stopAllSessions(notifyPeers: false)
        }

        // 4. Simultaneous slow Point-to-Verify between two UPDATED peers (initial handshakes
        //    delayed past crewRadarRetryDelaySeconds): neither rotates, both preserve initiator
        //    nonces, and both converge on identical 6-digit SAS codes.
        do {
            let dA = makeIsolatedDefaults()
            let dB = makeIsolatedDefaults()
            PrivacyModeSettings.setMode(.everyday, in: dA)
            PrivacyModeSettings.setMode(.everyday, in: dB)
            var now = Date(timeIntervalSince1970: 1_765_000_000)
            let bA = MockUWBBackend()
            let bB = MockUWBBackend()
            bA.tokenToReturn = Data("sim-alice-pv".utf8)
            bB.tokenToReturn = Data("sim-bob-pv".utf8)
            let aliceID = PeerID(str: "1111111111111111")
            let bobID = PeerID(str: "2222222222222222")
            let alice = UWBRangingService(
                backend: bA,
                now: { now },
                userDefaults: dA,
                tokenExchangeTimeoutSeconds: 10.0,
                crewRadarRetryDelaySeconds: 0.03
            )
            let bob = UWBRangingService(
                backend: bB,
                now: { now },
                userDefaults: dB,
                tokenExchangeTimeoutSeconds: 10.0,
                crewRadarRetryDelaySeconds: 0.03
            )
            alice.setEnabled(true)
            bob.setEnabled(true)
            alice.localFingerprintProvider = { legacyFP }
            alice.peerFingerprintProvider = { _ in updatedFP }
            alice.hasEstablishedNoiseSession = { _ in true }
            alice.peerSupportsUWB = { _ in true }
            alice.isPeerAuthorizedForProximityVerify = { _ in true }
            bob.localFingerprintProvider = { updatedFP }
            bob.peerFingerprintProvider = { _ in legacyFP }
            bob.hasEstablishedNoiseSession = { _ in true }
            bob.peerSupportsUWB = { _ in true }
            bob.isPeerAuthorizedForProximityVerify = { _ in true }

            var aToB: [Data] = []
            var bToA: [Data] = []
            alice.sendHandshakePayload = { payload, _ in aToB.append(payload) }
            bob.sendHandshakePayload = { payload, _ in bToA.append(payload) }

            #expect(alice.startProximityVerification(with: bobID))
            #expect(bob.startProximityVerification(with: aliceID))
            // Wait past the legacy retry delay — neither updated peer rotates or emits a 2nd packet.
            try? await Task.sleep(nanoseconds: 80_000_000)
            #expect(aToB.count == 1 && bToA.count == 1)

            bob.handleInboundHandshakePayload(aToB.removeFirst(), from: aliceID)
            alice.handleInboundHandshakePayload(bToA.removeFirst(), from: bobID)
            #expect(aToB.isEmpty && bToA.isEmpty)

            for _ in 0..<3 {
                bA.emitSample(for: bobID, distance: 0.20)
                bB.emitSample(for: aliceID, distance: 0.20)
                now = now.addingTimeInterval(0.3)
            }
            guard case let .readyToConfirm(_, _, _, sasA) = alice.verificationState,
                  case let .readyToConfirm(_, _, _, sasB) = bob.verificationState else {
                Issue.record("Expected both updated peers to reach .readyToConfirm, got \(alice.verificationState) / \(bob.verificationState)")
                return
            }
            #expect(sasA == sasB)
            alice.stopAllSessions(notifyPeers: false)
            bob.stopAllSessions(notifyPeers: false)
        }

        // 5. Simultaneous slow Point-to-Verify with an observed legacy peer where 3 close samples
        //    arrive on the updated phone BEFORE the legacy Subcase B reply reaches it: receiving
        //    the live reply must recompute `.readyToConfirm`'s SAS so both phones match.
        do {
            let defaults = makeIsolatedDefaults()
            PrivacyModeSettings.setMode(.everyday, in: defaults)
            var currentTime = Date(timeIntervalSince1970: 1_765_000_000)
            var tokIdx = 0
            let updatedBackend = MockUWBBackend()
            updatedBackend.tokenGenerator = {
                tokIdx += 1
                return Data("updated-sim-leg-\(tokIdx)".utf8)
            }
            let updated = UWBRangingService(
                backend: updatedBackend,
                now: { currentTime },
                userDefaults: defaults,
                tokenExchangeTimeoutSeconds: 10.0,
                crewRadarRetryDelaySeconds: 0.03
            )
            updated.setEnabled(true)
            updated.localFingerprintProvider = { updatedFP }
            updated.peerFingerprintProvider = { _ in legacyFP }
            updated.hasEstablishedNoiseSession = { _ in true }
            updated.peerSupportsUWB = { _ in true }
            updated.isPeerAuthorizedForCrewRanging = { _, _ in false }

            let legacyToken = Data("legacy-sim-pv-tok".utf8)
            let legacyInitNonce = Data(repeating: 0x51, count: 16)
            let legacySubcaseBNonce = Data(repeating: 0x52, count: 16)
            var toLegacy: [Data] = []
            updated.sendHandshakePayload = { payload, _ in toLegacy.append(payload) }

            let legacyCrewOffer = try #require(UWBHandshakePayload(
                purpose: .crewRadar,
                discoveryTokenData: legacyToken,
                challengeNonce: nil,
                groupID: groupID,
                timestampMs: 1_765_000_000_000
            ))
            updated.handleInboundHandshakePayload(legacyCrewOffer.encode(), from: legacyID)
            #expect(updated.startProximityVerification(with: legacyID))
            let rotated = await TestHelpers.waitUntil { toLegacy.count == 2 }
            #expect(rotated)
            let retryPayload = try #require(UWBHandshakePayload.decode(toLegacy[1]))
            let retryNonce = try #require(retryPayload.challengeNonce)

            // Legacy's simultaneous initial `.proximityVerify` arrives at updated (Subcase A, inReplyTo: nil).
            let legacySimInit = try #require(UWBHandshakePayload(
                purpose: .proximityVerify,
                discoveryTokenData: legacyToken,
                challengeNonce: legacyInitNonce,
                inReplyToNonce: nil,
                groupID: nil,
                timestampMs: 1_765_000_010_000
            ))
            updated.handleInboundHandshakePayload(legacySimInit.encode(), from: legacyID)

            // 3 close samples lock `.readyToConfirm` BEFORE legacy Subcase B's reply arrives.
            for _ in 0..<3 {
                updatedBackend.emitSample(for: legacyID, distance: 0.20)
                currentTime = currentTime.addingTimeInterval(0.3)
            }
            guard case let .readyToConfirm(_, _, _, staleSAS) = updated.verificationState else {
                Issue.record("Expected initial .readyToConfirm, got \(updated.verificationState)")
                return
            }

            // Legacy Subcase B reply arrives echoing retryNonce with legacy's fresh responder nonce.
            let legacySubcaseBReply = try #require(UWBHandshakePayload(
                purpose: .proximityVerify,
                discoveryTokenData: legacyToken,
                challengeNonce: legacySubcaseBNonce,
                inReplyToNonce: retryNonce,
                groupID: nil,
                timestampMs: 1_765_000_020_000
            ))
            updated.handleInboundHandshakePayload(legacySubcaseBReply.encode(), from: legacyID)
            guard case let .readyToConfirm(_, _, _, recomputedSAS) = updated.verificationState else {
                Issue.record("Expected recomputed .readyToConfirm, got \(updated.verificationState)")
                return
            }
            let expectedStaleSAS = UWBProximityVerificationPolicy.deriveShortAuthCode(
                localFingerprint: legacyFP,
                remoteFingerprint: updatedFP,
                localNonce: legacyInitNonce,
                remoteNonce: retryNonce,
                localTokenData: legacyToken,
                remoteTokenData: retryPayload.discoveryTokenData
            )
            let expectedLegacySAS = UWBProximityVerificationPolicy.deriveShortAuthCode(
                localFingerprint: legacyFP,
                remoteFingerprint: updatedFP,
                localNonce: legacySubcaseBNonce,
                remoteNonce: retryNonce,
                localTokenData: legacyToken,
                remoteTokenData: retryPayload.discoveryTokenData
            )
            #expect(staleSAS == expectedStaleSAS)
            #expect(recomputedSAS == expectedLegacySAS)
            updated.stopAllSessions(notifyPeers: false)
        }

        // 6. Legacy peer processes `M2 -> M1 -> repaired M2`, producing two replies (`R2_old` and
        //    `R2_new`) with different responder nonces. Regardless of whether `R2_new` arrives
        //    before or after `R2_old` (including across `.readyToConfirm`), the higher-generation
        //    repair nonce strictly dominates and both sides converge on identical SAS codes.
        for deliverNewReplyFirst in [true, false] {
            let defaults = makeIsolatedDefaults()
            PrivacyModeSettings.setMode(.everyday, in: defaults)
            var currentTime = Date(timeIntervalSince1970: 1_765_000_000)
            var tokIdx = 0
            let updatedBackend = MockUWBBackend()
            updatedBackend.tokenGenerator = {
                tokIdx += 1
                return Data("updated-gen-\(deliverNewReplyFirst)-\(tokIdx)".utf8)
            }
            let updated = UWBRangingService(
                backend: updatedBackend,
                now: { currentTime },
                userDefaults: defaults,
                tokenExchangeTimeoutSeconds: 10.0,
                crewRadarRetryDelaySeconds: 0.03
            )
            updated.setEnabled(true)
            updated.localFingerprintProvider = { updatedFP }
            updated.peerFingerprintProvider = { _ in legacyFP }
            updated.hasEstablishedNoiseSession = { _ in true }
            updated.peerSupportsUWB = { _ in true }
            updated.isPeerAuthorizedForCrewRanging = { _, _ in false }

            let legacyToken = Data("legacy-gen-tok-\(deliverNewReplyFirst)".utf8)
            var legacyRemoteToken: Data?
            var legacyLocalNonce: Data?
            var legacyRemoteNonce: Data?
            var seq: UInt8 = 0x60
            var toLegacy: [Data] = []
            var toUpdated: [Data] = []
            updated.sendHandshakePayload = { payload, _ in toLegacy.append(payload) }

            let deliverLegacySubcaseB: (Data) -> Void = { raw in
                guard let payload = UWBHandshakePayload.decode(raw),
                      payload.purpose == .proximityVerify,
                      let remoteNonce = payload.challengeNonce,
                      payload.inReplyToNonce == nil,
                      legacyRemoteToken != payload.discoveryTokenData else {
                    return
                }
                seq &+= 1
                let fresh = Data(repeating: seq, count: 16)
                legacyRemoteToken = payload.discoveryTokenData
                legacyLocalNonce = fresh
                legacyRemoteNonce = remoteNonce
                if let reply = UWBHandshakePayload(
                    purpose: .proximityVerify,
                    discoveryTokenData: legacyToken,
                    challengeNonce: fresh,
                    inReplyToNonce: remoteNonce,
                    groupID: nil,
                    timestampMs: 1_765_000_300_000
                ) {
                    toUpdated.append(reply.encode())
                }
            }

            let legacyOffer = try #require(UWBHandshakePayload(
                purpose: .crewRadar,
                discoveryTokenData: legacyToken,
                challengeNonce: nil,
                groupID: groupID,
                timestampMs: 1_765_000_000_000
            ))
            updated.handleInboundHandshakePayload(legacyOffer.encode(), from: legacyID)
            #expect(updated.startProximityVerification(with: legacyID))
            let rotated = await TestHelpers.waitUntil { toLegacy.count == 2 }
            #expect(rotated)
            let m1 = toLegacy.removeFirst()
            let m2 = toLegacy.removeFirst()

            // Legacy receives M2 first (producing R2_old), then obsolete M1 (producing R1).
            deliverLegacySubcaseB(m2)
            deliverLegacySubcaseB(m1)
            #expect(toUpdated.count == 2)
            let r2Old = toUpdated.removeFirst()
            let r1 = toUpdated.removeFirst()

            // Updated receives R1 -> sends repaired M2 with same token + fresh higher-gen nonce.
            updated.handleInboundHandshakePayload(r1, from: legacyID)
            #expect(toLegacy.count == 1)
            let repairedM2 = toLegacy.removeFirst()
            deliverLegacySubcaseB(repairedM2)
            #expect(toUpdated.count == 1)
            let r2New = toUpdated.removeFirst()

            if deliverNewReplyFirst {
                updated.handleInboundHandshakePayload(r2New, from: legacyID)
                // Obsolete R2_old arrives AFTER R2_new -> MUST be fenced and dropped!
                updated.handleInboundHandshakePayload(r2Old, from: legacyID)
                for _ in 0..<3 {
                    updatedBackend.emitSample(for: legacyID, distance: 0.20)
                    currentTime = currentTime.addingTimeInterval(0.3)
                }
            } else {
                updated.handleInboundHandshakePayload(r2Old, from: legacyID)
                for _ in 0..<3 {
                    updatedBackend.emitSample(for: legacyID, distance: 0.20)
                    currentTime = currentTime.addingTimeInterval(0.3)
                }
                // Higher-gen R2_new arrives even after `.readyToConfirm` -> upgrades nonce & SAS!
                updated.handleInboundHandshakePayload(r2New, from: legacyID)
            }

            guard case let .readyToConfirm(_, _, _, updatedSAS) = updated.verificationState else {
                Issue.record("Expected .readyToConfirm (deliverNewReplyFirst=\(deliverNewReplyFirst)), got \(updated.verificationState)")
                return
            }
            let expectedLegacySAS = UWBProximityVerificationPolicy.deriveShortAuthCode(
                localFingerprint: legacyFP,
                remoteFingerprint: updatedFP,
                localNonce: try #require(legacyLocalNonce),
                remoteNonce: try #require(legacyRemoteNonce),
                localTokenData: legacyToken,
                remoteTokenData: try #require(legacyRemoteToken)
            )
            #expect(updatedSAS == expectedLegacySAS)
            updated.stopAllSessions(notifyPeers: false)
        }

        // 7. M2 is acknowledged and 3 close samples reach `.readyToConfirm` BEFORE obsolete M1
        //    reaches the legacy peer: legacy installs M1's invalidated token and echoes retired n1.
        //    Updated peer must invalidate readiness, rotate once to fresh M3, and reconverge with
        //    matching tokens and SAS codes.
        do {
            let defaults = makeIsolatedDefaults()
            PrivacyModeSettings.setMode(.everyday, in: defaults)
            var currentTime = Date(timeIntervalSince1970: 1_765_000_000)
            var tokIdx = 0
            let updatedBackend = MockUWBBackend()
            updatedBackend.tokenGenerator = {
                tokIdx += 1
                return Data("updated-ready-repair-\(tokIdx)".utf8)
            }
            let updated = UWBRangingService(
                backend: updatedBackend,
                now: { currentTime },
                userDefaults: defaults,
                tokenExchangeTimeoutSeconds: 10.0,
                crewRadarRetryDelaySeconds: 0.03
            )
            updated.setEnabled(true)
            updated.localFingerprintProvider = { updatedFP }
            updated.peerFingerprintProvider = { _ in legacyFP }
            updated.hasEstablishedNoiseSession = { _ in true }
            updated.peerSupportsUWB = { _ in true }
            updated.isPeerAuthorizedForCrewRanging = { _, _ in false }

            let legacyToken = Data("legacy-ready-repair-tok".utf8)
            var legacyRemoteToken: Data?
            var legacyLocalNonce: Data?
            var legacyRemoteNonce: Data?
            var seq: UInt8 = 0x70
            var toLegacy: [Data] = []
            var toUpdated: [Data] = []
            updated.sendHandshakePayload = { payload, _ in toLegacy.append(payload) }

            let deliverLegacy: (Data) -> Void = { raw in
                guard let payload = UWBHandshakePayload.decode(raw),
                      payload.purpose == .proximityVerify,
                      let remoteNonce = payload.challengeNonce,
                      payload.inReplyToNonce == nil,
                      legacyRemoteToken != payload.discoveryTokenData else {
                    return
                }
                seq &+= 1
                let fresh = Data(repeating: seq, count: 16)
                legacyRemoteToken = payload.discoveryTokenData
                legacyLocalNonce = fresh
                legacyRemoteNonce = remoteNonce
                if let reply = UWBHandshakePayload(
                    purpose: .proximityVerify,
                    discoveryTokenData: legacyToken,
                    challengeNonce: fresh,
                    inReplyToNonce: remoteNonce,
                    groupID: nil,
                    timestampMs: 1_765_000_400_000
                ) {
                    toUpdated.append(reply.encode())
                }
            }

            let legacyOffer = try #require(UWBHandshakePayload(
                purpose: .crewRadar,
                discoveryTokenData: legacyToken,
                challengeNonce: nil,
                groupID: groupID,
                timestampMs: 1_765_000_000_000
            ))
            updated.handleInboundHandshakePayload(legacyOffer.encode(), from: legacyID)
            #expect(updated.startProximityVerification(with: legacyID))
            let rotated = await TestHelpers.waitUntil { toLegacy.count == 2 }
            #expect(rotated)
            let m1 = toLegacy.removeFirst()
            let m2 = toLegacy.removeFirst()

            // M2 is delivered & acknowledged first, and 3 close readings lock `.readyToConfirm`.
            deliverLegacy(m2)
            updated.handleInboundHandshakePayload(toUpdated.removeFirst(), from: legacyID)
            for _ in 0..<3 {
                updatedBackend.emitSample(for: legacyID, distance: 0.20)
                currentTime = currentTime.addingTimeInterval(0.3)
            }
            guard case .readyToConfirm(peerID: legacyID, _, _, _) = updated.verificationState else {
                Issue.record("Expected initial .readyToConfirm on M2, got \(updated.verificationState)")
                return
            }

            // Now obsolete M1 reaches legacy, overwriting legacy with invalidated token-1 and replying R1.
            deliverLegacy(m1)
            #expect(legacyRemoteToken == Data("updated-ready-repair-1".utf8))
            updated.handleInboundHandshakePayload(toUpdated.removeFirst(), from: legacyID)

            // Updated invalidates readiness and rotates once to fresh M3 (token-3).
            #expect(updated.verificationState == .awaitingToken(peerID: legacyID))
            #expect(tokIdx == 3)
            #expect(toLegacy.count == 1)
            deliverLegacy(toLegacy.removeFirst())
            #expect(legacyRemoteToken == Data("updated-ready-repair-3".utf8))
            updated.handleInboundHandshakePayload(toUpdated.removeFirst(), from: legacyID)
            #expect(toLegacy.isEmpty && toUpdated.isEmpty)

            for _ in 0..<3 {
                updatedBackend.emitSample(for: legacyID, distance: 0.20)
                currentTime = currentTime.addingTimeInterval(0.3)
            }
            guard case let .readyToConfirm(_, _, _, repairedSAS) = updated.verificationState else {
                Issue.record("Expected reconverged .readyToConfirm on M3, got \(updated.verificationState)")
                return
            }
            let expectedLegacySAS = UWBProximityVerificationPolicy.deriveShortAuthCode(
                localFingerprint: legacyFP,
                remoteFingerprint: updatedFP,
                localNonce: try #require(legacyLocalNonce),
                remoteNonce: try #require(legacyRemoteNonce),
                localTokenData: legacyToken,
                remoteTokenData: try #require(legacyRemoteToken)
            )
            #expect(repairedSAS == expectedLegacySAS)
            updated.stopAllSessions(notifyPeers: false)
        }

        // 8. Post-confirm grace-period recovery: updated confirms on M2 and dismisses its sheet
        //    (clearing `verificationProgress` and sheet authorization), then obsolete M1 overwrites
        //    the legacy peer before its user confirms. Updated re-sends its still-live M2 token
        //    once; when legacy replies with a new responder nonce, updated reconciles `.readyToConfirm`
        //    to the exact replacement SAS so both users can compare matching codes, while bounded
        //    grace cleanup still tears down the live session afterward.
        do {
            let defaults = makeIsolatedDefaults()
            PrivacyModeSettings.setMode(.everyday, in: defaults)
            var currentTime = Date(timeIntervalSince1970: 1_765_000_000)
            var tokIdx = 0
            let updatedBackend = MockUWBBackend()
            updatedBackend.tokenGenerator = {
                tokIdx += 1
                return Data("updated-grace-repair-\(tokIdx)".utf8)
            }
            let updated = UWBRangingService(
                backend: updatedBackend,
                now: { currentTime },
                userDefaults: defaults,
                tokenExchangeTimeoutSeconds: 10.0,
                postConfirmSessionGraceSeconds: 0.15,
                crewRadarRetryDelaySeconds: 0.03
            )
            updated.setEnabled(true)
            updated.localFingerprintProvider = { updatedFP }
            updated.peerFingerprintProvider = { _ in legacyFP }
            updated.hasEstablishedNoiseSession = { _ in true }
            updated.peerSupportsUWB = { _ in true }
            updated.isPeerAuthorizedForCrewRanging = { _, _ in false }

            let legacyToken = Data("legacy-grace-repair-tok".utf8)
            var legacyRemoteToken: Data?
            var legacyLocalNonce: Data?
            var legacyRemoteNonce: Data?
            var seq: UInt8 = 0x80
            var toLegacy: [Data] = []
            var toUpdated: [Data] = []
            updated.sendHandshakePayload = { payload, _ in toLegacy.append(payload) }

            let deliverLegacy: (Data) -> Void = { raw in
                guard let payload = UWBHandshakePayload.decode(raw) else { return }
                if payload.purpose == .stop {
                    legacyRemoteToken = nil
                    return
                }
                guard payload.purpose == .proximityVerify,
                      let remoteNonce = payload.challengeNonce,
                      payload.inReplyToNonce == nil,
                      legacyRemoteToken != payload.discoveryTokenData else {
                    return
                }
                seq &+= 1
                let fresh = Data(repeating: seq, count: 16)
                legacyRemoteToken = payload.discoveryTokenData
                legacyLocalNonce = fresh
                legacyRemoteNonce = remoteNonce
                if let reply = UWBHandshakePayload(
                    purpose: .proximityVerify,
                    discoveryTokenData: legacyToken,
                    challengeNonce: fresh,
                    inReplyToNonce: remoteNonce,
                    groupID: nil,
                    timestampMs: 1_765_000_500_000
                ) {
                    toUpdated.append(reply.encode())
                }
            }

            updated.setProximityVerifySheetPeer(legacyID)
            let legacyOffer = try #require(UWBHandshakePayload(
                purpose: .crewRadar,
                discoveryTokenData: legacyToken,
                challengeNonce: nil,
                groupID: groupID,
                timestampMs: 1_765_000_000_000
            ))
            updated.handleInboundHandshakePayload(legacyOffer.encode(), from: legacyID)
            #expect(updated.startProximityVerification(with: legacyID))
            let rotated = await TestHelpers.waitUntil { toLegacy.count == 2 }
            #expect(rotated)
            let m1 = toLegacy.removeFirst()
            let m2 = toLegacy.removeFirst()

            // M2 converges, updated reaches `.readyToConfirm`, user confirms, and sheet dismisses.
            deliverLegacy(m2)
            updated.handleInboundHandshakePayload(toUpdated.removeFirst(), from: legacyID)
            for _ in 0..<3 {
                updatedBackend.emitSample(for: legacyID, distance: 0.20)
                currentTime = currentTime.addingTimeInterval(0.3)
            }
            guard case let .readyToConfirm(_, _, _, sasCode) = updated.verificationState else {
                Issue.record("Expected .readyToConfirm before post-confirm grace test, got \(updated.verificationState)")
                return
            }
            #expect(updated.consumeConfirmedProximityVerification(confirmedSASCode: sasCode) != nil)
            // Mirror `VerificationSheetView` dismissal after Codes Match: `didConfirmInSheet == true`
            // skips `cancelProximityVerification()`, preserving a reconciled SAS even if repair
            // completes before `.onDisappear` runs.
            #expect(!VerificationSheetView.shouldCancelProximityVerificationOnDismiss(didConfirmInSheet: true))
            #expect(VerificationSheetView.shouldCancelProximityVerificationOnDismiss(didConfirmInSheet: false))
            updated.clearProximityVerifySheetPeer(legacyID)
            #expect(updated.verificationState == .idle)
            #expect(updatedBackend.activeRunningPeers.contains(legacyID))

            // Obsolete M1 arrives at legacy during the post-confirm grace period, overwriting legacy
            // with invalidated token-1 and sending R1.
            deliverLegacy(m1)
            #expect(legacyRemoteToken == Data("updated-grace-repair-1".utf8))
            updated.handleInboundHandshakePayload(toUpdated.removeFirst(), from: legacyID)

            // Updated stays `.idle` until legacy confirms replacement, keeps live token-2 running,
            // and re-sends token-2 once.
            #expect(updated.verificationState == .idle)
            #expect(tokIdx == 2)
            #expect(toLegacy.count == 1)
            deliverLegacy(toLegacy.removeFirst())
            #expect(legacyRemoteToken == Data("updated-grace-repair-2".utf8))
            // Legacy's reply with its fresh responder nonce reconciles `.readyToConfirm` to the exact
            // replacement SAS (preserved across successful sheet dismissal) while bounded grace
            // cleanup still tears down the live session.
            updated.handleInboundHandshakePayload(toUpdated.removeFirst(), from: legacyID)
            guard case let .readyToConfirm(peerID: reconciledPeer, _, _, reconciledSAS) = updated.verificationState else {
                Issue.record("Expected reconciled .readyToConfirm after post-confirm legacy reply, got \(updated.verificationState)")
                return
            }
            #expect(reconciledPeer == legacyID)
            let expectedReplacementSAS = UWBProximityVerificationPolicy.deriveShortAuthCode(
                localFingerprint: legacyFP,
                remoteFingerprint: updatedFP,
                localNonce: try #require(legacyLocalNonce),
                remoteNonce: try #require(legacyRemoteNonce),
                localTokenData: legacyToken,
                remoteTokenData: try #require(legacyRemoteToken)
            )
            #expect(reconciledSAS == expectedReplacementSAS)
            #expect(toLegacy.isEmpty && toUpdated.isEmpty)

            // Bounded grace cleanup tears down the live session cleanly after the grace window.
            let cleanedUp = await TestHelpers.waitUntil { updated.activeSessionPeers.isEmpty }
            #expect(cleanedUp)
        }

        // 9. Post-confirm legacy repair for peer B must NOT overwrite peer C's active verification
        //    state: B's reconciled SAS is deferred while C ranges and completes, then surfaces
        //    cleanly once C finishes.
        do {
            let defaults = makeIsolatedDefaults()
            PrivacyModeSettings.setMode(.everyday, in: defaults)
            var currentTime = Date(timeIntervalSince1970: 1_765_000_000)
            var tokIdx = 0
            let updatedBackend = MockUWBBackend()
            updatedBackend.tokenGenerator = {
                tokIdx += 1
                return Data("updated-multi-\(tokIdx)".utf8)
            }
            let peerC = PeerID(str: "cccccccccccccccc")
            let peerCFP = String(repeating: "c", count: 64)
            let updated = UWBRangingService(
                backend: updatedBackend,
                now: { currentTime },
                userDefaults: defaults,
                tokenExchangeTimeoutSeconds: 10.0,
                postConfirmSessionGraceSeconds: 5.0,
                crewRadarRetryDelaySeconds: 0.03
            )
            updated.setEnabled(true)
            updated.localFingerprintProvider = { updatedFP }
            updated.peerFingerprintProvider = { peer in peer == peerC ? peerCFP : legacyFP }
            updated.hasEstablishedNoiseSession = { _ in true }
            updated.peerSupportsUWB = { _ in true }
            updated.isPeerAuthorizedForCrewRanging = { _, _ in false }

            let legacyToken = Data("legacy-b-multi-tok".utf8)
            let peerCToken = Data("peer-c-tok".utf8)
            let peerCNonce = Data(repeating: 0xC1, count: 16)
            var legacyRemoteToken: Data?
            var legacyLocalNonce: Data?
            var legacyRemoteNonce: Data?
            var seq: UInt8 = 0x90
            var toLegacy: [Data] = []
            var toUpdatedFromLegacy: [Data] = []
            var toPeerC: [Data] = []
            updated.sendHandshakePayload = { payload, dest in
                if dest == legacyID {
                    toLegacy.append(payload)
                } else if dest == peerC {
                    toPeerC.append(payload)
                }
            }

            let deliverLegacy: (Data) -> Void = { raw in
                guard let payload = UWBHandshakePayload.decode(raw),
                      payload.purpose == .proximityVerify,
                      let remoteNonce = payload.challengeNonce,
                      payload.inReplyToNonce == nil,
                      legacyRemoteToken != payload.discoveryTokenData else {
                    return
                }
                seq &+= 1
                let fresh = Data(repeating: seq, count: 16)
                legacyRemoteToken = payload.discoveryTokenData
                legacyLocalNonce = fresh
                legacyRemoteNonce = remoteNonce
                if let reply = UWBHandshakePayload(
                    purpose: .proximityVerify,
                    discoveryTokenData: legacyToken,
                    challengeNonce: fresh,
                    inReplyToNonce: remoteNonce,
                    groupID: nil,
                    timestampMs: 1_765_000_600_000
                ) {
                    toUpdatedFromLegacy.append(reply.encode())
                }
            }

            // Confirm legacy peer B on retry M2.
            let legacyOffer = try #require(UWBHandshakePayload(
                purpose: .crewRadar,
                discoveryTokenData: legacyToken,
                challengeNonce: nil,
                groupID: groupID,
                timestampMs: 1_765_000_000_000
            ))
            updated.handleInboundHandshakePayload(legacyOffer.encode(), from: legacyID)
            #expect(updated.startProximityVerification(with: legacyID))
            let rotated = await TestHelpers.waitUntil { toLegacy.count == 2 }
            #expect(rotated)
            let m1B = toLegacy.removeFirst()
            let m2B = toLegacy.removeFirst()
            deliverLegacy(m2B)
            updated.handleInboundHandshakePayload(toUpdatedFromLegacy.removeFirst(), from: legacyID)
            for _ in 0..<3 {
                updatedBackend.emitSample(for: legacyID, distance: 0.20)
                currentTime = currentTime.addingTimeInterval(0.3)
            }
            guard case let .readyToConfirm(_, _, _, sasB) = updated.verificationState else {
                Issue.record("Expected .readyToConfirm for B, got \(updated.verificationState)")
                return
            }
            #expect(updated.consumeConfirmedProximityVerification(confirmedSASCode: sasB) != nil)

            // Immediately start verifying peer C during B's grace window.
            #expect(updated.startProximityVerification(with: peerC))
            let cInit = try #require(UWBHandshakePayload.decode(toPeerC.removeFirst()))
            let cReply = try #require(UWBHandshakePayload(
                purpose: .proximityVerify,
                discoveryTokenData: peerCToken,
                challengeNonce: peerCNonce,
                inReplyToNonce: cInit.challengeNonce,
                groupID: nil,
                timestampMs: 1_765_000_610_000
            ))
            updated.handleInboundHandshakePayload(cReply.encode(), from: peerC)
            if case .ranging(peerID: peerC, _, _, _) = updated.verificationState {
                // Expected
            } else {
                Issue.record("Expected .ranging for C, got \(updated.verificationState)")
            }

            // While C is ranging, obsolete M1 overwrites B -> R1 -> repair M2 -> B replies with new nonce.
            deliverLegacy(m1B)
            updated.handleInboundHandshakePayload(toUpdatedFromLegacy.removeFirst(), from: legacyID)
            deliverLegacy(toLegacy.removeFirst())
            updated.handleInboundHandshakePayload(toUpdatedFromLegacy.removeFirst(), from: legacyID)

            // C's active ranging state MUST remain undisturbed and complete 3 close samples!
            if case .ranging(peerID: peerC, _, _, _) = updated.verificationState {
                // Expected
            } else {
                Issue.record("Peer B post-confirm reply clobbered peer C verification state: \(updated.verificationState)")
            }
            for _ in 0..<3 {
                updatedBackend.emitSample(for: peerC, distance: 0.20)
                currentTime = currentTime.addingTimeInterval(0.3)
            }
            guard case let .readyToConfirm(peerID: readyPeerC, _, _, sasC) = updated.verificationState else {
                Issue.record("Expected .readyToConfirm for C after 3 close samples, got \(updated.verificationState)")
                return
            }
            #expect(readyPeerC == peerC)

            // Once C is confirmed, B's deferred reconciled SAS surfaces cleanly.
            #expect(updated.consumeConfirmedProximityVerification(confirmedSASCode: sasC) != nil)
            guard case let .readyToConfirm(peerID: surfacedB, _, _, reconciledSASB) = updated.verificationState else {
                Issue.record("Expected deferred reconciled .readyToConfirm for B after C confirmed, got \(updated.verificationState)")
                return
            }
            #expect(surfacedB == legacyID)
            let expectedReconciledB = UWBProximityVerificationPolicy.deriveShortAuthCode(
                localFingerprint: legacyFP,
                remoteFingerprint: updatedFP,
                localNonce: try #require(legacyLocalNonce),
                remoteNonce: try #require(legacyRemoteNonce),
                localTokenData: legacyToken,
                remoteTokenData: try #require(legacyRemoteToken)
            )
            #expect(reconciledSASB == expectedReconciledB)
            updated.stopAllSessions(notifyPeers: false)
        }

        // 10. Cancelling Point-to-Verify before the legacy retry delay cancels the pending retry cleanly.
        let cancelDefaults = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: cancelDefaults)
        let cancelService = UWBRangingService(
            backend: MockUWBBackend(),
            userDefaults: cancelDefaults,
            tokenExchangeTimeoutSeconds: 10.0,
            crewRadarRetryDelaySeconds: 0.03
        )
        cancelService.setEnabled(true)
        cancelService.localFingerprintProvider = { updatedFP }
        cancelService.peerFingerprintProvider = { _ in legacyFP }
        cancelService.hasEstablishedNoiseSession = { _ in true }
        cancelService.peerSupportsUWB = { _ in true }
        cancelService.isPeerAuthorizedForCrewRanging = { _, _ in false }
        var sentPayloads: [UWBHandshakePayload] = []
        cancelService.sendHandshakePayload = { raw, _ in
            if let decoded = UWBHandshakePayload.decode(raw) {
                sentPayloads.append(decoded)
            }
        }
        let cancelLegacyOffer = try #require(UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("cancel-legacy-tok".utf8),
            challengeNonce: nil,
            groupID: groupID,
            timestampMs: 1_765_000_000_000
        ))
        cancelService.handleInboundHandshakePayload(cancelLegacyOffer.encode(), from: legacyID)
        #expect(cancelService.startProximityVerification(with: legacyID))
        #expect(sentPayloads.count == 1)
        cancelService.cancelProximityVerification()
        #expect(sentPayloads.count == 2) // initial `.proximityVerify` + `.stop`
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(sentPayloads.count == 2)
    }

    @Test func lateOpenCrewRadarConvergesWithoutCacheAcrossResetsAndCrossGroupConsent() throws {
        let defaultsA = makeIsolatedDefaults()
        let defaultsB = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: defaultsA)
        PrivacyModeSettings.setMode(.everyday, in: defaultsB)

        var now = Date(timeIntervalSince1970: 1_765_000_000)
        let backendA = MockUWBBackend()
        let backendB = MockUWBBackend()
        backendA.tokenToReturn = Data("alice-early-token".utf8)
        backendB.tokenToReturn = Data("bob-late-token".utf8)

        let alice = UWBRangingService(backend: backendA, now: { now }, userDefaults: defaultsA)
        let bob = UWBRangingService(backend: backendB, now: { now }, userDefaults: defaultsB)
        alice.setEnabled(true)
        bob.setEnabled(true)

        let aliceID = PeerID(str: "aaaaaaaaaaaaaaaa")
        let bobID = PeerID(str: "bbbbbbbbbbbbbbbb")
        let group1 = Data(repeating: 0x33, count: 16)
        let group2 = Data(repeating: 0x34, count: 16)

        var aliceAllowedGroups: Set<Data> = [group1]
        var bobAllowedGroups: Set<Data> = []

        alice.hasEstablishedNoiseSession = { _ in true }
        alice.peerSupportsUWB = { _ in true }
        alice.isPeerAuthorizedForCrewRanging = { peer, gid in
            peer == bobID && aliceAllowedGroups.contains(gid)
        }

        bob.hasEstablishedNoiseSession = { _ in true }
        bob.peerSupportsUWB = { _ in true }
        bob.isPeerAuthorizedForCrewRanging = { peer, gid in
            peer == aliceID && bobAllowedGroups.contains(gid)
        }

        var aToBCount = 0
        var bToACount = 0
        var lastAToBPayload: Data?
        alice.sendHandshakePayload = { payload, _ in
            aToBCount += 1
            lastAToBPayload = payload
            bob.handleInboundHandshakePayload(payload, from: aliceID)
        }
        bob.sendHandshakePayload = { payload, _ in
            bToACount += 1
            alice.handleInboundHandshakePayload(payload, from: bobID)
        }

        // 1. Late-open Crew Radar: Alice opens G1 before Bob consents -> Bob drops without caching.
        //    When Bob opens G1 once, Alice runs Bob's token in Subcase A and echoes Bob's nonce + G1,
        //    so both sides converge immediately without any pending-offer cache.
        #expect(alice.startCrewRanging(with: bobID, groupID: group1))
        #expect(aToBCount == 1 && bToACount == 0)
        #expect(backendA.ranPeers.isEmpty && backendB.ranPeers.isEmpty)

        bobAllowedGroups = [group1]
        #expect(bob.startCrewRanging(with: aliceID, groupID: group1))
        #expect(aToBCount == 2 && bToACount == 1)
        #expect(backendA.ranPeers.count == 1)
        #expect(backendB.ranPeers.count == 1)
        #expect(backendA.ranPeers.last?.1 == Data("bob-late-token".utf8))
        #expect(backendB.ranPeers.last?.1 == Data("alice-early-token".utf8))
        let reply1 = try #require(lastAToBPayload.flatMap { UWBHandshakePayload.decode($0) })
        #expect(reply1.groupID == group1)
        #expect(reply1.challengeNonce == nil)
        #expect(reply1.inReplyToNonce != nil)

        // 2. Recovery after Bob resets radio state before opening Crew Radar (UWB off/on,
        //    Stealth Mode toggle, identity reset, and panic wipe): Alice still holds her awaiting
        //    session without having received `.stop`, and Bob's first open still converges both sides.
        let resetEvents: [() -> Void] = [
            {
                bob.setEnabled(false)
                bob.setEnabled(true)
            },
            {
                PrivacyModeSettings.setMode(.stealth, in: defaultsB)
                bob.refreshForPrivacyMode()
                PrivacyModeSettings.setMode(.everyday, in: defaultsB)
                bob.refreshForPrivacyMode()
                bob.setEnabled(true)
            },
            { bob.resetForIdentityChange() },
            {
                bob.resetForPanic()
                bob.setEnabled(true)
            }
        ]
        for (idx, resetBob) in resetEvents.enumerated() {
            alice.stopAllSessions(notifyPeers: false)
            bob.stopAllSessions(notifyPeers: false)
            aliceAllowedGroups = [group1]
            bobAllowedGroups = []
            backendA.tokenToReturn = Data("alice-reset-\(idx)".utf8)
            backendB.tokenToReturn = Data("bob-reset-\(idx)".utf8)
            now = now.addingTimeInterval(1)
            let ranABefore = backendA.ranPeers.count
            let ranBBefore = backendB.ranPeers.count

            #expect(alice.startCrewRanging(with: bobID, groupID: group1))
            #expect(backendA.ranPeers.count == ranABefore)
            #expect(backendB.ranPeers.count == ranBBefore)

            resetBob()
            bobAllowedGroups = [group1]
            #expect(bob.startCrewRanging(with: aliceID, groupID: group1))
            #expect(backendA.ranPeers.count == ranABefore + 1, "Alice failed to converge after reset #\(idx)")
            #expect(backendB.ranPeers.count == ranBBefore + 1, "Bob failed to converge after reset #\(idx)")
            #expect(backendA.ranPeers.last?.1 == Data("bob-reset-\(idx)".utf8))
            #expect(backendB.ranPeers.last?.1 == Data("alice-reset-\(idx)".utf8))
        }

        // 3. Asymmetric cross-group consent (strict per-group isolation):
        //    Alice consents ONLY to G1; Bob consents ONLY to G2.
        //    Opening disjoint groups must NOT range on either side; once Bob also opens G1,
        //    both converge cleanly on G1.
        alice.stopAllSessions(notifyPeers: false)
        bob.stopAllSessions(notifyPeers: false)
        aliceAllowedGroups = [group1]
        bobAllowedGroups = [group2]
        backendA.tokenToReturn = Data("alice-g1-only".utf8)
        backendB.tokenToReturn = Data("bob-g2-only".utf8)
        let ranADisjoint = backendA.ranPeers.count
        let ranBDisjoint = backendB.ranPeers.count

        #expect(alice.startCrewRanging(with: bobID, groupID: group1))
        #expect(bob.startCrewRanging(with: aliceID, groupID: group2))
        #expect(backendA.ranPeers.count == ranADisjoint)
        #expect(backendB.ranPeers.count == ranBDisjoint)

        bobAllowedGroups.insert(group1)
        backendB.tokenToReturn = Data("bob-now-g1".utf8)
        #expect(bob.startCrewRanging(with: aliceID, groupID: group1))
        #expect(backendA.ranPeers.count == ranADisjoint + 1)
        #expect(backendB.ranPeers.count == ranBDisjoint + 1)
        #expect(backendA.ranPeers.last?.1 == Data("bob-now-g1".utf8))
        #expect(backendB.ranPeers.last?.1 == Data("alice-g1-only".utf8))

        // 4. Overlapping cross-group consent: Alice consents to G1 + G2, Bob consents ONLY to G2.
        //    Alice opens G1 (Bob refuses), then Bob opens G2 -> Alice authorizes G2, echoes G2 in
        //    her reciprocal reply, and Bob accepts it so both converge on mutually authorized G2.
        alice.stopAllSessions(notifyPeers: false)
        bob.stopAllSessions(notifyPeers: false)
        aliceAllowedGroups = [group1, group2]
        bobAllowedGroups = [group2]
        backendA.tokenToReturn = Data("alice-g1g2".utf8)
        backendB.tokenToReturn = Data("bob-g2-shared".utf8)
        let ranAOverlap = backendA.ranPeers.count
        let ranBOverlap = backendB.ranPeers.count

        #expect(alice.startCrewRanging(with: bobID, groupID: group1))
        #expect(backendA.ranPeers.count == ranAOverlap)
        #expect(backendB.ranPeers.count == ranBOverlap)

        #expect(bob.startCrewRanging(with: aliceID, groupID: group2))
        #expect(backendA.ranPeers.count == ranAOverlap + 1)
        #expect(backendB.ranPeers.count == ranBOverlap + 1)
        #expect(backendA.ranPeers.last?.1 == Data("bob-g2-shared".utf8))
        #expect(backendB.ranPeers.last?.1 == Data("alice-g1g2".utf8))
        let overlapReply = try #require(lastAToBPayload.flatMap { UWBHandshakePayload.decode($0) })
        #expect(overlapReply.groupID == group2)

        // 5. Delayed reciprocal `.crewRadar` reply arriving after Alice stopped her session is
        //    dropped by `inReplyToNonce` live-session check and never reopens a session.
        alice.stopAllSessions(notifyPeers: false)
        bob.stopAllSessions(notifyPeers: false)
        aliceAllowedGroups = [group1]
        var capturedInit: Data?
        alice.sendHandshakePayload = { payload, _ in capturedInit = payload }
        #expect(alice.startCrewRanging(with: bobID, groupID: group1))
        let initNonce = try #require(capturedInit.flatMap { UWBHandshakePayload.decode($0)?.challengeNonce })
        alice.stopSession(for: bobID, notifyPeer: false)
        let ranAfterStop = backendA.ranPeers.count
        let delayedReply = try #require(UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("delayed-bob-token".utf8),
            challengeNonce: nil,
            inReplyToNonce: initNonce,
            groupID: group1,
            timestampMs: UInt64(now.addingTimeInterval(5).timeIntervalSince1970 * 1000)
        ))
        alice.handleInboundHandshakePayload(delayedReply.encode(), from: bobID)
        #expect(backendA.ranPeers.count == ranAfterStop)
        #expect(!alice.activeSessionPeers.contains(bobID))
    }

    @Test func staleOrConflictingCrewRadarRespectsActiveProximityVerifyWhileNewerRecoversFromDroppedStop() throws {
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
        service.isPeerAuthorizedForCrewRanging = { incoming, gid in incoming == peer && gid == crewGroupID }

        #expect(service.startProximityVerification(with: peer))
        let verifyReply = try #require(UWBHandshakePayload(
            purpose: .proximityVerify,
            discoveryTokenData: sharedPeerToken,
            challengeNonce: Data(repeating: 0x77, count: 16),
            timestampMs: 1_765_000_010_000
        ))
        service.handleInboundHandshakePayload(verifyReply.encode(), from: peer)
        #expect(sent.count == 1)
        #expect(backend.ranPeers.count == 1)
        let verifyState = service.verificationState

        // 1. Delayed/reordered Crew Radar carrying the same discoveryTokenData is ignored.
        let staleSameTokenCrew = try #require(UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: sharedPeerToken,
            groupID: crewGroupID,
            timestampMs: 1_765_000_010_000
        ))
        service.handleInboundHandshakePayload(staleSameTokenCrew.encode(), from: peer)
        #expect(sent.count == 1)
        #expect(backend.ranPeers.count == 1)
        #expect(service.verificationState == verifyState)

        // 2. Delayed/reordered Crew Radar from a monotonic (nonce-bearing) sender with an older
        //    token & older sender timestamp is ignored.
        let staleOlderTokenCrew = try #require(UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("peer-old-crew-token".utf8),
            challengeNonce: Data(repeating: 0x88, count: 16),
            groupID: crewGroupID,
            timestampMs: 1_765_000_009_000
        ))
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
        let newerCrewWhileReady = try #require(UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("peer-new-crew-token-1".utf8),
            groupID: crewGroupID,
            timestampMs: 1_765_000_020_000
        ))
        service.handleInboundHandshakePayload(newerCrewWhileReady.encode(), from: peer)
        #expect(sent.count == 1)
        #expect(backend.ranPeers.count == 1)
        #expect(service.verificationState == readyState)

        // 4. While still `.ranging` (not `.readyToConfirm`), a genuinely newer Crew Radar token
        //    recovers cleanly if the peer's `.stop` packet was lost over BLE.
        service.cancelProximityVerification()
        sent.removeAll()
        #expect(service.startProximityVerification(with: peer))
        service.handleInboundHandshakePayload(verifyReply.encode(), from: peer)
        #expect(sent.count == 1)
        let ranBeforeRecovery = backend.ranPeers.count
        let newerCrewRecovery = try #require(UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("peer-new-crew-token-2".utf8),
            challengeNonce: Data(repeating: 0x99, count: 16),
            groupID: crewGroupID,
            timestampMs: 1_765_000_025_000
        ))
        service.handleInboundHandshakePayload(newerCrewRecovery.encode(), from: peer)
        #expect(sent.count == 2)
        #expect(backend.ranPeers.count == ranBeforeRecovery + 1)
        #expect(service.verificationState == .idle)

        // 5. Legacy (`18cfe41`) peer without monotonic timestamps cancels ranging Point-to-Verify
        //    with `.stop` dropped and reopens Crew Radar after a backward wall-clock correction
        //    (fresh token, `challengeNonce == nil`, older timestamp): must still recover and reply.
        service.stopAllSessions(notifyPeers: false)
        sent.removeAll()
        #expect(service.startProximityVerification(with: peer))
        service.handleInboundHandshakePayload(verifyReply.encode(), from: peer)
        #expect(sent.count == 1)
        let ranBeforeLegacyRecovery = backend.ranPeers.count
        let legacyClockRollbackCrew = try #require(UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("legacy-rollback-crew-token".utf8),
            challengeNonce: nil,
            groupID: crewGroupID,
            timestampMs: 1_765_000_005_000
        ))
        service.handleInboundHandshakePayload(legacyClockRollbackCrew.encode(), from: peer)
        #expect(sent.count == 2)
        #expect(backend.ranPeers.count == ranBeforeLegacyRecovery + 1)
        #expect(backend.ranPeers.last?.1 == Data("legacy-rollback-crew-token".utf8))
        #expect(service.verificationState == .idle)
    }

    @Test func resolvedUWBVerificationPeerIDHidesCardWhenPeerLacksUWBUnlessSessionIsActive() {
        let noiseKey = Data((0..<32).map { UInt8($0 + 1) })
        let fullPeer = PeerID(hexData: noiseKey)
        let shortPeer = fullPeer.toShort()
        let ephemeralPeer = PeerID(str: "0123456789fedcba")
        let otherPeer = PeerID(str: "0011223344556677")

        #expect(VerificationSheetView.resolvedUWBVerificationPeerID(
            selectedPeerID: shortPeer,
            verificationState: .idle,
            isHardwareActive: true,
            isPeerVerified: { _ in false },
            peerSupportsUWB: { _ in false }
        ) == nil)
        #expect(VerificationSheetView.resolvedUWBVerificationPeerID(
            selectedPeerID: shortPeer,
            verificationState: .failed(reason: "Peer declined or does not have Ultra Wideband enabled."),
            isHardwareActive: true,
            isPeerVerified: { _ in false },
            peerSupportsUWB: { _ in false }
        ) == nil)
        #expect(VerificationSheetView.resolvedUWBVerificationPeerID(
            selectedPeerID: fullPeer,
            verificationState: .idle,
            isHardwareActive: true,
            resolveUWBPeerID: { _ in ephemeralPeer },
            isPeerVerified: { _ in false },
            peerSupportsUWB: { _ in true }
        ) == ephemeralPeer)

        let rangingState: UWBProximityVerificationState = .ranging(
            peerID: ephemeralPeer,
            distanceMeters: 0.25,
            consecutiveCloseSamples: 1,
            requiredSamples: 3
        )
        #expect(VerificationSheetView.resolvedUWBVerificationPeerID(
            selectedPeerID: fullPeer,
            verificationState: rangingState,
            isHardwareActive: true,
            resolveUWBPeerID: { _ in ephemeralPeer },
            isPeerVerified: { _ in false },
            peerSupportsUWB: { _ in false }
        ) == ephemeralPeer)
        #expect(VerificationSheetView.resolvedUWBVerificationPeerID(
            selectedPeerID: otherPeer,
            verificationState: rangingState,
            isHardwareActive: true,
            isPeerVerified: { _ in false },
            peerSupportsUWB: { _ in false }
        ) == nil)
        #expect(VerificationSheetView.resolvedUWBVerificationPeerID(
            selectedPeerID: nil,
            verificationState: rangingState,
            isHardwareActive: true,
            isPeerVerified: { _ in false },
            peerSupportsUWB: { _ in false }
        ) == ephemeralPeer)

        // Post-confirm reconciled `.readyToConfirm` SAS remains displayable even after local
        // verification already persisted, while `.idle` stays hidden for verified peers.
        let readyState: UWBProximityVerificationState = .readyToConfirm(
            peerID: ephemeralPeer,
            fingerprint: String(repeating: "f", count: 64),
            measuredDistanceMeters: 0.20,
            sasCode: "664 769"
        )
        #expect(VerificationSheetView.resolvedUWBVerificationPeerID(
            selectedPeerID: fullPeer,
            verificationState: readyState,
            isHardwareActive: true,
            resolveUWBPeerID: { _ in ephemeralPeer },
            isPeerVerified: { _ in true },
            peerSupportsUWB: { _ in true }
        ) == ephemeralPeer)
        #expect(VerificationSheetView.resolvedUWBVerificationPeerID(
            selectedPeerID: nil,
            verificationState: readyState,
            isHardwareActive: true,
            isPeerVerified: { _ in true },
            peerSupportsUWB: { _ in true }
        ) == ephemeralPeer)
        #expect(VerificationSheetView.resolvedUWBVerificationPeerID(
            selectedPeerID: fullPeer,
            verificationState: .idle,
            isHardwareActive: true,
            resolveUWBPeerID: { _ in ephemeralPeer },
            isPeerVerified: { _ in true },
            peerSupportsUWB: { _ in true }
        ) == nil)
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
        transport.peerCapabilities[peer] = [.uwbRanging]
        #expect(uwb.startProximityVerification(with: peer))
        let reply = UWBHandshakePayload(
            purpose: .proximityVerify,
            discoveryTokenData: Data("peer-token".utf8),
            challengeNonce: Data(repeating: 0x33, count: 16),
            timestampMs: 1_765_000_000_000
        )!
        uwb.handleInboundHandshakePayload(reply.encode(), from: peer)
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
        uwb.handleInboundHandshakePayload(reply.encode(), from: peer)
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
            transport.peerCapabilities[peer] = [.uwbRanging]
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

    private struct ChatViewModelUWBTestFixture {
        let identityManager: MockIdentityManager
        let transport: MockTransport
        let viewModel: ChatViewModel
        let verificationModel: VerificationModel
    }

    private func makeChatViewModelUWBTestFixture(
        configureTransport: ((MockTransport) -> Void)? = nil
    ) -> ChatViewModelUWBTestFixture {
        let keychain = MockKeychain()
        let keychainHelper = MockKeychainHelper()
        let idBridge = NostrIdentityBridge(keychain: keychainHelper)
        let identityManager = MockIdentityManager(keychain)
        let locationDefaults = makeIsolatedDefaults()
        let locationManager = LocationChannelManager(storage: locationDefaults)
        let defaults = makeIsolatedDefaults()
        let transport = MockTransport()
        configureTransport?(transport)

        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: identityManager,
            transport: transport,
            locationManager: locationManager,
            userDefaults: defaults,
            panicMediaWipe: {}
        )
        let privateConversationModel = PrivateConversationModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations
        )
        let verificationModel = VerificationModel(
            chatViewModel: viewModel,
            privateConversationModel: privateConversationModel
        )
        return ChatViewModelUWBTestFixture(
            identityManager: identityManager,
            transport: transport,
            viewModel: viewModel,
            verificationModel: verificationModel
        )
    }

    @Test func coordinatorEnforcesPeerUWBCapabilityCrewAuthAndClearsInitiatedConsentOnTeardown() throws {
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

        var groupIsActive = true
        var recordedInitiations: [(PeerID, Data, Bool)] = []
        coordinator.configure(
            transport: transport,
            localFingerprint: { myFP },
            isPeerBlocked: { _ in false },
            isPeerAuthorizedForCrewRanging: { [weak coordinator] peer, gid in
                let initiated = coordinator?.hasInitiatedCrewRanging(for: gid) ?? false
                recordedInitiations.append((peer, gid, initiated))
                return groupIsActive && peer.toShort() == memberPeer && gid == groupID
            },
            hasEstablishedNoiseSession: { _ in true },
            peerFingerprint: { peer in
                peer.toShort() == memberPeer ? memberFP : nonMemberFP
            },
            onPeerVerifiedByUWB: { _, _ in true },
            isActiveGroup: { gid in
                groupIsActive && gid == groupID
            }
        )
        uwb.setEnabled(true)

        // 1. Point-to-Verify fails closed when peer lacks .uwbRanging; succeeds once advertised.
        #expect(!uwb.startProximityVerification(with: nonMemberPeer))
        #expect(transport.sentUWB.isEmpty)
        transport.peerCapabilities[nonMemberPeer] = [.uwbRanging]
        #expect(uwb.startProximityVerification(with: nonMemberPeer))
        #expect(transport.sentUWB.count == 1)
        uwb.cancelProximityVerification()
        transport.sentUWB.removeAll()

        // 2. Inbound Crew Radar from non-member is dropped; from authorized member is answered.
        let crewHandshake = try #require(UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("remote-crew-token".utf8),
            groupID: groupID,
            timestampMs: 1_765_000_000_000
        ))
        coordinator.handleUWBHandshakePayload(crewHandshake.encode(), from: nonMemberPeer)
        #expect(transport.sentUWB.isEmpty)
        #expect(recordedInitiations.last?.2 == false)

        coordinator.handleUWBHandshakePayload(crewHandshake.encode(), from: memberPeer)
        #expect(transport.sentUWB.count == 1)
        #expect(transport.sentUWB.first?.1 == memberPeer)
        #expect(recordedInitiations.last?.2 == false)

        // 3. Starting Crew Radar records initiation; group removal, pruning, UWB off,
        //    identity change, and panic wipe clear it immediately.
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
        #expect(coordinator.hasInitiatedCrewRanging(for: groupID))
        coordinator.handleUWBHandshakePayload(crewHandshake.encode(), from: memberPeer)
        #expect(recordedInitiations.last?.2 == true)

        coordinator.handleGroupRemoved(groupID)
        #expect(!coordinator.hasInitiatedCrewRanging(for: groupID))

        uwb.stopAllSessions(notifyPeers: false)
        #expect(coordinator.startCrewUWBRanging(for: group) == 1)
        coordinator.pruneInitiatedCrewGroups(activeGroupIDs: [])
        #expect(!coordinator.hasInitiatedCrewRanging(for: groupID))

        uwb.stopAllSessions(notifyPeers: false)
        #expect(coordinator.startCrewUWBRanging(for: group) == 1)
        uwb.setEnabled(false)
        uwb.setEnabled(true)
        #expect(!coordinator.hasInitiatedCrewRanging(for: groupID))

        uwb.stopAllSessions(notifyPeers: false)
        #expect(coordinator.startCrewUWBRanging(for: group) == 1)
        coordinator.resetForIdentityChange()
        #expect(!coordinator.hasInitiatedCrewRanging(for: groupID))

        uwb.stopAllSessions(notifyPeers: false)
        #expect(coordinator.startCrewUWBRanging(for: group) == 1)
        coordinator.resetForPanic()
        uwb.setEnabled(true)
        #expect(!coordinator.hasInitiatedCrewRanging(for: groupID))

        // 4. Starting Crew Radar for a removed/inactive group fails closed without recording consent.
        groupIsActive = false
        transport.sentUWB.removeAll()
        #expect(coordinator.startCrewUWBRanging(for: group) == 0)
        #expect(transport.sentUWB.isEmpty)
        #expect(!coordinator.hasInitiatedCrewRanging(for: groupID))
    }

    @Test func chatViewModelAuthorizesCrewRadarOnlyForTrustedActiveMembersAndRevokesOnLeave() throws {
        let fixture = makeChatViewModelUWBTestFixture()
        let viewModel = fixture.viewModel
        let transport = fixture.transport
        let identityManager = fixture.identityManager
        let verificationModel = fixture.verificationModel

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

        // Unsolicited zero-click invite from an untrusted stranger is rejected EVEN IF it sets `crewModeEnabled = true`.
        let aliceSigningKey = Data(repeating: 0x0A, count: 32)
        let meMember = GroupMember(fingerprint: myFP, signingKey: Data(repeating: 0x0B, count: 32), nickname: "me")
        let aliceMember = GroupMember(fingerprint: aliceFP, signingKey: aliceSigningKey, nickname: "alice")
        let malloryMember = GroupMember(fingerprint: malloryFP, signingKey: Data(repeating: 0x0C, count: 32), nickname: "mallory")
        let unsolicitedGroup = BitchatGroup(
            groupID: groupID,
            name: "unsolicited",
            epoch: 1,
            members: [aliceMember, meMember],
            creatorFingerprint: aliceFP,
            crewModeEnabled: true
        )
        #expect(viewModel.groupStore.upsert(unsolicitedGroup, key: Data(repeating: 0x22, count: 32)))
        #expect(!viewModel.isAuthorizedCrewRangingPeer(aliceShortPeer, inGroupID: groupID))
        #expect(!viewModel.isAuthorizedCrewRangingPeer(malloryPeer, inGroupID: groupID))

        // Explicitly opening Crew Radar for the group authorizes active members (even with `crewModeEnabled == false`),
        // and leaving the group via ChatGroupCoordinator synchronously revokes remembered consent on the coordinator.
        let coordDefaults = makeIsolatedDefaults()
        PrivacyModeSettings.setMode(.everyday, in: coordDefaults)
        let uwb = UWBRangingService(backend: MockUWBBackend(), userDefaults: coordDefaults)
        let triBand = TriBandRadioCoordinator(
            uwbService: uwb,
            wifiBulkService: WiFiBulkTransferService(backend: LoopbackWiFiBulkBackend(), userDefaults: coordDefaults),
            loraBridgeService: LoRaBridgeService(backend: MockLoRaBackend(), userDefaults: coordDefaults)
        )
        let triBandTransport = MockTriBandTransport()
        triBand.configure(
            transport: triBandTransport,
            localFingerprint: { myFP },
            isPeerBlocked: { _ in false },
            hasEstablishedNoiseSession: { _ in true },
            peerFingerprint: { $0.toShort() == aliceShortPeer ? aliceFP : malloryFP },
            onPeerVerifiedByUWB: { _, _ in true },
            isActiveGroup: { viewModel.groupStore.group(withID: $0) != nil }
        )
        uwb.setEnabled(true)
        #expect(triBand.startCrewUWBRanging(for: unsolicitedGroup) == 0)
        #expect(triBand.hasInitiatedCrewRanging(for: groupID))
        #expect(viewModel.isAuthorizedCrewRangingPeer(
            aliceShortPeer,
            inGroupID: groupID,
            locallyInitiated: triBand.hasInitiatedCrewRanging(for: groupID)
        ))
        #expect(!viewModel.isAuthorizedCrewRangingPeer(
            malloryPeer,
            inGroupID: groupID,
            locallyInitiated: triBand.hasInitiatedCrewRanging(for: groupID)
        ))

        let groupCoord = ChatGroupCoordinator(
            context: viewModel,
            triBandRadioCoordinator: triBand
        )
        groupCoord.leaveGroup(peerID: unsolicitedGroup.peerID)
        #expect(!triBand.hasInitiatedCrewRanging(for: groupID))

        // A higher-epoch re-invite reusing the same groupID (same or different creator) does NOT inherit pre-leave consent.
        let reinvited = BitchatGroup(
            groupID: groupID,
            name: "reinvited",
            epoch: 2,
            members: [aliceMember, meMember],
            creatorFingerprint: aliceFP,
            crewModeEnabled: true
        )
        #expect(viewModel.groupStore.upsert(reinvited, key: Data(repeating: 0x23, count: 32)))
        #expect(!viewModel.isAuthorizedCrewRangingPeer(
            aliceShortPeer,
            inGroupID: groupID,
            locallyInitiated: triBand.hasInitiatedCrewRanging(for: groupID)
        ))

        // Normal locally created group (`crewModeEnabled == false`) authorizes members and rejects non-members.
        let created = try #require(viewModel.groupStore.createGroup(named: "my-crew", creator: meMember))
        #expect(!created.crewModeEnabled)
        let ownedGroupID = created.groupID
        _ = try #require(viewModel.groupStore.rotateKey(groupID: ownedGroupID, members: [meMember, aliceMember]))
        #expect(viewModel.isAuthorizedCrewRangingPeer(aliceShortPeer, inGroupID: ownedGroupID))
        #expect(!viewModel.isAuthorizedCrewRangingPeer(malloryPeer, inGroupID: ownedGroupID))

        // Blocking the member's fingerprint immediately revokes authorization.
        identityManager.setBlocked(aliceFP, isBlocked: true)
        #expect(!viewModel.isAuthorizedCrewRangingPeer(aliceShortPeer, inGroupID: ownedGroupID))
        identityManager.setBlocked(aliceFP, isBlocked: false)
        #expect(viewModel.isAuthorizedCrewRangingPeer(aliceShortPeer, inGroupID: ownedGroupID))

        // Live Noise-session key is required: no fallback to announce-registry fingerprints.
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

        // Spoofed co-admin invite claiming OUR fingerprint as creatorFingerprint must NOT authorize stranger.
        let spoofedSelfCreatorGroupID = Data(repeating: 0x64, count: 16)
        let spoofedSelfCreatorGroup = BitchatGroup(
            groupID: spoofedSelfCreatorGroupID,
            name: "spoofed-self",
            epoch: 1,
            members: [meMember, malloryMember],
            creatorFingerprint: myFP,
            adminFingerprints: [myFP, malloryFP],
            crewModeEnabled: true
        )
        #expect(viewModel.groupStore.upsert(spoofedSelfCreatorGroup, key: Data(repeating: 0x55, count: 32)))
        #expect(!viewModel.isAuthorizedCrewRangingPeer(malloryPeer, inGroupID: spoofedSelfCreatorGroupID))

        // Verified live sender on a non-participated group is authorized; stranger spoofing them as creator is rejected.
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

    @Test func verificationModelInvalidatesOnCapabilityOnlyAnnounceAndPreSeededDowngrade() {
        let fixture = makeChatViewModelUWBTestFixture()
        let viewModel = fixture.viewModel
        let transport = fixture.transport
        let verificationModel = fixture.verificationModel

        let peerNoiseKey = Data((0..<32).map { UInt8($0 + 0x20) })
        let peerID = PeerID(hexData: peerNoiseKey).toShort()
        transport.connectedPeers.insert(peerID)
        transport.peerNicknames[peerID] = "alice"
        transport.peerFingerprints[peerID] = peerNoiseKey.sha256Fingerprint()
        viewModel.didReceiveTransportEvent(.peerListUpdated([peerID]))
        #expect(!verificationModel.peerSupportsUWB(for: peerID))

        let revisionBeforeEnable = viewModel.peerCapabilitiesRevision
        let enableChanges = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = verificationModel.peerSupportsUWB(for: peerID)
        } onChange: {
            enableChanges.withLock { $0 += 1 }
        }

        // Peer enables UWB while staying connected (no nickname, roster, or encryption change).
        transport.peerCapabilitiesByID[peerID] = [.uwbRanging]
        viewModel.didReceiveTransportEvent(.peerListUpdated([peerID]))
        #expect(viewModel.peerCapabilitiesRevision == revisionBeforeEnable &+ 1)
        #expect(enableChanges.withLock { $0 } == 1)
        #expect(verificationModel.peerSupportsUWB(for: peerID))

        // Unchanged keepalive announce must not bump peerCapabilitiesRevision.
        viewModel.didReceiveTransportEvent(.peerListUpdated([peerID]))
        #expect(viewModel.peerCapabilitiesRevision == revisionBeforeEnable &+ 1)

        // Peer disabling UWB while still connected invalidates again.
        let disableChanges = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = verificationModel.peerSupportsUWB(for: peerID)
        } onChange: {
            disableChanges.withLock { $0 += 1 }
        }
        transport.peerCapabilitiesByID[peerID] = []
        viewModel.didReceiveTransportEvent(.peerListUpdated([peerID]))
        #expect(viewModel.peerCapabilitiesRevision == revisionBeforeEnable &+ 2)
        #expect(disableChanges.withLock { $0 } == 1)
        #expect(!verificationModel.peerSupportsUWB(for: peerID))

        // Pre-existing peer already advertising UWB at ChatViewModel init must invalidate on first downgrade.
        let bobNoiseKey = Data((0..<32).map { UInt8($0 + 0x30) })
        let bobPeer = PeerID(hexData: bobNoiseKey).toShort()
        let preSeeded = makeChatViewModelUWBTestFixture { mock in
            mock.connectedPeers.insert(bobPeer)
            mock.peerNicknames[bobPeer] = "bob"
            mock.peerFingerprints[bobPeer] = bobNoiseKey.sha256Fingerprint()
            mock.peerCapabilitiesByID[bobPeer] = [.uwbRanging]
            mock.updatePeerSnapshots([
                TransportPeerSnapshot(
                    peerID: bobPeer,
                    nickname: "bob",
                    isConnected: true,
                    noisePublicKey: bobNoiseKey,
                    lastSeen: Date(),
                    isVerified: true
                )
            ])
        }
        let preSeededRevBefore = preSeeded.viewModel.peerCapabilitiesRevision
        let preSeededChanges = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = preSeeded.verificationModel.peerSupportsUWB(for: bobPeer)
        } onChange: {
            preSeededChanges.withLock { $0 += 1 }
        }
        preSeeded.transport.peerCapabilitiesByID[bobPeer] = []
        preSeeded.viewModel.didReceiveTransportEvent(.peerListUpdated([bobPeer]))
        #expect(preSeeded.viewModel.peerCapabilitiesRevision == preSeededRevBefore &+ 1)
        #expect(preSeededChanges.withLock { $0 } == 1)
        #expect(!preSeeded.verificationModel.peerSupportsUWB(for: bobPeer))
    }
}
