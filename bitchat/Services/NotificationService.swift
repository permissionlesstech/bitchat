//
// NotificationService.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Synchronization
@preconcurrency import UserNotifications
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// The part of `UNUserNotificationCenter` that posting uses, so ordering
/// against a panic wipe can be tested without the live system center.
protocol NotificationCenterPosting: Sendable {
    func add(_ request: UNNotificationRequest) async throws
    func removeDeliveredNotifications(withIdentifiers identifiers: [String])
    func removePendingNotificationRequests(withIdentifiers identifiers: [String])
}

extension UNUserNotificationCenter: NotificationCenterPosting {}

/// Counts panic wipes and privacy clears so a notification post still on its
/// way to the center can detect when one overtook it.
final class NotificationPostGeneration: Sendable {
    private let value = Mutex<UInt>(0)

    var current: UInt {
        value.withLock { $0 }
    }

    func invalidate() {
        value.withLock { $0 &+= 1 }
    }

    func isCurrent(_ generation: UInt) -> Bool {
        value.withLock { $0 == generation }
    }
}

/// One removal of delivered alerts. The center lists its alerts with a delay
/// and removes them by request identifier, so this keeps the identifiers under
/// which it got a newer alert since the removal began.
final class DeliveredAlertRemoval: Sendable {
    private let replacedIdentifiers = Mutex<Set<String>>([])

    fileprivate func noteReplaced(_ identifier: String) {
        replacedIdentifiers.withLock { _ = $0.insert(identifier) }
    }

    fileprivate func isReplaced(_ identifier: String) -> Bool {
        replacedIdentifiers.withLock { $0.contains(identifier) }
    }
}

/// The posts on their way to the center. Clearing a conversation takes its
/// posts out, so a post that is not delivered yet can detect the clear.
final class NotificationPostsInFlight: Sendable {
    private struct WeakRemoval {
        weak var removal: DeliveredAlertRemoval?
    }

    private struct State {
        var posts: [UUID: UNNotificationContent] = [:]
        /// The removals that still run. Each one is held by its own task.
        var removals: [WeakRemoval] = []

        mutating func beginRemoval() -> DeliveredAlertRemoval {
            let removal = DeliveredAlertRemoval()
            removals.removeAll { $0.removal == nil }
            removals.append(WeakRemoval(removal: removal))
            return removal
        }
    }

    private let state = Mutex(State())
    /// The deliveries, and the removals, that wait for a running delivery with
    /// their request identifier. An identifier has an entry while one of its
    /// deliveries runs.
    private let waitingDeliveries = Mutex<[String: [@Sendable () async -> Void]]>([:])

    func begin(_ content: UNNotificationContent) -> UUID {
        let id = UUID()
        state.withLock { $0.posts[id] = content }
        return id
    }

    func contains(_ id: UUID) -> Bool {
        state.withLock { $0.posts[id] != nil }
    }

    func end(_ id: UUID) {
        state.withLock { $0.posts[id] = nil }
    }

    /// Takes the posts of these conversations out and begins the removal of
    /// their delivered alerts. Both happen at once: a post counts either as
    /// one from before the clear or as one from after it.
    @discardableResult
    func clear(threadIdentifiers: Set<String>) -> DeliveredAlertRemoval {
        state.withLock { state in
            state.posts = state.posts.filter {
                !NotificationService.matchesClearedThreads(content: $0.value, threadIdentifiers: threadIdentifiers)
            }
            return state.beginRemoval()
        }
    }

    /// Begins a removal of delivered alerts that takes no post out. Call it
    /// before the center lists its alerts.
    func beginRemoval() -> DeliveredAlertRemoval {
        state.withLock { $0.beginRemoval() }
    }

    /// Notes that the center has taken the post, which ends the alert it had
    /// under this identifier. Returns false when a clear took the post out.
    fileprivate func noteDelivered(_ id: UUID, identifier: String) -> Bool {
        state.withLock { state in
            guard state.posts[id] != nil else { return false }
            for entry in state.removals {
                entry.removal?.noteReplaced(identifier)
            }
            return true
        }
    }

    /// Removes the alerts that `removal` found in the center's list, except
    /// where a newer alert has taken the identifier since. An identifier whose
    /// delivery still runs has to wait for it: only then is it known whether
    /// that delivery left its alert. All others go at once, and no delivery
    /// of theirs can begin in between.
    func removeDelivered(
        _ identifiers: [String],
        of removal: DeliveredAlertRemoval,
        from center: NotificationCenterPosting
    ) {
        waitingDeliveries.withLock { waiting in
            let idle = identifiers.filter { identifier in
                guard waiting[identifier] != nil else { return !removal.isReplaced(identifier) }
                waiting[identifier]?.append {
                    guard !removal.isReplaced(identifier) else { return }
                    center.removeDeliveredNotifications(withIdentifiers: [identifier])
                }
                return false
            }
            if !idle.isEmpty {
                center.removeDeliveredNotifications(withIdentifiers: idle)
            }
        }
    }

    /// Runs the deliveries of one request identifier one after another, in
    /// the order they arrive. A delivery that takes its alert back removes it
    /// by that identifier, so it has to end before a later post adds its own
    /// alert, or it would remove that one. A delivery that arrives while
    /// another one runs is left to the running one, and this call returns.
    func deliverInTurn(identifier: String, _ delivery: @escaping @Sendable () async -> Void) async {
        let runsNow = waitingDeliveries.withLock { waiting -> Bool in
            guard waiting[identifier] == nil else {
                waiting[identifier]?.append(delivery)
                return false
            }
            waiting[identifier] = []
            return true
        }
        guard runsNow else { return }
        var next: (@Sendable () async -> Void)? = delivery
        while let current = next {
            await current()
            next = waitingDeliveries.withLock { waiting -> (@Sendable () async -> Void)? in
                guard var queued = waiting[identifier], !queued.isEmpty else {
                    waiting[identifier] = nil
                    return nil
                }
                let first = queued.removeFirst()
                waiting[identifier] = queued
                return first
            }
        }
    }
}

#if os(iOS)
/// Brief `UIApplication` background-task assertion protecting an async
/// `UNUserNotificationCenter.add(_:)` XPC handoff during background BLE wakes
/// so iOS does not re-suspend the process mid-delivery.
private final class NotificationBackgroundTaskLease: Sendable {
    private struct State: Sendable {
        var taskID: UIBackgroundTaskIdentifier = .invalid
        var ended = false
    }

    private let state = Mutex(State())

    init() {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.acquireOnMain()
            }
        } else {
            Task { @MainActor [weak self] in
                self?.acquireOnMain()
            }
        }
    }

    @MainActor
    private func acquireOnMain() {
        let alreadyEnded = state.withLock { $0.ended }
        guard !alreadyEnded else { return }
        let app = UIApplication.shared
        let id = app.beginBackgroundTask(withName: "chat.bitchat.notification") { [weak self] in
            self?.end()
        }
        let shouldEndImmediately = state.withLock { state -> Bool in
            if state.ended {
                return id != .invalid
            }
            state.taskID = id
            return false
        }
        if shouldEndImmediately {
            app.endBackgroundTask(id)
        }
    }

    func end() {
        let idToEnd: UIBackgroundTaskIdentifier = state.withLock { state in
            state.ended = true
            let current = state.taskID
            state.taskID = .invalid
            return current
        }
        guard idToEnd != .invalid else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                UIApplication.shared.endBackgroundTask(idToEnd)
            }
        } else {
            Task { @MainActor in
                UIApplication.shared.endBackgroundTask(idToEnd)
            }
        }
    }

    deinit {
        end()
    }
}
#endif

final class NotificationService: @unchecked Sendable {
    struct Dependencies: @unchecked Sendable {
        var requestAuthorization: (UNAuthorizationOptions, @escaping @Sendable (Bool, Error?) -> Void) -> Void
        var deliver: (UNNotificationRequest) -> Void
        var setCategories: (Set<UNNotificationCategory>) -> Void
        var removeAllDelivered: () -> Void
        var removeAllPending: () -> Void
        var removeDeliveredForThreads: (Set<String>) -> Void
        var removeNotificationsByIDs: ([String]) -> Void
        var removeDeliveredPastTimers: ([DeliveredAlertExpiry]) -> Void = { _ in }

        static let noop = Dependencies(
            requestAuthorization: { _, completion in completion(false, nil) },
            deliver: { _ in },
            setCategories: { _ in },
            removeAllDelivered: {},
            removeAllPending: {},
            removeDeliveredForThreads: { _ in },
            removeNotificationsByIDs: { _ in }
        )

        static func system(
            center: UNUserNotificationCenter = .current(),
            generation: NotificationPostGeneration = NotificationPostGeneration(),
            nearbyGeneration: NotificationPostGeneration = NotificationPostGeneration(),
            postsInFlight: NotificationPostsInFlight = NotificationPostsInFlight(),
            pushRecipientKey: @escaping @Sendable () -> Data? = {
                try? NostrIdentityBridge.shared.getCurrentNostrIdentity()?.privateKey
            }
        ) -> Dependencies {
            Dependencies(
                requestAuthorization: { options, completion in
                    center.requestAuthorization(options: options, completionHandler: completion)
                },
                deliver: { request in
                    let postedIn = generation.current
                    let isNearby = request.identifier == NotificationService.nearbyNotificationID
                    let nearbyPostedIn = isNearby ? nearbyGeneration.current : nil
                    let post = postsInFlight.begin(request.content)
                    #if os(iOS)
                    let lease = NotificationBackgroundTaskLease()
                    Task {
                        defer { lease.end() }
                        await NotificationService.deliver(
                            request,
                            postedIn: postedIn,
                            to: center,
                            generation: generation,
                            nearbyPostedIn: nearbyPostedIn,
                            nearbyGeneration: isNearby ? nearbyGeneration : nil,
                            post: post,
                            postsInFlight: postsInFlight
                        )
                    }
                    #else
                    Task {
                        await NotificationService.deliver(
                            request,
                            postedIn: postedIn,
                            to: center,
                            generation: generation,
                            nearbyPostedIn: nearbyPostedIn,
                            nearbyGeneration: isNearby ? nearbyGeneration : nil,
                            post: post,
                            postsInFlight: postsInFlight
                        )
                    }
                    #endif
                },
                setCategories: { categories in
                    center.setNotificationCategories(categories)
                },
                removeAllDelivered: {
                    center.removeAllDeliveredNotifications()
                },
                removeAllPending: {
                    center.removeAllPendingNotificationRequests()
                },
                removeDeliveredForThreads: { threadIdentifiers in
                    guard !threadIdentifiers.isEmpty else { return }
                    // Clear first: a post that ends before this line is in the list read below.
                    let removal = postsInFlight.clear(threadIdentifiers: threadIdentifiers)
                    Task {
                        await NotificationService.removeDelivered(
                            removal,
                            from: center,
                            postsInFlight: postsInFlight,
                            pushRecipientKey: pushRecipientKey
                        ) { notification, pushSenderThread in
                            NotificationService.matchesClearedThreads(
                                content: notification.request.content,
                                threadIdentifiers: threadIdentifiers,
                                pushSenderThread: pushSenderThread
                            )
                        }
                    }
                },
                removeNotificationsByIDs: { identifiers in
                    guard !identifiers.isEmpty else { return }
                    center.removePendingNotificationRequests(withIdentifiers: identifiers)
                    center.removeDeliveredNotifications(withIdentifiers: identifiers)
                },
                removeDeliveredPastTimers: { expiries in
                    guard !expiries.isEmpty else { return }
                    let removal = postsInFlight.beginRemoval()
                    Task {
                        await NotificationService.removeDelivered(
                            removal,
                            from: center,
                            postsInFlight: postsInFlight,
                            pushRecipientKey: pushRecipientKey
                        ) { notification, pushSenderThread in
                            NotificationService.isPastTimer(
                                content: notification.request.content,
                                deliveredAt: notification.date,
                                expiries: expiries,
                                pushSenderThread: pushSenderThread
                            )
                        }
                    }
                }
            )
        }
    }

    /// Removes the delivered alerts that `isCleared` selects. The alerts that
    /// can be told by their thread or routing peer ID go first. Opening a
    /// redacted push alert to learn its sender takes time, so those go second.
    /// An alert that is posted meanwhile stays, also when it has the identifier
    /// of a selected one, see `NotificationPostsInFlight.removeDelivered`.
    private static func removeDelivered(
        _ removal: DeliveredAlertRemoval,
        from center: UNUserNotificationCenter,
        postsInFlight: NotificationPostsInFlight,
        pushRecipientKey: @Sendable () -> Data?,
        where isCleared: (_ notification: UNNotification, _ pushSenderThread: String?) -> Bool
    ) async {
        let delivered = await center.deliveredNotifications()
        let matchingIDs = delivered
            .filter { isCleared($0, nil) }
            .map(\.request.identifier)
        if !matchingIDs.isEmpty {
            postsInFlight.removeDelivered(matchingIDs, of: removal, from: center)
        }
        let pushIDs = delivered
            .filter { notification in
                guard let senderThread = pushSenderThread(
                    of: notification.request.content,
                    recipientPrivateKey: pushRecipientKey()
                ) else {
                    return false
                }
                return isCleared(notification, senderThread)
            }
            .map(\.request.identifier)
        if !pushIDs.isEmpty {
            postsInFlight.removeDelivered(pushIDs, of: removal, from: center)
        }
    }

    /// Delivers a notification request while fencing against concurrent panic wipes
    /// (and, for nearby-peer alerts, concurrent Stealth Mode activation) and
    /// against a clear of its own conversation: drops the post if invalidated
    /// before `add`, and immediately removes it from delivered/pending queues if
    /// invalidated while `add` was in flight. That removal is by request
    /// identifier, so posts that share one reach the center one at a time: a
    /// post made after the clear is added only when the earlier one is done.
    static func deliver(
        _ request: UNNotificationRequest,
        postedIn: UInt,
        to center: NotificationCenterPosting,
        generation: NotificationPostGeneration,
        nearbyPostedIn: UInt? = nil,
        nearbyGeneration: NotificationPostGeneration? = nil,
        post: UUID? = nil,
        postsInFlight: NotificationPostsInFlight? = nil
    ) async {
        guard let postsInFlight else {
            await deliverNow(
                request,
                postedIn: postedIn,
                to: center,
                generation: generation,
                nearbyPostedIn: nearbyPostedIn,
                nearbyGeneration: nearbyGeneration,
                post: post,
                postsInFlight: nil
            )
            return
        }
        await postsInFlight.deliverInTurn(identifier: request.identifier) {
            await deliverNow(
                request,
                postedIn: postedIn,
                to: center,
                generation: generation,
                nearbyPostedIn: nearbyPostedIn,
                nearbyGeneration: nearbyGeneration,
                post: post,
                postsInFlight: postsInFlight
            )
        }
    }

    private static func deliverNow(
        _ request: UNNotificationRequest,
        postedIn: UInt,
        to center: NotificationCenterPosting,
        generation: NotificationPostGeneration,
        nearbyPostedIn: UInt?,
        nearbyGeneration: NotificationPostGeneration?,
        post: UUID?,
        postsInFlight: NotificationPostsInFlight?
    ) async {
        defer {
            if let post { postsInFlight?.end(post) }
        }
        let isStillValid: () -> Bool = {
            guard generation.isCurrent(postedIn) else { return false }
            if let post, let postsInFlight, !postsInFlight.contains(post) { return false }
            if let nearbyPostedIn, let nearbyGeneration {
                return nearbyGeneration.isCurrent(nearbyPostedIn)
            }
            return true
        }
        guard isStillValid() else { return }
        let isAdded: Bool
        do {
            try await center.add(request)
            isAdded = true
        } catch {
            isAdded = false
        }
        if isStillValid() {
            guard isAdded, let post, let postsInFlight else { return }
            guard !postsInFlight.noteDelivered(post, identifier: request.identifier) else { return }
        }
        center.removeDeliveredNotifications(withIdentifiers: [request.identifier])
        center.removePendingNotificationRequests(withIdentifiers: [request.identifier])
    }

    static let shared = NotificationService()

    /// Category for the "bitchatters nearby" notification, carrying the wave quick action.
    static let nearbyCategoryID = "chat.bitchat.category.nearby"
    static let waveActionID = "chat.bitchat.action.wave"
    static let nearbyTargetValue = "nearby"
    static let nearbyNotificationID = "network-available"

    /// Canonical thread identifiers so iOS/macOS groups notifications per
    /// conversation and opening a chat/channel can clear its delivered alerts.
    static func directThreadID(for key: String) -> String { "dm-\(key)" }
    static func groupThreadID(for peerID: PeerID) -> String { "group-\(peerID.id)" }
    static func geohashThreadID(for geohash: String) -> String { "geo-\(geohash.lowercased())" }
    static func verificationThreadID(for peerID: PeerID) -> String { "verify-\(peerID.id)" }
    static let redactedPrivateThreadID = "bitchat-private"
    static let redactedGeohashThreadID = "bitchat-geohash"
    static let meshMentionsThreadID = "mesh-mentions"
    static let nearbyThreadID = "mesh-nearby"
    /// Marks a verification alert in `userInfo`. A redacted one has the same
    /// thread and routing peer ID as a direct message alert of that peer.
    private static let verificationAlertKey = "verification"
    private static let maxTrackedSoundThreads = 256

    /// Matches both canonical per-conversation thread identifiers and redacted
    /// generic thread identifiers (via their routing `userInfo`) so opening a
    /// chat or geohash channel clears its delivered alerts even when previews
    /// and thread grouping are hidden. A redacted push alert has no routing
    /// `userInfo`; it matches through `pushSenderThread`, when that is known.
    static func matchesClearedThreads(
        content: UNNotificationContent,
        threadIdentifiers: Set<String>,
        pushSenderThread: String? = nil
    ) -> Bool {
        if threadIdentifiers.contains(content.threadIdentifier) {
            return true
        }
        if content.threadIdentifier == redactedPrivateThreadID,
           let pushSenderThread,
           threadIdentifiers.contains(pushSenderThread) {
            return true
        }
        if content.threadIdentifier == redactedPrivateThreadID,
           let peerID = content.userInfo["peerID"] as? String,
           !peerID.isEmpty {
            let parsedPeerID = PeerID(str: peerID)
            if content.userInfo[verificationAlertKey] != nil {
                return threadIdentifiers.contains(verificationThreadID(for: parsedPeerID))
            }
            if threadIdentifiers.contains(directThreadID(for: peerID))
                || threadIdentifiers.contains(groupThreadID(for: parsedPeerID)) {
                return true
            }
        }
        if content.threadIdentifier == redactedGeohashThreadID,
           let deeplink = content.userInfo["deeplink"] as? String {
            let prefix = "bitchat://geohash/"
            if deeplink.hasPrefix(prefix) {
                let geohash = String(deeplink.dropFirst(prefix.count))
                if !geohash.isEmpty && threadIdentifiers.contains(geohashThreadID(for: geohash)) {
                    return true
                }
            }
        }
        return false
    }

    /// The thread that holds the push alerts of a sender whom the notification
    /// extension has no peer ID for.
    static func pushThreadID(forNostrPubkey pubkey: String) -> String {
        directThreadID(for: PeerID(nostr_: pubkey).id)
    }

    /// The thread of the sender of a push alert that the notification
    /// extension left in the generic thread, with no name and no peer ID
    /// (previews hidden). Nothing in the alert tells them apart for a reader,
    /// but the alert still holds the sealed message. Only the Nostr key of the
    /// account opens it, and opening it proves who sent it.
    static func pushSenderThread(
        of content: UNNotificationContent,
        recipientPrivateKey: @autoclosure () -> Data?
    ) -> String? {
        guard content.threadIdentifier == redactedPrivateThreadID,
              content.userInfo["peerID"] == nil,
              let giftWrap = content.userInfo["gw"] as? [String: Any],
              let ephemeralPubkey = giftWrap["p"] as? String,
              let ciphertext = giftWrap["c"] as? String,
              let accountKey = recipientPrivateKey(),
              let message = NotificationServiceProcessor.decryptGiftWrap(
                  ephemeralPubkeyHex: ephemeralPubkey,
                  ciphertext: ciphertext,
                  recipientPrivateKey: accountKey
              ) else {
            return nil
        }
        return pushThreadID(forNostrPubkey: message.senderPubkeyHex)
    }

    /// The notification threads of one conversation with a disappearing timer,
    /// and the time before which an alert delivered into them is past that timer.
    struct DeliveredAlertExpiry: Equatable, Sendable {
        let threadIdentifiers: Set<String>
        let deliveredBefore: Date
    }

    /// Whether a delivered alert has been on screen longer than the timer of
    /// its conversation allows.
    static func isPastTimer(
        content: UNNotificationContent,
        deliveredAt: Date,
        expiries: [DeliveredAlertExpiry],
        pushSenderThread: String? = nil
    ) -> Bool {
        expiries.contains { expiry in
            deliveredAt < expiry.deliveredBefore
                && matchesClearedThreads(
                    content: content,
                    threadIdentifiers: expiry.threadIdentifiers,
                    pushSenderThread: pushSenderThread
                )
        }
    }

    /// Minimum interval between alert chimes on the same notification thread,
    /// preventing rapid-fire bursts (multi-message typing or Nostr catch-up)
    /// from playing repeated notification sounds back-to-back.
    static let defaultSoundThrottleSeconds: TimeInterval = 2.5

    /// Copy used when `NotificationPrivacySettings.hideMessagePreviews` is on.
    /// These say that something arrived without naming who sent it, quoting it,
    /// or disclosing which geohash it came from.
    private enum Redacted {
        static var directMessageTitle: String {
            String(localized: "notification.redacted.dm.title", defaultValue: "🔒 New DM", comment: "Lock-screen notification title for a received direct message when message previews are hidden; deliberately names neither the sender nor the content")
        }
        static var groupMessageTitle: String {
            String(localized: "notification.redacted.group.title", defaultValue: "🔒 New group message", comment: "Lock-screen notification title for a received group message when message previews are hidden; deliberately names neither the sender nor the group")
        }
        static var groupInviteTitle: String {
            String(localized: "notification.redacted.group_invite.title", defaultValue: "🔒 New group invite", comment: "Lock-screen notification title when added to a private group and message previews are hidden; deliberately omits the group name and inviter")
        }
        static var mentionTitle: String {
            String(localized: "notification.redacted.mention.title", defaultValue: "🫵 You were mentioned", comment: "Lock-screen notification title telling someone they were mentioned when message previews are hidden; deliberately omits who mentioned them")
        }
        static var geohashActivityTitle: String {
            String(localized: "notification.redacted.geohash.title", defaultValue: "📍 New activity nearby", comment: "Lock-screen notification title for activity in a location channel when message previews are hidden; deliberately omits the geohash")
        }
        static var verificationTitle: String {
            String(localized: "notification.redacted.verification.title", defaultValue: "✅ Peer verified", comment: "Lock-screen notification title for peer verification when message previews are hidden; deliberately omits the peer nickname")
        }
        static var body: String {
            String(localized: "notification.redacted.body", defaultValue: "Open bitchat to read", comment: "Lock-screen notification body shown in place of the message text when message previews are hidden")
        }
    }

    /// Whether delivered alerts must withhold sender, content, and geohash.
    ///
    /// Injected rather than read from the preference directly so tests state
    /// which behavior they are asserting instead of inheriting whatever the
    /// shared preference happens to hold when they run.
    private let hidePreviewsProvider: () -> Bool

    private var hidePreviews: Bool {
        hidePreviewsProvider()
    }

    /// Whether unsolicited nearby-peer alerts should be suppressed because
    /// Stealth Mode is active. Injected for test isolation alongside `hidePreviewsProvider`.
    private let isStealthModeProvider: () -> Bool

    private var isStealthMode: Bool {
        isStealthModeProvider()
    }

    private let isRunningTestsProvider: () -> Bool
    private let dependencies: Dependencies
    private let postGeneration: NotificationPostGeneration
    private let nearbyGeneration: NotificationPostGeneration
    private let nowProvider: () -> Date
    private let soundThrottleSeconds: TimeInterval
    private let lastSoundAtByThread = Mutex<[String: Date]>([:])

    /// Returns true if running in test environment (XCTest, Swift Testing, or CI)
    private var isRunningTests: Bool {
        isRunningTestsProvider()
    }

    private init() {
        let postGeneration = NotificationPostGeneration()
        let nearbyGeneration = NotificationPostGeneration()
        self.postGeneration = postGeneration
        self.nearbyGeneration = nearbyGeneration
        self.hidePreviewsProvider = { NotificationPrivacySettings.hideMessagePreviews }
        self.isStealthModeProvider = { PrivacyModeSettings.currentMode() == .stealth }
        self.isRunningTestsProvider = { TestEnvironment.isRunningTests }
        self.dependencies = TestEnvironment.isRunningTests
            ? .noop
            : .system(generation: postGeneration, nearbyGeneration: nearbyGeneration)
        self.nowProvider = Date.init
        self.soundThrottleSeconds = Self.defaultSoundThrottleSeconds
    }

    internal init(
        isRunningTestsProvider: @escaping () -> Bool = { TestEnvironment.isRunningTests },
        dependencies: Dependencies = .noop,
        postGeneration: NotificationPostGeneration = NotificationPostGeneration(),
        nearbyGeneration: NotificationPostGeneration = NotificationPostGeneration(),
        hidePreviewsProvider: @escaping () -> Bool = { NotificationPrivacySettings.hideMessagePreviews },
        isStealthModeProvider: @escaping () -> Bool = { PrivacyModeSettings.currentMode() == .stealth },
        nowProvider: @escaping () -> Date = Date.init,
        soundThrottleSeconds: TimeInterval = NotificationService.defaultSoundThrottleSeconds
    ) {
        self.isRunningTestsProvider = isRunningTestsProvider
        self.dependencies = dependencies
        self.postGeneration = postGeneration
        self.nearbyGeneration = nearbyGeneration
        self.hidePreviewsProvider = hidePreviewsProvider
        self.isStealthModeProvider = isStealthModeProvider
        self.nowProvider = nowProvider
        self.soundThrottleSeconds = soundThrottleSeconds
    }

    /// Panic-wipe hook: invalidates any in-flight posts and removes all delivered
    /// and pending local notifications from Notification Center so sender names,
    /// previews, and routing metadata cannot linger after a wipe. Removal, not
    /// erasure — the system's own record of shown alerts is outside the app's reach.
    func clearAllNotificationsForPanic() {
        guard !isRunningTests else { return }
        // Invalidate first so a post finishing concurrently takes itself back out.
        postGeneration.invalidate()
        nearbyGeneration.invalidate()
        lastSoundAtByThread.withLock { $0.removeAll(keepingCapacity: false) }
        dependencies.removeAllPending()
        dependencies.removeAllDelivered()
    }

    /// Stealth-mode hook: fences any in-flight `"network-available"` post and
    /// removes pending/delivered alerts by fixed identifier (also covering legacy
    /// 1.x nearby alerts that predated `nearbyThreadID`).
    func clearNearbyNotificationsForStealth() {
        guard !isRunningTests else { return }
        // Invalidate first so an in-flight nearby post removes itself after `add`.
        nearbyGeneration.invalidate()
        dependencies.removeNotificationsByIDs([Self.nearbyNotificationID])
    }

    /// Privacy-switch hook (Stealth Mode on, previews hidden, local history
    /// off). Alerts delivered before the switch can show names and message
    /// text that the new setting hides, so all of them go, and a post still on
    /// its way takes itself back out. Removal, not erasure, as for a panic wipe.
    func clearAllNotificationsForPrivacyChange() {
        clearAllNotificationsForPanic()
    }

    func removeDeliveredNotifications(forThreadIdentifiers threadIdentifiers: Set<String>) {
        guard !isRunningTests, !threadIdentifiers.isEmpty else { return }
        dependencies.removeDeliveredForThreads(threadIdentifiers)
    }

    /// Removes the delivered alerts that are past the disappearing timer of
    /// their conversation.
    func removeDeliveredNotifications(pastTimers expiries: [DeliveredAlertExpiry]) {
        guard !isRunningTests, !expiries.isEmpty else { return }
        dependencies.removeDeliveredPastTimers(expiries)
    }

    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
        guard !isRunningTests, !identifiers.isEmpty else { return }
        dependencies.removeNotificationsByIDs(identifiers)
    }

    func requestAuthorization() {
        guard !isRunningTests else { return }
        registerCategories()
        dependencies.requestAuthorization([.alert, .sound]) { _, _ in }
    }

    func registerCategories() {
        guard !isRunningTests else { return }
        // Require device authentication so a locked device cannot transmit
        // onto the local mesh when someone taps Wave from the lock screen.
        let wave = UNNotificationAction(
            identifier: Self.waveActionID,
            title: String(localized: "notification.action.wave", comment: "Title of the notification action button that sends a friendly wave back to a nearby person"),
            options: [.authenticationRequired]
        )
        let nearby = UNNotificationCategory(
            identifier: Self.nearbyCategoryID,
            actions: [wave],
            intentIdentifiers: [],
            options: []
        )
        dependencies.setCategories([nearby])
    }

    func sendLocalNotification(
        title: String,
        body: String,
        identifier: String,
        userInfo: [String: Any]? = nil,
        interruptionLevel: UNNotificationInterruptionLevel = .active,
        categoryIdentifier: String? = nil,
        threadIdentifier: String? = nil,
        silent: Bool = false
    ) {
        guard !isRunningTests else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = shouldPlaySound(forThreadIdentifier: threadIdentifier, silent: silent) ? .default : nil
        content.interruptionLevel = interruptionLevel
        if let categoryIdentifier = categoryIdentifier {
            content.categoryIdentifier = categoryIdentifier
        }
        if let threadIdentifier = threadIdentifier {
            content.threadIdentifier = threadIdentifier
        }

        if let userInfo = userInfo {
            content.userInfo = userInfo
        }

        let request = UNNotificationRequest(
            identifier: identifier,
            content: content,
            trigger: nil // Deliver immediately
        )

        dependencies.deliver(request)
    }

    func sendMentionNotification(
        from sender: String,
        message: String,
        channel: ChannelID = .mesh
    ) {
        let title = hidePreviews
            ? Redacted.mentionTitle
            : String(
                format: String(
                    localized: "notification.mention.title",
                    defaultValue: "🫵 You were mentioned by %@",
                    comment: "Notification title when mentioned in a public chat; placeholder is the sender nickname"
                ),
                locale: .current,
                sender
            )
        let body = hidePreviews ? Redacted.body : MessageInteractionCodec.formattedPreview(for: message)
        let identifier = "mention-\(UUID().uuidString)"

        let userInfo: [String: Any]
        let threadIdentifier: String
        switch channel {
        case .mesh:
            userInfo = ["target": Self.nearbyTargetValue]
            threadIdentifier = Self.meshMentionsThreadID
        case .location(let geohashChannel):
            let geohash = geohashChannel.geohash
            userInfo = ["deeplink": "bitchat://geohash/\(geohash)"]
            threadIdentifier = hidePreviews ? Self.redactedGeohashThreadID : Self.geohashThreadID(for: geohash)
        }

        sendLocalNotification(
            title: title,
            body: body,
            identifier: identifier,
            userInfo: userInfo,
            interruptionLevel: .timeSensitive,
            threadIdentifier: threadIdentifier
        )
    }

    func sendPrivateMessageNotification(
        from sender: String,
        message: String,
        peerID: PeerID,
        threadKey: String? = nil,
        isCatchUp: Bool = false,
        forceRedact: Bool = false
    ) {
        let shouldRedact = hidePreviews || forceRedact
        let title = shouldRedact
            ? Redacted.directMessageTitle
            : String(
                format: String(
                    localized: "notification.dm.title",
                    defaultValue: "🔒 DM from %@",
                    comment: "Notification title for a received direct message; placeholder is the sender nickname"
                ),
                locale: .current,
                sender
            )
        let body = shouldRedact ? Redacted.body : MessageInteractionCodec.formattedPreview(for: message)
        let canonicalThreadID = Self.directThreadID(for: threadKey ?? peerID.id)
        let threadIdentifier = shouldRedact ? Self.redactedPrivateThreadID : canonicalThreadID
        // Coalesce offline catch-up bursts (e.g. Nostr reconnect replay) into
        // one updatable notification per thread instead of stacking N banners.
        let identifier = isCatchUp
            ? "private-catchup-\(canonicalThreadID)"
            : "private-\(UUID().uuidString)"
        // Routing payload, not display copy: `userInfo` never reaches the lock
        // screen, and the conversation to open still has to be identifiable.
        let userInfo = ["peerID": peerID.id]

        sendLocalNotification(
            title: title,
            body: body,
            identifier: identifier,
            userInfo: userInfo,
            interruptionLevel: .timeSensitive,
            threadIdentifier: threadIdentifier
        )
    }

    func sendGroupMessageNotification(
        from sender: String,
        groupName: String,
        message: String,
        groupPeerID: PeerID,
        isCatchUp: Bool = false,
        forceRedact: Bool = false
    ) {
        let shouldRedact = hidePreviews || forceRedact
        let title = shouldRedact
            ? Redacted.groupMessageTitle
            : String(
                format: String(
                    localized: "notification.group.title",
                    defaultValue: "💬 %@ in %@",
                    comment: "Notification title for a received group message; placeholders are the sender nickname and group name"
                ),
                locale: .current,
                sender,
                groupName
            )
        let body = shouldRedact ? Redacted.body : MessageInteractionCodec.formattedPreview(for: message)
        let canonicalThreadID = Self.groupThreadID(for: groupPeerID)
        let threadIdentifier = shouldRedact ? Self.redactedPrivateThreadID : canonicalThreadID
        let identifier = isCatchUp
            ? "private-catchup-\(canonicalThreadID)"
            : "private-\(UUID().uuidString)"
        let userInfo = ["peerID": groupPeerID.id]

        sendLocalNotification(
            title: title,
            body: body,
            identifier: identifier,
            userInfo: userInfo,
            interruptionLevel: .timeSensitive,
            threadIdentifier: threadIdentifier
        )
    }

    func sendGroupInviteNotification(
        groupName: String,
        notice: String,
        groupPeerID: PeerID,
        forceRedact: Bool = false
    ) {
        let shouldRedact = hidePreviews || forceRedact
        let title = shouldRedact
            ? Redacted.groupInviteTitle
            : String(
                format: String(
                    localized: "notification.group_invite.title",
                    defaultValue: "👥 Added to %@",
                    comment: "Notification title when added to a private group; placeholder is the group name"
                ),
                locale: .current,
                groupName
            )
        let body = shouldRedact ? Redacted.body : notice
        let threadIdentifier = shouldRedact ? Self.redactedPrivateThreadID : Self.groupThreadID(for: groupPeerID)
        let identifier = "private-group-invite-\(groupPeerID.id)"
        let userInfo = ["peerID": groupPeerID.id]

        sendLocalNotification(
            title: title,
            body: body,
            identifier: identifier,
            userInfo: userInfo,
            interruptionLevel: .timeSensitive,
            threadIdentifier: threadIdentifier
        )
    }

    // Geohash public chat notification with deep link to a specific geohash
    func sendGeohashActivityNotification(geohash: String, titlePrefix: String = "#", bodyPreview: String) {
        // The geohash itself is location data, so hiding previews withholds it
        // from the alert while leaving the deep link intact for the tap.
        let title = hidePreviews ? Redacted.geohashActivityTitle : "\(titlePrefix)\(geohash)"
        let body = hidePreviews ? Redacted.body : bodyPreview
        let identifier = "geo-activity-\(geohash)-\(Date().timeIntervalSince1970)"
        let deeplink = "bitchat://geohash/\(geohash)"
        let userInfo: [String: Any] = ["deeplink": deeplink]
        sendLocalNotification(
            title: title,
            body: body,
            identifier: identifier,
            userInfo: userInfo,
            interruptionLevel: .active,
            threadIdentifier: hidePreviews ? Self.redactedGeohashThreadID : Self.geohashThreadID(for: geohash)
        )
    }

    func sendVerificationNotification(
        title: String,
        body: String,
        identifier: String,
        peerID: PeerID? = nil
    ) {
        let resolvedTitle = hidePreviews ? Redacted.verificationTitle : title
        let resolvedBody = hidePreviews ? Redacted.body : body
        let userInfo: [String: Any]? = peerID.map { ["peerID": $0.id, Self.verificationAlertKey: true] }
        let threadIdentifier: String? = peerID.map {
            hidePreviews ? Self.redactedPrivateThreadID : Self.verificationThreadID(for: $0)
        }
        sendLocalNotification(
            title: resolvedTitle,
            body: resolvedBody,
            identifier: identifier,
            userInfo: userInfo,
            interruptionLevel: .active,
            threadIdentifier: threadIdentifier
        )
    }

    func sendNetworkAvailableNotification(peerCount: Int) {
        // Suppress unsolicited proximity alerts in Stealth Mode so a nearby BLE
        // advertiser cannot light up a locked screen with "bitchat" without
        // sending a message.
        guard !isStealthMode else { return }

        let title = String(localized: "notification.nearby.title", defaultValue: "👥 bitchatters nearby!", comment: "Title of the local notification when mesh peers come into range")
        let body = peerCount == 1
            ? String(localized: "notification.nearby.body_one", defaultValue: "1 person around", comment: "Body of the nearby notification for exactly one peer")
            : String(format: String(localized: "notification.nearby.body_many", defaultValue: "%lld people around", comment: "Body of the nearby notification; placeholder is the peer count"), locale: .current, peerCount)
        // Fixed identifier prevents stacking duplicate nearby banners, but
        // clear any previously delivered/pending banner first so iOS raises a
        // fresh alert (screen wake, banner, and sound) instead of silently
        // updating an old un-dismissed entry in Notification Center.
        let identifier = Self.nearbyNotificationID
        if !isRunningTests {
            dependencies.removeNotificationsByIDs([identifier])
        }

        sendLocalNotification(
            title: title,
            body: body,
            identifier: identifier,
            userInfo: ["target": Self.nearbyTargetValue],
            interruptionLevel: .active,
            categoryIdentifier: Self.nearbyCategoryID,
            threadIdentifier: Self.nearbyThreadID
        )
    }

    private func shouldPlaySound(forThreadIdentifier threadIdentifier: String?, silent: Bool) -> Bool {
        guard !silent else { return false }
        guard let threadIdentifier, soundThrottleSeconds > 0 else { return true }
        let now = nowProvider()
        return lastSoundAtByThread.withLock { lastSoundAtByThread in
            if let last = lastSoundAtByThread[threadIdentifier],
               now.timeIntervalSince(last) < soundThrottleSeconds {
                return false
            }
            if lastSoundAtByThread.count >= Self.maxTrackedSoundThreads {
                let expiredKeys = lastSoundAtByThread.compactMap { key, timestamp in
                    now.timeIntervalSince(timestamp) >= soundThrottleSeconds ? key : nil
                }
                for key in expiredKeys {
                    lastSoundAtByThread.removeValue(forKey: key)
                }
                if lastSoundAtByThread.count >= Self.maxTrackedSoundThreads,
                   let oldestKey = lastSoundAtByThread.min(by: { $0.value < $1.value })?.key {
                    lastSoundAtByThread.removeValue(forKey: oldestKey)
                }
            }
            lastSoundAtByThread[threadIdentifier] = now
            return true
        }
    }
}
