//
// RelayWatcher.swift
// PushGatewayCore
//
// Persistent Nostr DM relay watcher subscribing to kind-1059 gift wraps for
// registered pubkeys and forwarding blind APNs wake-ups whenever a new
// encrypted envelope arrives.
//
// This is free and unencumbered software released into the public domain.
//

import Dispatch
import Foundation
#if os(Linux)
import NIOCore
import NIOPosix
import WebSocketKit
#endif

public final class RelayWatcher: @unchecked Sendable {
    public static let defaultRelays: [String] = [
        "wss://relay.damus.io",
        "wss://nos.lol",
        "wss://relay.primal.net",
        "wss://offchain.pub"
    ]

    private let relayURLs: [URL]
    private let store: RegistrationStore
    private let apns: APNSClient
    private let frameSender: (@Sendable (String) -> Void)?
    private let ownedPubkeysFilter: (@Sendable ([String]) -> [String])?
    private let onTokenInvalidated: (@Sendable (String, String, Date) -> Void)?
    private let lock = NSLock()
    private var isRunning = false
    private var sweepTimer: DispatchSourceTimer?
    private var lastSubscribedPubkeys: [String]?
    private let subscriptionID = "bitchat-push-1059"
    private static let expirySweepIntervalSeconds: TimeInterval = 3600

    #if os(Linux)
    private let eventLoopGroup = MultiThreadedEventLoopGroup.singleton
    private var socketsByURL: [URL: WebSocket] = [:]
    #else
    private let session: URLSession
    private var tasksByURL: [URL: URLSessionWebSocketTask] = [:]
    #endif

    public init(
        relayURLs: [String] = defaultRelays,
        store: RegistrationStore,
        apns: APNSClient,
        frameSender: (@Sendable (String) -> Void)? = nil,
        ownedPubkeysFilter: (@Sendable ([String]) -> [String])? = nil,
        onTokenInvalidated: (@Sendable (String, String, Date) -> Void)? = nil
    ) {
        self.relayURLs = relayURLs.compactMap { URL(string: $0) }
        self.store = store
        self.apns = apns
        self.frameSender = frameSender
        self.ownedPubkeysFilter = ownedPubkeysFilter
        self.onTokenInvalidated = onTokenInvalidated
        #if !os(Linux)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        self.session = URLSession(configuration: config)
        #endif
    }

    public var relayCount: Int { relayURLs.count }

    public func start() {
        lock.withLock {
            isRunning = true
            startExpirySweepTimerLocked()
        }
        for url in relayURLs {
            connect(url: url)
        }
    }

    public func stop() {
        #if os(Linux)
        let (sockets, timer): ([WebSocket], DispatchSourceTimer?) = lock.withLock {
            isRunning = false
            let t = sweepTimer
            sweepTimer = nil
            let all = Array(socketsByURL.values)
            socketsByURL.removeAll()
            return (all, t)
        }
        timer?.cancel()
        for ws in sockets {
            _ = ws.close(code: .goingAway)
        }
        #else
        let (tasks, timer): ([URLSessionWebSocketTask], DispatchSourceTimer?) = lock.withLock {
            isRunning = false
            let t = sweepTimer
            sweepTimer = nil
            let all = Array(tasksByURL.values)
            tasksByURL.removeAll()
            return (all, t)
        }
        timer?.cancel()
        for task in tasks {
            task.cancel(with: .goingAway, reason: nil)
        }
        #endif
    }

    private func startExpirySweepTimerLocked() {
        sweepTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        let interval = Int(Self.expirySweepIntervalSeconds)
        timer.schedule(deadline: .now() + .seconds(interval), repeating: .seconds(interval))
        timer.setEventHandler { [weak self] in
            self?.sweepExpiredAndRefreshIfNeeded()
        }
        timer.resume()
        sweepTimer = timer
    }

    private func currentOwnedPubkeys() -> [String] {
        let all = store.allRegisteredPubkeys
        guard let filter = ownedPubkeysFilter else { return all }
        return filter(all).sorted()
    }

    /// Prunes expired registrations and updates relay subscriptions whenever the
    /// active owned pubkey set differs from the last filter sent to relays (including
    /// when a read path such as `/health` or `devices(forPubkeyHex:)` already
    /// pruned the expired entry before the sweep ran).
    public func sweepExpiredAndRefreshIfNeeded() {
        _ = store.pruneExpired()
        refreshSubscriptionsIfNeeded()
    }

    /// Re-sends the kind-1059 `#p` filter only if the owned pubkey set changed
    /// since the last frame sent to relays.
    public func refreshSubscriptionsIfNeeded() {
        let currentPubkeys = currentOwnedPubkeys()
        let changed = lock.withLock { lastSubscribedPubkeys != currentPubkeys }
        if changed {
            refreshSubscriptions(for: currentPubkeys)
        }
    }

    /// Re-sends the kind-1059 `#p` filter across all connected relays unconditionally.
    public func refreshSubscriptions() {
        refreshSubscriptions(for: currentOwnedPubkeys())
    }

    private func refreshSubscriptions(for pubkeys: [String]) {
        guard let msg = makeSubscriptionFrame(for: pubkeys) else { return }
        #if os(Linux)
        let sockets: [WebSocket] = lock.withLock {
            lastSubscribedPubkeys = pubkeys
            return Array(socketsByURL.values)
        }
        for ws in sockets {
            ws.send(msg)
        }
        #else
        let tasks: [URLSessionWebSocketTask] = lock.withLock {
            lastSubscribedPubkeys = pubkeys
            return Array(tasksByURL.values)
        }
        for task in tasks {
            task.send(.string(msg)) { _ in }
        }
        #endif
        frameSender?(msg)
    }

    private func makeSubscriptionFrame(for pubkeys: [String]) -> String? {
        guard !pubkeys.isEmpty else {
            return "[\"CLOSE\",\"\(subscriptionID)\"]"
        }
        let filter: [String: Any] = [
            "kinds": [1059],
            "#p": pubkeys,
            "limit": 0
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: ["REQ", subscriptionID, filter]),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return text
    }

    private func connect(url: URL) {
        guard lock.withLock({ isRunning }) else { return }
        #if os(Linux)
        WebSocket.connect(to: url.absoluteString, on: eventLoopGroup) { [weak self] ws in
            guard let self else {
                _ = ws.close()
                return
            }
            self.lock.withLock {
                self.socketsByURL[url] = ws
            }
            let pubkeys = self.currentOwnedPubkeys()
            self.lock.withLock {
                self.lastSubscribedPubkeys = pubkeys
            }
            if let msg = self.makeSubscriptionFrame(for: pubkeys) {
                ws.send(msg)
            }
            ws.onText { [weak self] _, text in
                self?.handleRelayMessage(text)
            }
            ws.onClose.whenComplete { [weak self] _ in
                guard let self else { return }
                let shouldReconnect = self.lock.withLock { () -> Bool in
                    self.socketsByURL.removeValue(forKey: url)
                    return self.isRunning
                }
                guard shouldReconnect else { return }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { [weak self] in
                    self?.connect(url: url)
                }
            }
        }.whenFailure { [weak self] _ in
            guard let self, self.lock.withLock({ self.isRunning }) else { return }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { [weak self] in
                self?.connect(url: url)
            }
        }
        #else
        let task = session.webSocketTask(with: url)
        lock.withLock {
            tasksByURL[url] = task
        }
        task.resume()
        let pubkeys = currentOwnedPubkeys()
        lock.withLock {
            lastSubscribedPubkeys = pubkeys
        }
        if let msg = makeSubscriptionFrame(for: pubkeys) {
            task.send(.string(msg)) { _ in }
        }
        receiveLoop(task: task, url: url)
        #endif
    }

    #if !os(Linux)
    private func receiveLoop(task: URLSessionWebSocketTask, url: URL) {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                if case .string(let text) = message {
                    self.handleRelayMessage(text)
                }
                self.receiveLoop(task: task, url: url)
            case .failure:
                guard self.lock.withLock({ self.isRunning }) else { return }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { [weak self] in
                    self?.connect(url: url)
                }
            }
        }
    }
    #endif

    /// Parses a Nostr relay `["EVENT", subID, eventDict]` frame and dispatches APNs wake-ups.
    public func handleRelayMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
              arr.count >= 3,
              (arr[0] as? String) == "EVENT",
              let event = arr[2] as? [String: Any],
              let eventID = event["id"] as? String,
              (event["kind"] as? Int) == 1059,
              let tags = event["tags"] as? [[String]] else {
            return
        }

        let allRecipients = Set(
            tags.compactMap { tag -> String? in
                guard tag.count >= 2, tag[0] == "p", tag[1].count == 64 else { return nil }
                return tag[1].lowercased()
            }
        )
        let recipientPubkeys: [String]
        if let filter = ownedPubkeysFilter {
            recipientPubkeys = filter(Array(allRecipients))
        } else {
            recipientPubkeys = Array(allRecipients)
        }
        guard !recipientPubkeys.isEmpty else { return }

        guard store.markEventSeenIfNew(eventID) else { return }

        let ephemeralPubkey = event["pubkey"] as? String
        let ciphertext = event["content"] as? String

        var prunedOnRead = false
        for pubkey in recipientPubkeys {
            let devices = store.devices(forPubkeyHex: pubkey)
            if devices.isEmpty {
                prunedOnRead = true
                continue
            }
            for device in devices {
                Task {
                    do {
                        let result = try await self.apns.sendWakeup(
                            deviceToken: device.token,
                            bundleID: device.bundleID,
                            sandbox: device.sandbox,
                            silentOnly: device.silentOnly,
                            eventID: eventID,
                            giftWrapPubkey: ephemeralPubkey,
                            giftWrapCiphertext: ciphertext
                        )
                        if case .invalidToken = result {
                            let deletedAt = Date()
                            self.store.unregister(pubkeyHex: pubkey, token: device.token, now: deletedAt)
                            self.onTokenInvalidated?(pubkey, device.token, deletedAt)
                            self.sweepExpiredAndRefreshIfNeeded()
                        }
                    } catch {
                        // Transient APNs network error; never log sensitive tokens.
                    }
                }
            }
        }
        if prunedOnRead {
            sweepExpiredAndRefreshIfNeeded()
        }
    }
}
