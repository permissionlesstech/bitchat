import BitFoundation
import Foundation

/// Resolve the tap before changing any UI. A push handoff must be authenticated
/// before it can select a peer, even if the notification also has a peer hint.
enum NotificationResponseRoute: Equatable {
    case wave
    case push(handoffID: String?)
    case privateChat(PeerID)
    case nearby
    case localLink(URL)

    init?(
        identifier: String,
        actionIdentifier: String,
        userInfo: [AnyHashable: Any],
        isRemote: Bool
    ) {
        self.init(
            identifier: identifier,
            actionIdentifier: actionIdentifier,
            payload: NotificationPayload(userInfo: userInfo),
            isRemote: isRemote
        )
    }

    init?(
        identifier: String,
        actionIdentifier: String,
        payload: NotificationPayload,
        isRemote: Bool
    ) {
        if actionIdentifier == NotificationService.waveActionID {
            self = .wave
        } else if payload.isWakeup || payload.hasHandoffID || payload.handoffID != nil {
            self = .push(handoffID: payload.handoffID)
        } else if (identifier.hasPrefix("private-") || identifier.hasPrefix("verify-")),
                  let peerID = PeerID(str: payload.peerID) {
            self = .privateChat(peerID)
        } else if payload.target == NotificationService.nearbyTargetValue {
            self = .nearby
        } else if !isRemote, let deepLink = payload.deepLink, let url = URL(string: deepLink) {
            // Only local notifications may open URLs or accept invitations.
            self = .localLink(url)
        } else {
            return nil
        }
    }
}
