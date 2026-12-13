import UserNotifications
@testable import bitchat

/// Each test records deliveries locally without changing shared preview preferences.
final class NotificationRecorder {
    var requests: [UNNotificationRequest] = []

    func makeService(hidePreviews: Bool) -> NotificationService {
        var dependencies = NotificationService.Dependencies.noop
        dependencies.deliver = { self.requests.append($0) }
        return NotificationService(
            isRunningTestsProvider: { false },
            dependencies: dependencies,
            hidePreviewsProvider: { hidePreviews }
        )
    }
}
