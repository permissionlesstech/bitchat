//
// NIOHTTPServer.swift
// PushGatewayCore
//
// Event-driven SwiftNIO (NIOHTTP1) HTTP/1.1 server for Linux Fly.io nodes:
// - Non-blocking epoll I/O with zero blocking reader/writer worker threads
//   (eliminates single-IP worker-pool exhaustion permanently on Linux).
// - Dual-stack IPv6 (`::` with `IPV6_V6ONLY = 0`) + IPv4 fallback (`0.0.0.0`)
//   or explicit IPv6/IPv4 `bindHost` binding.
// - Enforces strict header/body size caps, HTTP smuggling & duplicate-header
//   rejection, per-IP and global connection ceilings (with post-header
//   `Fly-Client-IP` binding behind Fly.io's edge proxy), read/write idle and
//   total deadlines, security response headers, and graceful shutdown drain.
//
// This is free and unencumbered software released into the public domain.
//

#if os(Linux)
import Dispatch
import Foundation
import Glibc
import NIOCore
import NIOHTTP1
import NIOPosix
import Synchronization

public final class NIOHTTPServer: @unchecked Sendable {
    public static let defaultMaxPublicBodyBytes = 64 * 1024
    public static let defaultMaxInternalSyncBodyBytes = 4 * 1024 * 1024
    public static let defaultMaxHeaderBytes = 16 * 1024
    public static let defaultMaxConcurrentConnections = 256
    public static let defaultMaxConnectionsPerIP = 16
    public static let defaultReadDeadlineSeconds: TimeInterval = 5.0
    public static let defaultIdleReadTimeoutSeconds: TimeInterval = 2.0
    public static let defaultWriteTimeoutSeconds: TimeInterval = 5.0
    public static let defaultShutdownDrainTimeoutSeconds: TimeInterval = 5.0
    public static let defaultEventLoopThreads = max(1, min(System.coreCount, 4))

    private final class ConnectionLimiter: Sendable {
        private struct State: Sendable {
            var totalActive = 0
            var activeByIP: [String: Int] = [:]
        }

        private let state = Mutex(State())
        private let maxTotal: Int
        private let maxPerIP: Int

        init(maxTotal: Int, maxPerIP: Int) {
            self.maxTotal = max(1, maxTotal)
            self.maxPerIP = max(1, maxPerIP)
        }

        func tryAcquire(ip: String) -> Bool {
            state.withLock { state in
                guard state.totalActive < maxTotal else { return false }
                let ipCount = state.activeByIP[ip, default: 0]
                guard ipCount < maxPerIP else { return false }
                state.totalActive += 1
                state.activeByIP[ip] = ipCount + 1
                return true
            }
        }

        func tryAcquireGlobal() -> Bool {
            state.withLock { state in
                guard state.totalActive < maxTotal else { return false }
                state.totalActive += 1
                return true
            }
        }

        func tryBindIP(_ ip: String) -> Bool {
            state.withLock { state in
                let ipCount = state.activeByIP[ip, default: 0]
                guard ipCount < maxPerIP else { return false }
                state.activeByIP[ip] = ipCount + 1
                return true
            }
        }

        func release(ip: String?) {
            state.withLock { state in
                if state.totalActive > 0 {
                    state.totalActive -= 1
                }
                if let ip, let count = state.activeByIP[ip] {
                    if count <= 1 {
                        state.activeByIP.removeValue(forKey: ip)
                    } else {
                        state.activeByIP[ip] = count - 1
                    }
                }
            }
        }
    }

    private final class ActiveChannelRegistry: Sendable {
        struct Entry: Sendable {
            let channel: any Channel
            let onGracefulShutdown: @Sendable () -> Void
        }

        private struct SemaphoreBox: @unchecked Sendable {
            let value: DispatchSemaphore
        }

        private struct State: @unchecked Sendable {
            var isShuttingDown = false
            var entries: [ObjectIdentifier: Entry] = [:]
            var inFlightRequests = 0
            var drainWaiters: [SemaphoreBox] = []

            mutating func signalDrainWaitersIfDrained() {
                guard isShuttingDown, entries.isEmpty, inFlightRequests == 0 else { return }
                let waiters = drainWaiters
                drainWaiters.removeAll()
                for sem in waiters {
                    sem.value.signal()
                }
            }
        }

        private let state = Mutex(State())

        func resetForStart() {
            state.withLock {
                $0.isShuttingDown = false
            }
        }

        func tryRegister(_ channel: any Channel, onGracefulShutdown: @escaping @Sendable () -> Void) -> Bool {
            state.withLock { state in
                guard !state.isShuttingDown else { return false }
                state.entries[ObjectIdentifier(channel)] = Entry(
                    channel: channel,
                    onGracefulShutdown: onGracefulShutdown
                )
                return true
            }
        }

        func unregister(_ channel: any Channel) {
            state.withLock { state in
                state.entries.removeValue(forKey: ObjectIdentifier(channel))
                state.signalDrainWaitersIfDrained()
            }
        }

        func enterRequest() {
            state.withLock {
                $0.inFlightRequests += 1
            }
        }

        func leaveRequest() {
            state.withLock { state in
                state.inFlightRequests = max(0, state.inFlightRequests - 1)
                state.signalDrainWaitersIfDrained()
            }
        }

        func beginShutdown() -> [Entry] {
            state.withLock { state in
                state.isShuttingDown = true
                let snapshot = Array(state.entries.values)
                state.signalDrainWaitersIfDrained()
                return snapshot
            }
        }

        func remainingChannels() -> [any Channel] {
            state.withLock {
                $0.entries.values.map(\.channel)
            }
        }

        func waitUntilDrained(timeoutSeconds: TimeInterval) -> Bool {
            let waiter: SemaphoreBox? = state.withLock { state in
                if state.entries.isEmpty && state.inFlightRequests == 0 {
                    return nil
                }
                let sem = SemaphoreBox(value: DispatchSemaphore(value: 0))
                state.drainWaiters.append(sem)
                return sem
            }
            guard let waiter else { return true }
            return waiter.value.wait(timeout: .now() + max(0.05, timeoutSeconds)) == .success
        }
    }

    private struct HeaderSizeLimitExceededError: Error {}

    /// Enforces `maxHeaderBytes` on raw inbound bytes before `HTTPRequestDecoder` buffers
    /// oversized header blocks, using an O(1)-state CRLFCRLF / LFLF scanner with zero copies.
    private final class HeaderSizeLimitHandler: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        typealias InboundOut = ByteBuffer

        private let maxHeaderBytes: Int
        private var headerBytesSeen = 0
        private var crlfMatchCount = 0
        private var prevWasLF = false
        private var headerComplete = false
        private var rejected = false

        init(maxHeaderBytes: Int) {
            self.maxHeaderBytes = max(1, maxHeaderBytes)
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            if rejected {
                return
            }
            if headerComplete {
                context.fireChannelRead(data)
                return
            }
            let buffer = unwrapInboundIn(data)
            for byte in buffer.readableBytesView {
                headerBytesSeen += 1
                switch (crlfMatchCount, byte) {
                case (0, 0x0D): crlfMatchCount = 1
                case (1, 0x0A): crlfMatchCount = 2
                case (2, 0x0D): crlfMatchCount = 3
                case (3, 0x0A): crlfMatchCount = 4
                case (_, 0x0D): crlfMatchCount = 1
                default: crlfMatchCount = 0
                }
                let matchedLFLF = (byte == 0x0A && prevWasLF)
                prevWasLF = (byte == 0x0A)
                if crlfMatchCount == 4 || matchedLFLF {
                    if headerBytesSeen > maxHeaderBytes {
                        rejected = true
                        context.fireErrorCaught(HeaderSizeLimitExceededError())
                        return
                    }
                    headerComplete = true
                    break
                }
                if headerBytesSeen > maxHeaderBytes {
                    rejected = true
                    context.fireErrorCaught(HeaderSizeLimitExceededError())
                    return
                }
            }
            context.fireChannelRead(data)
        }
    }

    private final class HTTPConnectionHandler: ChannelInboundHandler {
        typealias InboundIn = HTTPServerRequestPart
        typealias OutboundOut = HTTPServerResponsePart

        private enum RequestState {
            case awaitingHead
            case readingBody(
                method: String,
                path: String,
                query: String?,
                headers: [String: String],
                bodyLimit: Int,
                expectedContentLength: Int?,
                body: Data
            )
            case handlingRequest
            case writingResponse
            case closing
        }

        private enum HeaderValidationResult {
            case valid(headers: [String: String], contentLength: Int?)
            case malformed
        }

        private let peerIP: String
        private let alreadyBoundIP: Bool
        private let router: PushGatewayRouter
        private let limiter: ConnectionLimiter
        private let activeChannels: ActiveChannelRegistry
        private let maxPublicBodyBytes: Int
        private let maxInternalSyncBodyBytes: Int
        private let readDeadline: TimeAmount
        private let writeTimeout: TimeAmount
        private let noteAnswer: @Sendable (Int) -> Void

        private var state: RequestState = .awaitingHead
        private var boundIP: String?
        private var activeContext: ChannelHandlerContext?
        private var readDeadlineTask: Scheduled<Void>?
        private var writeDeadlineTask: Scheduled<Void>?
        private var inFlightRouterTask: Task<Void, Never>?
        private var isClosed = false
        private var responseSent = false
        private var cleanedUp = false

        init(
            peerIP: String,
            alreadyBoundIP: Bool,
            router: PushGatewayRouter,
            limiter: ConnectionLimiter,
            activeChannels: ActiveChannelRegistry,
            maxPublicBodyBytes: Int,
            maxInternalSyncBodyBytes: Int,
            readDeadline: TimeAmount,
            writeTimeout: TimeAmount,
            noteAnswer: @escaping @Sendable (Int) -> Void
        ) {
            self.peerIP = peerIP
            self.alreadyBoundIP = alreadyBoundIP
            self.boundIP = alreadyBoundIP ? peerIP : nil
            self.router = router
            self.limiter = limiter
            self.activeChannels = activeChannels
            self.maxPublicBodyBytes = maxPublicBodyBytes
            self.maxInternalSyncBodyBytes = maxInternalSyncBodyBytes
            self.readDeadline = readDeadline
            self.writeTimeout = writeTimeout
            self.noteAnswer = noteAnswer
        }

        func handlerAdded(context: ChannelHandlerContext) {
            activeContext = context
        }

        func channelActive(context: ChannelHandlerContext) {
            activeContext = context
            let loopBoundHandler = NIOLoopBound(self, eventLoop: context.eventLoop)
            let loopBoundContext = NIOLoopBound(context, eventLoop: context.eventLoop)
            readDeadlineTask = context.eventLoop.scheduleTask(in: readDeadline) {
                let handler = loopBoundHandler.value
                switch handler.state {
                case .awaitingHead, .readingBody:
                    loopBoundContext.value.close(promise: nil)
                case .handlingRequest, .writingResponse, .closing:
                    break
                }
            }
        }

        func channelInactive(context: ChannelHandlerContext) {
            cleanup(channel: context.channel)
            context.fireChannelInactive()
        }

        func handlerRemoved(context: ChannelHandlerContext) {
            cleanup(channel: context.channel)
        }

        func initiateGracefulShutdown() {
            guard !isClosed else { return }
            switch state {
            case .awaitingHead, .readingBody:
                activeContext?.close(promise: nil)
            case .handlingRequest, .writingResponse, .closing:
                break
            }
        }

        func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
            if let idleEvent = event as? IdleStateHandler.IdleStateEvent {
                switch idleEvent {
                case .read:
                    switch state {
                    case .awaitingHead, .readingBody:
                        context.close(promise: nil)
                    case .handlingRequest, .writingResponse, .closing:
                        break
                    }
                case .write:
                    if case .writingResponse = state {
                        context.close(promise: nil)
                    }
                case .all:
                    switch state {
                    case .awaitingHead, .readingBody, .writingResponse:
                        context.close(promise: nil)
                    case .handlingRequest, .closing:
                        break
                    }
                }
                return
            }
            if let channelEvent = event as? ChannelEvent, channelEvent == .inputClosed {
                switch state {
                case .awaitingHead, .readingBody:
                    context.close(promise: nil)
                case .handlingRequest, .writingResponse, .closing:
                    break
                }
                return
            }
            context.fireUserInboundEventTriggered(event)
        }

        func errorCaught(context: ChannelHandlerContext, error: Error) {
            guard !isClosed else { return }
            if error is HeaderSizeLimitExceededError {
                writeResponseAndClose(
                    context: context,
                    response: HTTPResponse(statusCode: 413, json: ["error": "Payload too large"])
                )
                return
            }
            if let parserError = error as? HTTPParserError {
                switch parserError {
                case .headerOverflow:
                    writeResponseAndClose(
                        context: context,
                        response: HTTPResponse(statusCode: 413, json: ["error": "Payload too large"])
                    )
                default:
                    writeResponseAndClose(
                        context: context,
                        response: HTTPResponse(statusCode: 400, json: ["error": "Malformed HTTP request"])
                    )
                }
                return
            }
            context.close(promise: nil)
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            guard !isClosed else { return }
            let part = unwrapInboundIn(data)
            switch part {
            case .head(let head):
                handleHead(context: context, head: head)
            case .body(let buffer):
                handleBodyChunk(context: context, buffer: buffer)
            case .end:
                handleEnd(context: context)
            }
        }

        private func handleHead(context: ChannelHandlerContext, head: HTTPRequestHead) {
            guard case .awaitingHead = state else { return }

            let uriPieces = head.uri.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            let path = uriPieces.first.map(String.init) ?? head.uri
            let query: String? = uriPieces.count > 1 ? String(uriPieces[1]) : nil
            guard !path.isEmpty else {
                writeResponseAndClose(
                    context: context,
                    response: HTTPResponse(statusCode: 400, json: ["error": "Malformed HTTP request"])
                )
                return
            }

            let validated = Self.validateHeaders(head.headers)
            guard case .valid(let headers, let contentLength) = validated else {
                writeResponseAndClose(
                    context: context,
                    response: HTTPResponse(statusCode: 400, json: ["error": "Malformed HTTP request"])
                )
                return
            }

            if !alreadyBoundIP {
                let resolvedIP = router.resolvedClientIP(headers: headers, remoteAddress: peerIP)
                guard limiter.tryBindIP(resolvedIP) else {
                    writeResponseAndClose(
                        context: context,
                        response: HTTPResponse(statusCode: 429, json: ["error": "Too many concurrent connections."])
                    )
                    return
                }
                boundIP = resolvedIP
            }

            let bodyLimit = router.isAuthorizedInternalSyncHeader(path: path, headers: headers)
                ? maxInternalSyncBodyBytes
                : maxPublicBodyBytes
            if let contentLength, contentLength > bodyLimit {
                writeResponseAndClose(
                    context: context,
                    response: HTTPResponse(statusCode: 413, json: ["error": "Payload too large"])
                )
                return
            }

            var bodyData = Data()
            if let contentLength, contentLength > 0 {
                bodyData.reserveCapacity(min(contentLength, 64 * 1024))
            }
            state = .readingBody(
                method: head.method.rawValue,
                path: path,
                query: query,
                headers: headers,
                bodyLimit: bodyLimit,
                expectedContentLength: contentLength,
                body: bodyData
            )
        }

        private func handleBodyChunk(context: ChannelHandlerContext, buffer: ByteBuffer) {
            guard case .readingBody(
                let method,
                let path,
                let query,
                let headers,
                let bodyLimit,
                let expectedContentLength,
                var body
            ) = state else {
                return
            }
            let incoming = buffer.readableBytes
            guard incoming > 0 else { return }
            if body.count + incoming > bodyLimit {
                writeResponseAndClose(
                    context: context,
                    response: HTTPResponse(statusCode: 413, json: ["error": "Payload too large"])
                )
                return
            }
            body.append(contentsOf: buffer.readableBytesView)
            state = .readingBody(
                method: method,
                path: path,
                query: query,
                headers: headers,
                bodyLimit: bodyLimit,
                expectedContentLength: expectedContentLength,
                body: body
            )
        }

        private func handleEnd(context: ChannelHandlerContext) {
            guard case .readingBody(
                let method,
                let path,
                let query,
                let headers,
                _,
                let expectedContentLength,
                let body
            ) = state else {
                return
            }
            if let expectedContentLength, body.count != expectedContentLength {
                writeResponseAndClose(
                    context: context,
                    response: HTTPResponse(statusCode: 400, json: ["error": "Malformed HTTP request"])
                )
                return
            }

            readDeadlineTask?.cancel()
            readDeadlineTask = nil
            state = .handlingRequest

            let request = HTTPRequest(
                method: method,
                path: path,
                headers: headers,
                body: body,
                remoteAddress: peerIP,
                query: query
            )

            let eventLoop = context.eventLoop
            let loopBoundContext = NIOLoopBound(context, eventLoop: eventLoop)
            let loopBoundHandler = NIOLoopBound(self, eventLoop: eventLoop)
            let routerRef = self.router
            let registry = self.activeChannels

            registry.enterRequest()
            inFlightRouterTask = Task {
                let response = await routerRef.handle(request)
                eventLoop.execute {
                    defer { registry.leaveRequest() }
                    let handler = loopBoundHandler.value
                    let ctx = loopBoundContext.value
                    handler.handleRouterResponse(context: ctx, response: response)
                }
            }
        }

        private func handleRouterResponse(context: ChannelHandlerContext, response: HTTPResponse) {
            inFlightRouterTask = nil
            guard !isClosed else { return }
            writeResponseAndClose(context: context, response: response)
        }

        private func writeResponseAndClose(context: ChannelHandlerContext, response: HTTPResponse) {
            guard !isClosed, !responseSent else { return }
            responseSent = true
            // Every answer of this server goes through this write, so one call here
            // counts all rejections. The closure gets only the status code.
            noteAnswer(response.statusCode)
            state = .writingResponse
            readDeadlineTask?.cancel()
            readDeadlineTask = nil

            var headers = HTTPHeaders()
            headers.add(name: "Content-Type", value: "application/json")
            headers.add(name: "Cache-Control", value: "no-store")
            headers.add(name: "X-Content-Type-Options", value: "nosniff")
            headers.add(name: "Content-Length", value: "\(response.body.count)")
            headers.add(name: "Connection", value: "close")

            let status = HTTPResponseStatus(statusCode: response.statusCode, reasonPhrase: response.statusText)
            let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
            var buffer = context.channel.allocator.buffer(capacity: response.body.count)
            if !response.body.isEmpty {
                buffer.writeBytes(response.body)
            }

            let loopBoundContext = NIOLoopBound(context, eventLoop: context.eventLoop)
            let loopBoundHandler = NIOLoopBound(self, eventLoop: context.eventLoop)
            writeDeadlineTask = context.eventLoop.scheduleTask(in: writeTimeout) {
                loopBoundContext.value.close(promise: nil)
            }

            context.write(wrapOutboundOut(.head(head)), promise: nil)
            if buffer.readableBytes > 0 {
                context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
            }
            let closePromise = context.eventLoop.makePromise(of: Void.self)
            closePromise.futureResult.whenComplete { _ in
                let handler = loopBoundHandler.value
                handler.writeDeadlineTask?.cancel()
                handler.writeDeadlineTask = nil
                handler.state = .closing
                loopBoundContext.value.close(promise: nil)
            }
            context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: closePromise)
        }

        private func cleanup(channel: any Channel) {
            guard !cleanedUp else { return }
            cleanedUp = true
            isClosed = true
            state = .closing
            activeContext = nil
            readDeadlineTask?.cancel()
            readDeadlineTask = nil
            writeDeadlineTask?.cancel()
            writeDeadlineTask = nil
            inFlightRouterTask?.cancel()
            inFlightRouterTask = nil
            limiter.release(ip: boundIP)
            activeChannels.unregister(channel)
        }

        private static func validateHeaders(_ rawHeaders: HTTPHeaders) -> HeaderValidationResult {
            var headers: [String: String] = [:]
            var hostCount = 0
            var authCount = 0
            var clusterAuthCount = 0
            var flyClientIPCount = 0
            var parsedContentLength: Int?

            for (rawName, rawValue) in rawHeaders {
                let name = rawName.trimmingCharacters(in: .whitespaces).lowercased()
                let value = rawValue.trimmingCharacters(in: .whitespaces)
                switch name {
                case "transfer-encoding":
                    return .malformed
                case "host":
                    hostCount += 1
                    if hostCount > 1 { return .malformed }
                case "authorization":
                    authCount += 1
                    if authCount > 1 { return .malformed }
                case ClusterAuth.headerName:
                    clusterAuthCount += 1
                    if clusterAuthCount > 1 { return .malformed }
                case "fly-client-ip":
                    flyClientIPCount += 1
                    if flyClientIPCount > 1 || value.isEmpty || value.contains(",") {
                        return .malformed
                    }
                case "content-length":
                    guard !value.isEmpty,
                          value.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                          let val = Int(value),
                          val >= 0 else {
                        return .malformed
                    }
                    if let existing = parsedContentLength, existing != val {
                        return .malformed
                    }
                    parsedContentLength = val
                default:
                    break
                }
                headers[name] = value
            }

            return .valid(headers: headers, contentLength: parsedContentLength)
        }
    }

    private let port: UInt16
    private let bindHost: String?
    private let router: PushGatewayRouter
    private let maxPublicBodyBytes: Int
    private let maxInternalSyncBodyBytes: Int
    private let maxHeaderBytes: Int
    private let readDeadlineSeconds: TimeInterval
    private let idleReadTimeoutSeconds: TimeInterval
    private let writeTimeoutSeconds: TimeInterval
    private let shutdownDrainTimeoutSeconds: TimeInterval
    private let numberOfThreads: Int

    private struct ServerState: @unchecked Sendable {
        var eventLoopGroup: MultiThreadedEventLoopGroup?
        var serverChannel: (any Channel)?
        var actualBoundPort: UInt16 = 0
        var stopStarted = false
    }

    private let state = Mutex(ServerState())
    private let stopCompleted = DispatchSemaphore(value: 0)

    private let connectionLimiter: ConnectionLimiter
    private let activeChannels = ActiveChannelRegistry()
    /// Counts one answer by its status and logs the summary line when one is due.
    private let noteAnswer: @Sendable (Int) -> Void

    public init(
        port: UInt16,
        router: PushGatewayRouter,
        bindHost: String? = nil,
        maxConcurrentConnections: Int = NIOHTTPServer.defaultMaxConcurrentConnections,
        maxConnectionsPerIP: Int = NIOHTTPServer.defaultMaxConnectionsPerIP,
        maxPublicBodyBytes: Int = NIOHTTPServer.defaultMaxPublicBodyBytes,
        maxInternalSyncBodyBytes: Int = NIOHTTPServer.defaultMaxInternalSyncBodyBytes,
        maxHeaderBytes: Int = NIOHTTPServer.defaultMaxHeaderBytes,
        readDeadlineSeconds: TimeInterval = NIOHTTPServer.defaultReadDeadlineSeconds,
        idleReadTimeoutSeconds: TimeInterval = NIOHTTPServer.defaultIdleReadTimeoutSeconds,
        writeTimeoutSeconds: TimeInterval = NIOHTTPServer.defaultWriteTimeoutSeconds,
        shutdownDrainTimeoutSeconds: TimeInterval = NIOHTTPServer.defaultShutdownDrainTimeoutSeconds,
        numberOfThreads: Int = NIOHTTPServer.defaultEventLoopThreads,
        logLine: @escaping @Sendable (String) -> Void = { print($0) }
    ) {
        self.port = port
        let trimmedHost = bindHost?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.bindHost = (trimmedHost?.isEmpty == false) ? trimmedHost : nil
        self.router = router
        self.maxPublicBodyBytes = max(1, maxPublicBodyBytes)
        self.maxInternalSyncBodyBytes = max(self.maxPublicBodyBytes, maxInternalSyncBodyBytes)
        self.maxHeaderBytes = max(256, maxHeaderBytes)
        self.readDeadlineSeconds = max(0.05, readDeadlineSeconds)
        self.idleReadTimeoutSeconds = max(0.05, min(readDeadlineSeconds, idleReadTimeoutSeconds))
        self.writeTimeoutSeconds = max(0.05, writeTimeoutSeconds)
        self.shutdownDrainTimeoutSeconds = max(0.05, shutdownDrainTimeoutSeconds)
        self.numberOfThreads = max(1, numberOfThreads)
        self.connectionLimiter = ConnectionLimiter(
            maxTotal: maxConcurrentConnections,
            maxPerIP: maxConnectionsPerIP
        )
        let rejectionTally = RejectionTally()
        self.noteAnswer = { status in
            if let line = rejectionTally.record(status: status, now: Date()) {
                logLine(line)
            }
        }
    }

    public var boundPort: UInt16 {
        state.withLock { $0.actualBoundPort }
    }

    public func startBlocking() throws {
        let channel = try startListening()
        do {
            try channel.closeFuture.wait()
        } catch {
            if !state.withLock({ $0.stopStarted }) {
                throw error
            }
        }
    }

    /// Binds and listens synchronously (failing fast on port errors); SwiftNIO's
    /// `EventLoopGroup` accepts and serves connections asynchronously in the background.
    public func startInBackground() throws {
        _ = try startListening()
    }

    /// Stops accepting new connections, closes idle pre-request channels immediately,
    /// drains in-flight requests/responses up to `shutdownDrainTimeoutSeconds`, and
    /// shuts down the `EventLoopGroup`. Thread-safe and idempotent.
    public func stop() {
        let shouldRun: Bool = state.withLock { state in
            guard !state.stopStarted else { return false }
            state.stopStarted = true
            return true
        }
        guard shouldRun else {
            stopCompleted.wait()
            stopCompleted.signal()
            return
        }
        defer {
            stopCompleted.signal()
        }

        let (channelToClose, groupToShutdown): ((any Channel)?, MultiThreadedEventLoopGroup?) = state.withLock { state in
            let ch = state.serverChannel
            let grp = state.eventLoopGroup
            state.serverChannel = nil
            state.eventLoopGroup = nil
            return (ch, grp)
        }

        if let channelToClose {
            try? channelToClose.close().wait()
        }

        let openEntries = activeChannels.beginShutdown()
        for entry in openEntries {
            entry.onGracefulShutdown()
        }

        let drained = activeChannels.waitUntilDrained(timeoutSeconds: shutdownDrainTimeoutSeconds)
        if !drained {
            for ch in activeChannels.remainingChannels() {
                ch.close(promise: nil)
            }
            _ = activeChannels.waitUntilDrained(timeoutSeconds: 0.5)
        }

        if let groupToShutdown {
            try? groupToShutdown.syncShutdownGracefully()
        }
    }

    private func startListening() throws -> any Channel {
        activeChannels.resetForStart()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: numberOfThreads)
        do {
            let channel = try bindServerChannel(group: group)
            let resolvedPort = UInt16(clamping: channel.localAddress?.port ?? Int(port))
            let alreadyStopped: Bool = state.withLock { state in
                if state.stopStarted {
                    return true
                }
                state.eventLoopGroup = group
                state.serverChannel = channel
                state.actualBoundPort = resolvedPort
                return false
            }
            if alreadyStopped {
                try? channel.close().wait()
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ECANCELED))
            }
            return channel
        } catch {
            try? group.syncShutdownGracefully()
            throw error
        }
    }

    private func bindServerChannel(group: MultiThreadedEventLoopGroup) throws -> any Channel {
        if let bindHost {
            var cleaned = bindHost
            if cleaned.hasPrefix("["), cleaned.hasSuffix("]") {
                cleaned = String(cleaned.dropFirst().dropLast())
            }
            let address: SocketAddress
            do {
                address = try SocketAddress(ipAddress: cleaned, port: Int(port))
            } catch {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
            }
            switch address {
            case .v6:
                return try makeBootstrap(group: group, ipv6Only: true).bind(to: address).wait()
            case .v4:
                return try makeBootstrap(group: group, ipv6Only: nil).bind(to: address).wait()
            case .unixDomainSocket:
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
            }
        }

        let v6Address = try SocketAddress(ipAddress: "::", port: Int(port))
        do {
            return try makeBootstrap(group: group, ipv6Only: false).bind(to: v6Address).wait()
        } catch let ioError as IOError where Self.isIPv6UnavailableError(ioError.errnoCode) {
            let v4Address = try SocketAddress(ipAddress: "0.0.0.0", port: Int(port))
            return try makeBootstrap(group: group, ipv6Only: nil).bind(to: v4Address).wait()
        }
    }

    private func makeBootstrap(group: MultiThreadedEventLoopGroup, ipv6Only: Bool?) -> ServerBootstrap {
        let routerRef = self.router
        let limiterRef = self.connectionLimiter
        let activeRegistry = self.activeChannels
        let publicBodyCap = self.maxPublicBodyBytes
        let syncBodyCap = self.maxInternalSyncBodyBytes
        let headerCap = self.maxHeaderBytes
        let readDeadline = Self.timeAmount(seconds: self.readDeadlineSeconds)
        let idleReadTimeout = Self.timeAmount(seconds: self.idleReadTimeoutSeconds)
        let writeTimeout = Self.timeAmount(seconds: self.writeTimeoutSeconds)
        let noteAnswer = self.noteAnswer

        var bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(
                ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SocketOptionName(SO_REUSEADDR)),
                value: 1
            )
        if let ipv6Only {
            bootstrap = bootstrap.serverChannelOption(
                ChannelOptions.socket(SocketOptionLevel(IPPROTO_IPV6), SocketOptionName(IPV6_V6ONLY)),
                value: ipv6Only ? 1 : 0
            )
        }
        return bootstrap
            .childChannelOption(
                ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SocketOptionName(SO_REUSEADDR)),
                value: 1
            )
            .childChannelOption(
                ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), SocketOptionName(TCP_NODELAY)),
                value: 1
            )
            .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 16)
            .childChannelOption(ChannelOptions.recvAllocator, value: AdaptiveRecvByteBufferAllocator())
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .childChannelInitializer { channel in
                let peerIP = Self.extractPeerIP(from: channel.remoteAddress)
                let alreadyBoundIP: Bool
                if routerRef.trustFlyClientIP {
                    guard limiterRef.tryAcquireGlobal() else {
                        return channel.close()
                    }
                    alreadyBoundIP = false
                } else {
                    guard limiterRef.tryAcquire(ip: peerIP) else {
                        return channel.close()
                    }
                    alreadyBoundIP = true
                }
                let initialBoundIP: String? = alreadyBoundIP ? peerIP : nil

                let handler = HTTPConnectionHandler(
                    peerIP: peerIP,
                    alreadyBoundIP: alreadyBoundIP,
                    router: routerRef,
                    limiter: limiterRef,
                    activeChannels: activeRegistry,
                    maxPublicBodyBytes: publicBodyCap,
                    maxInternalSyncBodyBytes: syncBodyCap,
                    readDeadline: readDeadline,
                    writeTimeout: writeTimeout,
                    noteAnswer: noteAnswer
                )
                let loopBoundHandler = NIOLoopBound(handler, eventLoop: channel.eventLoop)
                let onGracefulShutdown: @Sendable () -> Void = {
                    loopBoundHandler.eventLoop.execute {
                        loopBoundHandler.value.initiateGracefulShutdown()
                    }
                }
                guard activeRegistry.tryRegister(channel, onGracefulShutdown: onGracefulShutdown) else {
                    limiterRef.release(ip: initialBoundIP)
                    return channel.close()
                }
                do {
                    let sync = channel.pipeline.syncOperations
                    try sync.addHandler(IdleStateHandler(readTimeout: idleReadTimeout, writeTimeout: writeTimeout))
                    try sync.addHandler(HeaderSizeLimitHandler(maxHeaderBytes: headerCap))
                    try sync.addHandler(HTTPResponseEncoder())
                    try sync.addHandler(ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .dropBytes)))
                    try sync.addHandler(handler)
                    return channel.eventLoop.makeSucceededVoidFuture()
                } catch {
                    activeRegistry.unregister(channel)
                    limiterRef.release(ip: initialBoundIP)
                    channel.close(promise: nil)
                    return channel.eventLoop.makeFailedFuture(error)
                }
            }
    }

    private static func isIPv6UnavailableError(_ err: Int32) -> Bool {
        err == EAFNOSUPPORT || err == EPROTONOSUPPORT || err == EADDRNOTAVAIL
    }

    private static func extractPeerIP(from address: SocketAddress?) -> String {
        guard let raw = address?.ipAddress?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return "unknown"
        }
        if raw.hasPrefix("::ffff:") {
            return String(raw.dropFirst("::ffff:".count))
        }
        return raw
    }

    private static func timeAmount(seconds: TimeInterval) -> TimeAmount {
        let clampedMs = max(1, Int64((max(0.001, seconds) * 1_000.0).rounded()))
        return .milliseconds(clampedMs)
    }
}
#endif
