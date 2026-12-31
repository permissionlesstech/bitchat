//
// WiFiBulkTransferService.swift
// bitchat
//
// Band 2 (High-Speed Local Burst): Opportunistic direct peer-to-peer Wi-Fi
// media and file transfer orchestrated over an established BLE Noise XX session.
//
// Architecture:
// - BLE remains the low-power discovery, control plane, and Android interop layer.
// - When sending private media >= 16 KiB to a Noise-authenticated peer advertising
//   `PeerCapabilities.wifiBulk` (bit 1), sender and receiver negotiate a single-use
//   random service token + ephemeral 256-bit ChaCha20-Poly1305 transfer key inside
//   Noise (`wifiBulkOffer` 0x24 / `wifiBulkAccept` 0x25).
// - Data streams directly over Apple Peer-to-Peer Wi-Fi (`Network.framework`
//   Bonjour `_bitchat-bulk._tcp` with `includePeerToPeer = true`, i.e., AWDL /
//   local P2P Wi-Fi), encrypted per-chunk with `WiFiBulkFrameCrypto` and
//   verified against SHA-256.
// - Any decline, timeout (2.5s), or socket error transparently falls back to BLE
//   encrypted fragmentation so transfers never stall.
//
// Privacy & security invariants:
// - Zero persistent identity on Bonjour: only a random 128-bit single-use token
//   is advertised for the seconds a burst is active.
// - Hard-disabled in Stealth Mode and torn down synchronously on panic wipe.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import CryptoKit
import Foundation
import Network
import Observation
import Security
import Synchronization

// MARK: - Telemetry & Errors

struct WiFiBulkTransferStats: Equatable, Sendable {
    let byteCount: Int
    let durationSeconds: TimeInterval
    let transportKind: WiFiBulkTransportKind
    let direction: Direction

    enum Direction: String, Equatable, Sendable {
        case sent
        case received
    }

    var megabitsPerSecond: Double {
        guard durationSeconds > 0.0001 else { return 0 }
        return (Double(byteCount) * 8.0) / (durationSeconds * 1_000_000.0)
    }
}

enum WiFiBulkLinkError: Error, Equatable, Sendable {
    case cancelled
    case listenerFailed
    case connectionFailed
    case authenticationFailed
    case payloadTooLarge
}

// MARK: - Link Backend Protocol

protocol WiFiBulkLinkBackend: AnyObject, Sendable {
    var isWiFiAwareSupported: Bool { get }
    var preferredTransportKind: WiFiBulkTransportKind { get }

    func startSenderListener(
        transferID: String,
        serviceToken: String,
        expectedReceiverAuth: Data,
        sealedStream: Data,
        onProgress: @escaping @Sendable (Double) -> Void,
        onTransferCompleted: @escaping @Sendable (Result<Void, Error>) -> Void
    ) async throws -> UInt16

    func receiveFromPeer(
        transferID: String,
        serviceToken: String,
        receiverAuth: Data,
        maxEncryptedBytes: Int,
        onConnected: @escaping @Sendable () -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Data

    func cancel(transferID: String)
    func cancelAll()
}

// MARK: - Live Network.framework P2P Wi-Fi (AWDL / Bonjour) Backend

final class LiveNetworkWiFiBulkBackend: WiFiBulkLinkBackend, @unchecked Sendable {
    static let bonjourServiceType = "_bitchat-bulk._tcp"

    private struct ConnectionState: @unchecked Sendable {
        var activeListeners: [String: NWListener] = [:]
        var activeConnections: [String: NWConnection] = [:]
        var pendingAuthProbes: [String: [NWConnection]] = [:]
    }

    private let queue = DispatchQueue(label: "chat.bitchat.wifibulk", qos: .userInitiated)
    private let state = Mutex(ConnectionState())
    private static let maxPendingProbesPerTransfer = 4
    private static let receiverAuthTimeoutSeconds: TimeInterval = 3.0

    /// Streams over `Network.framework` Bonjour with `includePeerToPeer = true`
    /// (AWDL / local peer-to-peer Wi-Fi). Reports `false` / `.awdlBonjour` until
    /// native Wi-Fi Aware (NAN) publisher/subscriber sockets are implemented.
    var isWiFiAwareSupported: Bool { false }

    var preferredTransportKind: WiFiBulkTransportKind { .awdlBonjour }

    private func makePeerToPeerParameters() -> NWParameters {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.connectionTimeout = 10
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.includePeerToPeer = true
        params.allowLocalEndpointReuse = true
        return params
    }

    func startSenderListener(
        transferID: String,
        serviceToken: String,
        expectedReceiverAuth: Data,
        sealedStream: Data,
        onProgress: @escaping @Sendable (Double) -> Void,
        onTransferCompleted: @escaping @Sendable (Result<Void, Error>) -> Void
    ) async throws -> UInt16 {
        try Task.checkCancellation()
        let params = makePeerToPeerParameters()
        let listener = try NWListener(using: params)
        listener.service = NWListener.Service(name: serviceToken, type: Self.bonjourServiceType)

        final class OnceFlag: Sendable {
            private let fired = Mutex(false)
            var isFired: Bool {
                fired.withLock { $0 }
            }
            func tryFire() -> Bool {
                fired.withLock { alreadyFired in
                    if alreadyFired { return false }
                    alreadyFired = true
                    return true
                }
            }
        }
        let completionGate = OnceFlag()
        let acceptedGate = OnceFlag()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let readyGate = OnceFlag()

                listener.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .ready:
                        if readyGate.tryFire() {
                            let port = listener.port?.rawValue ?? 0
                            continuation.resume(returning: port)
                        }
                    case .failed(let error):
                        self?.removeListener(for: transferID)
                        if readyGate.tryFire() {
                            continuation.resume(throwing: error)
                        } else if completionGate.tryFire() {
                            onTransferCompleted(.failure(error))
                        }
                    case .cancelled:
                        self?.removeListener(for: transferID)
                        if readyGate.tryFire() {
                            continuation.resume(throwing: WiFiBulkLinkError.cancelled)
                        }
                    default:
                        break
                    }
                }

                listener.newConnectionHandler = { [weak self] connection in
                    guard let self,
                          !acceptedGate.isFired,
                          self.registerAuthProbe(connection, for: transferID) else {
                        connection.cancel()
                        return
                    }

                    // Require the connecting peer to prove possession of the Noise-negotiated
                    // `transferKey` via HMAC-SHA256 BEFORE consuming `acceptedGate` or
                    // stopping Bonjour advertisement (defeats LAN connection-hijacking DoS).
                    let probeAuthFinished = OnceFlag()
                    self.queue.asyncAfter(deadline: .now() + Self.receiverAuthTimeoutSeconds) { [weak self] in
                        if probeAuthFinished.tryFire() {
                            self?.removeAuthProbe(connection, for: transferID)
                            connection.cancel()
                        }
                    }

                    connection.stateUpdateHandler = { [weak self] connState in
                        guard let self else {
                            connection.cancel()
                            return
                        }
                        switch connState {
                        case .ready:
                            connection.receive(
                                minimumIncompleteLength: WiFiBulkFrameCrypto.receiverAuthTagBytes,
                                maximumLength: WiFiBulkFrameCrypto.receiverAuthTagBytes
                            ) { [weak self] authBytes, _, _, authError in
                                guard let self else {
                                    connection.cancel()
                                    return
                                }
                                guard probeAuthFinished.tryFire() else {
                                    return
                                }
                                self.removeAuthProbe(connection, for: transferID)

                                guard authError == nil,
                                      let authBytes,
                                      WiFiBulkFrameCrypto.verifyReceiverAuthProof(
                                          authBytes,
                                          expected: expectedReceiverAuth
                                      ),
                                      acceptedGate.tryFire() else {
                                    // Unauthenticated probe or duplicate race: drop this socket
                                    // without consuming the listener or reporting completion.
                                    connection.cancel()
                                    return
                                }

                                // Authenticated receiver confirmed: stop advertising, atomically
                                // promote this connection (failing closed if transfer was just
                                // cancelled), cancel remaining probes, and stream ciphertext.
                                listener.service = nil
                                guard let otherProbes = self.promoteAuthenticatedConnection(connection, for: transferID) else {
                                    connection.cancel()
                                    return
                                }
                                otherProbes.forEach { $0.cancel() }

                                connection.stateUpdateHandler = { [weak self] postAuthState in
                                    switch postAuthState {
                                    case .failed(let error):
                                        self?.cancel(transferID: transferID)
                                        if completionGate.tryFire() {
                                            onTransferCompleted(.failure(error))
                                        }
                                    case .cancelled:
                                        if completionGate.tryFire() {
                                            onTransferCompleted(.failure(WiFiBulkLinkError.cancelled))
                                        }
                                    default:
                                        break
                                    }
                                }

                                self.streamBytes(
                                    sealedStream,
                                    over: connection,
                                    onProgress: onProgress
                                ) { [weak self] result in
                                    self?.cancel(transferID: transferID)
                                    if completionGate.tryFire() {
                                        onTransferCompleted(result)
                                    }
                                }
                            }
                        case .failed, .cancelled:
                            if probeAuthFinished.tryFire() {
                                self.removeAuthProbe(connection, for: transferID)
                            }
                        default:
                            break
                        }
                    }
                    connection.start(queue: self.queue)
                }

                storeListener(listener, for: transferID)
                if Task.isCancelled {
                    self.cancel(transferID: transferID)
                    if readyGate.tryFire() {
                        continuation.resume(throwing: WiFiBulkLinkError.cancelled)
                    }
                    return
                }
                listener.start(queue: queue)
            }
        } onCancel: {
            self.cancel(transferID: transferID)
        }
    }

    func receiveFromPeer(
        transferID: String,
        serviceToken: String,
        receiverAuth: Data,
        maxEncryptedBytes: Int,
        onConnected: @escaping @Sendable () -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Data {
        try Task.checkCancellation()
        let params = makePeerToPeerParameters()
        let endpoint = NWEndpoint.service(
            name: serviceToken,
            type: Self.bonjourServiceType,
            domain: "local.",
            interface: nil
        )
        let connection = NWConnection(to: endpoint, using: params)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
            final class ReceiveBox: Sendable {
                private struct State: Sendable {
                    var resumed = false
                    var buffer = Data()
                }

                private let state = Mutex(State())

                func append(_ data: Data, maxBytes: Int) -> Int? {
                    state.withLock { state in
                        guard state.buffer.count + data.count <= maxBytes else {
                            return nil
                        }
                        state.buffer.append(data)
                        return state.buffer.count
                    }
                }

                func finishWithBuffer(continuation: CheckedContinuation<Data, Error>) {
                    let result: Data? = state.withLock { state in
                        guard !state.resumed else { return nil }
                        state.resumed = true
                        return state.buffer
                    }
                    if let result {
                        continuation.resume(returning: result)
                    }
                }

                func finish(_ result: Result<Data, Error>, continuation: CheckedContinuation<Data, Error>) {
                    let shouldResume = state.withLock { state -> Bool in
                        guard !state.resumed else { return false }
                        state.resumed = true
                        return true
                    }
                    guard shouldResume else { return }
                    switch result {
                    case .success(let data): continuation.resume(returning: data)
                    case .failure(let error): continuation.resume(throwing: error)
                    }
                }
            }
            let box = ReceiveBox()

            @Sendable func receiveNext() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
                    if let error {
                        self?.cancel(transferID: transferID)
                        box.finish(.failure(error), continuation: continuation)
                        return
                    }
                    if let data, !data.isEmpty {
                        guard let totalCount = box.append(data, maxBytes: maxEncryptedBytes) else {
                            self?.cancel(transferID: transferID)
                            box.finish(.failure(WiFiBulkLinkError.payloadTooLarge), continuation: continuation)
                            return
                        }
                        let fraction = min(0.99, Double(totalCount) / Double(max(1, maxEncryptedBytes)))
                        onProgress(fraction)
                    }
                    if isComplete {
                        self?.cancel(transferID: transferID)
                        onProgress(1.0)
                        box.finishWithBuffer(continuation: continuation)
                        return
                    }
                    receiveNext()
                }
            }

            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    // Send our 32-byte key-authenticated proof before confirming readiness or receiving ciphertext.
                    connection.send(content: receiverAuth, completion: .contentProcessed { [weak self] sendError in
                        if let sendError {
                            self?.cancel(transferID: transferID)
                            box.finish(.failure(sendError), continuation: continuation)
                            return
                        }
                        onConnected()
                        receiveNext()
                    })
                case .failed(let error):
                    self?.cancel(transferID: transferID)
                    box.finish(.failure(error), continuation: continuation)
                case .cancelled:
                    box.finish(.failure(WiFiBulkLinkError.cancelled), continuation: continuation)
                default:
                    break
                }
            }
                storeConnection(connection, for: transferID)
                if Task.isCancelled {
                    self.cancel(transferID: transferID)
                    box.finish(.failure(WiFiBulkLinkError.cancelled), continuation: continuation)
                    return
                }
                connection.start(queue: queue)
            }
        } onCancel: {
            self.cancel(transferID: transferID)
        }
    }

    func cancel(transferID: String) {
        let (listener, conn, probes) = state.withLock { state -> (NWListener?, NWConnection?, [NWConnection]) in
            let listener = state.activeListeners.removeValue(forKey: transferID)
            let conn = state.activeConnections.removeValue(forKey: transferID)
            let probes = state.pendingAuthProbes.removeValue(forKey: transferID) ?? []
            return (listener, conn, probes)
        }
        listener?.cancel()
        conn?.cancel()
        probes.forEach { $0.cancel() }
    }

    func cancelAll() {
        let (listeners, conns, probes) = state.withLock { state -> ([NWListener], [NWConnection], [NWConnection]) in
            let listeners = Array(state.activeListeners.values)
            let conns = Array(state.activeConnections.values)
            let probes = state.pendingAuthProbes.values.flatMap { $0 }
            state.activeListeners.removeAll()
            state.activeConnections.removeAll()
            state.pendingAuthProbes.removeAll()
            return (listeners, conns, probes)
        }
        listeners.forEach { $0.cancel() }
        conns.forEach { $0.cancel() }
        probes.forEach { $0.cancel() }
    }

    private func registerAuthProbe(_ connection: NWConnection, for transferID: String) -> Bool {
        state.withLock { state in
            guard state.activeListeners[transferID] != nil else { return false }
            var probes = state.pendingAuthProbes[transferID] ?? []
            guard probes.count < Self.maxPendingProbesPerTransfer else { return false }
            probes.append(connection)
            state.pendingAuthProbes[transferID] = probes
            return true
        }
    }

    private func removeAuthProbe(_ connection: NWConnection, for transferID: String) {
        state.withLock { state in
            guard var probes = state.pendingAuthProbes[transferID] else { return }
            probes.removeAll { $0 === connection }
            if probes.isEmpty {
                state.pendingAuthProbes.removeValue(forKey: transferID)
            } else {
                state.pendingAuthProbes[transferID] = probes
            }
        }
    }

    /// Atomically promotes an authenticated connection iff the listener is still
    /// active, returning any remaining unauthenticated probes to cancel.
    private func promoteAuthenticatedConnection(_ connection: NWConnection, for transferID: String) -> [NWConnection]? {
        state.withLock { state in
            guard state.activeListeners[transferID] != nil else { return nil }
            let probes = state.pendingAuthProbes.removeValue(forKey: transferID) ?? []
            state.activeConnections[transferID] = connection
            return probes.filter { $0 !== connection }
        }
    }

    func streamBytes(
        _ data: Data,
        over connection: NWConnection,
        onProgress: @escaping @Sendable (Double) -> Void,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        let total = data.count
        let sliceSize = 65_536

        // A processed send means only that the local stack took the bytes. The
        // receiver closes the connection after it read the whole stream. If it
        // stops earlier, this read fails, and the transfer falls back to BLE.
        @Sendable func waitForReceiverToClose() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isComplete, error in
                if let error {
                    completion(.failure(error))
                } else {
                    completion(isComplete ? .success(()) : .failure(WiFiBulkLinkError.connectionFailed))
                }
            }
        }

        @Sendable func sendSlice(offset: Int) {
            if offset >= total {
                connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { error in
                    if let error {
                        completion(.failure(error))
                    } else {
                        onProgress(1.0)
                        waitForReceiverToClose()
                    }
                })
                return
            }
            let end = min(offset + sliceSize, total)
            let chunk = data.subdata(in: offset..<end)
            let isLast = end >= total
            // Use one context for all slices. Network.framework holds back a slice
            // in a new context until the message in the old context is complete.
            connection.send(
                content: chunk,
                contentContext: .finalMessage,
                isComplete: isLast,
                completion: .contentProcessed { error in
                    if let error {
                        completion(.failure(error))
                        return
                    }
                    onProgress(Double(end) / Double(max(1, total)))
                    if isLast {
                        waitForReceiverToClose()
                    } else {
                        sendSlice(offset: end)
                    }
                }
            )
        }
        sendSlice(offset: 0)
    }

    private func storeListener(_ listener: NWListener, for id: String) {
        let previous = state.withLock { state -> NWListener? in
            let existing = state.activeListeners[id]
            state.activeListeners[id] = listener
            return existing
        }
        previous?.cancel()
    }

    private func removeListener(for id: String) {
        state.withLock { _ = $0.activeListeners.removeValue(forKey: id) }
    }

    private func storeConnection(_ connection: NWConnection, for id: String) {
        let previous = state.withLock { state -> NWConnection? in
            let existing = state.activeConnections[id]
            state.activeConnections[id] = connection
            return existing
        }
        previous?.cancel()
    }
}

// MARK: - WiFiBulkTransferService

@Observable
@MainActor
final class WiFiBulkTransferService {
    static let shared = WiFiBulkTransferService()

    enum Limits {
        /// Payloads >= 16 KiB opportunistically upgrade from BLE fragments to P2P Wi-Fi.
        static let bulkThresholdBytes = 16 * 1024
        /// Maximum simultaneous inbound/outbound Wi-Fi bursts.
        static let maxConcurrentTransfers = 4
        /// Fast offer-accept timeout so non-responding peers seamlessly fall back to BLE.
        static let offerTimeoutSeconds: TimeInterval = 2.5
        /// Overall transfer deadline per burst.
        static let transferTimeoutSeconds: TimeInterval = 30.0
        /// Receiver/sender cap matching `BitchatFilePacket`'s framed ceiling
        /// (~1.13 MiB for a 1 MiB file + TLV metadata) so an offer cannot force
        /// multi-megabyte buffering before `BitchatFilePacket.decode` rejects > 1 MiB.
        static let maxInboundPayloadBytes: Int = FileTransferLimits.maxFramedFileBytes
        /// Aggregate inbound payload budget across concurrent transfers.
        static let maxTotalInboundBytes: Int = 4 * 1024 * 1024
    }

    private struct OutboundPendingTransfer {
        let peerID: PeerID
        var byteCount: Int
        let startedAt: Date
        let transportKind: WiFiBulkTransportKind
        let onFallbackToBLE: @MainActor () -> Void
        let onSucceeded: @MainActor () -> Void
        var accepted: Bool
        var startupTask: Task<Void, Never>?
        var timeoutTask: Task<Void, Never>?
    }

    private struct InboundPendingTransfer {
        let peerID: PeerID
        let expectedBytes: Int
        let receiveTask: Task<Void, Never>
        let timeoutTask: Task<Void, Never>
        var didSendAccept: Bool
    }

    private(set) var isEnabled: Bool
    private(set) var activeTransferCount: Int = 0
    private(set) var lastTransferStats: WiFiBulkTransferStats?
    private(set) var completedBurstCount: Int = 0

    @ObservationIgnored private let backend: any WiFiBulkLinkBackend
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let offerTimeoutSeconds: TimeInterval
    @ObservationIgnored private let transferTimeoutSeconds: TimeInterval
    @ObservationIgnored private let transferProgressManager: TransferProgressManager

    @ObservationIgnored private var outboundTransfers: [String: OutboundPendingTransfer] = [:]
    @ObservationIgnored private var inboundTransfers: [String: InboundPendingTransfer] = [:]

    // MARK: - Wiring (closure-injected)

    @ObservationIgnored var sendOfferPayload: (@MainActor (_ payload: Data, _ peerID: PeerID) -> Void)?
    @ObservationIgnored var sendAcceptPayload: (@MainActor (_ payload: Data, _ peerID: PeerID) -> Void)?
    @ObservationIgnored var isPeerBlocked: (@MainActor (_ peerID: PeerID) -> Bool)?
    /// Fail-closed authorization gate: only verified or mutual-favorite peers may
    /// auto-trigger outbound P2P Wi-Fi/mDNS connections on an inbound offer.
    @ObservationIgnored var isPeerAuthorizedForAutoAccept: (@MainActor (_ peerID: PeerID) -> Bool)?
    @ObservationIgnored var peerSupportsWiFiBulk: (@MainActor (_ peerID: PeerID) -> Bool)?
    @ObservationIgnored var hasEstablishedNoiseSession: (@MainActor (_ peerID: PeerID) -> Bool)?
    @ObservationIgnored var onAvailabilityChanged: (@MainActor (_ advertised: Bool) -> Void)?
    @ObservationIgnored var onReceivedPrivateFile: (@MainActor (_ packet: BitchatFilePacket, _ from: PeerID, _ transferID: String) -> Void)?
    @ObservationIgnored var onBlockedOutboundTransferCancelled: (@MainActor (_ transferID: String) -> Void)?

    var isWiFiAwareSupported: Bool { backend.isWiFiAwareSupported }

    var shouldAdvertiseCapability: Bool {
        isEnabled && PrivacyModeSettings.currentMode(in: userDefaults) != .stealth
    }

    init(
        backend: (any WiFiBulkLinkBackend)? = nil,
        now: @escaping () -> Date = Date.init,
        userDefaults: UserDefaults = .standard,
        offerTimeoutSeconds: TimeInterval = Limits.offerTimeoutSeconds,
        transferTimeoutSeconds: TimeInterval = Limits.transferTimeoutSeconds,
        transferProgressManager: TransferProgressManager = .shared
    ) {
        self.backend = backend ?? LiveNetworkWiFiBulkBackend()
        self.now = now
        self.userDefaults = userDefaults
        self.offerTimeoutSeconds = offerTimeoutSeconds
        self.transferTimeoutSeconds = transferTimeoutSeconds
        self.transferProgressManager = transferProgressManager
        self.isEnabled = TriBandRadioSettings.isWiFiBulkEnabled(in: userDefaults)
    }

    // MARK: - Controls

    func setEnabled(_ enabled: Bool) {
        let effective = enabled && PrivacyModeSettings.currentMode(in: userDefaults) != .stealth
        TriBandRadioSettings.setWiFiBulkEnabled(enabled, in: userDefaults)
        guard isEnabled != effective else {
            onAvailabilityChanged?(shouldAdvertiseCapability)
            return
        }
        isEnabled = effective
        if !effective {
            cancelAllTransfers(triggerFallbacks: true)
        }
        onAvailabilityChanged?(shouldAdvertiseCapability)
    }

    func refreshForPrivacyMode() {
        let effective = TriBandRadioSettings.isWiFiBulkEnabled(in: userDefaults)
        if !effective {
            isEnabled = false
            cancelAllTransfers(triggerFallbacks: true)
        } else {
            isEnabled = true
        }
        onAvailabilityChanged?(shouldAdvertiseCapability)
    }

    // MARK: - Admission Check

    /// Returns `true` when sending `filePacket` to `peerID` should attempt a
    /// P2P Wi-Fi burst before falling back to BLE fragments.
    func shouldAttemptBulkUpgrade(for filePacket: BitchatFilePacket, to peerID: PeerID) -> Bool {
        let shortPeer = peerID.toShort()
        guard shouldAdvertiseCapability else { return false }
        guard !(isPeerBlocked?(shortPeer) ?? false) else { return false }
        guard peerSupportsWiFiBulk?(shortPeer) ?? false else { return false }
        guard hasEstablishedNoiseSession?(shortPeer) ?? false else { return false }
        guard activeTransferCount < Limits.maxConcurrentTransfers else { return false }
        let approxBytes = filePacket.content.count
        return filePacket.canEncode
            && approxBytes >= Limits.bulkThresholdBytes
            && approxBytes <= FileTransferLimits.maxPayloadBytes
    }

    // MARK: - Outbound Transfer Initiation

    /// Attempts to deliver `filePacket` to `peerID` over an authenticated P2P
    /// Wi-Fi burst. Calls `onFallbackToBLE` automatically if the peer declines,
    /// times out, or the local Wi-Fi link fails.
    @discardableResult
    func startBulkSend(
        _ filePacket: BitchatFilePacket,
        to peerID: PeerID,
        transferID: String,
        onSucceeded: @escaping @MainActor () -> Void = {},
        onFallbackToBLE: @escaping @MainActor () -> Void
    ) -> Bool {
        let shortPeer = peerID.toShort()
        guard shouldAdvertiseCapability,
              !(isPeerBlocked?(shortPeer) ?? false),
              activeTransferCount < Limits.maxConcurrentTransfers,
              outboundTransfers[transferID] == nil,
              filePacket.canEncode,
              filePacket.content.count <= FileTransferLimits.maxPayloadBytes else {
            return false
        }

        // Fast preflight lower bound before offloading encoding & AEAD sealing
        // off `@MainActor`: TLV overhead is bounded (typically <300 bytes), so
        // tiny payloads well below the bulk threshold exit synchronously.
        if filePacket.content.count + (filePacket.fileName?.utf8.count ?? 0) + (filePacket.mimeType?.utf8.count ?? 0) + 64 < Limits.bulkThresholdBytes {
            return false
        }

        let transferKey = Self.randomBytes(count: WiFiBulkOfferPayload.transferKeyBytes)
        let serviceToken = "bc-" + Self.randomBytes(count: 8).hexEncodedString()
        let kind = backend.preferredTransportKind
        let startedAt = now()

        outboundTransfers[transferID] = OutboundPendingTransfer(
            peerID: shortPeer,
            byteCount: filePacket.content.count,
            startedAt: startedAt,
            transportKind: kind,
            onFallbackToBLE: onFallbackToBLE,
            onSucceeded: onSucceeded,
            accepted: false,
            startupTask: nil,
            timeoutTask: nil
        )
        refreshActiveCount()

        transferProgressManager.start(id: transferID, totalFragments: 1)

        let expectedReceiverAuth = WiFiBulkFrameCrypto.receiverAuthProof(
            transferKey: transferKey,
            transferID: transferID,
            serviceToken: serviceToken
        )

        let startupTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // Gate 1: Do not start a Bonjour/AWDL listener if cancellation,
            // Stealth Mode, peer blocking, or panic teardown already ran before
            // this task began.
            guard !Task.isCancelled,
                  self.shouldAdvertiseCapability,
                  !(self.isPeerBlocked?(shortPeer) ?? false),
                  self.outboundTransfers[transferID] != nil else {
                if self.isPeerBlocked?(shortPeer) ?? false,
                   self.outboundTransfers[transferID] != nil {
                    self.cancelOutboundBlockedTransfer(transferID)
                }
                return
            }
            let prepared: (encodedCount: Int, digest: Data, sealedStream: Data)? = await Task.detached(priority: .userInitiated) {
                guard let encodedFile = filePacket.encode(),
                      encodedFile.count >= Limits.bulkThresholdBytes,
                      encodedFile.count <= Limits.maxInboundPayloadBytes else {
                    return nil
                }
                let digest = Data(SHA256.hash(data: encodedFile))
                guard let sealedStream = try? WiFiBulkFrameCrypto.sealStream(
                    payload: encodedFile,
                    transferKey: transferKey,
                    transferID: transferID,
                    payloadSHA256: digest
                ) else {
                    return nil
                }
                return (encodedFile.count, digest, sealedStream)
            }.value

            guard !Task.isCancelled,
                  self.shouldAdvertiseCapability,
                  self.outboundTransfers[transferID] != nil else {
                return
            }
            guard let prepared else {
                self.failOutboundToBLE(transferID: transferID)
                return
            }
            self.outboundTransfers[transferID]?.byteCount = prepared.encodedCount
            let encodedCount = prepared.encodedCount
            let digest = prepared.digest
            let sealedStream = prepared.sealedStream
            do {
                let port = try await self.backend.startSenderListener(
                    transferID: transferID,
                    serviceToken: serviceToken,
                    expectedReceiverAuth: expectedReceiverAuth,
                    sealedStream: sealedStream,
                    onProgress: { _ in },
                    onTransferCompleted: { [weak self] result in
                        Task { @MainActor in
                            self?.finishOutboundTransfer(transferID: transferID, result: result)
                        }
                    }
                )

                // Gate 2: If ownership, capability, or peer block state changed
                // while awaiting listener startup, explicitly tear down the newly
                // registered listener so it never advertises orphaned.
                guard !Task.isCancelled,
                      self.shouldAdvertiseCapability,
                      !(self.isPeerBlocked?(shortPeer) ?? false),
                      self.outboundTransfers[transferID] != nil else {
                    self.backend.cancel(transferID: transferID)
                    if self.isPeerBlocked?(shortPeer) ?? false {
                        if self.outboundTransfers[transferID] != nil {
                            self.cancelOutboundBlockedTransfer(transferID)
                        }
                    } else if self.outboundTransfers[transferID] != nil {
                        self.failOutboundToBLE(transferID: transferID)
                    }
                    return
                }

                guard let offer = WiFiBulkOfferPayload(
                    transferID: transferID,
                    serviceToken: serviceToken,
                    port: port,
                    transportKind: kind,
                    payloadSize: UInt32(encodedCount),
                    payloadSHA256: digest,
                    transferKey: transferKey,
                    filenameHint: filePacket.fileName
                ) else {
                    self.failOutboundToBLE(transferID: transferID)
                    return
                }

                self.outboundTransfers[transferID]?.startupTask = nil
                self.armOfferTimeout(for: transferID)
                self.sendOfferPayload?(offer.encode(), shortPeer)
            } catch {
                self.backend.cancel(transferID: transferID)
                guard !Task.isCancelled, self.outboundTransfers[transferID] != nil else {
                    return
                }
                if self.isPeerBlocked?(shortPeer) ?? false {
                    self.cancelOutboundBlockedTransfer(transferID)
                    return
                }
                SecureLogger.debug("WiFiBulk: listener failed for \(transferID.prefix(8))…, falling back to BLE: \(error)", category: .ble)
                self.failOutboundToBLE(transferID: transferID)
            }
        }
        outboundTransfers[transferID]?.startupTask = startupTask
        return true
    }

    // MARK: - Inbound Noise Signaling (0x24 Offer / 0x25 Accept)

    func handleInboundOfferPayload(_ rawData: Data, from peerID: PeerID) {
        let shortPeer = peerID.toShort()
        guard let offer = WiFiBulkOfferPayload.decode(rawData) else {
            SecureLogger.warning("WiFiBulk: dropped malformed offer from \(shortPeer.id.prefix(8))…", category: .ble)
            return
        }

        if isPeerBlocked?(shortPeer) ?? false {
            return
        }

        guard shouldAdvertiseCapability else {
            sendDecline(transferID: offer.transferID, reason: .disabled, to: shortPeer)
            return
        }

        guard isPeerAuthorizedForAutoAccept?(shortPeer) == true else {
            SecureLogger.warning("WiFiBulk: declined unsolicited offer from unauthorized peer \(shortPeer.id.prefix(8))…", category: .security)
            sendDecline(transferID: offer.transferID, reason: .rejectedByPolicy, to: shortPeer)
            return
        }

        guard Self.isValidServiceToken(offer.serviceToken) else {
            SecureLogger.warning("WiFiBulk: dropped offer with invalid service token from \(shortPeer.id.prefix(8))…", category: .security)
            sendDecline(transferID: offer.transferID, reason: .rejectedByPolicy, to: shortPeer)
            return
        }
        guard Int(offer.payloadSize) <= Limits.maxInboundPayloadBytes else {
            SecureLogger.warning("WiFiBulk: declined oversized offer (\(offer.payloadSize) B) from \(shortPeer.id.prefix(8))…", category: .security)
            sendDecline(transferID: offer.transferID, reason: .payloadTooLarge, to: shortPeer)
            return
        }

        let activeInboundBytes = inboundTransfers.values.reduce(0) { $0 + $1.expectedBytes }
        guard activeTransferCount < Limits.maxConcurrentTransfers,
              inboundTransfers[offer.transferID] == nil,
              activeInboundBytes + Int(offer.payloadSize) <= Limits.maxTotalInboundBytes else {
            sendDecline(transferID: offer.transferID, reason: .busy, to: shortPeer)
            return
        }

        let selectedKind = backend.preferredTransportKind
        let startedAt = now()
        // Allow framing overhead (+64 KiB + 16B tag per 32 KiB chunk).
        let maxEncrypted = Int(offer.payloadSize) + ((Int(offer.payloadSize) / WiFiBulkFrameCrypto.defaultChunkSize) + 2) * 64 + 4096
        let transferID = offer.transferID
        let receiverAuth = WiFiBulkFrameCrypto.receiverAuthProof(
            transferKey: offer.transferKey,
            transferID: transferID,
            serviceToken: offer.serviceToken
        )

        let receiveTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if let entry = self.inboundTransfers.removeValue(forKey: transferID) {
                    entry.timeoutTask.cancel()
                }
                self.refreshActiveCount()
            }
            guard !Task.isCancelled,
                  self.shouldAdvertiseCapability,
                  !(self.isPeerBlocked?(shortPeer) ?? false),
                  self.inboundTransfers[transferID] != nil else {
                return
            }
            do {
                let encryptedStream = try await self.backend.receiveFromPeer(
                    transferID: transferID,
                    serviceToken: offer.serviceToken,
                    receiverAuth: receiverAuth,
                    maxEncryptedBytes: maxEncrypted,
                    onConnected: { [weak self] in
                        Task { @MainActor [weak self] in
                            self?.emitPendingAcceptIfNeeded(
                                for: transferID,
                                to: shortPeer,
                                selectedKind: selectedKind
                            )
                        }
                    },
                    onProgress: { _ in }
                )
                guard !Task.isCancelled,
                      self.shouldAdvertiseCapability,
                      !(self.isPeerBlocked?(shortPeer) ?? false),
                      self.inboundTransfers[transferID] != nil else {
                    self.backend.cancel(transferID: transferID)
                    return
                }

                self.emitPendingAcceptIfNeeded(
                    for: transferID,
                    to: shortPeer,
                    selectedKind: selectedKind
                )

                let opened: (plaintextCount: Int, filePacket: BitchatFilePacket)? = try await Task.detached(priority: .userInitiated) {
                    let plaintext = try WiFiBulkFrameCrypto.openStream(
                        encryptedStream,
                        transferKey: offer.transferKey,
                        transferID: transferID,
                        expectedSHA256: offer.payloadSHA256,
                        expectedSize: Int(offer.payloadSize)
                    )
                    guard let filePacket = BitchatFilePacket.decode(plaintext) else {
                        return nil
                    }
                    return (plaintext.count, filePacket)
                }.value
                guard !Task.isCancelled,
                      self.shouldAdvertiseCapability,
                      !(self.isPeerBlocked?(shortPeer) ?? false),
                      self.inboundTransfers[transferID] != nil else {
                    return
                }
                guard let opened else {
                    SecureLogger.warning("WiFiBulk: invalid BitchatFilePacket after AEAD verification", category: .security)
                    self.sendDecline(transferID: transferID, reason: .payloadTooLarge, to: shortPeer)
                    return
                }
                let elapsed = max(0.001, self.now().timeIntervalSince(startedAt))
                self.lastTransferStats = WiFiBulkTransferStats(
                    byteCount: opened.plaintextCount,
                    durationSeconds: elapsed,
                    transportKind: selectedKind,
                    direction: .received
                )
                self.completedBurstCount += 1
                self.onReceivedPrivateFile?(opened.filePacket, shortPeer, transferID)
            } catch {
                SecureLogger.debug("WiFiBulk: receive failed for \(transferID.prefix(8))…: \(error)", category: .ble)
                guard !Task.isCancelled,
                      self.shouldAdvertiseCapability,
                      self.inboundTransfers[transferID] != nil else {
                    return
                }
                self.sendDecline(transferID: transferID, reason: .transportUnavailable, to: shortPeer)
            }
        }
        let deadlineNs = UInt64(max(0.05, transferTimeoutSeconds) * 1_000_000_000)
        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: deadlineNs)
            guard !Task.isCancelled, let self, self.inboundTransfers[transferID] != nil else { return }
            SecureLogger.debug("WiFiBulk: inbound transfer \(transferID.prefix(8))… timed out, cancelling connection", category: .ble)
            self.cancelTransfer(transferID)
        }
        inboundTransfers[transferID] = InboundPendingTransfer(
            peerID: shortPeer,
            expectedBytes: Int(offer.payloadSize),
            receiveTask: receiveTask,
            timeoutTask: timeoutTask,
            didSendAccept: false
        )
        refreshActiveCount()
    }

    private static func isValidServiceToken(_ token: String) -> Bool {
        guard token.hasPrefix("bc-") else { return false }
        let suffix = token.dropFirst(3)
        guard !suffix.isEmpty, suffix.count <= 48 else { return false }
        return suffix.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || scalar.value == 0x2D
        }
    }

    func handleInboundAcceptPayload(_ rawData: Data, from peerID: PeerID) {
        let shortPeer = peerID.toShort()
        if isPeerBlocked?(shortPeer) ?? false {
            handlePeerBlocked(shortPeer)
            return
        }
        guard let accept = WiFiBulkAcceptPayload.decode(rawData),
              var pending = outboundTransfers[accept.transferID],
              pending.peerID == shortPeer else {
            return
        }

        if accept.accepted {
            guard pending.startupTask == nil, !pending.accepted else { return }
        }

        pending.timeoutTask?.cancel()
        pending.timeoutTask = nil

        guard accept.accepted else {
            SecureLogger.debug("WiFiBulk: peer declined \(accept.transferID.prefix(8))… (\(String(describing: accept.declineReason))), falling back to BLE", category: .ble)
            failOutboundToBLE(transferID: accept.transferID)
            return
        }

        pending.accepted = true
        // Arm the overall transfer deadline once the peer accepts.
        let id = accept.transferID
        let deadlineNs = UInt64(max(0.05, transferTimeoutSeconds) * 1_000_000_000)
        pending.timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: deadlineNs)
            guard !Task.isCancelled, let self else { return }
            if self.isPeerBlocked?(shortPeer) ?? false {
                self.cancelOutboundBlockedTransfer(id)
            } else {
                self.failOutboundToBLE(transferID: id)
            }
        }
        outboundTransfers[id] = pending
    }

    func cancelTransfer(_ transferID: String) {
        let removedOutbound = outboundTransfers.removeValue(forKey: transferID)
        if let pending = removedOutbound {
            pending.startupTask?.cancel()
            pending.timeoutTask?.cancel()
        }
        if let inbound = inboundTransfers.removeValue(forKey: transferID) {
            inbound.timeoutTask.cancel()
            inbound.receiveTask.cancel()
        }
        backend.cancel(transferID: transferID)
        refreshActiveCount()
        if removedOutbound != nil {
            transferProgressManager.cancel(id: transferID)
        }
    }

    func handlePeerDisconnected(_ peerID: PeerID) {
        let shortPeer = peerID.toShort()
        let matchingOutbound = outboundTransfers.compactMap { $0.value.peerID == shortPeer ? $0.key : nil }
        for id in matchingOutbound {
            failOutboundToBLE(transferID: id)
        }
        let matchingInbound = inboundTransfers.compactMap { $0.value.peerID == shortPeer ? $0.key : nil }
        for id in matchingInbound {
            cancelTransfer(id)
        }
    }

    @discardableResult
    func handlePeerBlocked(_ peerID: PeerID) -> [String] {
        let shortPeer = peerID.toShort()
        let matchingOutbound = outboundTransfers.compactMap { $0.value.peerID == shortPeer ? $0.key : nil }
        for id in matchingOutbound {
            cancelOutboundBlockedTransfer(id)
        }
        let matchingInbound = inboundTransfers.compactMap { $0.value.peerID == shortPeer ? $0.key : nil }
        for id in matchingInbound {
            cancelTransfer(id)
        }
        return matchingOutbound
    }

    // MARK: - Identity Replacement & Panic Wipe

    /// Cancels in-flight P2P Wi-Fi transfers and ephemeral listeners bound to a
    /// replaced local identity without altering the user's Wi-Fi preference.
    func resetForIdentityChange() {
        cancelAllTransfers(triggerFallbacks: false)
        lastTransferStats = nil
        completedBurstCount = 0
    }

    func resetForPanic() {
        cancelAllTransfers(triggerFallbacks: false)
        lastTransferStats = nil
        completedBurstCount = 0
        isEnabled = false
        onAvailabilityChanged?(false)
    }

    // MARK: - Internals

    private func cancelOutboundBlockedTransfer(_ transferID: String) {
        cancelTransfer(transferID)
        onBlockedOutboundTransferCancelled?(transferID)
    }

    private func finishBlockedOutboundProgress(_ transferID: String) {
        transferProgressManager.cancel(id: transferID)
        onBlockedOutboundTransferCancelled?(transferID)
    }

    private func armOfferTimeout(for transferID: String) {
        guard var pending = outboundTransfers[transferID], !pending.accepted else { return }
        let timeoutNs = UInt64(max(0.05, offerTimeoutSeconds) * 1_000_000_000)
        pending.timeoutTask?.cancel()
        pending.timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNs)
            guard !Task.isCancelled,
                  let self,
                  let current = self.outboundTransfers[transferID],
                  !current.accepted else {
                return
            }
            SecureLogger.debug("WiFiBulk: offer timed out for \(transferID.prefix(8))…, falling back to BLE", category: .ble)
            self.failOutboundToBLE(transferID: transferID)
        }
        outboundTransfers[transferID] = pending
    }

    private func finishOutboundTransfer(transferID: String, result: Result<Void, Error>) {
        guard let pending = outboundTransfers.removeValue(forKey: transferID) else { return }
        pending.startupTask?.cancel()
        pending.timeoutTask?.cancel()
        refreshActiveCount()

        guard !(isPeerBlocked?(pending.peerID) ?? false) else {
            backend.cancel(transferID: transferID)
            finishBlockedOutboundProgress(transferID)
            return
        }

        switch result {
        case .success:
            let elapsed = max(0.001, now().timeIntervalSince(pending.startedAt))
            lastTransferStats = WiFiBulkTransferStats(
                byteCount: pending.byteCount,
                durationSeconds: elapsed,
                transportKind: pending.transportKind,
                direction: .sent
            )
            completedBurstCount += 1
            transferProgressManager.recordFragmentSent(id: transferID)
            pending.onSucceeded()
        case .failure(let error):
            SecureLogger.debug("WiFiBulk: stream send failed for \(transferID.prefix(8))…, falling back to BLE: \(error)", category: .ble)
            backend.cancel(transferID: transferID)
            pending.onFallbackToBLE()
        }
    }

    private func failOutboundToBLE(transferID: String) {
        guard let pending = outboundTransfers.removeValue(forKey: transferID) else { return }
        pending.startupTask?.cancel()
        pending.timeoutTask?.cancel()
        backend.cancel(transferID: transferID)
        refreshActiveCount()
        guard !(isPeerBlocked?(pending.peerID) ?? false) else {
            finishBlockedOutboundProgress(transferID)
            return
        }
        pending.onFallbackToBLE()
    }

    private func cancelAllTransfers(triggerFallbacks: Bool) {
        let pending = Array(outboundTransfers)
        outboundTransfers.removeAll()
        for (_, item) in pending {
            item.startupTask?.cancel()
            item.timeoutTask?.cancel()
        }
        for entry in inboundTransfers.values {
            entry.timeoutTask.cancel()
            entry.receiveTask.cancel()
        }
        inboundTransfers.removeAll()
        backend.cancelAll()
        refreshActiveCount()
        if triggerFallbacks {
            for (transferID, item) in pending {
                if isPeerBlocked?(item.peerID) ?? false {
                    finishBlockedOutboundProgress(transferID)
                } else {
                    item.onFallbackToBLE()
                }
            }
        }
    }

    private func emitPendingAcceptIfNeeded(
        for transferID: String,
        to peerID: PeerID,
        selectedKind: WiFiBulkTransportKind
    ) {
        guard shouldAdvertiseCapability,
              var entry = inboundTransfers[transferID],
              !entry.didSendAccept,
              let accept = WiFiBulkAcceptPayload(
                  transferID: transferID,
                  accepted: true,
                  selectedTransportKind: selectedKind
              ) else {
            return
        }
        entry.didSendAccept = true
        inboundTransfers[transferID] = entry
        sendAcceptPayload?(accept.encode(), peerID)
    }

    private func sendDecline(transferID: String, reason: WiFiBulkDeclineReason, to peerID: PeerID) {
        guard let decline = WiFiBulkAcceptPayload(
            transferID: transferID,
            accepted: false,
            declineReason: reason
        ) else { return }
        sendAcceptPayload?(decline.encode(), peerID)
    }

    private func refreshActiveCount() {
        activeTransferCount = outboundTransfers.count + inboundTransfers.count
    }

    private static func randomBytes(count: Int) -> Data {
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes { ptr in
            SecRandomCopyBytes(kSecRandomDefault, count, ptr.baseAddress!)
        }
        if status != errSecSuccess {
            return Data((0..<count).map { _ in UInt8.random(in: 0...255) })
        }
        return bytes
    }
}
