import Foundation
@testable import bitchat

final class MockTorWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var completions: [@MainActor @Sendable (Bool) -> Void] = []
    private var _awaitCallCount = 0
    private var _isReady: Bool

    var awaitCallCount: Int {
        lock.withLock { _awaitCallCount }
    }

    var isReady: Bool {
        get { lock.withLock { _isReady } }
        set { lock.withLock { _isReady = newValue } }
    }

    init(isReady: Bool) {
        self._isReady = isReady
    }

    func await(completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        lock.withLock {
            _awaitCallCount += 1
            completions.append(completion)
        }
    }

    @MainActor
    func resolve(_ ready: Bool) {
        let pending: [@MainActor @Sendable (Bool) -> Void] = lock.withLock {
            _isReady = ready
            let copy = completions
            completions.removeAll()
            return copy
        }
        pending.forEach { $0(ready) }
    }
}

final class MockRelayScheduler: @unchecked Sendable {
    struct ScheduledAction: Sendable {
        let delay: TimeInterval
        let action: @Sendable () -> Void
    }

    private let lock = NSLock()
    private var _scheduled: [ScheduledAction] = []

    var scheduled: [ScheduledAction] {
        lock.withLock { _scheduled }
    }

    func schedule(delay: TimeInterval, action: @escaping @Sendable () -> Void) {
        lock.withLock {
            _scheduled.append(ScheduledAction(delay: delay, action: action))
        }
    }

    func runNext() {
        let next: ScheduledAction? = lock.withLock {
            guard !_scheduled.isEmpty else { return nil }
            return _scheduled.removeFirst()
        }
        next?.action()
    }

    func runFirst(matchingDelay delay: TimeInterval) {
        let next: ScheduledAction? = lock.withLock {
            guard let index = _scheduled.firstIndex(where: { $0.delay == delay }) else { return nil }
            return _scheduled.remove(at: index)
        }
        next?.action()
    }

    func runAll() {
        let pending: [ScheduledAction] = lock.withLock {
            let copy = _scheduled
            _scheduled.removeAll()
            return copy
        }
        pending.forEach { $0.action() }
    }
}

final class MockRelaySessionFactory: NostrRelaySessionProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var _requestedURLs: [String] = []
    private var _connectionsByURL: [String: [MockRelayConnection]] = [:]
    var pingErrorByURL: [String: Error?] = [:]
    var sendErrorByURL: [String: Error?] = [:]
    var deferPingCompletionsByURL: Set<String> = []
    var deferKeepalivePings = false
    var allowsDuplicatePongCallbacks = false

    var requestedURLs: [String] {
        lock.withLock { _requestedURLs }
    }

    func clearRequestedURLs() {
        lock.withLock { _requestedURLs.removeAll() }
    }

    var connectionsByURL: [String: [MockRelayConnection]] {
        lock.withLock { _connectionsByURL }
    }

    var allConnections: [MockRelayConnection] {
        lock.withLock { _connectionsByURL.values.flatMap { $0 } }
    }

    func webSocketTask(with url: URL) -> NostrRelayConnectionProtocol {
        lock.withLock {
            _requestedURLs.append(url.absoluteString)
            let connection = MockRelayConnection(
                pingError: pingErrorByURL[url.absoluteString] ?? nil,
                sendError: sendErrorByURL[url.absoluteString] ?? nil
            )
            connection.deferPingCompletions = deferPingCompletionsByURL.contains(url.absoluteString)
            connection.deferAfterFirstPing = deferKeepalivePings
            connection.allowsDuplicatePongCallbacks = allowsDuplicatePongCallbacks
            _connectionsByURL[url.absoluteString, default: []].append(connection)
            return connection
        }
    }

    func latestConnection(for url: String) -> MockRelayConnection? {
        lock.withLock { _connectionsByURL[url]?.last }
    }
}

final class MockRelayConnection: NostrRelayConnectionProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private let pingError: Error?
    private var _sendError: Error?
    func setSendError(_ error: Error?) {
        lock.withLock { _sendError = error }
    }
    private var receiveHandler: (@Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void)?
    private var _cancelCallCount = 0
    var cancelCallCount: Int { lock.withLock { _cancelCallCount } }
    private var _sentMessages: [URLSessionWebSocketTask.Message] = []
    var sentMessages: [URLSessionWebSocketTask.Message] { lock.withLock { _sentMessages } }

    var sentStrings: [String] {
        sentMessages.compactMap {
            switch $0 {
            case .string(let string): string
            case .data(let data): String(data: data, encoding: .utf8)
            @unknown default: nil
            }
        }
    }

    init(pingError: Error? = nil, sendError: Error? = nil) {
        self.pingError = pingError
        self._sendError = sendError
    }

    func resume() {}

    func cancel(with _: URLSessionWebSocketTask.CloseCode, reason _: Data?) {
        let pendingReceive: (@Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void)? = lock.withLock {
            _cancelCallCount += 1
            let current = receiveHandler
            receiveHandler = nil
            return current
        }
        pendingReceive?(.failure(URLError(.cancelled)))
    }

    private var _deferSendCompletions = false
    var deferSendCompletions: Bool {
        get { lock.withLock { _deferSendCompletions } }
        set { lock.withLock { _deferSendCompletions = newValue } }
    }
    private var deferredSendCompletions: [@Sendable (Error?) -> Void] = []

    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void) {
        let immediateError: (shouldCall: Bool, error: Error?) = lock.withLock {
            _sentMessages.append(message)
            if _deferSendCompletions {
                deferredSendCompletions.append(completionHandler)
                return (false, nil)
            }
            return (true, _sendError)
        }
        if immediateError.shouldCall {
            completionHandler(immediateError.error)
        }
    }

    func flushDeferredSendCompletions(errorOverride: Error? = nil) {
        let (pending, error): ([@Sendable (Error?) -> Void], Error?) = lock.withLock {
            let copy = deferredSendCompletions
            deferredSendCompletions = []
            return (copy, errorOverride ?? _sendError)
        }
        pending.forEach { $0(error) }
    }

    func receive(completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void) {
        let immediate: Result<URLSessionWebSocketTask.Message, Error>? = lock.withLock {
            if !pendingResults.isEmpty {
                return pendingResults.removeFirst()
            }
            receiveHandler = completionHandler
            return nil
        }
        if let immediate {
            completionHandler(immediate)
        }
    }

    private var _deferPingCompletions = false
    var deferPingCompletions: Bool {
        get { lock.withLock { _deferPingCompletions } }
        set { lock.withLock { _deferPingCompletions = newValue } }
    }
    private var _deferAfterFirstPing = false
    var deferAfterFirstPing: Bool {
        get { lock.withLock { _deferAfterFirstPing } }
        set { lock.withLock { _deferAfterFirstPing = newValue } }
    }
    private var _allowsDuplicatePongCallbacks = false
    var allowsDuplicatePongCallbacks: Bool {
        get { lock.withLock { _allowsDuplicatePongCallbacks } }
        set { lock.withLock { _allowsDuplicatePongCallbacks = newValue } }
    }
    private var _pingCount = 0
    private var _pendingPingHandlers: [@Sendable (Error?) -> Void] = []
    var pendingPingHandlers: [@Sendable (Error?) -> Void] {
        lock.withLock { _pendingPingHandlers }
    }

    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void) {
        let wrappedHandler = lock.withLock { _allowsDuplicatePongCallbacks }
            ? pongReceiveHandler
            : URLSessionWebSocketTaskAdapter.makeOneShotPingHandler(pongReceiveHandler)
        let shouldCallImmediately = lock.withLock { () -> Bool in
            _pingCount += 1
            if _deferPingCompletions || (_deferAfterFirstPing && _pingCount > 1) {
                _pendingPingHandlers.append(wrappedHandler)
                return false
            }
            return true
        }
        if shouldCallImmediately {
            wrappedHandler(pingError)
        }
    }

    func popPendingPingHandler() -> (@Sendable (Error?) -> Void)? {
        lock.withLock {
            guard !_pendingPingHandlers.isEmpty else { return nil }
            return _pendingPingHandlers.removeFirst()
        }
    }

    func fail(error: Error) {
        let handler = lock.withLock { () -> (@Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void)? in
            let current = receiveHandler
            receiveHandler = nil
            return current
        }
        handler?(.failure(error))
    }

    func emitEventMessage(subscriptionID: String, event: NostrEvent) throws {
        let eventData = try JSONEncoder().encode(event)
        let eventJSONObject = try JSONSerialization.jsonObject(with: eventData)
        let payload: [Any] = ["EVENT", subscriptionID, eventJSONObject]
        try emit(jsonObject: payload)
    }

    func emitEOSE(subscriptionID: String) throws {
        try emit(jsonObject: ["EOSE", subscriptionID])
    }

    func emitOK(eventID: String, success: Bool, reason: String) throws {
        try emit(jsonObject: ["OK", eventID, success, reason])
    }

    func emitNotice(message: String) throws {
        try emit(jsonObject: ["NOTICE", message])
    }

    func emitRawString(_ string: String) throws {
        deliver(.success(.string(string)))
    }

    private func emit(jsonObject: Any) throws {
        let data = try JSONSerialization.data(withJSONObject: jsonObject)
        deliver(.success(.data(data)))
    }

    // Frames emitted before the manager re-arms `receive` are queued so
    // back-to-back emissions model a socket with several buffered frames.
    private var pendingResults: [Result<URLSessionWebSocketTask.Message, Error>] = []

    private func deliver(_ result: Result<URLSessionWebSocketTask.Message, Error>) {
        let handler = lock.withLock { () -> (@Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void)? in
            if let current = receiveHandler {
                receiveHandler = nil
                return current
            }
            pendingResults.append(result)
            return nil
        }
        handler?(result)
    }
}
