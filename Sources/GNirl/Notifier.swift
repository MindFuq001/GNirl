import Foundation
import UserNotifications

/// Delivers user notifications for tunnel drops and recoveries.
///
/// The user is usually wearing the headset and cannot see the menu bar, so a
/// silent drop is indistinguishable from "the internet is broken". A menu-bar
/// app that is only ad-hoc signed may be denied `UNUserNotificationCenter`
/// authorization; in that case we degrade to AppleScript notifications so the
/// user still gets told.
enum Notifier {
    private static var systemCenterAvailable = false
    private static var configured = false
    /// Set by the app so notification state shows up in the GNirl log — when
    /// banners do not appear, the reason is usually a system setting.
    static var log: ((String) -> Void)?

    static func configure() {
        guard !configured else { return }
        configured = true
        // `UNUserNotificationCenter` traps when there is no app bundle (e.g.
        // `swift run`); fall back to AppleScript-only notifications there.
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { granted, error in
            systemCenterAvailable = granted && error == nil
            if let error {
                log?("Notifications: system center unavailable (\(error.localizedDescription)) — using AppleScript")
            } else {
                log?(granted
                     ? "Notifications: system center authorized"
                     : "Notifications: denied in System Settings — using AppleScript fallback")
            }
        }
    }

    static func post(title: String, body: String) {
        if systemCenterAvailable {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            let request = UNNotificationRequest(
                identifier: UUID().uuidString,
                content: content,
                trigger: nil
            )
            UNUserNotificationCenter.current().add(request) { error in
                if error != nil { postViaAppleScript(title: title, body: body) }
            }
        } else {
            postViaAppleScript(title: title, body: body)
        }
    }

    private static func postViaAppleScript(title: String, body: String) {
        let script = """
        display notification "\(escape(body))" with title "\(escape(title))"
        """
        DispatchQueue.global(qos: .utility).async {
            Shell.run("/usr/bin/osascript", ["-e", script])
        }
    }

    private static func escape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}
