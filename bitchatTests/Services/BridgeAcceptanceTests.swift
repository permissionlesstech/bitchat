import BitFoundation
import Foundation
import Testing
@testable import bitchat

@MainActor
struct BridgeAcceptanceTests {
    private let peer = PeerID(str: "00000000000000ba")
    private let directory = CourierDirectory(
        noiseKey: { _ in Data(repeating: 0xBA, count: 32) },
        isTrustedCourier: { _ in false }
    )

    @Test
    func confirmedBridgeDropSurvivesRestartAndRetryExpiry() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let keychain = MockKeychain()
        var date = Date()
        var accepted: [String] = []
        var failures: [String] = []
        var deposits = 0
        func makeRouter() -> MessageRouter {
            let router = MessageRouter(
                transports: [MockTransport()], now: { date }, courierDirectory: directory,
                outboxStore: MessageOutboxStore(keychain: keychain, fileURL: url)
            )
            router.onMessageSent = { id, _ in accepted.append(id) }
            router.onMessageDropped = { id, _ in failures.append(id) }
            router.bridgeCourierDeposit = { _, _, _, confirm in
                deposits += 1
                confirm(true)
            }
            return router
        }

        do {
            let router = makeRouter()
            router.sendPrivate("hello", to: peer, recipientNickname: "Peer", messageID: "one")
            router.retryBridgeCourierDeposits()
            await router.waitForOutboxWrites()
        }
        let restarted = makeRouter()
        restarted.retryBridgeCourierDeposits()
        #expect(deposits == 1)
        #expect(accepted == ["one"])
        date = date.addingTimeInterval(25 * 3600)
        restarted.cleanupExpiredMessages()
        await restarted.waitForOutboxWrites()
        #expect(failures.isEmpty)
        #expect(MessageOutboxStore(keychain: keychain, fileURL: url).load().isEmpty)
    }

    @Test(arguments: [true, false])
    func staleBridgeCallbackCannotAcceptAReusedID(acknowledgeFirst: Bool) throws {
        let router = MessageRouter(transports: [MockTransport()], courierDirectory: directory)
        var completions: [@MainActor (Bool) -> Void] = []
        var sent: [String] = []
        router.bridgeCourierDeposit = { _, _, _, confirm in completions.append(confirm) }
        router.onMessageSent = { id, _ in sent.append(id) }
        router.sendPrivate("earlier", to: peer, recipientNickname: "Peer", messageID: "one")
        if acknowledgeFirst { router.markDelivered("one", from: [peer]) }
        router.sendPrivate("later", to: peer, recipientNickname: "Peer", messageID: "one")
        try #require(completions.count == 2)
        completions[0](true)
        #expect(sent.isEmpty)
        completions[1](true)
        #expect(sent == ["one"])
        router.sendPrivate("later", to: peer, recipientNickname: "Peer", messageID: "one")
        #expect(completions.count == 2)
        router.sendPrivate("new body", to: peer, recipientNickname: "Peer", messageID: "one")
        #expect(completions.count == 3)
    }

    @Test
    func evictionOnlyFailsMessagesWithoutConfirmation() {
        let router = MessageRouter(transports: [MockTransport()], courierDirectory: directory)
        var failures: [String] = []
        router.onMessageDropped = { id, _ in failures.append(id) }
        router.bridgeCourierDeposit = { _, id, _, confirm in confirm(id == "m0") }
        for i in 0..<(PrivateMessageRetention.maxMessagesPerPeer + 2) {
            router.sendPrivate("message", to: peer, recipientNickname: "Peer", messageID: "m\(i)")
        }
        #expect(failures == ["m1"])
    }

    @Test
    func pendingHandshakeDoesNotReportSentOnFlush() {
        let ble = MockTransport()
        ble.connectedPeers = [peer]
        ble.securePeers = []
        var sent: [String] = []
        let router = MessageRouter(transports: [ble], courierDirectory: directory)
        router.onMessageSent = { id, _ in sent.append(id) }
        router.sendPrivate("hello", to: peer, recipientNickname: "Peer", messageID: "one")
        router.flushOutbox(for: peer)
        #expect(sent.isEmpty)
        ble.securePeers = [peer]
        router.flushOutbox(for: peer)
        #expect(sent == ["one"])
    }
}
