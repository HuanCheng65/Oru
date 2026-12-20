import AppKit
@preconcurrency import UserNotifications

/// How a finished extraction is reported. The result selected in Finder is
/// the feedback, but only while the user can see it: when they have gone to
/// another app, Finder is not pulled in front of it, and a notification
/// says where the result is instead. Clicking it selects the result.
///
/// Permission is asked the first time the user leaves while an extraction
/// runs, when a notification is about to be useful. Without it (not asked
/// yet, refused, or a failed post) the result is selected in Finder as before.
@MainActor
final class Notifier: NSObject {
    static let shared = Notifier()

    /// Called once a click was handled or the last post settled, so a
    /// launch made only for requests can end.
    var settled: (() -> Void)?

    private var running = 0
    private var activation: NSObjectProtocol?
    private var asked = false
    /// Posts whose outcome is not known yet; quitting waits for them.
    private var posting = 0
    var isPosting: Bool { posting > 0 }

    fileprivate nonisolated static let revealKey = "reveal"

    /// The user is looking at neither Finder nor this app.
    private var userIsAway: Bool {
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        return front != Bundle.main.bundleIdentifier && front != "com.apple.finder"
    }

    // MARK: Extractions

    func extractionStarted() {
        running += 1
        guard activation == nil else { return }
        activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { Notifier.shared.userMayHaveLeft() }
        }
    }

    func extractionEnded() {
        running -= 1
        precondition(running >= 0, "more extractions ended than started")
        if running == 0, let a = activation {
            NSWorkspace.shared.notificationCenter.removeObserver(a)
            activation = nil
        }
    }

    private func userMayHaveLeft() {
        guard !asked, userIsAway else { return }
        #if DEBUG
        // The harness runs unattended: never put a system prompt on screen.
        if Snapshot.enabled { return }
        #endif
        asked = true
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            center.requestAuthorization(options: [.alert]) { _, error in
                if let error { NSLog("Oru: notification permission request failed: %@", String(describing: error)) }
            }
        }
    }

    /// The extraction placed `result`. Selects it in Finder, or, when the
    /// user is away and notifications are allowed, posts where it is.
    func extracted(_ result: URL, archiveName: String) {
        let away = userIsAway
        #if DEBUG
        if Snapshot.enabled {
            Snapshot.recordFeedback(away ? "notify" : "reveal", for: result)
            return
        }
        #endif
        guard away else {
            NSWorkspace.shared.activateFileViewerSelecting([result])
            return
        }
        let folder = FileManager.default.displayName(atPath: result.deletingLastPathComponent().path)
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Extracted \(Format.quoted(archiveName))", comment: "Notification title when an extraction finished while the user was in another app")
        content.body = String(localized: "In \(Format.quoted(folder))", comment: "Notification body: the folder the result is in")
        content.userInfo = [Self.revealKey: result.path]
        post(content) { NSWorkspace.shared.activateFileViewerSelecting([result]) }
    }

    /// Posts when allowed and shown somewhere (a banner or Notification
    /// Center); otherwise, or when the post fails, runs `fallback`.
    private func post(_ content: UNMutableNotificationContent, fallback: @escaping @MainActor @Sendable () -> Void) {
        posting += 1
        let center = UNUserNotificationCenter.current()
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        center.getNotificationSettings { settings in
            let allowed = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
            let shown = settings.alertStyle != .none || settings.notificationCenterSetting == .enabled
            guard allowed && shown else {
                Task { @MainActor in
                    fallback()
                    Notifier.shared.postSettled()
                }
                return
            }
            center.add(request) { error in
                Task { @MainActor in
                    if let error {
                        NSLog("Oru: could not post a notification: %@", String(describing: error))
                        fallback()
                    }
                    Notifier.shared.postSettled()
                }
            }
        }
    }

    private func postSettled() {
        posting -= 1
        precondition(posting >= 0, "more posts settled than started")
        if posting == 0 { settled?() }
    }

    // MARK: Clicks

    fileprivate func handle(reveal: String?) {
        if let path = reveal {
            let url = URL(fileURLWithPath: path)
            if FileManager.default.fileExists(atPath: url.path) {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } else {
                // Moved or deleted since: show the folder it was placed in.
                let folder = url.deletingLastPathComponent()
                if FileManager.default.fileExists(atPath: folder.path) {
                    NSWorkspace.shared.activateFileViewerSelecting([folder])
                } else {
                    NSLog("Oru: notification for %@, whose folder is gone too", path)
                }
            }
        } else {
            NSLog("Oru: clicked a notification without a target")
        }
        settled?()
    }
}

extension Notifier: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let reveal = info[Notifier.revealKey] as? String
        Task { @MainActor in
            Notifier.shared.handle(reveal: reveal)
            completionHandler()
        }
    }

    /// Posted while the user is away, the app may be in front by the time
    /// it arrives: show it all the same.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }
}
