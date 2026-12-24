import DiarchyCore
@preconcurrency import UserNotifications

/// Shows what the helper has to tell the user as notifications. macOS asks for the permission at the first one.
final class Notifier: NSObject, UNUserNotificationCenterDelegate, Sendable {
    func show(_ notice: WindowsHelperNotice.Text) async {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        // Asks the user only the first time; later it answers with what was decided then.
        guard (try? await center.requestAuthorization(options: [.alert])) == true else { return }
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    /// Shown also while the menu or the Settings window has the focus.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }
}
