import BitFoundation
import Foundation
import Testing
import UserNotifications
@testable import bitchat

/// Lock-screen notifications used to carry the DM body and the sender's
/// nickname verbatim, and the geohash in the title, so a locked phone lying on
/// a table narrated conversations to anyone looking at it. These cover the
/// redaction that is now the default.
///
/// The preference is injected rather than written to shared preferences. These
/// run in the same process as `NotificationServiceTests`, and mutating the
/// global store made whichever ran second depend on the other's cleanup — which
/// passed locally and failed in CI.
struct NotificationRedactionTests {
    private final class RecordingDeliverer {
        var requests: [UNNotificationRequest] = []
    }

    private func makeService(
        hidePreviews: Bool
    ) -> (NotificationService, RecordingDeliverer) {
        let deliverer = RecordingDeliverer()
        var deps = NotificationService.Dependencies.noop
        deps.deliver = { deliverer.requests.append($0) }
        let service = NotificationService(
            isRunningTestsProvider: { false },
            dependencies: deps,
            hidePreviewsProvider: { hidePreviews }
        )
        return (service, deliverer)
    }

    private func isolatedDefaults() -> UserDefaults {
        UserDefaults(suiteName: "bitchat.tests.notifications.\(UUID().uuidString)")!
    }

    @Test func previewsAreHiddenByDefault() {
        // A fresh install must start quiet rather than opt-in quiet.
        #expect(NotificationPrivacySettings.hideMessagePreviews(in: isolatedDefaults()))
    }

    @Test func theSettingRoundTrips() {
        let defaults = isolatedDefaults()

        NotificationPrivacySettings.setHideMessagePreviews(false, in: defaults)
        #expect(!NotificationPrivacySettings.hideMessagePreviews(in: defaults))

        // Panic wipe restores the safe default rather than the last choice.
        NotificationPrivacySettings.reset(in: defaults)
        #expect(NotificationPrivacySettings.hideMessagePreviews(in: defaults))
    }

    @Test func redactedDirectMessageWithholdsSenderAndBody() throws {
        let (service, deliverer) = makeService(hidePreviews: true)

        service.sendPrivateMessageNotification(
            from: "alice",
            message: "meet at the north gate",
            peerID: PeerID(str: "00112233445566ff"),
            forceRedact: false
        )

        let content = try #require(deliverer.requests.first).content
        #expect(!content.title.contains("alice"))
        #expect(!content.body.contains("north gate"))
        #expect(!content.title.isEmpty)
        // Still routable: userInfo is never rendered on the lock screen.
        #expect(content.userInfo["peerID"] as? String == "00112233445566ff")
    }

    @Test func redactedMentionWithholdsSenderAndBody() throws {
        let (service, deliverer) = makeService(hidePreviews: true)

        service.sendMentionNotification(from: "bob", message: "regroup now")

        let content = try #require(deliverer.requests.first).content
        #expect(!content.title.contains("bob"))
        #expect(!content.body.contains("regroup"))
    }

    @Test func redactedGeohashActivityWithholdsTheGeohash() throws {
        let (service, deliverer) = makeService(hidePreviews: true)

        service.sendGeohashActivityNotification(
            geohash: "u4pruyd",
            bodyPreview: "someone said something"
        )

        let content = try #require(deliverer.requests.first).content
        #expect(!content.title.contains("u4pruyd"))
        #expect(!content.body.contains("someone said"))
        // The deep link still carries it: tapping must land in the channel.
        #expect(content.userInfo["deeplink"] as? String == "bitchat://geohash/u4pruyd")
    }

    @Test func previewsShownWhenTheSettingIsOff() {
        let (service, deliverer) = makeService(hidePreviews: false)

        service.sendPrivateMessageNotification(
            from: "alice",
            message: "meet at the north gate",
            peerID: PeerID(str: "00112233445566ff"),
            forceRedact: false
        )
        service.sendGeohashActivityNotification(
            geohash: "u4pruyd",
            bodyPreview: "someone said something"
        )

        #expect(deliverer.requests.count == 2)
        let dm = deliverer.requests[0].content
        #expect(dm.title.contains("alice"))
        #expect(dm.body == "meet at the north gate")
        let geo = deliverer.requests[1].content
        #expect(geo.title.contains("u4pruyd"))
        #expect(geo.body == "someone said something")
    }

    @Test func redactedVerificationWithholdsPeerNickname() throws {
        let (service, deliverer) = makeService(hidePreviews: true)

        service.sendVerificationNotification(
            title: "Mutual verification",
            body: "You and alice verified each other",
            identifier: "verify-mutual-1"
        )

        let content = try #require(deliverer.requests.first).content
        #expect(!content.title.contains("alice"))
        #expect(!content.body.contains("alice"))
        #expect(!content.title.isEmpty)
        #expect(!content.body.isEmpty)
    }

    @Test func unredactedVerificationShowsPeerNickname() throws {
        let (service, deliverer) = makeService(hidePreviews: false)

        service.sendVerificationNotification(
            title: "Mutual verification",
            body: "You and alice verified each other",
            identifier: "verify-mutual-2"
        )

        let content = try #require(deliverer.requests.first).content
        #expect(content.title == "Mutual verification")
        #expect(content.body == "You and alice verified each other")
    }

    @Test func disabledPrivateHistoryEnforcesHiddenPreviews() {
        let suiteName = "bitchat.tests.notifications.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        NotificationPrivacySettings.setHideMessagePreviews(false, in: defaults)
        #expect(!NotificationPrivacySettings.hideMessagePreviews(in: defaults))

        PrivacyModeSettings.setPersistPrivateHistory(false, in: defaults, notificationCenter: NotificationCenter())
        #expect(NotificationPrivacySettings.hideMessagePreviews(in: defaults))

        // Re-enabling history restores the Everyday opt-out preference.
        PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults, notificationCenter: NotificationCenter())
        #expect(!NotificationPrivacySettings.hideMessagePreviews(in: defaults))
    }

    @Test(arguments: [true, false])
    func checksConversationPolicyOnlyWhenPreviewsCanBeShown(hidePreviews: Bool) {
        let (service, deliverer) = makeService(hidePreviews: hidePreviews)
        let dm = PeerID(str: "00112233445566ff")
        let group = PeerID(str: "group_00112233445566778899aabbccddeeff")
        var checked: [PeerID] = []
        func requiresRedaction(_ peer: PeerID) -> Bool {
            checked.append(peer)
            return false
        }

        service.sendPrivateMessageNotification(
            from: "alice", message: "hello", peerID: dm, forceRedact: requiresRedaction(dm)
        )
        service.sendGroupMessageNotification(
            from: "bob", groupName: "ops", message: "hello", groupPeerID: group,
            forceRedact: requiresRedaction(group)
        )
        service.sendGroupInviteNotification(
            groupName: "ops", notice: "hello", groupPeerID: group, forceRedact: requiresRedaction(group)
        )

        #expect(checked == (hidePreviews ? [] : [dm, group, group]))
        #expect(deliverer.requests.count == 3)
        #expect(deliverer.requests.allSatisfy { ($0.content.body == "hello") == !hidePreviews })
    }

    @Test func forceRedactOverridesShownPreviewsForDMGroupAndInvite() throws {
        let (service, deliverer) = makeService(hidePreviews: false)
        let dmPeer = PeerID(str: "00112233445566ff")
        let groupPeer = PeerID(str: "group_00112233445566778899aabbccddeeff")

        service.sendPrivateMessageNotification(
            from: "alice",
            message: "secret dm",
            peerID: dmPeer,
            forceRedact: true
        )
        service.sendGroupMessageNotification(
            from: "bob",
            groupName: "ops-room",
            message: "secret group msg",
            groupPeerID: groupPeer,
            forceRedact: true
        )
        service.sendGroupInviteNotification(
            groupName: "ops-room",
            notice: "bob added you to ops-room",
            groupPeerID: groupPeer,
            forceRedact: true
        )

        #expect(deliverer.requests.count == 3)
        let dm = deliverer.requests[0].content
        #expect(!dm.title.contains("alice"))
        #expect(!dm.body.contains("secret dm"))
        #expect(dm.userInfo["peerID"] as? String == dmPeer.id)

        let group = deliverer.requests[1].content
        #expect(!group.title.contains("bob"))
        #expect(!group.title.contains("ops-room"))
        #expect(!group.body.contains("secret group msg"))
        #expect(group.userInfo["peerID"] as? String == groupPeer.id)

        let invite = deliverer.requests[2].content
        #expect(!invite.title.contains("ops-room"))
        #expect(!invite.body.contains("ops-room"))
        #expect(!invite.body.contains("bob"))
        #expect(invite.userInfo["peerID"] as? String == groupPeer.id)
    }
}
