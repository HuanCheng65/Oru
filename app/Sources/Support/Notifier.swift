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
    /// Brings the batch window forward; set by the app delegate.
    var showBatch: (() -> Void)?

    private var running = 0
    private var activation: NSObjectProtocol?
    private var asked = false
    /// Posts whose outcome is not known yet; quitting waits for them.
    private var posting = 0
    var isPosting: Bool { posting > 0 }

    fileprivate nonisolated static let revealKey = "reveal"
    fileprivate nonisolated static let batchKey = "batch"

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

    /// Extractions placed `results` (one archive's, or a batch's). Selects
    /// them in Finder, or, when the user is away and notifications are
    /// allowed, posts `title` and the folder they are in.
    func extracted(_ results: [URL], title: String) {
        precondition(!results.isEmpty, "nothing was extracted")
        let away = userIsAway
        #if DEBUG
        if Snapshot.enabled {
            Snapshot.recordFeedback(away ? "notify" : "reveal", for: results)
            return
        }
        #endif
        guard away else {
            NSWorkspace.shared.activateFileViewerSelecting(results)
            return
        }
        let content = UNMutableNotificationContent()
        content.title = title
        let folders = Set(results.map { $0.deletingLastPathComponent() })
        if folders.count == 1, let folder = folders.first {
            content.body = String(localized: "In \(Format.quoted(FileManager.default.displayName(atPath: folder.path)))",
                                  comment: "Notification body: the folder the result is in")
        }
        content.userInfo = [Self.revealKey: results.map(\.path)]
        post(content) { NSWorkspace.shared.activateFileViewerSelecting(results) }
    }

    /// A batch ended with archives that need the user. When they are away,
    /// a notification says so; clicking it brings the batch window forward.
    func batchNeedsAttention(_ count: Int, extracted: Int) {
        let away = userIsAway
        #if DEBUG
        if Snapshot.enabled {
            Snapshot.recordFeedback(away ? "notify-attention" : "window", for: [])
            return
        }
        #endif
        guard away else { return }
        let content = UNMutableNotificationContent()
        content.title = String(localized: "\(count) archives need attention")
        if extracted > 0 {
            content.body = String(localized: "The other \(extracted) were extracted.")
        }
        content.userInfo = [Self.batchKey: true]
        // The batch window shows them already.
        post(content) {}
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

    fileprivate func handle(reveal: [String]?, batch: Bool) {
        if let reveal {
            // Moved or deleted since: the folder it was placed in instead.
            let shown = reveal.map(URL.init(fileURLWithPath:)).compactMap { url -> URL? in
                if FileManager.default.fileExists(atPath: url.path) { return url }
                let folder = url.deletingLastPathComponent()
                return FileManager.default.fileExists(atPath: folder.path) ? folder : nil
            }
            if shown.isEmpty {
                NSLog("Oru: notification for %@, all gone with their folders", reveal.joined(separator: ", "))
            } else {
                NSWorkspace.shared.activateFileViewerSelecting(Array(Set(shown)))
            }
        } else if batch {
            showBatch?()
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
        let reveal = info[Notifier.revealKey] as? [String]
        let batch = info[Notifier.batchKey] as? Bool ?? false
        Task { @MainActor in
            Notifier.shared.handle(reveal: reveal, batch: batch)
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
