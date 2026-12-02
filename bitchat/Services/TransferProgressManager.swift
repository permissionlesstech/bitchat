import Foundation
import Combine

/// Centralized progress bus for Bluetooth file transfers.
/// Emits Combine events consumed by ChatViewModel to update UI progress indicators.
final class TransferProgressManager: @unchecked Sendable {
    static let shared = TransferProgressManager()

    enum Event {
        case started(id: String, totalFragments: Int)
        case updated(id: String, sentFragments: Int, totalFragments: Int)
        case completed(id: String, totalFragments: Int)
        case cancelled(id: String, sentFragments: Int, totalFragments: Int)
        case rejected(id: String, reason: String)
    }

    private struct TransferState {
        var sent: Int
        var total: Int
        var lastEmitTime: CFAbsoluteTime
        var lastEmitSent: Int
    }

    private static let minUpdateEmitInterval: CFAbsoluteTime = 0.10

    private let subject = PassthroughSubject<Event, Never>()
    private let queue = DispatchQueue(label: "com.bitchat.transfer-progress", attributes: .concurrent)
    private var states: [String: TransferState] = [:]

    var publisher: AnyPublisher<Event, Never> {
        subject.eraseToAnyPublisher()
    }

    func start(id: String, totalFragments: Int) {
        queue.async(flags: .barrier) { [weak self] in
            guard let self = self else { return }
            self.states[id] = TransferState(
                sent: 0,
                total: totalFragments,
                lastEmitTime: 0,
                lastEmitSent: 0
            )
            self.subject.send(.started(id: id, totalFragments: totalFragments))
        }
    }

    func recordFragmentSent(id: String) {
        queue.async(flags: .barrier) { [weak self] in
            guard let self = self, var state = self.states[id] else { return }
            state.sent = min(state.sent + 1, state.total)
            let isFinal = state.sent >= state.total
            let now = CFAbsoluteTimeGetCurrent()
            // Coalesce high-frequency fragment updates to >=100 ms or >=2% delta,
            // while always emitting the first and final fragment immediately.
            let shouldEmitUpdate = isFinal
                || state.sent == 1
                || (now - state.lastEmitTime) >= Self.minUpdateEmitInterval
                || (state.sent - state.lastEmitSent) * 50 >= max(1, state.total)

            if shouldEmitUpdate {
                state.lastEmitTime = now
                state.lastEmitSent = state.sent
            }
            self.states[id] = state

            if shouldEmitUpdate {
                self.subject.send(.updated(id: id, sentFragments: state.sent, totalFragments: state.total))
            }
            if isFinal {
                self.states.removeValue(forKey: id)
                self.subject.send(.completed(id: id, totalFragments: state.total))
            }
        }
    }

    func cancel(id: String) {
        queue.async(flags: .barrier) { [weak self] in
            guard let self = self, let state = self.states.removeValue(forKey: id) else { return }
            self.subject.send(.cancelled(id: id, sentFragments: state.sent, totalFragments: state.total))
        }
    }

    /// Fails a preflight check while keeping the outgoing placeholder visible
    /// with an actionable reason instead of treating policy/size rejection as
    /// a user cancellation.
    func rejectBeforeStart(id: String, reason: String) {
        queue.async(flags: .barrier) { [weak self] in
            guard let self = self else { return }
            self.states.removeValue(forKey: id)
            self.subject.send(.rejected(id: id, reason: reason))
        }
    }

    /// Panic-wipe hook: synchronously removes all in-flight transfer entries
    /// so no transfer IDs remain in memory after panic completion.
    func resetForPanic() {
        queue.sync(flags: .barrier) {
            self.states.removeAll(keepingCapacity: false)
        }
    }

    #if DEBUG
    func snapshot(id: String) -> (sent: Int, total: Int)? {
        var result: (sent: Int, total: Int)?
        queue.sync {
            if let s = states[id] {
                result = (sent: s.sent, total: s.total)
            }
        }
        return result
    }
    #endif
}
