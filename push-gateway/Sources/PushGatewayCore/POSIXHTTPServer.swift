//
// POSIXHTTPServer.swift
// PushGatewayCore
//
// Zero-dependency dual-stack (IPv6 + IPv4) POSIX TCP HTTP/1.1 server for the
// BitChat Push Gateway (used on macOS and in unit tests).
//
// This is free and unencumbered software released into the public domain.
//

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Dispatch
import Foundation
import Synchronization

public final class POSIXHTTPServer: @unchecked Sendable {
    internal static let fallbackWriteQueue = DispatchQueue(
        label: "chat.bitchat.push-gateway.http-write-fallback",
        attributes: .concurrent
    )

    private struct ServerState: Sendable {
        var serverFD: Int32 = -1
        var actualBoundPort: UInt16 = 0
        var isStopped = false
    }

    private let port: UInt16
    private let bindHost: String?
    private let router: PushGatewayRouter
    private let state = Mutex(ServerState())
    private let ioQueue = DispatchQueue(label: "chat.bitchat.push-gateway.http-io", attributes: .concurrent)
    private let writeQueue = DispatchQueue(label: "chat.bitchat.push-gateway.http-write", attributes: .concurrent)
    private let acceptQueue = DispatchQueue(label: "chat.bitchat.push-gateway.http-accept")
    private let connectionLimiter: ConnectionLimiter
    private let readPool: BoundedSocketReadPool
    private let writeDispatcher: BoundedWorkDispatcher
    private let inFlightTracker = InFlightTracker()
    public let maxConnectionsPerIP: Int
    public let maxConcurrentReads: Int
    public let maxConcurrentWrites: Int
    public let shutdownDrainTimeoutSeconds: TimeInterval

    internal static let maxPublicBodyBytes = 64 * 1024
    internal static let maxInternalSyncBodyBytes = 4 * 1024 * 1024
    internal static let maxHeaderBytes = 16 * 1024

    public static let defaultMaxConcurrentConnections = 256
    /// Strictly below both `defaultMaxConcurrentReads` (32) and `defaultMaxConcurrentWrites` (16)
    /// so a single IP cannot exhaust either worker pool.
    public static let defaultMaxConnectionsPerIP = 8
    /// Capped at half of Linux's 64-thread `swift-corelibs-libdispatch` pool so blocking
    /// `poll()` reads can never starve `writeQueue` or Swift Concurrency tasks.
    public static let defaultMaxConcurrentReads = 32
    public static let defaultMaxConcurrentWrites = 16
    public static let defaultReadDeadlineSeconds: TimeInterval = 5.0
    public static let defaultIdleReadTimeoutSeconds: TimeInterval = 2.0
    public static let defaultShutdownDrainTimeoutSeconds: TimeInterval = 5.0
    private static let minTrickleBodyBytesPerSecond: Double = 512.0
    private static let trickleGraceSeconds: TimeInterval = 1.0
    private static let totalReadDeadlineSeconds: TimeInterval = defaultReadDeadlineSeconds
    private static let totalWriteDeadlineSeconds: TimeInterval = 5.0

    /// Computes a safe default per-IP connection ceiling strictly bounded to at most half
    /// of both the read and write worker pools so a single client IP cannot starve either pool.
    public static func safeDefaultMaxConnectionsPerIP(
        maxConcurrentReads: Int,
        maxConcurrentWrites: Int,
        maxConcurrentConnections: Int = POSIXHTTPServer.defaultMaxConcurrentConnections
    ) -> Int {
        let effectiveTotal = max(1, maxConcurrentConnections)
        let effectiveReads = min(max(1, maxConcurrentReads), 48)
        let effectiveWrites = min(max(1, maxConcurrentWrites), 16)
        let workerHalfBound = max(1, min(effectiveReads / 2, effectiveWrites / 2))
        return min(effectiveTotal, min(defaultMaxConnectionsPerIP, workerHalfBound))
    }

    public init(
        port: UInt16,
        router: PushGatewayRouter,
        bindHost: String? = nil,
        maxConcurrentConnections: Int = POSIXHTTPServer.defaultMaxConcurrentConnections,
        maxConnectionsPerIP: Int? = nil,
        maxConcurrentReads: Int = POSIXHTTPServer.defaultMaxConcurrentReads,
        maxConcurrentWrites: Int = POSIXHTTPServer.defaultMaxConcurrentWrites,
        readDeadlineSeconds: TimeInterval = POSIXHTTPServer.defaultReadDeadlineSeconds,
        idleReadTimeoutSeconds: TimeInterval = POSIXHTTPServer.defaultIdleReadTimeoutSeconds,
        shutdownDrainTimeoutSeconds: TimeInterval = POSIXHTTPServer.defaultShutdownDrainTimeoutSeconds
    ) {
        let effectiveTotal = max(1, maxConcurrentConnections)
        let effectiveReads = min(max(1, maxConcurrentReads), 48)
        let effectiveWrites = min(max(1, maxConcurrentWrites), 16)
        let effectivePerIP: Int
        if let maxConnectionsPerIP {
            effectivePerIP = min(effectiveTotal, max(1, maxConnectionsPerIP))
        } else {
            effectivePerIP = Self.safeDefaultMaxConnectionsPerIP(
                maxConcurrentReads: effectiveReads,
                maxConcurrentWrites: effectiveWrites,
                maxConcurrentConnections: effectiveTotal
            )
        }
        self.port = port
        self.bindHost = bindHost?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? bindHost?.trimmingCharacters(in: .whitespacesAndNewlines)
            : nil
        self.router = router
        self.maxConnectionsPerIP = effectivePerIP
        self.maxConcurrentReads = effectiveReads
        self.maxConcurrentWrites = effectiveWrites
        self.shutdownDrainTimeoutSeconds = max(0, shutdownDrainTimeoutSeconds)
        self.connectionLimiter = ConnectionLimiter(
            maxTotal: effectiveTotal,
            maxPerIP: effectivePerIP
        )
        let maxPreHeaderWaiters = max(1, min(effectiveReads / 2, effectivePerIP))
        self.readPool = BoundedSocketReadPool(
            queue: ioQueue,
            maxConcurrency: effectiveReads,
            maxPreHeaderWaiters: maxPreHeaderWaiters,
            readDeadlineSeconds: readDeadlineSeconds,
            idleReadTimeoutSeconds: idleReadTimeoutSeconds
        )
        self.writeDispatcher = BoundedWorkDispatcher(
            queue: writeQueue,
            maxConcurrency: effectiveWrites
        )
    }

    internal var maxPreHeaderWaiters: Int {
        readPool.maxPreHeaderWaiters
    }

    internal var activeInFlightCount: Int {
        inFlightTracker.activeCount
    }

    internal var activeConnectionCount: Int {
        connectionLimiter.activeTotalCount
    }

    public var boundPort: UInt16 {
        state.withLock { $0.actualBoundPort }
    }

    public func startBlocking() throws {
        let fd = try startListening()
        acceptLoop(listenFD: fd)
    }

    /// Binds and listens synchronously (failing fast on port errors), then accepts
    /// connections asynchronously on a dedicated background queue.
    public func startInBackground() throws {
        let fd = try startListening()
        acceptQueue.async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
    }

    public func stop() {
        let fdToClose: Int32 = state.withLock { state in
            state.isStopped = true
            let fd = state.serverFD
            state.serverFD = -1
            return fd
        }
        if fdToClose >= 0 {
            _ = shutdown(fdToClose, Int32(SHUT_RDWR))
            close(fdToClose)
        }
        readPool.drainAndCancelAll(limiter: connectionLimiter)
        _ = inFlightTracker.wait(timeoutSeconds: shutdownDrainTimeoutSeconds)
    }

    private func startListening() throws -> Int32 {
        readPool.resetForStart()
        let fd = try createListeningSocket(port: port, bindHost: bindHost)
        let resolvedPort = Self.queryBoundPort(fd: fd) ?? port
        state.withLock { state in
            state.isStopped = false
            state.serverFD = fd
            state.actualBoundPort = resolvedPort
        }
        return fd
    }

    @discardableResult
    internal func acceptClientSocket(fd clientFD: Int32, peerIP: String, trustProxy: Bool? = nil) -> Bool {
        let useProxyMode = trustProxy ?? router.trustFlyClientIP
        let alreadyBoundIP: Bool
        if useProxyMode {
            // Behind Fly.io's edge proxy all public sockets share `fly-proxy`'s peer IP:
            // enforce the global socket ceiling now and bind per-client-IP concurrency
            // once the HTTP header block (`Fly-Client-IP`) has been read.
            guard connectionLimiter.tryAcquireGlobal() else {
                close(clientFD)
                return false
            }
            alreadyBoundIP = false
        } else {
            guard connectionLimiter.tryAcquire(ip: peerIP) else {
                // Shed excess global or per-IP connections immediately (Slowloris mitigation).
                close(clientFD)
                return false
            }
            alreadyBoundIP = true
        }

        Self.configureNoSigPipe(fd: clientFD)
        let flags = fcntl(clientFD, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(clientFD, F_SETFL, flags | O_NONBLOCK)
        }

        let context = ReadPoolContext(
            router: router,
            limiter: connectionLimiter,
            writeDispatcher: writeDispatcher,
            inFlight: inFlightTracker,
            isStopping: { [weak self] in
                guard let self else { return true }
                return self.state.withLock { $0.isStopped }
            }
        )
        return readPool.enqueue(
            QueuedReadConnection(
                fd: clientFD,
                peerIP: peerIP,
                alreadyBoundIP: alreadyBoundIP,
                acceptedAt: Date()
            ),
            context: context
        )
    }

    private func acceptLoop(listenFD: Int32) {
        let trustProxy = router.trustFlyClientIP
        while true {
            var clientAddr = sockaddr_storage()
            var clientLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(listenFD, $0, &clientLen)
                }
            }
            if clientFD < 0 {
                // Capture errno BEFORE locking so mutex/syscall side effects cannot clobber it.
                let err = errno
                if state.withLock({ $0.isStopped }) {
                    return
                }
                if err == EBADF || err == EINVAL {
                    return
                }
                if err == EMFILE || err == ENFILE {
                    // Brief sleep backoff prevents 100% CPU busy-spin on FD exhaustion.
                    usleep(50_000)
                }
                continue
            }
            let peerIP = Self.extractPeerIP(from: &clientAddr) ?? "unknown"
            acceptClientSocket(fd: clientFD, peerIP: peerIP, trustProxy: trustProxy)
        }
    }

    private static func queryBoundPort(fd: Int32) -> UInt16? {
        var addr = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let res = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard res == 0 else { return nil }
        if Int32(addr.ss_family) == AF_INET6 {
            let sin6 = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
            }
            return UInt16(bigEndian: sin6.sin6_port)
        } else if Int32(addr.ss_family) == AF_INET {
            let sin4 = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            }
            return UInt16(bigEndian: sin4.sin_port)
        }
        return nil
    }

    private static func extractPeerIP(from storage: inout sockaddr_storage) -> String? {
        let family = Int32(storage.ss_family)
        if family == AF_INET {
            var sin4 = withUnsafePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &sin4.sin_addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
                return nil
            }
            let utf8Bytes = buffer.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:))
            return String(bytes: utf8Bytes, encoding: .utf8)?.lowercased()
        } else if family == AF_INET6 {
            var sin6 = withUnsafePointer(to: &storage) {
                $0.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
            }
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &sin6.sin6_addr, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else {
                return nil
            }
            let utf8Bytes = buffer.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:))
            guard let ip = String(bytes: utf8Bytes, encoding: .utf8)?.lowercased() else {
                return nil
            }
            if ip.hasPrefix("::ffff:") {
                return String(ip.dropFirst("::ffff:".count))
            }
            return ip
        }
        return nil
    }

    private static func isIPv6UnavailableError(_ err: Int32) -> Bool {
        err == EAFNOSUPPORT || err == EPROTONOSUPPORT || err == EADDRNOTAVAIL
    }

    /// Creates a listening socket. When `bindHost` is `nil`, binds dual-stack IPv6 (`::` with
    /// `IPV6_V6ONLY = 0`) and falls back to IPv4 (`0.0.0.0`) ONLY when IPv6 is unavailable on
    /// the host — never silently hiding `EADDRINUSE` / `EACCES` errors that would break 6PN.
    private func createListeningSocket(port: UInt16, bindHost: String?) throws -> Int32 {
        #if os(Linux)
        let streamType = Int32(SOCK_STREAM.rawValue)
        #else
        let streamType = SOCK_STREAM
        #endif

        if let bindHost {
            var cleaned = bindHost
            if cleaned.hasPrefix("["), cleaned.hasSuffix("]") {
                cleaned = String(cleaned.dropFirst().dropLast())
            }
            var addr6Literal = in6_addr()
            if inet_pton(AF_INET6, cleaned, &addr6Literal) == 1 {
                let v6FD = socket(AF_INET6, streamType, 0)
                guard v6FD >= 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                var reuse: Int32 = 1
                setsockopt(v6FD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
                var v6Only: Int32 = 1
                setsockopt(v6FD, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &v6Only, socklen_t(MemoryLayout<Int32>.size))

                var addr6 = sockaddr_in6()
                #if !os(Linux)
                addr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
                #endif
                addr6.sin6_family = sa_family_t(AF_INET6)
                addr6.sin6_port = port.bigEndian
                addr6.sin6_addr = addr6Literal

                let bindResult = withUnsafePointer(to: &addr6) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        bind(v6FD, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                    }
                }
                guard bindResult == 0, listen(v6FD, 128) == 0 else {
                    let err = errno
                    close(v6FD)
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
                }
                return v6FD
            }

            var addr4Literal = in_addr()
            if inet_pton(AF_INET, cleaned, &addr4Literal) == 1 {
                let v4FD = socket(AF_INET, streamType, 0)
                guard v4FD >= 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                var reuse: Int32 = 1
                setsockopt(v4FD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

                var addr4 = sockaddr_in()
                #if !os(Linux)
                addr4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                #endif
                addr4.sin_family = sa_family_t(AF_INET)
                addr4.sin_port = port.bigEndian
                addr4.sin_addr = addr4Literal

                let bindResult = withUnsafePointer(to: &addr4) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        bind(v4FD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                guard bindResult == 0, listen(v4FD, 128) == 0 else {
                    let err = errno
                    close(v4FD)
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
                }
                return v4FD
            }

            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
        }

        let v6FD = socket(AF_INET6, streamType, 0)
        if v6FD >= 0 {
            var reuse: Int32 = 1
            setsockopt(v6FD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
            var v6Only: Int32 = 0
            setsockopt(v6FD, Int32(IPPROTO_IPV6), IPV6_V6ONLY, &v6Only, socklen_t(MemoryLayout<Int32>.size))

            var addr6 = sockaddr_in6()
            #if !os(Linux)
            addr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            #endif
            addr6.sin6_family = sa_family_t(AF_INET6)
            addr6.sin6_port = port.bigEndian
            addr6.sin6_addr = in6addr_any

            let bindResult = withUnsafePointer(to: &addr6) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(v6FD, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            if bindResult == 0 && listen(v6FD, 128) == 0 {
                return v6FD
            }
            let v6Err = errno
            close(v6FD)
            guard Self.isIPv6UnavailableError(v6Err) else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(v6Err))
            }
        } else {
            let v6SockErr = errno
            guard Self.isIPv6UnavailableError(v6SockErr) else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(v6SockErr))
            }
        }

        // IPv4 fallback (only when IPv6 is genuinely unsupported on this host).
        let v4FD = socket(AF_INET, streamType, 0)
        guard v4FD >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var opt: Int32 = 1
        setsockopt(v4FD, SOL_SOCKET, SO_REUSEADDR, &opt, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        #if !os(Linux)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(0))

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(v4FD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            close(v4FD)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        guard listen(v4FD, 128) == 0 else {
            let err = errno
            close(v4FD)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        return v4FD
    }

    /// Runs all blocking POSIX socket reads on the bounded read pool (never on Swift's
    /// cooperative thread pool), enforces total + idle/trickle read deadlines against Slowloris
    /// trickling, and dispatches response writes onto a dedicated `writeQueue` so slow
    /// readers cannot starve response completion.
    private static func configureNoSigPipe(fd: Int32) {
        #if canImport(Darwin)
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        #else
        _ = fd
        #endif
    }

    internal static func processConnectionOnIOQueue(
        fd: Int32,
        peerIP: String,
        router: PushGatewayRouter,
        ioQueue: DispatchQueue,
        writeQueue: DispatchQueue? = nil,
        writeDispatcher: (@Sendable (@escaping @Sendable () -> Void) -> Void)? = nil,
        limiter: ConnectionLimiter,
        alreadyBoundIP: Bool = true,
        readDeadlineSeconds: TimeInterval = POSIXHTTPServer.totalReadDeadlineSeconds,
        idleReadTimeoutSeconds: TimeInterval = POSIXHTTPServer.defaultIdleReadTimeoutSeconds,
        headerDeadlineSeconds: TimeInterval? = nil,
        initialHeaderBuffer: Data = Data(),
        canBlockForHeader: Bool = true,
        isStopping: (@Sendable () -> Bool)? = nil,
        onPreHeaderFinished: (@Sendable () -> Void)? = nil,
        onIncompleteHeader: (@Sendable (Data) -> Void)? = nil,
        onComplete: (@Sendable () -> Void)? = nil
    ) {
        _ = ioQueue
        Self.configureNoSigPipe(fd: fd)
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0, (flags & O_NONBLOCK) == 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        let enqueueWrite: @Sendable (@escaping @Sendable () -> Void) -> Void
        if let writeDispatcher {
            enqueueWrite = writeDispatcher
        } else {
            let targetWriteQueue = writeQueue ?? fallbackWriteQueue
            enqueueWrite = { work in targetWriteQueue.async(execute: work) }
        }

        let readResult = readHTTPRequest(
            fd: fd,
            peerIP: peerIP,
            router: router,
            limiter: limiter,
            alreadyBoundIP: alreadyBoundIP,
            deadlineSeconds: readDeadlineSeconds,
            idleTimeoutSeconds: min(readDeadlineSeconds, max(0.05, idleReadTimeoutSeconds)),
            headerDeadlineSeconds: headerDeadlineSeconds,
            initialHeaderBuffer: initialHeaderBuffer,
            canBlockForHeader: canBlockForHeader,
            isStopping: isStopping,
            onPreHeaderFinished: onPreHeaderFinished
        )
        switch readResult {
        case .incompleteHeader(let partialHeader):
            if let onIncompleteHeader {
                onIncompleteHeader(partialHeader)
            } else {
                close(fd)
                limiter.release(ip: alreadyBoundIP ? peerIP : nil)
            }
            onComplete?()
        case .perIPLimitExceeded:
            let response = HTTPResponse(statusCode: 429, json: ["error": "Too many concurrent connections."])
            enqueueWrite {
                Self.writeResponseAndClose(fd: fd, response: response)
                limiter.release(ip: nil)
                onComplete?()
            }
        case .payloadTooLarge(let boundIP):
            let response = HTTPResponse(statusCode: 413, json: ["error": "Payload too large"])
            enqueueWrite {
                Self.writeResponseAndClose(fd: fd, response: response)
                limiter.release(ip: boundIP)
                onComplete?()
            }
        case .malformed(let boundIP):
            let response = HTTPResponse(statusCode: 400, json: ["error": "Malformed HTTP request"])
            enqueueWrite {
                Self.writeResponseAndClose(fd: fd, response: response)
                limiter.release(ip: boundIP)
                onComplete?()
            }
        case .unsupportedHTTPVersion(let boundIP):
            let response = HTTPResponse(statusCode: 505, json: ["error": "HTTP version not supported"])
            enqueueWrite {
                Self.writeResponseAndClose(fd: fd, response: response)
                limiter.release(ip: boundIP)
                onComplete?()
            }
        case .timedOut(let boundIP):
            close(fd)
            limiter.release(ip: boundIP)
            onComplete?()
        case .request(let req, let boundIP):
            Task {
                let response = await router.handle(req)
                enqueueWrite {
                    Self.writeResponseAndClose(fd: fd, response: response)
                    limiter.release(ip: boundIP)
                    onComplete?()
                }
            }
        }
    }

    private enum SocketReadResult {
        case request(HTTPRequest, boundIP: String?)
        case payloadTooLarge(boundIP: String?)
        case malformed(boundIP: String?)
        case unsupportedHTTPVersion(boundIP: String?)
        case timedOut(boundIP: String?)
        case perIPLimitExceeded
        case incompleteHeader(Data)
    }

    private static let headerTerminator = Data("\r\n\r\n".utf8)

    private static func readHTTPRequest(
        fd: Int32,
        peerIP: String,
        router: PushGatewayRouter,
        limiter: ConnectionLimiter,
        alreadyBoundIP: Bool,
        deadlineSeconds: TimeInterval,
        idleTimeoutSeconds: TimeInterval,
        headerDeadlineSeconds: TimeInterval? = nil,
        initialHeaderBuffer: Data = Data(),
        canBlockForHeader: Bool = true,
        isStopping: (@Sendable () -> Bool)? = nil,
        onPreHeaderFinished: (@Sendable () -> Void)? = nil
    ) -> SocketReadResult {
        defer { onPreHeaderFinished?() }
        let startTime = Date()
        let totalDeadline = startTime.addingTimeInterval(deadlineSeconds)
        let effectiveHeaderTimeout = min(deadlineSeconds, max(0.05, headerDeadlineSeconds ?? idleTimeoutSeconds))
        let headerDeadline = startTime.addingTimeInterval(effectiveHeaderTimeout)
        let maxPollSliceMs: Double = isStopping != nil ? 100.0 : 5000.0
        var lastProgressAt = startTime
        var headerBuffer = initialHeaderBuffer
        var chunk = [UInt8](repeating: 0, count: 16_384)
        var parsedHeader: PushGatewayRouter.ParsedHeaderBlock?
        var bodyBuffer = Data()
        var expectedContentLength = 0
        var bodyStartedAt: Date?
        var boundIP: String? = alreadyBoundIP ? peerIP : nil

        // Phase 1: Read and parse the HTTP header block (capped at `maxHeaderBytes` and `headerDeadline`).
        while parsedHeader == nil {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n > 0 {
                lastProgressAt = Date()
                headerBuffer.append(contentsOf: chunk[0..<n])

                if let headerRange = headerBuffer.range(of: headerTerminator) {
                    guard headerRange.upperBound <= maxHeaderBytes else {
                        return .payloadTooLarge(boundIP: boundIP)
                    }
                    guard let headerText = String(data: headerBuffer[..<headerRange.lowerBound], encoding: .utf8) else {
                        return .malformed(boundIP: boundIP)
                    }
                    let parsed: PushGatewayRouter.ParsedHeaderBlock
                    switch PushGatewayRouter.parseHeaderBlockResult(headerText) {
                    case .success(let header):
                        parsed = header
                    case .failure(.malformed):
                        return .malformed(boundIP: boundIP)
                    case .failure(.unsupportedHTTPVersion):
                        return .unsupportedHTTPVersion(boundIP: boundIP)
                    }
                    if !alreadyBoundIP {
                        let resolvedIP = router.resolvedClientIP(headers: parsed.headers, remoteAddress: peerIP)
                        guard limiter.tryBindIP(resolvedIP) else {
                            return .perIPLimitExceeded
                        }
                        boundIP = resolvedIP
                    }
                    let bodyLimit = Self.bodyLimit(path: parsed.path, headers: parsed.headers, router: router)
                    expectedContentLength = parsed.contentLength ?? 0
                    if expectedContentLength > bodyLimit {
                        return .payloadTooLarge(boundIP: boundIP)
                    }
                    parsedHeader = parsed
                    bodyStartedAt = lastProgressAt

                    // Transfer any already-buffered body bytes directly into `bodyBuffer`
                    // and drop `headerBuffer` immediately (eliminating extra multi-MiB copies).
                    if expectedContentLength > 0 {
                        let initialReserve = min(expectedContentLength, 64 * 1024)
                        bodyBuffer.reserveCapacity(initialReserve)
                        let available = headerBuffer.endIndex - headerRange.upperBound
                        if available > 0 {
                            let toCopy = min(available, expectedContentLength)
                            bodyBuffer.append(headerBuffer[headerRange.upperBound..<(headerRange.upperBound + toCopy)])
                        }
                    }
                    headerBuffer = Data()
                    break
                } else if headerBuffer.count > maxHeaderBytes {
                    return .payloadTooLarge(boundIP: boundIP)
                }
                if lastProgressAt >= headerDeadline || lastProgressAt >= totalDeadline {
                    return .timedOut(boundIP: boundIP)
                }
                continue
            } else if n == 0 {
                return .malformed(boundIP: boundIP)
            } else {
                let err = errno
                if err == EINTR { continue }
                guard err == EAGAIN || err == EWOULDBLOCK else {
                    return .malformed(boundIP: boundIP)
                }
            }

            let now = Date()
            let remainingTotal = totalDeadline.timeIntervalSince(now)
            let remainingHeader = headerDeadline.timeIntervalSince(now)
            let waitSec = min(remainingTotal, remainingHeader)
            if waitSec <= 0 {
                return .timedOut(boundIP: boundIP)
            }
            if isStopping?() == true {
                return .timedOut(boundIP: boundIP)
            }
            if !canBlockForHeader {
                return .incompleteHeader(headerBuffer)
            }

            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let timeoutMs = max(1, Int32(min(waitSec * 1000.0, maxPollSliceMs)))
            let ready = poll(&pfd, 1, timeoutMs)
            if ready < 0 {
                let err = errno
                if err == EINTR { continue }
                return .malformed(boundIP: boundIP)
            }
            if ready == 0 {
                if isStopping?() == true {
                    return .timedOut(boundIP: boundIP)
                }
                if Date() >= headerDeadline || Date() >= totalDeadline {
                    return .timedOut(boundIP: boundIP)
                }
                continue
            }
        }

        // Release blocking pre-header waiter slot as soon as Phase 1 finishes.
        onPreHeaderFinished?()

        guard let header = parsedHeader else {
            return .malformed(boundIP: boundIP)
        }

        // Phase 2: Stream remaining body bytes directly into `bodyBuffer` with idle + trickle timeouts.
        let effectiveGrace = min(trickleGraceSeconds, max(0.1, idleTimeoutSeconds * 0.5))
        while bodyBuffer.count < expectedContentLength {
            let now = Date()
            let remainingTotal = totalDeadline.timeIntervalSince(now)
            let remainingIdle = lastProgressAt.addingTimeInterval(idleTimeoutSeconds).timeIntervalSince(now)
            let waitSec = min(remainingTotal, remainingIdle)
            if waitSec <= 0 {
                return .timedOut(boundIP: boundIP)
            }
            if let started = bodyStartedAt {
                let bodyElapsed = now.timeIntervalSince(started)
                if bodyElapsed >= effectiveGrace {
                    let bytesPerSec = Double(bodyBuffer.count) / bodyElapsed
                    if bytesPerSec < minTrickleBodyBytesPerSecond {
                        return .timedOut(boundIP: boundIP)
                    }
                }
            }

            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let timeoutMs = max(1, Int32(min(waitSec * 1000.0, maxPollSliceMs)))
            let ready = poll(&pfd, 1, timeoutMs)
            if ready < 0 {
                let err = errno
                if err == EINTR { continue }
                break
            }
            if ready == 0 {
                if isStopping?() == true {
                    return .timedOut(boundIP: boundIP)
                }
                let afterPoll = Date()
                if afterPoll >= totalDeadline || afterPoll >= lastProgressAt.addingTimeInterval(idleTimeoutSeconds) {
                    return .timedOut(boundIP: boundIP)
                }
                continue
            }

            let toRead = min(chunk.count, expectedContentLength - bodyBuffer.count)
            let n = recv(fd, &chunk, toRead, 0)
            if n < 0 {
                let err = errno
                if err == EINTR || err == EAGAIN || err == EWOULDBLOCK { continue }
                break
            }
            if n == 0 { break }
            lastProgressAt = Date()
            bodyBuffer.append(contentsOf: chunk[0..<n])
        }

        guard bodyBuffer.count == expectedContentLength else {
            return .malformed(boundIP: boundIP)
        }

        let req = HTTPRequest(
            method: header.method,
            path: header.path,
            headers: header.headers,
            body: bodyBuffer,
            remoteAddress: peerIP,
            query: header.query
        )
        return .request(req, boundIP: boundIP)
    }

    internal static func formatWireResponse(_ response: HTTPResponse) -> Data {
        let header = "HTTP/1.1 \(response.statusCode) \(response.statusText)\r\n"
            + "Content-Type: application/json\r\n"
            + "Cache-Control: no-store\r\n"
            + "X-Content-Type-Options: nosniff\r\n"
            + "Content-Length: \(response.body.count)\r\n"
            + "Connection: close\r\n\r\n"
        var wire = Data(header.utf8)
        wire.append(response.body)
        return wire
    }

    internal static func writeResponseAndClose(fd: Int32, response: HTTPResponse) {
        defer { close(fd) }
        let wire = formatWireResponse(response)
        sendAll(fd: fd, data: wire, deadlineSeconds: totalWriteDeadlineSeconds)
    }

    private static func sendAll(fd: Int32, data: Data, deadlineSeconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(deadlineSeconds)
        #if os(Linux)
        let sendFlags = Int32(MSG_NOSIGNAL)
        #else
        let sendFlags: Int32 = 0
        #endif
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var totalSent = 0
            while totalSent < data.count {
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 { break }
                let written = send(fd, base.advanced(by: totalSent), data.count - totalSent, sendFlags)
                if written < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    if err == EAGAIN || err == EWOULDBLOCK {
                        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                        let timeoutMs = max(1, Int32(min(remaining * 1000.0, 5000.0)))
                        let ready = poll(&pfd, 1, timeoutMs)
                        if ready < 0 {
                            if errno == EINTR { continue }
                            break
                        }
                        if ready == 0 { break }
                        continue
                    }
                    break
                }
                if written == 0 { break }
                totalSent += written
            }
        }
    }

    private static func bodyLimit(path: String, headers: [String: String], router: PushGatewayRouter) -> Int {
        if router.isAuthorizedInternalSyncHeader(path: path, headers: headers) {
            return maxInternalSyncBodyBytes
        }
        return maxPublicBodyBytes
    }

    internal static func bodyLimit(forHeaderText headerText: String, router: PushGatewayRouter) -> Int {
        guard let parsed = PushGatewayRouter.parseHeaderBlock(headerText) else {
            return maxPublicBodyBytes
        }
        return bodyLimit(path: parsed.path, headers: parsed.headers, router: router)
    }
}
