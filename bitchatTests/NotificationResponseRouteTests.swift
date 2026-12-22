import BitFoundation
import Foundation
import Testing
@testable import bitchat

@Suite("Notification tap routing")
struct NotificationResponseRouteTests {
    private let peer = PeerID(str: "0123456789abcdef")

    @Test("The wave action wins over normal tap destinations")
    func waveAction() {
        let route = NotificationResponseRoute(
            identifier: "network-available",
            actionIdentifier: NotificationService.waveActionID,
            userInfo: ["target": NotificationService.nearbyTargetValue],
            isRemote: false
        )
        #expect(route == .wave)
    }

    @Test("Wakeups and handoffs cannot bypass authentication using a private peer hint")
    func pushPrecedence() {
        func route(_ fields: [AnyHashable: Any]) -> NotificationResponseRoute? {
            var info = fields
            info["peerID"] = peer.id
            info["target"] = NotificationService.nearbyTargetValue
            return NotificationResponseRoute(
                identifier: "private-message",
                actionIdentifier: "",
                userInfo: info,
                isRemote: true
            )
        }

        #expect(route(["bitchat_handoff_id": "handoff"]) == .push(handoffID: "handoff"))
        #expect(route(["bitchat_handoff_id": 42]) == .push(handoffID: nil))
        #expect(route(["bitchat_wakeup": true]) == .push(handoffID: nil))
        #expect(route(["bitchat_wakeup": false]) == .privateChat(peer))
    }

    @Test("Only local notifications can open internal or external links", arguments: [
        "bitchat://geohash/u4pru", "https://example.com/invite"
    ])
    func linkOrigin(link: String) throws {
        let url = try #require(URL(string: link))
        func route(isRemote: Bool) -> NotificationResponseRoute? {
            NotificationResponseRoute(
                identifier: "mention-1",
                actionIdentifier: "",
                userInfo: ["deeplink": link],
                isRemote: isRemote
            )
        }

        #expect(route(isRemote: false) == .localLink(url))
        #expect(route(isRemote: true) == nil)
    }

    @Test("An explicit nearby target wins over the fallback link")
    func nearbyBeforeLink() {
        let route = NotificationResponseRoute(
            identifier: "mention-1",
            actionIdentifier: "",
            userInfo: [
                "target": NotificationService.nearbyTargetValue,
                "deeplink": "bitchat://geohash/u4pru"
            ],
            isRemote: false
        )
        #expect(route == .nearby)
    }
}
