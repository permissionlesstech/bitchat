import XCTest
@preconcurrency import UserNotifications
import BitFoundation
@testable import bitchat

final class NotificationServiceTests: XCTestCase {
    func test_requestAuthorization_skipsWhenRunningTests() {
        var requestCallCount = 0
        var deps = NotificationService.Dependencies.noop
        deps.requestAuthorization = { _, completion in
            requestCallCount += 1
            completion(true, nil)
        }
        let service = NotificationService(
            isRunningTestsProvider: { true },
            dependencies: deps
        )

        service.requestAuthorization()

        XCTAssertEqual(requestCallCount, 0)
    }

    func test_requestAuthorization_requestsAlertAndSoundPermissionsWithoutBadgeAndSecuresWaveAction() {
        var requestCallCount = 0
        var lastOptions: UNAuthorizationOptions?
        var registeredCategories: Set<UNNotificationCategory> = []
        var deps = NotificationService.Dependencies.noop
        deps.requestAuthorization = { options, completion in
            requestCallCount += 1
            lastOptions = options
            completion(true, nil)
        }
        deps.setCategories = { categories in
            registeredCategories = categories
        }
        let service = NotificationService(
            isRunningTestsProvider: { false },
            dependencies: deps
        )

        service.requestAuthorization()

        XCTAssertEqual(requestCallCount, 1)
        XCTAssertEqual(lastOptions, [.alert, .sound])
        let nearbyCategory = registeredCategories.first { $0.identifier == NotificationService.nearbyCategoryID }
        let waveAction = nearbyCategory?.actions.first { $0.identifier == NotificationService.waveActionID }
        XCTAssertNotNil(waveAction)
        XCTAssertTrue(waveAction?.options.contains(.authenticationRequired) == true)
    }

    func test_sendLocalNotification_buildsImmediateRequestWithUserInfo() {
        var requests: [UNNotificationRequest] = []
        var deps = NotificationService.Dependencies.noop
        deps.deliver = { requests.append($0) }
        let service = NotificationService(
            isRunningTestsProvider: { false },
            dependencies: deps
        )

        service.sendLocalNotification(
            title: "Hello",
            body: "World",
            identifier: "custom-id",
            userInfo: ["peerID": "abcd"],
            interruptionLevel: .timeSensitive
        )

        let request = requests.singleValue
        XCTAssertEqual(request?.identifier, "custom-id")
        XCTAssertEqual(request?.content.title, "Hello")
        XCTAssertEqual(request?.content.body, "World")
        XCTAssertEqual(request?.content.userInfo["peerID"] as? String, "abcd")
        XCTAssertEqual(request?.content.interruptionLevel, .timeSensitive)
        XCTAssertNil(request?.trigger)
    }

    /// Previews shown: the opt-in behavior. Stated explicitly rather than
    /// inherited from the shared preference, which now defaults to hidden.
    func test_sendPrivateMessageNotification_populatesPeerMetadata() {
        var requests: [UNNotificationRequest] = []
        var deps = NotificationService.Dependencies.noop
        deps.deliver = { requests.append($0) }
        let service = NotificationService(
            isRunningTestsProvider: { false },
            dependencies: deps,
            hidePreviewsProvider: { false }
        )
        let peerID = PeerID(str: "deadbeefdeadbeef")

        service.sendPrivateMessageNotification(from: "Alice", message: "hi", peerID: peerID)

        let request = requests.singleValue
        XCTAssertEqual(request?.content.title, "🔒 DM from Alice")
        XCTAssertEqual(request?.content.body, "hi")
        XCTAssertEqual(request?.content.userInfo["peerID"] as? String, peerID.id)
        XCTAssertEqual(request?.content.userInfo.count, 1)
        XCTAssertEqual(request?.content.interruptionLevel, .timeSensitive)
        XCTAssertEqual(request?.content.threadIdentifier, NotificationService.directThreadID(for: peerID.id))
    }

    func test_sendPrivateMessageNotification_formatsMediaAndReactions() {
        var requests: [UNNotificationRequest] = []
        var deps = NotificationService.Dependencies.noop
        deps.deliver = { requests.append($0) }
        let service = NotificationService(
            isRunningTestsProvider: { false },
            dependencies: deps,
            hidePreviewsProvider: { false }
        )
        let peerID = PeerID(str: "deadbeefdeadbeef")

        service.sendPrivateMessageNotification(
            from: "Lulose",
            message: "[voice] 0D84B302-F93A-45D5-986A-CE9196C.m4a",
            peerID: peerID
        )
        service.sendPrivateMessageNotification(
            from: "Lulose",
            message: "[react:7831339C:❤️]",
            peerID: peerID
        )

        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].content.body, "Voice message")
        XCTAssertEqual(requests[1].content.body, "Reacted ❤️")
    }

    /// Previews hidden: the default. The routing payload has to survive
    /// redaction, or tapping the alert would not open the conversation.
    func test_sendPrivateMessageNotification_withPreviewsHidden_keepsRoutingButDropsContent() {
        var requests: [UNNotificationRequest] = []
        var deps = NotificationService.Dependencies.noop
        deps.deliver = { requests.append($0) }
        let service = NotificationService(
            isRunningTestsProvider: { false },
            dependencies: deps,
            hidePreviewsProvider: { true }
        )
        let peerID = PeerID(str: "deadbeefdeadbeef")

        service.sendPrivateMessageNotification(from: "Alice", message: "hi", peerID: peerID)

        let request = requests.singleValue
        XCTAssertFalse(request?.content.title.contains("Alice") ?? true)
        XCTAssertFalse(request?.content.body.contains("hi") ?? true)
        XCTAssertFalse(request?.content.title.isEmpty ?? true)
        XCTAssertEqual(request?.content.threadIdentifier, NotificationService.redactedPrivateThreadID)
        XCTAssertEqual(request?.content.userInfo["peerID"] as? String, peerID.id)
        XCTAssertEqual(request?.content.userInfo.count, 1)
    }

    func test_wrapperNotifications_setExpectedIdentifiersAndDeepLinks() {
        var requests: [UNNotificationRequest] = []
        var deps = NotificationService.Dependencies.noop
        deps.deliver = { requests.append($0) }
        let service = NotificationService(
            isRunningTestsProvider: { false },
            dependencies: deps,
            hidePreviewsProvider: { false },
            isStealthModeProvider: { false }
        )

        service.sendGeohashActivityNotification(geohash: "87yv", bodyPreview: "Someone is here")
        service.sendNetworkAvailableNotification(peerCount: 2)

        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].content.userInfo["deeplink"] as? String, "bitchat://geohash/87yv")
        XCTAssertTrue(requests[0].identifier.hasPrefix("geo-activity-87yv-"))
        XCTAssertEqual(requests[0].content.threadIdentifier, NotificationService.geohashThreadID(for: "87yv"))
        XCTAssertEqual(requests[0].content.interruptionLevel, .active)
        XCTAssertEqual(requests[1].identifier, "network-available")
        XCTAssertEqual(requests[1].content.interruptionLevel, .active)
        XCTAssertEqual(requests[1].content.userInfo["target"] as? String, NotificationService.nearbyTargetValue)
        XCTAssertEqual(requests[1].content.threadIdentifier, NotificationService.nearbyThreadID)
        XCTAssertEqual(requests[1].content.body, "2 people around")
    }

    func test_clearAllNotificationsForPanic_clearsPendingAndDelivered() {
        var removePendingCalls = 0
        var removeDeliveredCalls = 0
        var deps = NotificationService.Dependencies.noop
        deps.removeAllPending = { removePendingCalls += 1 }
        deps.removeAllDelivered = { removeDeliveredCalls += 1 }
        let service = NotificationService(
            isRunningTestsProvider: { false },
            dependencies: deps
        )

        service.clearAllNotificationsForPanic()

        XCTAssertEqual(removePendingCalls, 1)
        XCTAssertEqual(removeDeliveredCalls, 1)
    }

    func test_clearAllNotificationsForPanic_skipsWhenRunningTests() {
        var removePendingCalls = 0
        var removeDeliveredCalls = 0
        var deps = NotificationService.Dependencies.noop
        deps.removeAllPending = { removePendingCalls += 1 }
        deps.removeAllDelivered = { removeDeliveredCalls += 1 }
        let service = NotificationService(
            isRunningTestsProvider: { true },
            dependencies: deps
        )

        service.clearAllNotificationsForPanic()

        XCTAssertEqual(removePendingCalls, 0)
        XCTAssertEqual(removeDeliveredCalls, 0)
    }

    func test_clearAllNotificationsForPanic_invalidatesPostsBeforeRemoving() {
        let generation = NotificationPostGeneration()
        let postedBefore = generation.current
        var stillCurrentAtRemoval: Bool?
        var deps = NotificationService.Dependencies.noop
        deps.removeAllPending = {
            stillCurrentAtRemoval = generation.isCurrent(postedBefore)
        }
        let service = NotificationService(
            isRunningTestsProvider: { false },
            dependencies: deps,
            postGeneration: generation
        )

        service.clearAllNotificationsForPanic()

        XCTAssertEqual(stillCurrentAtRemoval, false)
    }

    func test_deliver_handsTheCenterARequestNoWipeOvertook() async {
        let center = FakeNotificationCenter()
        let generation = NotificationPostGeneration()

        await NotificationService.deliver(
            Self.request("dm-1"),
            postedIn: generation.current,
            to: center,
            generation: generation
        )

        XCTAssertEqual(center.added, ["dm-1"])
        XCTAssertEqual(center.removedDelivered, [])
        XCTAssertEqual(center.removedPending, [])
    }

    func test_deliver_dropsARequestPostedBeforeAWipe() async {
        let center = FakeNotificationCenter()
        let generation = NotificationPostGeneration()
        let postedIn = generation.current
        generation.invalidate()

        await NotificationService.deliver(
            Self.request("dm-1"),
            postedIn: postedIn,
            to: center,
            generation: generation
        )

        XCTAssertEqual(center.added, [])
    }

    func test_deliver_takesBackARequestAWipeOvertakesInFlight() async {
        let center = FakeNotificationCenter()
        center.holdAdds()
        let generation = NotificationPostGeneration()
        let postedIn = generation.current

        let delivery = Self.startDelivery(
            identifier: "dm-1",
            postedIn: postedIn,
            to: center,
            generation: generation
        )
        let held = await center.waitUntilAddHeld(timeout: TestConstants.settleTimeout)
        XCTAssertTrue(held, "the center started taking the request")
        generation.invalidate()
        center.releaseHeldAdd()
        await delivery.value

        XCTAssertEqual(center.added, ["dm-1"])
        XCTAssertEqual(center.removedDelivered, ["dm-1"])
        XCTAssertEqual(center.removedPending, ["dm-1"])
    }

    func test_deliver_takesBackARequestAClearOfItsConversationOvertakesInFlight() async {
        let peerID = PeerID(str: "0011223344556677")
        let ownThread = NotificationService.directThreadID(for: peerID.id)
        let shown = UNMutableNotificationContent()
        shown.threadIdentifier = ownThread
        let redacted = UNMutableNotificationContent()
        redacted.threadIdentifier = NotificationService.redactedPrivateThreadID
        redacted.userInfo = ["peerID": peerID.id]

        for content in [shown, redacted] {
            let center = FakeNotificationCenter()
            center.holdAdds()
            let postsInFlight = NotificationPostsInFlight()
            let post = postsInFlight.begin(content)

            let delivery = Self.startDelivery(
                identifier: "dm-1",
                postedIn: 0,
                to: center,
                generation: NotificationPostGeneration(),
                post: post,
                postsInFlight: postsInFlight
            )
            let held = await center.waitUntilAddHeld(timeout: TestConstants.settleTimeout)
            XCTAssertTrue(held, "the center started taking the request")
            postsInFlight.clear(threadIdentifiers: [ownThread])
            center.releaseHeldAdd()
            await delivery.value

            XCTAssertEqual(center.added, ["dm-1"])
            XCTAssertEqual(center.removedDelivered, ["dm-1"])
            XCTAssertEqual(center.removedPending, ["dm-1"])
        }
    }

    func test_deliver_keepsARequestWhenAnotherConversationIsCleared() async {
        let content = UNMutableNotificationContent()
        content.threadIdentifier = NotificationService.directThreadID(for: "0011223344556677")
        let center = FakeNotificationCenter()
        let postsInFlight = NotificationPostsInFlight()
        let post = postsInFlight.begin(content)
        postsInFlight.clear(threadIdentifiers: [NotificationService.directThreadID(for: "8899aabbccddeeff")])

        await Self.startDelivery(
            identifier: "dm-1",
            postedIn: 0,
            to: center,
            generation: NotificationPostGeneration(),
            post: post,
            postsInFlight: postsInFlight
        ).value

        XCTAssertEqual(center.added, ["dm-1"])
        XCTAssertEqual(center.removedDelivered, [])
        // The post left the table, so the table cannot grow.
        XCTAssertFalse(postsInFlight.contains(post))
    }

    func test_deliver_dropsARequestPostedBeforeAClearOfItsConversation() async {
        let ownThread = NotificationService.directThreadID(for: "0011223344556677")
        let content = UNMutableNotificationContent()
        content.threadIdentifier = ownThread
        let center = FakeNotificationCenter()
        let postsInFlight = NotificationPostsInFlight()
        let post = postsInFlight.begin(content)
        postsInFlight.clear(threadIdentifiers: [ownThread])

        await Self.startDelivery(
            identifier: "dm-1",
            postedIn: 0,
            to: center,
            generation: NotificationPostGeneration(),
            post: post,
            postsInFlight: postsInFlight
        ).value

        XCTAssertEqual(center.added, [])
    }

    func test_clearNearbyNotificationsForStealth_invalidatesGenerationBeforeRemovingFixedID() {
        let nearbyGeneration = NotificationPostGeneration()
        let postedBefore = nearbyGeneration.current
        var stillCurrentAtRemoval: Bool?
        var removedIDs: [[String]] = []
        var deps = NotificationService.Dependencies.noop
        deps.removeNotificationsByIDs = { ids in
            stillCurrentAtRemoval = nearbyGeneration.isCurrent(postedBefore)
            removedIDs.append(ids)
        }
        let service = NotificationService(
            isRunningTestsProvider: { false },
            dependencies: deps,
            nearbyGeneration: nearbyGeneration
        )

        service.clearNearbyNotificationsForStealth()

        XCTAssertEqual(stillCurrentAtRemoval, false)
        XCTAssertEqual(removedIDs, [[NotificationService.nearbyNotificationID]])
    }

    func test_deliver_takesBackNearbyRequestWhenStealthActivationOvertakesInFlight() async {
        let center = FakeNotificationCenter()
        center.holdAdds()
        let generation = NotificationPostGeneration()
        let nearbyGeneration = NotificationPostGeneration()
        let postedIn = generation.current
        let nearbyPostedIn = nearbyGeneration.current

        let delivery = Self.startDelivery(
            identifier: NotificationService.nearbyNotificationID,
            postedIn: postedIn,
            to: center,
            generation: generation,
            nearbyPostedIn: nearbyPostedIn,
            nearbyGeneration: nearbyGeneration
        )
        let held = await center.waitUntilAddHeld(timeout: TestConstants.settleTimeout)
        XCTAssertTrue(held, "the center started taking the nearby request")
        nearbyGeneration.invalidate()
        center.releaseHeldAdd()
        await delivery.value

        XCTAssertEqual(center.added, [NotificationService.nearbyNotificationID])
        XCTAssertEqual(center.removedDelivered, [NotificationService.nearbyNotificationID])
        XCTAssertEqual(center.removedPending, [NotificationService.nearbyNotificationID])
    }

    func test_groupAndGroupInviteNotifications_populateGroupCopyRedactionAndThread() {
        var requests: [UNNotificationRequest] = []
        var deps = NotificationService.Dependencies.noop
        deps.deliver = { requests.append($0) }
        let groupPeerID = PeerID(str: "group_deadbeefdeadbeef")

        let shown = NotificationService(
            isRunningTestsProvider: { false },
            dependencies: deps,
            hidePreviewsProvider: { false }
        )
        shown.sendGroupMessageNotification(
            from: "Alice",
            groupName: "Squad",
            message: "[voice] clip.m4a",
            groupPeerID: groupPeerID
        )
        shown.sendGroupInviteNotification(
            groupName: "Squad",
            notice: "You joined Squad",
            groupPeerID: groupPeerID
        )

        let hidden = NotificationService(
            isRunningTestsProvider: { false },
            dependencies: deps,
            hidePreviewsProvider: { true }
        )
        hidden.sendGroupMessageNotification(
            from: "Alice",
            groupName: "Squad",
            message: "secret",
            groupPeerID: groupPeerID
        )

        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requests[0].content.title, "💬 Alice in Squad")
        XCTAssertEqual(requests[0].content.body, "Voice message")
        XCTAssertEqual(requests[0].content.interruptionLevel, .timeSensitive)
        XCTAssertEqual(requests[0].content.threadIdentifier, NotificationService.groupThreadID(for: groupPeerID))
        XCTAssertEqual(requests[0].content.userInfo["peerID"] as? String, groupPeerID.id)

        XCTAssertEqual(requests[1].content.title, "👥 Added to Squad")
        XCTAssertEqual(requests[1].content.body, "You joined Squad")
        XCTAssertEqual(requests[1].content.interruptionLevel, .timeSensitive)

        XCTAssertFalse(requests[2].content.title.contains("Alice"))
        XCTAssertFalse(requests[2].content.title.contains("Squad"))
        XCTAssertFalse(requests[2].content.body.contains("secret"))
        XCTAssertEqual(requests[2].content.threadIdentifier, NotificationService.redactedPrivateThreadID)
    }

    func test_mentionNotifications_attachChannelRoutingAndTimeSensitiveLevel() {
        var requests: [UNNotificationRequest] = []
        var deps = NotificationService.Dependencies.noop
        deps.deliver = { requests.append($0) }
        let service = NotificationService(
            isRunningTestsProvider: { false },
            dependencies: deps,
            hidePreviewsProvider: { false }
        )

        service.sendMentionNotification(from: "Alice", message: "hey @me", channel: .mesh)
        service.sendMentionNotification(
            from: "Bob#1234",
            message: "hey @me#5678",
            channel: .location(GeohashChannel(level: .city, geohash: "u4pru"))
        )

        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].content.userInfo["target"] as? String, NotificationService.nearbyTargetValue)
        XCTAssertEqual(requests[0].content.threadIdentifier, NotificationService.meshMentionsThreadID)
        XCTAssertEqual(requests[0].content.interruptionLevel, .timeSensitive)

        XCTAssertEqual(requests[1].content.userInfo["deeplink"] as? String, "bitchat://geohash/u4pru")
        XCTAssertEqual(requests[1].content.threadIdentifier, NotificationService.geohashThreadID(for: "u4pru"))
        XCTAssertEqual(requests[1].content.interruptionLevel, .timeSensitive)
    }

    func test_catchUpAndSoundThrottling_coalescesThreadAndSilencesRapidBursts() {
        var requests: [UNNotificationRequest] = []
        var now = Date(timeIntervalSince1970: 1_000)
        var deps = NotificationService.Dependencies.noop
        deps.deliver = { requests.append($0) }
        let service = NotificationService(
            isRunningTestsProvider: { false },
            dependencies: deps,
            hidePreviewsProvider: { false },
            nowProvider: { now },
            soundThrottleSeconds: 3.0
        )
        let peerID = PeerID(str: "deadbeefdeadbeef")

        service.sendPrivateMessageNotification(from: "Alice", message: "one", peerID: peerID, threadKey: "fp-alice", isCatchUp: true)
        now.addTimeInterval(1.0)
        service.sendPrivateMessageNotification(from: "Alice", message: "two", peerID: peerID, threadKey: "fp-alice", isCatchUp: true)
        now.addTimeInterval(5.0)
        service.sendPrivateMessageNotification(from: "Alice", message: "three", peerID: peerID, threadKey: "fp-alice", isCatchUp: false)

        XCTAssertEqual(requests.count, 3)
        // Catch-up messages share one updatable identifier per thread.
        XCTAssertEqual(requests[0].identifier, requests[1].identifier)
        XCTAssertNotEqual(requests[2].identifier, requests[1].identifier)
        // Sound plays on first, is throttled on second (1s later), and plays again on third (5s later).
        XCTAssertNotNil(requests[0].content.sound)
        XCTAssertNil(requests[1].content.sound)
        XCTAssertNotNil(requests[2].content.sound)
    }

    func test_removeDeliveredNotificationsForThreadIdentifiers_delegatesToCenter() {
        var cleared: [Set<String>] = []
        var deps = NotificationService.Dependencies.noop
        deps.removeDeliveredForThreads = { cleared.append($0) }
        let service = NotificationService(
            isRunningTestsProvider: { false },
            dependencies: deps
        )

        service.removeDeliveredNotifications(forThreadIdentifiers: ["dm-abc", "verify-abc"])
        service.removeDeliveredNotifications(forThreadIdentifiers: [])

        XCTAssertEqual(cleared, [["dm-abc", "verify-abc"]])
    }

    func test_verificationNotification_withPeerID_populatesRoutingAndThread() {
        var requests: [UNNotificationRequest] = []
        var deps = NotificationService.Dependencies.noop
        deps.deliver = { requests.append($0) }
        let service = NotificationService(
            isRunningTestsProvider: { false },
            dependencies: deps,
            hidePreviewsProvider: { false }
        )
        let peerID = PeerID(str: "0011223344556677")

        service.sendVerificationNotification(title: "Verified", body: "You verified Alice", identifier: "verify-1", peerID: peerID)

        let req = requests.singleValue
        XCTAssertEqual(req?.content.userInfo["peerID"] as? String, peerID.id)
        XCTAssertEqual(req?.content.threadIdentifier, NotificationService.verificationThreadID(for: peerID))
    }

    func test_redactedVerificationNotification_isClearedOnlyWithItsOwnThread() {
        var requests: [UNNotificationRequest] = []
        var deps = NotificationService.Dependencies.noop
        deps.deliver = { requests.append($0) }
        let service = NotificationService(
            isRunningTestsProvider: { false },
            dependencies: deps,
            hidePreviewsProvider: { true }
        )
        let peerID = PeerID(str: "0011223344556677")
        service.sendVerificationNotification(title: "Verified", body: "You verified Alice", identifier: "verify-1", peerID: peerID)
        service.sendPrivateMessageNotification(from: "Alice", message: "hi", peerID: peerID)
        XCTAssertEqual(requests.count, 2)

        func areCleared(by threads: Set<String>) -> [Bool] {
            requests.map { NotificationService.matchesClearedThreads(content: $0.content, threadIdentifiers: threads) }
        }
        let messageThread = NotificationService.directThreadID(for: peerID.id)
        let verificationThread = NotificationService.verificationThreadID(for: peerID)
        // An expired timer clears only the message thread.
        XCTAssertEqual(areCleared(by: [messageThread]), [false, true])
        XCTAssertEqual(areCleared(by: [messageThread, verificationThread]), [true, true])
    }

    func test_sendNetworkAvailableNotification_suppressedInStealthModeWhileMessagesStillNotify() {
        var requests: [UNNotificationRequest] = []
        var deps = NotificationService.Dependencies.noop
        deps.deliver = { requests.append($0) }
        let service = NotificationService(
            isRunningTestsProvider: { false },
            dependencies: deps,
            hidePreviewsProvider: { true },
            isStealthModeProvider: { true }
        )

        service.sendNetworkAvailableNotification(peerCount: 3)
        XCTAssertTrue(requests.isEmpty)

        // Direct messages still deliver (redacted) when someone actually writes.
        service.sendPrivateMessageNotification(
            from: "Alice",
            message: "here",
            peerID: PeerID(str: "0011223344556677")
        )
        XCTAssertEqual(requests.count, 1)
        XCTAssertFalse(requests[0].content.title.contains("Alice"))
    }

    func test_sendNetworkAvailableNotification_deliversInEverydayModeEvenWithHiddenPreviews() {
        var requests: [UNNotificationRequest] = []
        var deps = NotificationService.Dependencies.noop
        deps.deliver = { requests.append($0) }
        let service = NotificationService(
            isRunningTestsProvider: { false },
            dependencies: deps,
            hidePreviewsProvider: { true },
            isStealthModeProvider: { false }
        )

        service.sendNetworkAvailableNotification(peerCount: 1)

        let req = requests.singleValue
        XCTAssertEqual(req?.identifier, "network-available")
        XCTAssertEqual(req?.content.threadIdentifier, NotificationService.nearbyThreadID)
        XCTAssertEqual(req?.content.body, "1 person around")
    }

    func test_sendNetworkAvailableNotification_clearsPriorBannerBeforeDeliveringFreshRequest() {
        var events: [String] = []
        var deps = NotificationService.Dependencies.noop
        deps.removeNotificationsByIDs = { ids in
            events.append("remove:\(ids.joined(separator: ","))")
        }
        deps.deliver = { req in
            events.append("deliver:\(req.identifier)")
        }

        let everyday = NotificationService(
            isRunningTestsProvider: { false },
            dependencies: deps,
            isStealthModeProvider: { false }
        )
        everyday.sendNetworkAvailableNotification(peerCount: 2)
        XCTAssertEqual(events, [
            "remove:\(NotificationService.nearbyNotificationID)",
            "deliver:\(NotificationService.nearbyNotificationID)"
        ])

        events.removeAll()
        let stealth = NotificationService(
            isRunningTestsProvider: { false },
            dependencies: deps,
            isStealthModeProvider: { true }
        )
        stealth.sendNetworkAvailableNotification(peerCount: 2)
        XCTAssertTrue(events.isEmpty)
    }

    private static func request(_ identifier: String) -> UNNotificationRequest {
        UNNotificationRequest(identifier: identifier, content: UNMutableNotificationContent(), trigger: nil)
    }

    private static func startDelivery(
        identifier: String,
        postedIn: UInt,
        to center: FakeNotificationCenter,
        generation: NotificationPostGeneration,
        nearbyPostedIn: UInt? = nil,
        nearbyGeneration: NotificationPostGeneration? = nil,
        post: UUID? = nil,
        postsInFlight: NotificationPostsInFlight? = nil
    ) -> Task<Void, Never> {
        Task.detached {
            await NotificationService.deliver(
                NotificationServiceTests.request(identifier),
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
}

private final class FakeNotificationCenter: NotificationCenterPosting, @unchecked Sendable {
    private let lock = NSLock()
    private var addedIDs: [String] = []
    private var removedDeliveredIDs: [String] = []
    private var removedPendingIDs: [String] = []
    private var shouldHoldAdds = false
    private var didHoldAdd = false
    private var heldAdd: CheckedContinuation<Void, Never>?

    var added: [String] { lock.withLock { addedIDs } }
    var removedDelivered: [String] { lock.withLock { removedDeliveredIDs } }
    var removedPending: [String] { lock.withLock { removedPendingIDs } }

    func holdAdds() {
        lock.withLock {
            shouldHoldAdds = true
            didHoldAdd = false
        }
    }

    func waitUntilAddHeld(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !lock.withLock({ didHoldAdd }) && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
        return lock.withLock { didHoldAdd }
    }

    func releaseHeldAdd() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            defer { heldAdd = nil }
            return heldAdd
        }
        continuation?.resume()
    }

    func add(_ request: UNNotificationRequest) async throws {
        if lock.withLock({ shouldHoldAdds }) {
            await withCheckedContinuation { continuation in
                lock.withLock {
                    heldAdd = continuation
                    didHoldAdd = true
                }
            }
        }
        lock.withLock { addedIDs.append(request.identifier) }
    }

    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
        lock.withLock { removedDeliveredIDs += identifiers }
    }

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        lock.withLock { removedPendingIDs += identifiers }
    }
}

private extension Array {
    var singleValue: Element? {
        count == 1 ? self[0] : nil
    }
}
