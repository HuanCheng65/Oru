import AppKit
import UserNotifications
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()
    /// The archive window that has keyboard focus, for menu commands.
    @Published var keySession: ArchiveSession? {
        didSet { refresh() }
    }
    /// The same window when it is a workspace, where archives are edited.
    weak var keyWorkspace: WorkspaceWindowController?
    /// Whether 显示 › 更改编码… applies to the current window. Published here
    /// because menu commands observe this object, not the sessions.
    @Published private(set) var canChangeEncoding = false
    /// Whether 前往 › 上层文件夹, 返回 and 前进 apply.
    @Published private(set) var canGoUp = false
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false
    /// What 文件 menu's editing commands apply to: the key window is a
    /// workspace showing an archive that can be edited.
    @Published private(set) var canEdit = false
    @Published private(set) var isEdited = false
    /// 存储, 存储为… and 复原 apply, from any archive the window shows.
    @Published private(set) var canSave = false
    /// 设置密码… applies: the opened file is shown and can be edited.
    @Published private(set) var canSetPassword = false
    /// 测试压缩包 applies, in either kind of window.
    @Published private(set) var canTest = false
    /// 挂载 applies, in either kind of window.
    @Published private(set) var canMount = false
    /// 存储为… applies: any archive in a workspace.
    @Published private(set) var canSaveAs = false
    /// Edits are refused for the format alone: the editing commands stay
    /// on, to say how to edit it.
    @Published private(set) var explainsReadOnly = false
    @Published private(set) var selectionCount = 0
    /// Archives opened lately, newest first, for 文件 › 打开最近使用. The
    /// system keeps the list, leaves out files that are gone, and shows the
    /// same one in the Dock menu.
    @Published private(set) var recent: [URL] = NSDocumentController.shared.recentDocumentURLs

    func opened(_ archive: URL) {
        NSDocumentController.shared.noteNewRecentDocumentURL(archive)
        readRecent()
    }

    func readRecent() {
        let now = NSDocumentController.shared.recentDocumentURLs
        if now != recent { recent = now }
    }

    func clearRecent() {
        NSDocumentController.shared.clearRecentDocuments(nil)
        readRecent()
    }
    /// How the key workspace shows its archive, for the 显示 menu; nil
    /// with another window in front.
    @Published private(set) var viewMode: ArchiveSession.ViewMode?
    @Published private(set) var sort: SortOrder?

    func refresh() {
        let value = keySession?.canChangeEncoding ?? false
        if value != canChangeEncoding { canChangeEncoding = value }
        let up = keySession?.canGoUp ?? false
        if up != canGoUp { canGoUp = up }
        let back = keySession?.canGoBack ?? false
        if back != canGoBack { canGoBack = back }
        let forward = keySession?.canGoForward ?? false
        if forward != canGoForward { canGoForward = forward }
        let workspace = keyWorkspace != nil && keyWorkspace?.session === keySession
        let edit = workspace && keySession?.canEdit == true
        if edit != canEdit { canEdit = edit }
        let edited = workspace && keySession?.isEdited == true
        if edited != isEdited { isEdited = edited }
        let save = workspace && keySession?.canSave == true
        if save != canSave { canSave = save }
        let password = workspace && keySession?.canSetPassword == true
        if password != canSetPassword { canSetPassword = password }
        let saveAs = workspace && keySession?.canSaveAs == true
        if saveAs != canSaveAs { canSaveAs = saveAs }
        let test = keySession?.canTest ?? false
        if test != canTest { canTest = test }
        let mount = keySession?.canMount ?? false
        if mount != canMount { canMount = mount }
        let explains = workspace && keySession?.explainsReadOnly == true
        if explains != explainsReadOnly { explainsReadOnly = explains }
        let count = keySession?.selection.count ?? 0
        if count != selectionCount { selectionCount = count }
        let mode = workspace && keySession?.current != nil ? keySession?.shownMode : nil
        if mode != viewMode { viewMode = mode }
        let order = mode == nil ? nil : keySession?.sort
        if order != sort { sort = order }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// NSApp.delegate is SwiftUI's adaptor, not this: set at launch.
    private(set) static var shared: AppDelegate!

    /// Mini windows and workspaces: one per open archive.
    private var archiveWindows: [any ArchiveWindow] = []
    private var compressWindows: [CompressWindowController] = []
    /// Archives from right-click 解压 requests naming several at once.
    private var batch: BatchWindowController?
    /// Files or a request arrived with the launch: no open panel.
    private var launchedWithFiles = false
    /// Launched only to answer right-click requests: no Dock icon, and the
    /// app quits when they are done. Opening anything directly ends it.
    private var servingOnly = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        Self.shared = self
        AttachedImage.ejectStale()
        TempFiles.removeStale()
        NSApp.servicesProvider = self
        // Set before launching ends, or a click that launched the app is lost.
        UNUserNotificationCenter.current().delegate = Notifier.shared
        Notifier.shared.settled = { [weak self] in self?.quitIfOnlyServedRequests() }
        Notifier.shared.showBatch = { [weak self] in self?.batch?.reveal() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Extensions.enableOnce()
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated {
                let w = n.object as? NSWindow
                let key = self?.archiveWindows.first { $0.window === w }
                AppState.shared.keyWorkspace = key as? WorkspaceWindowController
                AppState.shared.keySession = key?.session
            }
        }
        // Launched to answer a 服务 command, which arrives after launch, or
        // by a click on a notification, which Notifier handles: no open
        // panel, and the app quits once that is done.
        if Self.launchedAsServiceProvider() || notification.userInfo?[NSApplication.launchUserNotificationUserInfoKey] != nil {
            startServing()
            return
        }
        // By now a launch for a request or with files has said so.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            if !self.servingOnly { Updates.shared.start() }
            // Launched from the Dock or Finder without a file.
            guard !self.launchedWithFiles, self.archiveWindows.isEmpty, self.compressWindows.isEmpty else { return }
            self.showWelcome()
        }
    }

    private static func launchedAsServiceProvider() -> Bool {
        guard let e = NSAppleEventManager.shared().currentAppleEvent,
              e.eventClass == kCoreEventClass, e.eventID == kAEOpenApplication else { return false }
        return e.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsServiceItem
    }

    /// A right-click request is the first thing the app was launched for:
    /// it drops its Dock icon (the app starts as a regular app, as starting
    /// without one and turning it on later leaves the app unable to come to
    /// the front) and quits once the requests are done.
    private func startServing() {
        guard !launchedWithFiles, !servingOnly else { return }
        servingOnly = true
        NSApp.setActivationPolicy(.accessory)
    }

    /// A shortcut's action begins. One the app was launched for comes
    /// before anything else, as a request does.
    func automationStarted() {
        if archiveWindows.isEmpty, compressWindows.isEmpty, welcomeWindow?.isVisible != true, !NSApp.isActive { startServing() }
        launchedWithFiles = true
    }

    func automationEnded() {
        // After the result has been handed over.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.quitIfOnlyServedRequests() }
    }

    /// The user opened something directly while the app was serving
    /// requests: it stays, with its Dock icon.
    private func becomeRegular() {
        guard servingOnly else { return }
        servingOnly = false
        NSApp.setActivationPolicy(.regular)
        Updates.shared.start()
    }

    /// Quit once the last request is done, as no Dock icon is there to
    /// quit the app by. A notification still being posted is waited for
    /// (Notifier calls back once it is): termination would lose it.
    private func quitIfOnlyServedRequests() {
        guard servingOnly, archiveWindows.isEmpty, compressWindows.isEmpty, batch == nil, Automation.running == 0, !Notifier.shared.isPosting else { return }
        NSApp.terminate(nil)
    }

    /// Quitting cancels running extractions and waits (up to 5 s) for the
    /// engine to stop, then removes every staging folder, so no hidden
    /// partial output is left next to the user's files.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Edits not yet saved are settled first, one window at a time: the
        // quit is called off, and asked for again once that window's are
        // saved or dropped. (While a quit waits, the main queue that saving
        // reports back on is not drained.)
        let edited = archiveWindows.compactMap { $0 as? WorkspaceWindowController }.first { $0.session.isEdited }
        if let edited {
            edited.window?.makeKeyAndOrderFront(nil)
            edited.confirmEdits { NSApp.terminate(nil) }
            return .terminateCancel
        }
        let sessions = archiveWindows.map(\.session) + (batch?.queue.allSessions ?? []) + Automation.sessions
        sessions.forEach { $0.close() }
        if !sessions.contains(where: \.isBusy) {
            sessions.forEach { $0.abandonStaging() }
            return .terminateNow
        }
        // While termination is pending the main run loop is in a modal mode
        // where the main dispatch queue is not drained; a timer in the common
        // modes still fires.
        let deadline = Date().addingTimeInterval(5)
        let timer = Timer(timeInterval: 0.1, repeats: true) { t in
            MainActor.assumeIsolated {
                guard !sessions.contains(where: \.isBusy) || Date() > deadline else { return }
                t.invalidate()
                sessions.forEach { $0.abandonStaging() }
                NSApp.reply(toApplicationShouldTerminate: true)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        Clipboard.relinquish()
        Engine.end()
        AttachedImage.finish()
        if let replacement { open(replacement) }
    }

    // MARK: Updating itself from a disk image or an archive

    /// The new version of this app, put in its place: opened once this one ends.
    private var replacement: URL?

    /// Runs `then` once nothing open stands in the way of quitting: edits
    /// are saved or dropped, one window at a time. The app does not quit
    /// under a sheet, so one shown comes first.
    func settleForQuit(then: @escaping () -> Void) {
        if let asking = NSApp.windows.first(where: { $0.attachedSheet != nil }) {
            asking.makeKeyAndOrderFront(nil)
            NSSound.beep()
            return
        }
        guard let edited = archiveWindows.compactMap({ $0 as? WorkspaceWindowController }).first(where: { $0.session.isEdited }) else { return then() }
        edited.window?.makeKeyAndOrderFront(nil)
        // On the next turn: the question just answered is still shown on this one.
        edited.confirmEdits { [weak self] in DispatchQueue.main.async { self?.settleForQuit(then: then) } }
    }

    /// Quits, and opens the version that took this one's place.
    func restart(as app: URL) {
        replacement = app
        NSApp.terminate(nil)
    }

    /// As a second copy, since this one has yet to end.
    private func open(_ app: URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-n", app.path]
        #if DEBUG
        // The snapshot harness brings nothing to the front.
        if ProcessInfo.processInfo.environment["PZ_NO_LAUNCH"] != nil { p.arguments = ["-g", "-n", app.path] }
        #endif
        do {
            try p.run()
            p.waitUntilExit()
        } catch {
            return NSLog("Oru: the new version could not be opened: %@", String(describing: error))
        }
        if p.terminationStatus != 0 { NSLog("Oru: the new version could not be opened: open ended with %d", p.terminationStatus) }
    }

    /// Archives may have been moved or deleted while another app was in front.
    func applicationDidBecomeActive(_ notification: Notification) {
        AppState.shared.readRecent()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        becomeRegular()
        if !flag { showWelcome() }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        if files.isEmpty { startServing() }
        launchedWithFiles = true
        for url in urls where !url.isFileURL {
            guard let r = Request(url: url) else {
                // Anyone can open a oru: URL; one this app did not
                // make is not acted on.
                NSLog("Oru: ignored a URL that is not a request: %@", url.absoluteString)
                continue
            }
            handle(r)
        }
        if !files.isEmpty {
            becomeRegular()
            handle(files)
        }
        quitIfOnlyServedRequests()
    }

    func handle(_ r: Request) {
        switch r.verb {
        case .extract:
            let archives = SplitArchive.wholes(r.files.filter { url in
                guard ArchiveFiles.isArchive(url) else {
                    NSLog("Oru: 解压 request for a file that is not an archive: %@", url.path)
                    return false
                }
                return true
            })
            // Several archives at once, or any while a batch runs, go
            // through one queue; a single one keeps its own mini window.
            if let batch, !batch.queue.isFinished {
                batch.queue.add(archives)
            } else if archives.count >= 2 {
                startBatch(archives)
            } else {
                for url in archives { openArchive(url, unseen: true) }
            }
        case .compress:
            openCompress(r.files, unseen: true)
        case .compressCopy:
            openCompress(r.files, unseen: true, copies: true)
        case .compressPanel:
            openCompress(r.files)
        }
    }

    // MARK: - 服务 menu (NSServices in Info.plist)

    @objc func compressService(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        serve(.compress, pboard, error)
    }

    @objc func compressCopyService(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        serve(.compressCopy, pboard, error)
    }

    @objc func compressPanelService(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        serve(.compressPanel, pboard, error)
    }

    @objc func extractService(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        serve(.extract, pboard, error)
    }

    private func serve(_ verb: Request.Verb, _ pboard: NSPasteboard, _ error: AutoreleasingUnsafeMutablePointer<NSString>) {
        startServing()
        launchedWithFiles = true
        let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else {
            // NSSendFileTypes admits only files; reaching here is a bug in
            // that declaration. The message is shown by the calling app.
            error.pointee = String(localized: "No files were received.") as NSString
            quitIfOnlyServedRequests()
            return
        }
        handle(Request(verb: verb, files: urls))
        quitIfOnlyServedRequests()
    }

    func handle(_ urls: [URL]) {
        let archives = SplitArchive.wholes(urls.filter(ArchiveFiles.isArchive))
        let others = urls.filter { !ArchiveFiles.isArchive($0) }
        for a in archives { openArchive(a) }
        if !others.isEmpty { openCompress(others) }
    }

    /// `unseen`: a right-click 解压. It extracts at once, and the window
    /// appears only if the user has to decide something or it takes a while.
    func openArchive(_ url: URL, unseen: Bool = false) {
        // The same archive twice: bring its window forward instead.
        if let existing = archiveWindows.first(where: { $0.session.archiveURL == url }) {
            existing.window?.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let direct = unseen || Preferences.doubleClick == .extract
        let session = ArchiveSession(url: url, extractImmediately: direct)
        let wc = MiniWindowController(session: session)
        wc.onClosed = { [weak self] c in self?.archiveWindowClosed(c) }
        wc.onExpand = { [weak self] mini in self?.expand(mini) }
        archiveWindows.append(wc)
        // The newest window is the current one until another becomes key.
        AppState.shared.keySession = session
        session.load()
        let others = archiveWindows.filter { $0 !== wc }.compactMap { $0.window }.filter(\.isVisible).map(\.frame)
        if unseen {
            wc.showWhenNeeded(occupied: others)
        } else {
            wc.showNearPointer(occupied: others)
            NSApp.activate()
        }
        #if DEBUG
        if archiveWindows.count == 1 { Snapshot.start(session: session) { [weak wc] in wc?.window } }
        #endif
    }

    private func startBatch(_ archives: [URL]) {
        let queue = BatchQueue()
        let wc = BatchWindowController(queue: queue)
        batch = wc
        queue.onFinished = { [weak self, weak wc] in
            guard let self, let wc, self.batch === wc else { return }
            self.batch = nil
            wc.close()
            self.quitIfOnlyServedRequests()
        }
        queue.onHandOver = { [weak self] session in self?.showHeld(session) }
        queue.add(archives)
        wc.showWhenNeeded()
        #if DEBUG
        Snapshot.start(batch: queue) { [weak wc] in wc?.window }
        #endif
    }

    private var welcomeWindow: NSWindow?

    /// The window for opening the app without a file: one, brought forward
    /// when open already. It closes once it has handed files on.
    func showWelcome() {
        becomeRegular()
        // A closed one is made anew, so its setup list is decided again.
        let w = (welcomeWindow?.isVisible == true ? welcomeWindow : nil) ?? {
            let view = WelcomeView(
                open: { [weak self] urls in
                    self?.welcomeWindow?.close()
                    self?.handle(urls)
                },
                showOpenPanel: { [weak self] in
                    if self?.showOpenPanel() == true { self?.welcomeWindow?.close() }
                },
                showCompressPanel: { [weak self] in
                    if self?.showCompressPanel() == true { self?.welcomeWindow?.close() }
                },
                showFormatSettings: { [weak self] in self?.showSettings(tab: "formats") })
            let w = NSWindow(contentViewController: NSHostingController(rootView: view))
            w.styleMask = [.titled, .closable, .miniaturizable]
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.title = "Oru"
            w.isReleasedWhenClosed = false
            w.center()
            welcomeWindow = w
            #if DEBUG
            Snapshot.start(session: nil) { [weak w] in w }
            #endif
            return w
        }()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// Opens Settings on `tab` (SettingsView's tags). The SwiftUI Settings
    /// scene is reached through its menu item (⌘,), as the menu does it:
    /// `openSettings` is meant for views inside the app's scenes, not for
    /// one hosted in a window made here.
    func showSettings(tab: String) {
        UserDefaults.standard.set(tab, forKey: "settingsTab")
        guard let menu = NSApp.mainMenu?.items.first?.submenu,
              let i = menu.items.firstIndex(where: { $0.keyEquivalent == "," }) else {
            preconditionFailure("the app menu has no Settings item")
        }
        menu.performActionForItem(at: i)
    }

    private var aboutWindow: NSWindow?
    private var licensesWindow: NSWindow?

    /// 关于 Oru: one window, brought forward when open already.
    func showAbout() {
        let w = aboutWindow ?? {
            let w = NSWindow(contentViewController: NSHostingController(rootView: AboutView { [weak self] in self?.showLicenses() }))
            w.styleMask = [.titled, .closable]
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isReleasedWhenClosed = false
            w.center()
            aboutWindow = w
            return w
        }()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private func showLicenses() {
        let w = licensesWindow ?? {
            let w = NSWindow(contentViewController: NSHostingController(rootView: LicensesView()))
            w.styleMask = [.titled, .closable, .miniaturizable]
            w.title = String(localized: "Third-Party Licenses")
            w.isReleasedWhenClosed = false
            w.center()
            licensesWindow = w
            return w
        }()
        w.makeKeyAndOrderFront(nil)
    }

    /// An archive the batch set aside, now in an ordinary mini window: its
    /// password, name conflict or encoding is asked there as for any other.
    private func showHeld(_ session: ArchiveSession) {
        let wc = MiniWindowController(session: session)
        wc.onClosed = { [weak self] c in self?.archiveWindowClosed(c) }
        wc.onExpand = { [weak self] mini in self?.expand(mini) }
        archiveWindows.append(wc)
        AppState.shared.keySession = session
        let others = archiveWindows.filter { $0 !== wc }.compactMap { $0.window }.filter(\.isVisible).map(\.frame)
            + [batch?.window].compactMap { $0 }.filter(\.isVisible).map(\.frame)
        wc.showNearPointer(occupied: others)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func archiveWindowClosed(_ c: any ArchiveWindow) {
        archiveWindows.removeAll { $0 === c }
        // A handed-over session lives on in its workspace.
        if AppState.shared.keySession === c.session, !archiveWindows.contains(where: { $0.session === c.session }) {
            AppState.shared.keySession = nil
        }
        quitIfOnlyServedRequests()
    }

    /// 展开为完整窗口: the workspace takes the mini window's session as it is.
    private func expand(_ mini: MiniWindowController) {
        let ws = workspace(for: mini.session)
        becomeRegular()
        ws.show(over: mini.window?.frame)
        mini.handOver()
        NSApp.activate()
        #if DEBUG
        Snapshot.retarget { [weak ws] in ws?.window }
        #endif
    }

    private func workspace(for session: ArchiveSession) -> WorkspaceWindowController {
        let ws = WorkspaceWindowController(session: session)
        ws.onClosed = { [weak self] c in self?.archiveWindowClosed(c) }
        ws.onOpenCopy = { [weak self] url, frame in self?.openWorkspace(url, over: frame) }
        archiveWindows.append(ws)
        return ws
    }

    /// A copy saved with 存储为…, straight into a workspace like the window it came from.
    private func openWorkspace(_ url: URL, over frame: NSRect?) {
        let session = ArchiveSession(url: url, extractImmediately: false)
        let ws = workspace(for: session)
        AppState.shared.keySession = session
        session.load()
        ws.show(over: frame)
        NSApp.activate()
        #if DEBUG
        Snapshot.retarget(session: session) { [weak ws] in ws?.window }
        #endif
    }

    /// `unseen`: a right-click 压缩. It compresses with the defaults at once,
    /// and the panel appears only on a problem or when it takes a while.
    /// `copies`: 压缩并拷贝.
    func openCompress(_ urls: [URL], unseen: Bool = false, copies: Bool = false) {
        let wc = CompressWindowController(sources: urls, copies: copies)
        wc.onClosed = { [weak self] c in
            self?.compressWindows.removeAll { $0 === c }
            self?.quitIfOnlyServedRequests()
        }
        compressWindows.append(wc)
        if unseen {
            wc.compressWhenNeeded()
        } else {
            wc.showCentered()
            NSApp.activate()
        }
        #if DEBUG
        if compressWindows.count == 1 {
            Snapshot.compress = wc.model
            Snapshot.start(session: nil) { [weak wc] in wc?.window }
        }
        #endif
    }

    /// True when files were chosen.
    @discardableResult
    func showOpenPanel() -> Bool {
        becomeRegular()
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.canChooseDirectories = true
        p.canChooseFiles = true
        p.prompt = String(localized: "Open")
        p.message = String(localized: "Choose an archive, or files to compress")
        NSApp.activate()
        guard p.runModal() == .OK else { return false }
        handle(p.urls)
        return true
    }

    /// True when files were chosen.
    @discardableResult
    func showCompressPanel() -> Bool {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.canChooseDirectories = true
        p.canChooseFiles = true
        p.prompt = String(localized: "Choose")
        NSApp.activate()
        guard p.runModal() == .OK else { return false }
        openCompress(p.urls)
        return true
    }
}

extension TempFiles {
    /// Temporary copies are kept while the app runs (an opened document may
    /// still be in use); copies from earlier sessions older than a day go.
    static func removeStale() {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            return  // no folder yet: nothing to clean
        }
        let cutoff = Date().addingTimeInterval(-86_400)
        // An image's mount is not a copy: see AttachedImage.
        for item in items where !item.lastPathComponent.hasPrefix(AttachedImage.prefix) {
            // An item whose date cannot be read is left alone.
            guard let date = (try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { continue }
            if date < cutoff {
                do {
                    try fm.removeItem(at: item)
                } catch {
                    NSLog("Oru: could not remove %@: %@", item.path, error.localizedDescription)
                }
            }
        }
    }
}

