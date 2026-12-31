import BitFoundation
import CoreBluetooth
import Foundation

/// Optional transport capabilities, discovered with `as?` instead of casting
/// to a concrete transport class. `Transport` stays the contract every
/// transport genuinely implements; a capability protocol here is the
/// contract for one mesh-only feature surface, so app wiring depends on the
/// feature it needs rather than on `BLEService` itself.

/// Radio-state reporting for transports backed by a local radio.
protocol BluetoothStateReporting: AnyObject {
    func getCurrentBluetoothState() -> CBManagerState
}

/// A completed empty-mesh interval recorded synchronously by the transport when
/// connected peer count dropped to 0 and later returned to >= 1.
struct MeshEmptyInterval: Equatable, Sendable {
    let disconnectedAt: Date
    let reconnectedAt: Date

    var duration: TimeInterval {
        reconnectedAt.timeIntervalSince(disconnectedAt)
    }
}

/// Background discovery, state-restoration, and termination hooks for
/// transports backed by an OS-managed local radio (CoreBluetooth on iOS).
protocol MeshBackgroundLifecycleControlling: AnyObject {
    /// Wall-clock timestamp when the mesh last transitioned from >=1 connected
    /// peer to 0 connected peers, or `nil` while at least one peer is connected
    /// (or before any peer connected). Recorded synchronously at the transport
    /// layer so suspended-app notification resets still fire even if iOS paused
    /// the process before a MainActor disconnect task executed.
    var lastAllPeersDisconnectedAt: Date? { get }

    /// Most recent completed empty-mesh interval (`>0 -> 0 -> >0`), preserved
    /// after `lastAllPeersDisconnectedAt` clears on reconnect so a MainActor
    /// wake that missed the disconnect still sees how long the mesh was empty.
    var lastCompletedEmptyInterval: MeshEmptyInterval? { get }

    #if os(iOS)
    /// Prepares for OS termination on iOS without cancelling CoreBluetooth
    /// scans, advertising, or pending connections so state restoration can
    /// relaunch the app on the next peer encounter.
    func prepareForSystemTerminationPreservingRestoration()

    /// Records a cold CoreBluetooth background restoration launch and acquires
    /// a bounded background wake lease immediately.
    func noteBackgroundRestorationLaunch(
        centralIdentifiers: [String],
        peripheralIdentifiers: [String]
    )
    #endif

    /// Heals background BLE discovery during periodic `BGAppRefreshTask` wakes
    /// (prunes expired pending connects, adopts OS-connected peripherals,
    /// verifies peripheral advertising, refreshes the central scan duplicate
    /// filter, and reconciles peer connectivity).
    func performBackgroundMeshHealthRefresh()
}

/// Panic-mode lifecycle for transports that own durable identity state.
/// A transport implementing this owns its own restart sequencing:
/// `completePanicReset` decides whether services come back, so generic
/// `startServices()` calls after a panic belong only to transports that
/// don't implement it.
protocol PanicResettingTransport: AnyObject {
    /// Quiesces the radio and drains in-flight work ahead of a panic wipe.
    func suspendForPanicReset()
    /// Finishes a panic wipe, optionally restarting services.
    func completePanicReset(restartServices: Bool)
    /// Rotates the transport identity as part of a panic reset.
    func resetIdentityForPanic(currentNickname: String, restartServices: Bool)
}

/// File and private-media transfer over a mesh transport, including the
/// capability-proof policy that gates encrypted private media.
protocol MeshFileTransferring: AnyObject {
    func sendFileBroadcast(_ packet: BitchatFilePacket, transferId: String)
    func sendFilePrivate(
        _ packet: BitchatFilePacket,
        to peerID: PeerID,
        transferId: String,
        allowLegacyFallback: Bool
    )
    /// Automatic whole-file retry is admitted only while this exact Noise
    /// generation authenticates bit 9. It must never queue across a session
    /// replacement or enter the signed raw legacy path.
    func sendFilePrivateReceiptRetry(
        _ packet: BitchatFilePacket,
        to peerID: PeerID,
        transferId: String
    )
    func cancelTransfer(_ transferId: String)
    func privateMediaSendPolicy(to peerID: PeerID) -> PrivateMediaSendPolicy
    /// The exact current Noise generation that authenticated both encrypted
    /// private media (bit 8) and durable receipts/retry (bit 9).
    func authenticatedPrivateMediaReceiptSessionGeneration(to peerID: PeerID) -> UUID?
    func resolvePrivateMediaSendPolicy(
        to peerID: PeerID,
        completion: @escaping @MainActor @Sendable (PrivateMediaSendPolicy) -> Void
    )
}

/// Live voice / push-to-talk: one encoded `VoiceBurstPacket`,
/// fire-and-forget inside the Noise session (private) or as a signed
/// ephemeral broadcast (public). Frames are only useful now — the
/// transport drops them (never queues) without an established session.
protocol MeshVoiceStreaming: AnyObject {
    func sendVoiceFrame(_ burstContent: Data, to peerID: PeerID)
    func sendVoiceFrameBroadcast(_ burstContent: Data)
}

/// Courier store-and-forward: seal a message to the recipient's static
/// key and hand it to connected couriers for physical delivery while the
/// recipient is offline. Returns false when the transport cannot courier.
protocol MeshCourierTransporting: AnyObject {
    @discardableResult
    func sendCourierMessage(_ content: String, messageID: String, recipientNoiseKey: Data, via couriers: [PeerID]) -> Bool
    /// Forwards a carry-only sealed courier envelope across an attached
    /// external off-grid bridge (e.g. LoRa) even when no direct BLE courier
    /// neighbor is present on the local island. Returns true only when the
    /// external radio bridge actually accepts the packet into its queue. The
    /// queue drops the packet when `isWithdrawn` returns `true`.
    @MainActor
    @discardableResult
    func bridgeCourierMessageOverExternalRadio(
        _ content: String,
        messageID: String,
        recipientNoiseKey: Data,
        isWithdrawn: @escaping @MainActor @Sendable () -> Bool,
        onCompletion: (@MainActor @Sendable (Bool) -> Void)?
    ) -> Bool
    /// Retries any unbridged carried envelopes in the local courier store over
    /// an attached external radio bridge once capacity or connectivity returns.
    @MainActor
    func flushCarriedCourierEnvelopesToExternalRadio()
}

extension MeshCourierTransporting {
    @MainActor
    @discardableResult
    func bridgeCourierMessageOverExternalRadio(
        _ content: String,
        messageID: String,
        recipientNoiseKey: Data,
        isWithdrawn: @escaping @MainActor @Sendable () -> Bool,
        onCompletion: (@MainActor @Sendable (Bool) -> Void)?
    ) -> Bool {
        false
    }

    @MainActor
    func flushCarriedCourierEnvelopesToExternalRadio() {}
}

/// Private groups: creator-signed state travels 1:1 over Noise sessions;
/// group messages flood like public broadcasts.
protocol MeshGroupMessaging: AnyObject {
    func sendGroupInvite(_ statePayload: Data, to peerID: PeerID)
    func sendGroupKeyUpdate(_ statePayload: Data, to peerID: PeerID)
    func broadcastGroupMessage(_ envelope: Data)
    func sendNostrRouteExchange(_ payload: Data, to peerID: PeerID)
    func discardPendingNostrRouteExchanges()
}

extension MeshGroupMessaging {
    func sendNostrRouteExchange(_ payload: Data, to peerID: PeerID) {}
    func discardPendingNostrRouteExchanges() {}
}

/// Bulletin board: broadcast a pre-signed board payload (post or
/// tombstone) so it spreads over relay and gossip sync.
protocol MeshBoardBroadcasting: AnyObject {
    func sendBoardPayload(_ payload: Data)
}

/// Mesh diagnostics (/ping, /trace, topology map).
protocol MeshDiagnosing: AnyObject {
    /// Sends a directed ping probe; the completion fires exactly once on
    /// the main actor with the measured result, or nil on timeout.
    func sendMeshPing(to peerID: PeerID, completion: @escaping @MainActor @Sendable (MeshPingResult?) -> Void)
    /// Estimated intermediate hops toward `peerID` from gossiped topology
    /// ([] = direct link, nil = no known path).
    func computeMeshPath(to peerID: PeerID) -> [PeerID]?
    /// Current mesh graph for the topology map.
    func currentMeshTopology() -> MeshTopologySnapshot?
}

/// QR verification and transitive vouching over the Noise session.
protocol MeshVerifying: AnyObject {
    func sendVerifyChallenge(to peerID: PeerID, noiseKeyHex: String, nonceA: Data)
    func sendVerifyResponse(to peerID: PeerID, noiseKeyHex: String, nonceA: Data)
    /// Sends an encoded vouch-attestation batch inside the Noise session.
    func sendVouchAttestations(_ payload: Data, to peerID: PeerID)
}

/// Store-and-forward archive: the public messages this device is carrying
/// for gossip sync, decoded for display as "heard here earlier" echoes.
protocol MeshPublicArchiving: AnyObject {
    func collectArchivedPublicMessages(completion: @escaping @MainActor @Sendable ([ArchivedPublicMessage]) -> Void)
    /// Drops any carried public messages from a (newly blocked) sender so
    /// they can't resurface as archived echoes on a later launch.
    func purgeArchivedPublicMessages(from peerID: PeerID)
    /// Erases the whole carried public-message archive, on disk included.
    func purgeAllArchivedPublicMessages()
}

/// Internet-gateway and geohash-bridge wiring surface (BLE mesh today).
/// Everything the gateway/bridge/courier services need from the mesh
/// transport, so their bootstrap wiring never touches the concrete class.
protocol MeshBridgingTransport: AnyObject {
    // Runtime-advertised capability bits
    func setLocalCapability(_ capability: PeerCapabilities, enabled: Bool)
    func setLocalBridgeGeohash(_ cell: String?)
    func advertisedBridgeGeohash() -> String?

    // Peers currently advertising bridging roles
    func reachableGatewayPeers() -> [PeerID]
    func reachableBridgePeers() -> [PeerID]

    // Gateway carrier packets (mesh <-> Nostr uplink/downlink)
    @discardableResult
    func sendNostrCarrier(_ payload: Data, to gatewayPeer: PeerID) -> Bool
    func broadcastNostrCarrier(_ payload: Data)
    /// Sink for received carrier packets (set once by app wiring; called on
    /// the main actor after transport-level checks).
    var onNostrCarrierPacket: (@MainActor (_ payload: Data, _ from: PeerID, _ directedToUs: Bool) -> Void)? { get set }

    // Bridge courier drops (sealed envelopes carried across the bridge)
    func sealBridgeCourierEnvelope(_ content: String, messageID: String, recipientNoiseKey: Data) -> CourierEnvelope?
    @discardableResult
    func openBridgedCourierEnvelope(_ envelope: CourierEnvelope) -> Bool
    @discardableResult
    func deliverBridgedEnvelope(_ envelope: CourierEnvelope, to peerID: PeerID) -> Bool
    func verifiedPeersWithNoiseKeys() -> [(peerID: PeerID, noiseKey: Data)]
    /// Fired (off-main) when a signature-verified announce is processed.
    var onVerifiedPeerAnnounce: (@Sendable (_ peerID: PeerID) -> Void)? { get set }
}

/// Outcome of submitting a mesh packet to an external off-grid radio bridge.
enum LoRaBridgeEnqueueResult: Equatable, Sendable {
    /// Accepted into the radio outbound queue (or transmitted immediately).
    case enqueued
    /// Already bridged across the external radio or permanently ineligible.
    case alreadyHandledOrIneligible
    /// An identical semantic packet/envelope is already waiting in the radio queue.
    case alreadyQueued
    /// Rejected transiently because the radio queue is full or the radio is offline.
    case queueFullOrUnavailable

    var isEnqueued: Bool {
        self == .enqueued
    }
}

/// Tri-Band Radio Fabric transport surface (UWB, P2P Wi-Fi bulk, LoRa bridge).
/// Keeps all three auxiliary radio bands decoupled from `BLEService`.
protocol MeshTriBandTransporting: AnyObject {
    func setLocalCapability(_ capability: PeerCapabilities, enabled: Bool)
    func peerAdvertisesCapability(_ capability: PeerCapabilities, peerID: PeerID) -> Bool
    func reachablePeers(advertising capability: PeerCapabilities) -> [PeerID]

    /// Authenticated Noise XX control-plane payloads for UWB and P2P Wi-Fi.
    func sendUWBHandshake(_ payload: Data, to peerID: PeerID)
    func sendWiFiBulkOffer(_ payload: Data, to peerID: PeerID)
    func sendWiFiBulkAccept(_ payload: Data, to peerID: PeerID)
    /// Drops any queued pre-handshake Tri-Band control payloads for a blocked peer.
    func cancelPendingTriBandPayloads(for peerID: PeerID)

    /// Delivers a verified private file received over P2P Wi-Fi directly into
    /// the mesh transport's private media admission & receipt pipeline.
    func deliverExternalPrivateFile(_ filePacket: BitchatFilePacket, from peerID: PeerID, transferID: String)

    /// Injects an inbound `BitchatPacket` reassembled from LoRa into the mesh
    /// receive/dedup/relay pipeline.
    func injectExternalMeshPacket(_ packet: BitchatPacket)

    /// Invoked on the main actor when an eligible local/relayed packet leaves
    /// the mesh so an attached LoRa bridge can forward it long-range. Pass
    /// `allowEviction: false` when refilling from durable carried stores so
    /// backlog retries only fill free queue slots without displacing in-flight
    /// packets. Drops the packet from the queue when `isWithdrawn` returns
    /// `true`. Invokes `onCompletion` with `true` on full air transmission or
    /// `false` if evicted/cleared/withdrawn before leaving the radio.
    var onOutboundMeshPacketForBridge: (
        @MainActor @Sendable (
            _ packet: BitchatPacket,
            _ allowEviction: Bool,
            _ isWithdrawn: (@MainActor @Sendable () -> Bool)?,
            _ onCompletion: (@MainActor @Sendable (Bool) -> Void)?
        ) -> LoRaBridgeEnqueueResult
    )? { get set }

    /// Flushes carried courier envelopes that have not yet been bridged over
    /// the external radio when queue capacity frees up or a radio connects.
    @MainActor
    func flushCarriedCourierEnvelopesToExternalRadio()
}
