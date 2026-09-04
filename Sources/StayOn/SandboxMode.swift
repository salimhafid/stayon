import Foundation
import UserNotifications

/// The App Store build runs under App Sandbox, which denies
/// CWInterface.setPower (CoreWLAN -3930, verified empirically) and blocks the
/// `ipconfig` subprocess. One codebase, two behaviors: the direct build
/// self-heals by radio-cycling; the sandboxed build detects outages and
/// notifies instead.
enum SandboxMode {
    static let isSandboxed =
        ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil
}

/// Outage notifications for the sandboxed build. All mutating calls are made
/// from NetworkGuard's serial queue, so the episode flag needs no locking.
enum Notifier {
    private static var notifiedThisEpisode = false

    static func requestAuthorizationIfNeeded() {
        guard SandboxMode.isSandboxed else { return }
        UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// One notification per outage episode; reset when the path recovers.
    static func notifyConnectionLost() {
        guard !notifiedThisEpisode else { return }
        notifiedThisEpisode = true
        let content = UNMutableNotificationContent()
        content.title = "Network connection lost"
        content.body = "Click to open Wi-Fi Settings and reconnect."
        content.sound = .default
        let request = UNNotificationRequest(identifier: "stayon.connection-lost",
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    static func episodeEnded() {
        notifiedThisEpisode = false
    }
}
