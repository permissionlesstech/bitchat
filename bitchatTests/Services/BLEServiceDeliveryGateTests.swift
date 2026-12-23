import BitFoundation
import Foundation
import os
import Testing
@testable import bitchat

/// Tests the production delivery gate, `BLEService.emitTransportEvent`.
/// Only a confirmed insert that still passes `shouldDeliver` afterwards may
/// run `completion`, which acknowledges the message to its sender.
struct BLEServiceDeliveryGateTests {
    private static let messageID = "delivery-gate-message"

    @Test @MainActor
    func initialRejectionSkipsTheSink() async {
        let sink = MessageSink(confirms: true)
        let result = await attempt(sink: sink, shouldDeliver: [false])

        #expect(sink.messageIDs.isEmpty)
        #expect(result.deliveryChecks == 1)
        #expect(result.completions == 0)
        #expect(result.outcomes == [.rejected])
    }

    @Test @MainActor
    func missingSinkIsRejected() async {
        let result = await attempt(sink: nil, shouldDeliver: [true, true])

        #expect(result.completions == 0)
        #expect(result.outcomes == [.rejected])
    }

    @Test @MainActor
    func rejectingSinkIsRejected() async {
        let sink = MessageSink(confirms: false)
        let result = await attempt(sink: sink, shouldDeliver: [true, true])

        #expect(sink.messageIDs == [Self.messageID])
        #expect(result.completions == 0)
        #expect(result.outcomes == [.rejected])
    }

    @Test @MainActor
    func confirmedInsertIsAcceptedAndAcknowledged() async {
        let sink = MessageSink(confirms: true)
        let result = await attempt(sink: sink, shouldDeliver: [true, true])

        #expect(sink.messageIDs == [Self.messageID])
        #expect(result.deliveryChecks == 2)
        #expect(result.completions == 1)
        #expect(result.outcomes == [.accepted])
    }

    @Test @MainActor
    func rejectionAfterInsertIsNotAcknowledged() async {
        // For example, the user deletes the media while the UI inserts it.
        let sink = MessageSink(confirms: true)
        let result = await attempt(sink: sink, shouldDeliver: [true, false])

        #expect(sink.messageIDs == [Self.messageID])
        #expect(result.deliveryChecks == 2)
        #expect(result.completions == 0)
        #expect(result.outcomes == [.rejected])
    }

    @Test @MainActor
    func plainDelegateIsInvokedButNotAcknowledged() async {
        let delegate = PlainDelegate()
        let result = await attempt(sink: delegate, shouldDeliver: [true, true])

        #expect(delegate.messageIDs == [Self.messageID])
        #expect(result.completions == 0)
        #expect(result.outcomes == [.invokedUnconfirmed])
    }

    // MARK: - Helpers

    private struct Attempt: Sendable {
        var deliveryChecks = 0
        var completions = 0
        var outcomes: [TransportEventDeliveryOutcome] = []
    }

    /// Sends one message through the gate. `shouldDeliver` answers the
    /// gate's checks in order, and `false` after the last answer.
    @MainActor
    private func attempt(
        sink: TransportEventDelegate?,
        shouldDeliver answers: [Bool]
    ) async -> Attempt {
        let ble = makeService()
        ble.eventDelegate = sink
        let result = OSAllocatedUnfairLock(initialState: Attempt())

        ble.engine.emitTransportEvent(
            .messageReceived(makeMessage()),
            shouldDeliver: {
                result.withLock { state in
                    let index = state.deliveryChecks
                    state.deliveryChecks += 1
                    return answers.indices.contains(index) ? answers[index] : false
                }
            },
            completion: { result.withLock { $0.completions += 1 } },
            finalization: { outcome in result.withLock { $0.outcomes.append(outcome) } }
        )

        var yields = 0
        while result.withLock({ $0.outcomes.isEmpty }), yields < 100 {
            await Task.yield()
            yields += 1
        }
        return result.withLock { $0 }
    }

    private func makeService() -> BLEService {
        let keychain = MockKeychain()
        return BLEService(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            initializeBluetoothManagers: false
        )
    }

    private func makeMessage() -> BitchatMessage {
        BitchatMessage(
            id: Self.messageID,
            sender: "Peer",
            content: "hello",
            timestamp: Date(),
            isRelay: false,
            isPrivate: true,
            recipientNickname: "Me",
            senderPeerID: PeerID(str: "1122334455667788")
        )
    }
}

/// A sink that confirms or refuses each message synchronously.
private final class MessageSink: SynchronousMessageTransportEventDelegate {
    private let confirms: Bool
    private(set) var messageIDs: [String] = []

    init(confirms: Bool) {
        self.confirms = confirms
    }

    func didReceiveTransportEvent(_ event: TransportEvent) {}

    func didReceiveTransportMessageSynchronously(_ message: BitchatMessage) -> Bool {
        messageIDs.append(message.id)
        return confirms
    }
}

/// A delegate that receives messages but cannot confirm the insert.
private final class PlainDelegate: TransportEventDelegate {
    private(set) var messageIDs: [String] = []

    func didReceiveTransportEvent(_ event: TransportEvent) {
        guard case .messageReceived(let message) = event else { return }
        messageIDs.append(message.id)
    }
}
