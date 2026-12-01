import Foundation
import UserNotifications

enum Notifier {
    private static var asked = false

    /// Permission is requested LAZILY — only at the first finding that really
    /// needs a notification.
    ///
    /// Asking on every launch was intrusive and pointless: most launches
    /// end without a single alert, so the user paid with a dialog
    /// for a feature they never used.
    private static func ensureAuthorized(_ then: @escaping @Sendable (Bool) -> Void) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional:
                then(true)
            case .notDetermined:
                guard !asked else { return then(false) }
                asked = true
                center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                    then(granted)
                }
            default:
                then(false)
            }
        }
    }

    /// We notify only about D1 (critical). The rest lives quietly in the popover,
    /// because a tool that wakes you every fifteen minutes gets turned off within a week.
    static func post(_ finding: Finding) {
        ensureAuthorized { granted in
            guard granted else { return }
            deliver(finding)
        }
    }

    private static func deliver(_ finding: Finding) {
        let content = UNMutableNotificationContent()
        content.title = "\(finding.detector.label): \(finding.title)"
        content.body = finding.summary
        content.sound = .default
        let request = UNNotificationRequest(identifier: finding.id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}
