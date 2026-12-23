//
// POSIXHTTPServer+Concurrency.swift
// PushGatewayCore
//
// Connection limiter, bounded work dispatcher, in-flight tracker, and
// poll/kqueue-backed bounded socket read pool for POSIXHTTPServer.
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

extension POSIXHTTPServer {
    internal final class ConnectionLimiter: @unchecked Sendable {
        private let lock = NSLock()
        private let maxTotal: Int
        private let maxPerIP: Int
        private var totalActive = 0
        private var activeByIP: [String: Int] = [:]

        init(maxTotal: Int, maxPerIP: Int) {
            self.maxTotal = max(1, maxTotal)
            self.maxPerIP = max(1, maxPerIP)
        }

        func tryAcquire(ip: String) -> Bool {
            lock.withLock {
                guard totalActive < maxTotal else { return false }
                let ipCount = activeByIP[ip, default: 0]
                guard ipCount < maxPerIP else { return false }
                totalActive += 1
                activeByIP[ip] = ipCount + 1
                return true
            }
        }

        /// Admits a socket against the global connection cap when running behind a trusted
        /// reverse proxy (where all external sockets share `fly-proxy`'s peer IP until the
        /// `Fly-Client-IP` header is read).
        func tryAcquireGlobal() -> Bool {
            lock.withLock {
                guard totalActive < maxTotal else { return false }
                totalActive += 1
                return true
            }
        }

        /// Enforces the per-client-IP cap once `Fly-Client-IP` (or direct peer IP) is resolved.
        func tryBindIP(_ ip: String) -> Bool {
            lock.withLock {
                let ipCount = activeByIP[ip, default: 0]
                guard ipCount < maxPerIP else { return false }
                activeByIP[ip] = ipCount + 1
                return true
            }
        }

        func release(ip: String?) {
            lock.withLock {
                if totalActive > 0 {
                    totalActive -= 1
                }
                if let ip, let count = activeByIP[ip] {
                    if count <= 1 {
                        activeByIP.removeValue(forKey: ip)
                    } else {
                        activeByIP[ip] = count - 1
                    }
                }
            }
        }

        var activeTotalCount: Int {
            lock.withLock { totalActive }
        }

        func activeCount(forIP ip: String) -> Int {
            lock.withLock { activeByIP[ip, default: 0] }
        }
    }

    /// Bounded concurrent work dispatcher preventing blocking POSIX `poll()` / `send()`
    /// operations from exhausting Linux's 64-thread `swift-corelibs-libdispatch` worker pool.
    internal final class BoundedWorkDispatcher: @unchecked Sendable {
        private let lock = NSLock()
        private let queue: DispatchQueue
        public let maxConcurrency: Int
        private var activeWorkers = 0
        private var pending: [@Sendable () -> Void] = []

        init(queue: DispatchQueue, maxConcurrency: Int) {
            self.queue = queue
            self.maxConcurrency = max(1, maxConcurrency)
        }

        func submit(_ work: @escaping @Sendable () -> Void) {
            let shouldSpawn: Bool = lock.withLock {
                pending.append(work)
                guard activeWorkers < maxConcurrency else { return false }
                activeWorkers += 1
                return true
            }
            if shouldSpawn {
                spawnWorker()
            }
        }

        private func spawnWorker() {
            queue.async { [self] in
                while true {
                    let nextWork: (@Sendable () -> Void)? = self.lock.withLock {
                        if self.pending.isEmpty {
                            self.activeWorkers -= 1
                            return nil
                        }
                        return self.pending.removeFirst()
                    }
                    guard let nextWork else { return }
                    nextWork()
                }
            }
        }

        var activeWorkerCount: Int {
            lock.withLock { activeWorkers }
        }
    }

    internal final class OneShotCompletion: @unchecked Sendable {
        private let lock = NSLock()
        private var completed = false
        private let action: @Sendable () -> Void

        init(_ action: @escaping @Sendable () -> Void) {
            self.action = action
        }

        func complete() {
            let shouldRun: Bool = lock.withLock {
                guard !completed else { return false }
                completed = true
                return true
            }
            if shouldRun {
                action()
            }
        }

        deinit {
            complete()
        }
    }

    internal final class InFlightTracker: @unchecked Sendable {
        private let group = DispatchGroup()
        private let lock = NSLock()
        private var count = 0

        func enter() -> OneShotCompletion {
            lock.withLock {
                count += 1
            }
            group.enter()
            return OneShotCompletion { [self] in
                self.lock.withLock {
                    if self.count > 0 {
                        self.count -= 1
                    }
                }
                self.group.leave()
            }
        }

        @discardableResult
        func wait(timeoutSeconds: TimeInterval) -> Bool {
            let clamped = max(0, timeoutSeconds)
            return group.wait(timeout: .now() + clamped) == .success
        }

        var activeCount: Int {
            lock.withLock { count }
        }
    }

    internal struct QueuedReadConnection: Sendable {
        let fd: Int32
        let peerIP: String
        let alreadyBoundIP: Bool
        let acceptedAt: Date
        let headerBuffer: Data

        init(
            fd: Int32,
            peerIP: String,
            alreadyBoundIP: Bool,
            acceptedAt: Date,
            headerBuffer: Data = Data()
        ) {
            self.fd = fd
            self.peerIP = peerIP
            self.alreadyBoundIP = alreadyBoundIP
            self.acceptedAt = acceptedAt
            self.headerBuffer = headerBuffer
        }
    }

    internal struct ReadPoolContext: @unchecked Sendable {
        let router: PushGatewayRouter
        let limiter: ConnectionLimiter
        let writeDispatcher: BoundedWorkDispatcher
        let inFlight: InFlightTracker
        let isStopping: @Sendable () -> Bool
    }

    /// Bounded reader pool that caps concurrent blocking `poll()` threads safely below
    /// Linux's 64-thread GCD limit, caps blocking pre-header waiters so slow or unbound
    /// proxy sockets cannot starve fast-lane ready readers, and prioritizes queued sockets
    /// with `POLLIN` bytes ready.
    internal final class BoundedSocketReadPool: @unchecked Sendable {
        private enum PopDecision {
            case work(conn: QueuedReadConnection, canBlockForHeader: Bool, inFlightToken: OneShotCompletion)
            case scheduleRecheck
            case exit
        }

        private let lock = NSLock()
        private let queue: DispatchQueue
        let maxConcurrency: Int
        let maxPreHeaderWaiters: Int
        let readDeadlineSeconds: TimeInterval
        let idleReadTimeoutSeconds: TimeInterval
        private var activeWorkers = 0
        private var activePreHeaderWaiters = 0
        private var pending: [QueuedReadConnection] = []
        private var pollScratch: [pollfd] = []
        private var isDrainingForStop = false
        private var pendingCheckScheduled = false
        private var generation: UInt64 = 0

        init(
            queue: DispatchQueue,
            maxConcurrency: Int,
            maxPreHeaderWaiters: Int,
            readDeadlineSeconds: TimeInterval,
            idleReadTimeoutSeconds: TimeInterval
        ) {
            self.queue = queue
            self.maxConcurrency = max(1, maxConcurrency)
            self.maxPreHeaderWaiters = min(self.maxConcurrency, max(1, maxPreHeaderWaiters))
            self.readDeadlineSeconds = max(0.05, readDeadlineSeconds)
            self.idleReadTimeoutSeconds = max(0.05, idleReadTimeoutSeconds)
        }

        func resetForStart() {
            lock.withLock {
                isDrainingForStop = false
                pendingCheckScheduled = false
                generation &+= 1
            }
        }

        func drainAndCancelAll(limiter: ConnectionLimiter) {
            let dropped: [QueuedReadConnection] = lock.withLock {
                isDrainingForStop = true
                pendingCheckScheduled = false
                generation &+= 1
                let all = pending
                pending.removeAll()
                return all
            }
            for item in dropped {
                close(item.fd)
                limiter.release(ip: item.alreadyBoundIP ? item.peerIP : nil)
            }
        }

        @discardableResult
        func enqueue(_ conn: QueuedReadConnection, context: ReadPoolContext) -> Bool {
            let action: (rejected: Bool, spawn: Bool) = lock.withLock {
                if isDrainingForStop {
                    return (true, false)
                }
                pending.append(conn)
                guard activeWorkers < maxConcurrency else {
                    return (false, false)
                }
                activeWorkers += 1
                return (false, true)
            }
            if action.rejected {
                close(conn.fd)
                context.limiter.release(ip: conn.alreadyBoundIP ? conn.peerIP : nil)
                return false
            }
            if action.spawn {
                spawnWorker(context: context)
            }
            return true
        }

        private func releasePreHeaderWaiter(context: ReadPoolContext) {
            let shouldSpawn: Bool = lock.withLock {
                if activePreHeaderWaiters > 0 {
                    activePreHeaderWaiters -= 1
                }
                guard !isDrainingForStop, !pending.isEmpty, activeWorkers < maxConcurrency else {
                    return false
                }
                activeWorkers += 1
                return true
            }
            if shouldSpawn {
                spawnWorker(context: context)
            }
        }

        private func requeueIncompleteHeader(_ conn: QueuedReadConnection, context: ReadPoolContext) {
            let action: (rejected: Bool, shouldSchedule: Bool) = lock.withLock {
                if isDrainingForStop {
                    return (true, false)
                }
                pending.append(conn)
                let schedule = !pendingCheckScheduled
                if schedule {
                    pendingCheckScheduled = true
                }
                return (false, schedule)
            }
            if action.rejected {
                close(conn.fd)
                context.limiter.release(ip: conn.alreadyBoundIP ? conn.peerIP : nil)
                return
            }
            if action.shouldSchedule {
                schedulePendingRecheck(context: context)
            }
        }

        private func pollPendingLocked() -> Int32 {
            pollScratch.removeAll(keepingCapacity: true)
            pollScratch.reserveCapacity(pending.count)
            for conn in pending {
                pollScratch.append(pollfd(fd: conn.fd, events: Int16(POLLIN), revents: 0))
            }
            return pollScratch.withUnsafeMutableBufferPointer { buf -> Int32 in
                guard let base = buf.baseAddress else { return 0 }
                return poll(base, nfds_t(buf.count), 0)
            }
        }

        private func popNextDecisionLocked(
            inFlight: InFlightTracker
        ) -> (decision: PopDecision, expiredToClose: [QueuedReadConnection]) {
            if isDrainingForStop {
                activeWorkers -= 1
                return (.exit, [])
            }
            guard !pending.isEmpty else {
                activeWorkers -= 1
                return (.exit, [])
            }

            let now = Date()
            let headerTimeout = min(readDeadlineSeconds, idleReadTimeoutSeconds)
            let readyCount = pollPendingLocked()

            var selectedConn: QueuedReadConnection?
            var expiredToClose: [QueuedReadConnection] = []
            var kept: [QueuedReadConnection] = []
            kept.reserveCapacity(pending.count)

            for idx in pending.indices {
                let conn = pending[idx]
                let isReady = readyCount > 0 && pollScratch[idx].revents != 0
                if selectedConn == nil && isReady {
                    selectedConn = conn
                } else if !isReady && now.timeIntervalSince(conn.acceptedAt) >= headerTimeout {
                    expiredToClose.append(conn)
                } else {
                    kept.append(conn)
                }
            }
            pending = kept

            if let conn = selectedConn {
                let canBlock = activePreHeaderWaiters < maxPreHeaderWaiters
                if canBlock {
                    activePreHeaderWaiters += 1
                }
                let token = inFlight.enter()
                return (.work(conn: conn, canBlockForHeader: canBlock, inFlightToken: token), expiredToClose)
            }

            guard !pending.isEmpty else {
                activeWorkers -= 1
                return (.exit, expiredToClose)
            }

            if activePreHeaderWaiters < maxPreHeaderWaiters {
                let conn = pending.removeFirst()
                activePreHeaderWaiters += 1
                let token = inFlight.enter()
                return (.work(conn: conn, canBlockForHeader: true, inFlightToken: token), expiredToClose)
            }

            activeWorkers -= 1
            let shouldSchedule = !pendingCheckScheduled
            if shouldSchedule {
                pendingCheckScheduled = true
            }
            return (shouldSchedule ? .scheduleRecheck : .exit, expiredToClose)
        }

        private func schedulePendingRecheck(context: ReadPoolContext) {
            let expectedGen = lock.withLock { generation }
            queue.asyncAfter(deadline: .now() + .milliseconds(25)) { [weak self] in
                guard let self else { return }
                let result: (workersToSpawn: Int, expired: [QueuedReadConnection], reschedule: Bool) = self.lock.withLock {
                    self.pendingCheckScheduled = false
                    guard !self.isDrainingForStop, self.generation == expectedGen, !self.pending.isEmpty else {
                        return (0, [], false)
                    }

                    let now = Date()
                    let headerTimeout = min(self.readDeadlineSeconds, self.idleReadTimeoutSeconds)
                    let readyCount = self.pollPendingLocked()

                    var readySockets = 0
                    var expired: [QueuedReadConnection] = []
                    var kept: [QueuedReadConnection] = []
                    kept.reserveCapacity(self.pending.count)
                    for idx in self.pending.indices {
                        let conn = self.pending[idx]
                        let isReady = readyCount > 0 && self.pollScratch[idx].revents != 0
                        if isReady {
                            readySockets += 1
                            kept.append(conn)
                        } else if now.timeIntervalSince(conn.acceptedAt) >= headerTimeout {
                            expired.append(conn)
                        } else {
                            kept.append(conn)
                        }
                    }
                    self.pending = kept

                    guard !self.pending.isEmpty else {
                        return (0, expired, false)
                    }

                    let freeWaiterSlots = max(0, self.maxPreHeaderWaiters - self.activePreHeaderWaiters)
                    let dispatchable = max(readySockets, freeWaiterSlots)
                    let availableWorkers = max(0, self.maxConcurrency - self.activeWorkers)
                    let toSpawn = min(dispatchable, availableWorkers)
                    self.activeWorkers += toSpawn

                    let stillWaiting = self.pending.count > toSpawn
                    let shouldReschedule = stillWaiting && !self.pendingCheckScheduled
                    if shouldReschedule {
                        self.pendingCheckScheduled = true
                    }
                    return (toSpawn, expired, shouldReschedule)
                }

                for conn in result.expired {
                    close(conn.fd)
                    context.limiter.release(ip: conn.alreadyBoundIP ? conn.peerIP : nil)
                }
                for _ in 0..<result.workersToSpawn {
                    self.spawnWorker(context: context)
                }
                if result.reschedule {
                    self.schedulePendingRecheck(context: context)
                }
            }
        }

        private func spawnWorker(context: ReadPoolContext) {
            queue.async { [self] in
                while true {
                    let (decision, expired) = self.lock.withLock {
                        self.popNextDecisionLocked(inFlight: context.inFlight)
                    }
                    for conn in expired {
                        close(conn.fd)
                        context.limiter.release(ip: conn.alreadyBoundIP ? conn.peerIP : nil)
                    }
                    switch decision {
                    case .exit:
                        return
                    case .scheduleRecheck:
                        self.schedulePendingRecheck(context: context)
                        return
                    case .work(let nextConn, let canBlockForHeader, let inFlightToken):
                        let waiterRelease: OneShotCompletion? = canBlockForHeader
                            ? OneShotCompletion { [self] in
                                self.releasePreHeaderWaiter(context: context)
                            }
                            : nil
                        let elapsed = Date().timeIntervalSince(nextConn.acceptedAt)
                        let remaining = max(0.25, self.readDeadlineSeconds - elapsed)
                        let remainingHeader = max(
                            0.05,
                            min(self.readDeadlineSeconds, self.idleReadTimeoutSeconds) - elapsed
                        )
                        POSIXHTTPServer.processConnectionOnIOQueue(
                            fd: nextConn.fd,
                            peerIP: nextConn.peerIP,
                            router: context.router,
                            ioQueue: self.queue,
                            writeQueue: nil,
                            writeDispatcher: { work in context.writeDispatcher.submit(work) },
                            limiter: context.limiter,
                            alreadyBoundIP: nextConn.alreadyBoundIP,
                            readDeadlineSeconds: remaining,
                            idleReadTimeoutSeconds: min(remaining, self.idleReadTimeoutSeconds),
                            headerDeadlineSeconds: remainingHeader,
                            initialHeaderBuffer: nextConn.headerBuffer,
                            canBlockForHeader: canBlockForHeader,
                            isStopping: context.isStopping,
                            onPreHeaderFinished: { waiterRelease?.complete() },
                            onIncompleteHeader: { [self] partialHeader in
                                let parked = QueuedReadConnection(
                                    fd: nextConn.fd,
                                    peerIP: nextConn.peerIP,
                                    alreadyBoundIP: nextConn.alreadyBoundIP,
                                    acceptedAt: nextConn.acceptedAt,
                                    headerBuffer: partialHeader
                                )
                                self.requeueIncompleteHeader(parked, context: context)
                            },
                            onComplete: { inFlightToken.complete() }
                        )
                        waiterRelease?.complete()
                    }
                }
            }
        }
    }
}
