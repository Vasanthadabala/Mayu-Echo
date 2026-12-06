import AppKit
import UserNotifications

/// The sound and notification that say a reply is ready or needs approval, while Mayu Echo
/// is in the background.
enum AttentionAlert {
    enum Reason {
        case finished
        case needsApproval
        case failed
    }

    static func playSound() {
        NSSound(named: "Glass")?.play()
    }

    /// Asks macOS for permission the first time, which shows its own prompt.
    static func requestPermission() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])) ?? false
    }

    /// Whether macOS lets Mayu Echo show notifications.
    static func isAllowed() async -> Bool {
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        return status == .authorized || status == .provisional
    }

    static func post(_ reason: Reason, chatTitle: String?) {
        let content = UNMutableNotificationContent()
        content.title = chatTitle ?? "Mayu Echo"
        content.body = body(for: reason)

        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    static func body(for reason: Reason) -> String {
        switch reason {
        case .finished: return "The reply is ready."
        case .needsApproval: return "The agent needs your approval to continue."
        case .failed: return "The reply stopped with an error."
        }
    }

    /// Notifications in System Settings, where the user can allow them again.
    static let systemSettingsURL = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")
}
