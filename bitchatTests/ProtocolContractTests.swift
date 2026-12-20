import Testing
import Foundation
import Combine
import CoreBluetooth
import BitFoundation
@testable import bitchat

private final class DefaultTransportProbe: Transport {
    weak var eventDelegate: TransportEventDelegate?
    weak var peerEventsDelegate: TransportPeerEventsDelegate?

    let subject = CurrentValueSubject<[TransportPeerSnapshot], Never>([])
    let myPeerID = PeerID(str: "0011223344556677")
    var myNickname = "Tester"
    private(set) var sentMessages: [(content: String, mentions: [String])] = []

    func currentPeerSnapshots() -> [TransportPeerSnapshot] { subject.value }
    func setNickname(_ nickname: String) { myNickname = nickname }
    func startServices() {}
    func stopServices() {}
    func emergencyDisconnectAll() {}
    func isPeerConnected(_ peerID: PeerID) -> Bool { false }
    func isPeerReachable(_ peerID: PeerID) -> Bool { false }
    func peerNickname(peerID: PeerID) -> String? { nil }
    func getPeerNicknames() -> [PeerID: String] { [:] }
    func getFingerprint(for peerID: PeerID) -> String? { nil }
    func getNoiseSessionState(for peerID: PeerID) -> LazyHandshakeState { .none }
    func triggerHandshake(with peerID: PeerID) {}
    func sendMessage(_ content: String, mentions: [String]) { sentMessages.append((content, mentions)) }
    func sendPrivateMessage(_ content: String, to peerID: PeerID, recipientNickname: String, messageID: String) {}
    func sendReadReceipt(_ receipt: ReadReceipt, to peerID: PeerID) {}
    func sendFavoriteNotification(to peerID: PeerID, isFavorite: Bool) {}
    func sendBroadcastAnnounce() {}
    func sendDeliveryAck(for messageID: String, to peerID: PeerID) {}
}

struct ProtocolContractTests {
    @Test
    func commandInfo_exposesAliasesPlaceholdersAndGeoVariants() {
        // Aliases must match what CommandProcessor actually accepts —
        // the suggestion panel is the only command-discovery surface.
        #expect(CommandInfo.message.id == "msg")
        #expect(CommandInfo.message.alias == "/msg")
        #expect(CommandInfo.message.placeholder != nil)
        #expect(CommandInfo.clear.placeholder == nil)
        #expect(CommandInfo.ping.description.isEmpty == false)
        #expect(CommandInfo.all(isGeoPublic: false, isGeoDM: false).contains(.help))
        // Mesh diagnostics and groups are suggested only in mesh.
        #expect(CommandInfo.all(isGeoPublic: false, isGeoDM: false).contains(.ping))
        #expect(CommandInfo.all(isGeoPublic: true, isGeoDM: false).contains(.ping) == false)
        #expect(CommandInfo.all(isGeoPublic: false, isGeoDM: true).contains(.group) == false)
    }

    @Test
    func commandSuggestionKeyboardIgnoresUsageRemindersAndPlainText() {
        #expect(
            CommandSuggestionFilter.isKeyboardNavigable(
                messageText: "/m",
                isGeoPublic: false,
                isGeoDM: false
            )
        )
        #expect(
            CommandSuggestionFilter.filteredCommands(
                messageText: "/m",
                isGeoPublic: false,
                isGeoDM: false
            ).map(\.alias) == ["/msg"]
        )
        // After the first space the row is a usage reminder, not a picker.
        #expect(
            !CommandSuggestionFilter.isKeyboardNavigable(
                messageText: "/msg ",
                isGeoPublic: false,
                isGeoDM: false
            )
        )
        #expect(
            !CommandSuggestionFilter.isKeyboardNavigable(
                messageText: "hello",
                isGeoPublic: false,
                isGeoDM: false
            )
        )
        #expect(
            !CommandSuggestionFilter.isKeyboardNavigable(
                messageText: "/zzz",
                isGeoPublic: false,
                isGeoDM: false
            )
        )
    }

    @Test
    func protocolEnums_haveStableContracts() {
        #expect(MessageType.requestSync.description == "requestSync")
        #expect(NoisePayloadType.verifyResponse.description == "verifyResponse")
        #expect(DeliveryStatus.sending.displayText == "Sending...")
        #expect(DeliveryStatus.sent.displayText == "Sent")
        #expect(DeliveryStatus.delivered(to: "Alice", at: Date()).displayText == "Delivered to Alice")
        #expect(DeliveryStatus.read(by: "Bob", at: Date()).displayText == "Read by Bob")
        #expect(DeliveryStatus.failed(reason: "oops").displayText == "Failed: oops")
        #expect(DeliveryStatus.partiallyDelivered(reached: 1, total: 3).displayText == "Delivered to 1/3")
    }

    @Test
    func transportDefaults_forwardOrNoOp() {
        let probe = DefaultTransportProbe()
        let peerID = PeerID(str: "0123456789abcdef")

        probe.sendMessage("hello", mentions: ["@alice"], messageID: "msg-1", timestamp: Date())

        #expect(probe.sentMessages.count == 1)
        #expect(probe.sentMessages.first?.content == "hello")
        // Mesh-only features are capability protocols now, not inert
        // defaults: a core-only transport simply doesn't have them.
        #expect(!(probe as AnyObject is MeshFileTransferring))
        #expect(!(probe as AnyObject is MeshDiagnosing))
        #expect(probe.peerCapabilities(peerID).isEmpty)
        // Secure delivery defaults to prompt delivery (itself defaulting to
        // reachability) for transports without a forgeable link layer.
        #expect(probe.canDeliverSecurely(to: peerID) == false)
    }

    @Test
    func previewMessage_exposesStableSampleShape() {
        let preview = BitchatMessage.preview

        #expect(preview.sender == "John Doe")
        #expect(preview.content == "Hello")
        #expect(preview.deliveryStatus == .sent)
        #expect(preview.isPrivate == false)
    }
}
