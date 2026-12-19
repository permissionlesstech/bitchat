import BitFoundation
import Foundation
@testable import bitchat

/// Give each view model only the simulation's DM capabilities. Exposing
/// MeshBridgingTransport or MeshTriBandTransporting here would reconfigure
/// process-wide gateway, courier and radio callbacks for the other tests.
final class SimulatedDMTransport: PendingPrivateMessageTransport {
    private let service: BLEService

    init(_ service: BLEService) { self.service = service }

    var eventDelegate: TransportEventDelegate? {
        get { service.eventDelegate }
        set { service.eventDelegate = newValue }
    }
    var peerEventsDelegate: TransportPeerEventsDelegate? {
        get { service.peerEventsDelegate }
        set { service.peerEventsDelegate = newValue }
    }
    var myPeerID: PeerID { service.myPeerID }
    func setNickname(_ nickname: String) { service.setNickname(nickname) }
    func startServices() { service.startServices() }
    func stopServices() { service.stopServices() }
    func emergencyDisconnectAll() { service.emergencyDisconnectAll() }
    func currentPeerSnapshots() -> [TransportPeerSnapshot] { service.currentPeerSnapshots() }
    func isPeerConnected(_ peerID: PeerID) -> Bool { service.isPeerConnected(peerID) }
    func isPeerReachable(_ peerID: PeerID) -> Bool { service.isPeerReachable(peerID) }
    func canDeliverSecurely(to peerID: PeerID) -> Bool { service.canDeliverSecurely(to: peerID) }
    func privateMessageSessionGeneration(for peerID: PeerID) -> UUID? {
        service.privateMessageSessionGeneration(for: peerID)
    }
    func noiseSessionPublicKeyData(for peerID: PeerID) -> Data? { service.noiseSessionPublicKeyData(for: peerID) }
    func installNoiseSessionCallbacks(
        onPeerAuthenticated: @escaping (PeerID, String) -> Void,
        onHandshakeRequired: @escaping (PeerID) -> Void
    ) {
        service.installNoiseSessionCallbacks(onPeerAuthenticated: onPeerAuthenticated, onHandshakeRequired: onHandshakeRequired)
    }
    func sendPrivateMessage(_ content: String, to peerID: PeerID, recipientNickname: String, messageID: String) {
        service.sendPrivateMessage(content, to: peerID, recipientNickname: recipientNickname, messageID: messageID)
    }
    func sendPrivateMessage(
        _ content: String, to peerID: PeerID, messageID: String, expiresAt: Date, handoff: PrivateMessageHandoff?
    ) {
        service.sendPrivateMessage(content, to: peerID, messageID: messageID, expiresAt: expiresAt, handoff: handoff)
    }
    func cancelPendingPrivateMessage(_ messageID: String, for peerID: PeerID) {
        service.cancelPendingPrivateMessage(messageID, for: peerID)
    }
    func sendReadReceipt(_ receipt: ReadReceipt, to peerID: PeerID) { service.sendReadReceipt(receipt, to: peerID) }
    func sendDeliveryAck(for id: String, to peerID: PeerID) { service.sendDeliveryAck(for: id, to: peerID) }
    func sendFavoriteNotification(to peerID: PeerID, isFavorite: Bool) {
        service.sendFavoriteNotification(to: peerID, isFavorite: isFavorite)
    }
}
