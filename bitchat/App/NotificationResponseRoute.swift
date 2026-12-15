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
        if actionIdentifier == NotificationService.waveActionID {
            self = .wave
        } else if (userInfo["bitchat_wakeup"] as? Bool) == true || userInfo["bitchat_handoff_id"] != nil {
            self = .push(handoffID: userInfo["bitchat_handoff_id"] as? String)
        } else if (identifier.hasPrefix("private-") || identifier.hasPrefix("verify-")),
                  let peerID = PeerID(str: userInfo["peerID"] as? String) {
            self = .privateChat(peerID)
        } else if userInfo["target"] as? String == NotificationService.nearbyTargetValue {
            self = .nearby
        } else if !isRemote, let deepLink = userInfo["deeplink"] as? String, let url = URL(string: deepLink) {
            // Only local notifications may open URLs or accept invitations.
            self = .localLink(url)
        } else {
            return nil
        }
    }
}
