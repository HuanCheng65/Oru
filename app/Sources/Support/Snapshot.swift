#if DEBUG
import AppIntents
import AppKit
import SwiftUI
import Combine

/// Debug-only visual check: with PZ_SNAPSHOT=<dir> the app runs the steps in
/// PZ_SCRIPT (comma separated) against the first window, writes a PNG of the
/// window's content after each `snap`, then quits. PZ_SPACE_FLOOR (bytes)
/// replaces Engine.spaceFloor, so a small file can raise the low-space question.
///
/// Steps: snap[:name] · snapcard[:name] · expand · icons · list · select:N · open:N · extract · extractsel ·
///        extractto:<folder> · dragsel:<folder> · search:<text> · back · forward · close · keepboth · replace · pw:<password> · remember · storepw:<password> · forgetpw · book[:<password=note|…>] · bookstate · clickat:<x>x<y>[x2] (in the sheet shown or the newest window; x2 double-clicks) · bookmenu:<title> (picks it in the menu clickat opens next) · field:<n>=<text> (in the sheet shown) · rememberin:<archive|book> · haspw · 7z · backup · encnames · split:<MB> · keepbothc · proceed (past a low-space question) · forgetall · about · licenses · batchstate:<label> · batchstop · batchproceed · batchok · batchhand:N · front:<bundle id> · cancel (archive or compress) · encoding:<id> · disclose:<path> · discloseall:<path> · fold:<path> · wkey:<key> (to the window, for AppKit controls) · windows:<label> · chooseformats · mode:<list|icons|columns|gallery> · trail:<a|a/b> · pick:<path> ·
///        add:<file>[|<file>…][><folder>] (as a drop) · delete:<path> · rename:<path>=<name> · renameui:<path> · typename:<text> ·
///        newfolder · move:<a|b>><folder> · copyto:… · dup:<path> · cmdc · cmdv · clipfile:<file> (PZ_PASTEBOARD) · save · saveas:<file>[:zip|:7z] · saveasopen · saset:<key>=<value> · sasubmit · saresolve:<replace|keepboth> · cfolder:<folder> (压缩's 位置) · revert · undo · redo · sheetbtn:<title> (a button of the sheet shown) · endsheet · width:<points> (of the window) · wait · quit
@MainActor
enum Snapshot {
    static let dir: String? = ProcessInfo.processInfo.environment["PZ_SNAPSHOT"]
    private static var steps: [String] = []
    private static var counter = 0

    static var enabled: Bool { dir != nil }
    /// How an extraction would have been reported: "reveal" (select in
    /// Finder) or "notify" (the user was in another app). Written to the
    /// state file at once, as the window may close right after.
    static func recordFeedback(_ feedback: String, for results: [URL]) {
        guard let dir else { return }
        let f = URL(fileURLWithPath: dir).appendingPathComponent("state.txt")
        let old = (try? String(contentsOf: f, encoding: .utf8)) ?? ""
        let names = results.map(\.lastPathComponent).joined(separator: "|")
        try? (old + "extracted\tfeedback=\(feedback)\t\(names)\n").write(to: f, atomically: true, encoding: .utf8)
    }

    static var compress: CompressModel?
    /// Set when the window under test is replaced (展开为完整窗口, or the
    /// copy 存储为… opens): later steps act on the new window, and with
    /// `session` set, on its archive.
    private static var replacement: (() -> NSWindow?)?
    private static weak var replacementSession: ArchiveSession?

    static func retarget(session: ArchiveSession? = nil, _ window: @escaping () -> NSWindow?) {
        replacement = window
        if let session { replacementSession = session }
    }

    /// The batch under test, when the app started one (several archives in one request).
    private static var batch: BatchQueue?

    static func start(batch queue: BatchQueue, window: @escaping () -> NSWindow?) {
        guard enabled else { return }
        batch = queue
        start(session: nil, window: window)
    }

    private static func logBatch(_ label: String) {
        guard let dir, let q = batch else { return }
        let items = q.items.map { "\($0.name)=\($0.state)" }.joined(separator: "; ")
        let line = "\(label)\tfinished=\(q.isFinished)\tlowSpace=\(q.lowSpace.map(String.init) ?? "-")\t\(items)\n"
        let f = URL(fileURLWithPath: dir).appendingPathComponent("state.txt")
        let old = (try? String(contentsOf: f, encoding: .utf8)) ?? ""
        try? (old + line).write(to: f, atomically: true, encoding: .utf8)
    }

    static func start(session: ArchiveSession?, window: @escaping () -> NSWindow?) {
        guard enabled else { return }
        switch ProcessInfo.processInfo.environment["PZ_APPEARANCE"] {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: break
        }
        // Keep the window away from the pointer so no row shows a hover state.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard let w = window(), let vf = (w.screen ?? NSScreen.main)?.visibleFrame else { return }
            let mouse = NSEvent.mouseLocation
            let x = mouse.x < vf.midX ? vf.maxX - w.frame.width - 40 : vf.minX + 40
            w.setFrameTopLeftPoint(NSPoint(x: x, y: vf.maxY - 40))
        }
        steps = (ProcessInfo.processInfo.environment["PZ_SCRIPT"] ?? "snap,quit")
            .split(separator: ",").map(String.init)
        run(session: session, window: window)
    }

    private static func run(session: ArchiveSession?, window: @escaping () -> NSWindow?) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            guard !steps.isEmpty else { NSApp.terminate(nil); return }
            let session = replacementSession ?? session
            let step = steps.removeFirst()
            let parts = step.split(separator: ":", maxSplits: 1).map(String.init)
            let arg = parts.count > 1 ? parts[1] : ""
            switch parts[0] {
            case "snap":
                if let w = (replacement ?? window)() { write(w, name: arg) }
            case "snapframe":
                // The whole window, title bar and toolbar included.
                if let w = (replacement ?? window)(), let frame = w.contentView?.superview { write(frame, name: arg) }
            case "snapcard":
                if let w = (replacement ?? window)()?.childWindows?.first { write(w, name: arg) }
            case "expand": session?.onExpand?()
            case "agree": session?.agreeToLicense()
            case "install": session?.install()
            case "salvage": session?.salvage()
            case "disguised": session?.showDisguised()
            case "shortcut":
                // shortcut:<extract|compress>;<path|path…>;<folder>;<password>;<preset id>
                Task { @MainActor in
                    let f = arg.components(separatedBy: ";") + ["", "", "", ""]
                    let files = f[1].split(separator: "|").map { IntentFile(fileURL: URL(fileURLWithPath: String($0))) }
                    var log: String
                    do {
                        let to = f[2].isEmpty ? nil : IntentFile(fileURL: URL(fileURLWithPath: f[2], isDirectory: true))
                        let made: [IntentFile]
                        if f[0] == "extract" {
                            let i = ExtractArchivesIntent()
                            (i.archives, i.folder, i.password) = (files, to, f[3])
                            made = try await i.perform().value ?? []
                        } else {
                            let i = CompressFilesIntent()
                            (i.files, i.folder, i.password) = (files, to, f[3])
                            i.preset = f[4].isEmpty ? nil : PresetEntity(id: f[4], name: f[4])
                            made = try await i.perform().value ?? []
                        }
                        log = made.map { $0.fileURL?.path ?? "in memory" }.joined(separator: " | ")
                    } catch let e as Automation.Failure {
                        log = "failed: " + e.message
                    } catch { log = "failed: \(error)" }
                    NSLog("shortcut %@ -> %@", arg, log)
                }
            case "fontversion": session?.chooseFontVersion(Int(arg)!)
            case "installchosen": session?.installChosenFonts()
            case "quitinstall": session?.quitAndInstall()
            case "ejectagain": session?.retryEject()
            case "icons": session?.setViewMode(.icons)
            case "mode":
                if let m = ArchiveSession.ViewMode(rawValue: arg) { session?.setViewMode(m) }
            case "trail":
                // Column view: folders opened, "|" between them; the last chosen.
                let trail = arg.split(separator: "|").map(String.init)
                session?.columnTrail = trail
                if let last = trail.last { session?.selection = [last]; session?.cursor = last }
            case "pick":
                // One item by its path in the archive, chosen alone.
                session?.selection = [arg]; session?.cursor = arg; session?.anchor = arg
            case "list": session?.setViewMode(.list)
            case "select":
                if let s = session, let i = Int(arg), i < s.items.count { s.selection.insert(s.items[i].path) }
            case "open":
                if let s = session, let i = Int(arg), i < s.items.count { s.open(s.items[i]) }
            case "extract": session?.extractAll()
            case "test": session?.test()
            case "mount": session?.mount()
            case "extractsel": session?.extractSelected()
            case "extractto": session?.extractSelected(to: URL(fileURLWithPath: arg))
            case "search": session?.searchText = arg
            case "keepboth": session?.resolveConflict(.keepBoth)
            case "merge": session?.mergeIntoExisting()
            case "mergeas": session?.resolveMerge(arg == "skip" ? .skip : arg == "replace" ? .replace : .keepBoth)
            case "proceed": session?.continueDespiteLowSpace()
            case "batchstate": logBatch(arg)
            case "batchstop": batch?.stop()
            case "batchproceed": batch?.continueDespiteLowSpace()
            case "batchok": batch?.dismiss()
            case "batchhand":
                if let q = batch, let i = Int(arg), i < q.held.count { q.handOver(q.held[i].id) }
            case "forgetall":
                try! PasswordStore.forgetAll()
            case "book":
                // book:<password=note|…> makes 密码本 hold just these; "book" alone empties it.
                try! PasswordBook.shared.change { list in
                    list = arg.split(separator: "|").map { pair in
                        let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
                        return PasswordBook.Entry(note: kv[1], password: kv[0])
                    }
                }
            case "clickat", "shiftat", "cmdat":
                // clickat:<x>x<y> clicks there, from the top left, in the sheet shown or else the newest window;
                // shiftat and cmdat with ⇧ or ⌘ held.
                let at = arg.split(separator: "x").compactMap { Double($0) }
                let shown = NSApp.windows.filter { $0.isVisible && $0.styleMask.contains(.titled) }
                if let w = shown.compactMap(\.attachedSheet).first ?? shown.max(by: { $0.windowNumber < $1.windowNumber }) {
                    for c in 1...(at.count > 2 ? Int(at[2]) : 1) {
                        postMouse(w, at: NSPoint(x: at[0], y: w.frame.height - at[1]),
                                  flags: parts[0] == "shiftat" ? .shift : parts[0] == "cmdat" ? .command : [], count: c)
                    }
                }
            case "dragat":
                // dragat:<x>x<y>x<x>x<y> drags from the first place to the second, in the newest window;
                // with "xhold" at the end the button stays down.
                let at = arg.split(separator: "x").compactMap { Double($0) }
                if let w = NSApp.windows.filter({ $0.isVisible && $0.styleMask.contains(.titled) }).max(by: { $0.windowNumber < $1.windowNumber }) {
                    for (i, type) in ([.leftMouseDown] + Array(repeating: .leftMouseDragged, count: 8) + [.leftMouseUp] as [NSEvent.EventType]).enumerated() {
                        if type == .leftMouseUp && arg.hasSuffix("xhold") { break }
                        let t = Double(min(i, 8)) / 8
                        let p = NSPoint(x: at[0] + (at[2] - at[0]) * t, y: w.frame.height - at[1] - (at[3] - at[1]) * t)
                        let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                        if let e { NSApp.postEvent(e, atStart: false) }
                    }
                }
            case "selectall": workspace((replacement ?? window)())?.selectAll(nil)
            case "sortby": session?.sort = .choosing(SortOrder.Key(rawValue: arg)!)
            case "foldermenu":
                // Logs the menu of the empty space of a folder.
                if let session {
                    let menu = NSMenu()
                    FolderMenu.fill(menu, for: arg, in: session)
                    NSLog("MENU %@", menu.items.map { ([$0.title] + ($0.submenu?.items.map(\.title) ?? [])).joined(separator: ">") }.joined(separator: ","))
                }
            case "folderpick":
                // folderpick:<title> picks from the menu of the empty space of the folder shown.
                if let session, let folder = session.current?.folder {
                    let menu = NSMenu()
                    FolderMenu.fill(menu, for: folder, in: session)
                    menu.performActionForItem(at: menu.items.firstIndex { $0.title == arg }!)
                }
            case "menukey":
                // menukey:<1–4 or s> types it with ⌘, for the menu bar's commands: only with the app in front.
                if NSApp.keyWindow != nil {
                    // The menus go by the key's code, not only its character.
                    let codes: [String: UInt16] = ["1": 18, "2": 19, "3": 20, "4": 21, "s": 1]
                    let c = CGEvent(keyboardEventSource: nil, virtualKey: codes[arg]!, keyDown: true)!
                    c.flags = .maskCommand
                    let e = NSEvent(cgEvent: c)!
                    NSApp.postEvent(e, atStart: false)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { NSLog("menukey %@: shown as %@", arg, session?.viewMode.rawValue ?? "-") }
                } else {
                    NSLog("menukey %@: no window is key", arg)
                }
            case "bookmenu":
                // bookmenu:<title> picks from the next menu opened (by clickat, on the key button), logs what it offers, and closes it at once.
                NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
                    MainActor.assumeIsolated {
                        guard let m = note.object as? NSMenu else { return }
                        NSLog("MENU %@", m.items.map(\.title).joined(separator: ","))
                        m.cancelTrackingWithoutAnimation()
                        if let i = m.items.firstIndex(where: { $0.title == arg }) { m.performActionForItem(at: i) }
                    }
                }
            case "field":
                // field:<n>=<text> types into the nth text field of the sheet shown.
                let kv = arg.split(separator: "=", maxSplits: 1).map(String.init)
                if let sheet = NSApp.windows.compactMap(\.attachedSheet).first {
                    let fields = views(in: sheet.contentView).compactMap { $0 as? NSTextField }.filter(\.isEditable)
                    sheet.makeFirstResponder(fields[Int(kv[0])!])
                    (sheet.firstResponder as? NSTextView)?.insertText(kv[1], replacementRange: NSRange(location: NSNotFound, length: 0))
                } else {
                    NSLog("Snapshot: no sheet for %@", arg)
                }
            case "bookstate":
                // Logs what 密码本 holds (test passwords only).
                NSLog("BOOK %@", try! PasswordBook.read().map { "\($0.note)=\($0.password)" }.joined(separator: ","))
            case "rememberin": UserDefaults.standard.set(arg, forKey: Preferences.rememberInKey)
            case "front":
                // Another app comes to the front, as when the user leaves.
                guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: arg).first else {
                    fatalError("front:\(arg): no such app running")
                }
                app.activate()
            case "replace": session?.resolveConflict(.replace)
            case "pw": session?.submitPassword(arg)
            case "remember": session?.rememberPassword = true
            case "haspw":
                // Logs whether the keychain holds a password for the archive.
                if let s = session, let w = (replacement ?? window)() {
                    let fp = try! PasswordStore.fingerprint(of: s.archiveURL)
                    let has = (try! PasswordStore.password(for: fp)) != nil
                    logState(s, w, label: has ? "haspw-yes" : "haspw-no")
                }
            case "storepw", "forgetpw":
                // storepw:<password> remembers a password for the archive as
                // if it had proven right; forgetpw removes it.
                if let s = session {
                    let fp = try! PasswordStore.fingerprint(of: s.archiveURL)
                    if parts[0] == "storepw" {
                        try! PasswordStore.save(arg, for: fp, archiveName: s.displayName)
                    } else {
                        try! PasswordStore.forget(fp)
                    }
                }
            case "cancel": session?.cancel(); compress?.cancel()
            case "submit": compress?.submit()
            case "password": compress?.options.usePassword = true; compress?.password = "secret"
            case "more": compress?.showMore = true
            case "format":
                guard let f = CompressRequest.Format(rawValue: arg) else { preconditionFailure("format \(arg)") }
                compress?.options.format = f
            case "preset":
                guard let p = PresetStore.shared.preset(arg) else { preconditionFailure("preset \(arg)") }
                compress?.choose(p)
            case "preseteditor":
                // The popover's content in a window of its own.
                NSWindow(contentViewController: NSHostingController(rootView: PresetEditor(title: String(localized: "New Preset"), name: arg, symbol: "star") { _, _ in }))
                    .makeKeyAndOrderFront(nil)
            case "savepreset": compress?.saveAsPreset(name: arg, symbol: "leaf")
            case "encnames": compress?.options.encryptNames = true
            case "split": compress?.options.split = true; compress?.options.volumeSize = Int(arg) ?? 0
            case "separately": compress?.separately = true
            case "testafter": compress?.testAfter = true
            case "trash": compress?.trashOriginals = true
            case "excludepage": compress?.page = .exclude
            case "sensitivepage": compress?.showSensitive()
            case "exgit": compress?.options.excludeGitIgnored = true
            case "exvcs": compress?.options.excludeVersionControl = true
            case "exsecrets": compress?.options.sensitiveFiles = .exclude
            case "exname": compress?.options.excludedNames.append(arg)
            case "putback":
                if let m = compress, let item = m.leftOut.first(where: { m.shownPath($0.path) == arg }) { m.setPutBack(item, true) }
            case "mainpage": compress?.page = .main
            case "clipc": compress?.copyToPasteboard()
            case "genpw": compress?.options.usePassword = true; compress?.generatePassword()
            case "updatec": compress?.update()
            case "onlyinarchive": compress?.resolveOnlyInArchive(remove: arg == "remove")
            case "namec": compress?.name = arg
            case "keepbothc": compress?.resolveConflict(.keepBoth)
            case "cfolder": compress?.folder = URL(fileURLWithPath: arg)
            case "encoding": session?.setEncoding(arg)
            case "snapall":
                for (i, w) in NSApp.windows.enumerated() where w.isVisible { write(w, name: "\(arg)-w\(i)") }
            case "encmenu": NotificationCenter.default.post(name: .showEncodingMenu, object: nil)
            case "dragsel":
                // dragsel:<folder>: what a drop of the selection into a folder
                // does: read each file URL off the drag pasteboard, copy it there.
                if let s = session, let first = s.selectedNodes.first {
                    let pb = NSPasteboard(name: NSPasteboard.Name("Oru.snapshot.\(UUID().uuidString)"))
                    pb.clearContents()
                    pb.writeObjects(DragOut.nodes(from: first, in: s).compactMap { DragOut.item(for: $0, in: s) })
                    for item in pb.pasteboardItems ?? [] {
                        guard let string = item.string(forType: .fileURL), let url = URL(string: string) else {
                            NSLog("Snapshot: a dragged item gave no file URL")
                            continue
                        }
                        do {
                            try FileManager.default.copyItem(at: url, to: URL(fileURLWithPath: arg).appendingPathComponent(url.lastPathComponent))
                        } catch {
                            NSLog("Snapshot: copying %@ failed: %@", url.path, String(describing: error))
                        }
                    }
                    pb.releaseGlobally()
                }
            case "ql":
                if let w = window(), let wc = w.windowController as? MiniWindowController { wc.debugToggleQuickLook() }
            case "about":
                // 关于 Oru is the first item of the app menu.
                NSApp.mainMenu?.items.first?.submenu?.performActionForItem(at: 0)
            case "licenses":
                // Shown directly, without going through the About window.
                let w = NSWindow(contentViewController: NSHostingController(rootView: LicensesView()))
                w.makeKeyAndOrderFront(nil)
            case "settings":
                // settings[:tab]. The scene is reached through its menu item (⌘,).
                if !arg.isEmpty { UserDefaults.standard.set(arg, forKey: "settingsTab") }
                if let menu = NSApp.mainMenu?.items.first?.submenu,
                   let i = menu.items.firstIndex(where: { $0.keyEquivalent == "," }) {
                    menu.performActionForItem(at: i)
                }
            case "click", "cmdclick", "shiftclick", "dblclick":
                // Real mouse events through the app's event queue. Rows are
                // located from the prototype's metrics (header 56 pt, rows 38 pt).
                // "N@x" clicks row N at x points from the left (a triangle).
                let spec = arg.split(separator: "@")
                if let w = window(), let i = Int(spec.first ?? "") {
                    let y = rowY(w, session, i)
                    let x = spec.count > 1 ? Double(spec[1]) ?? 120 : 120
                    let flags: NSEvent.ModifierFlags = parts[0] == "cmdclick" ? .command : parts[0] == "shiftclick" ? .shift : []
                    let clicks = parts[0] == "dblclick" ? 2 : 1
                    for c in 1...clicks { postMouse(w, at: NSPoint(x: x, y: y), flags: flags, count: c) }
                }
            case "key":
                if let w = window() { postKey(w, arg) }
            case "wkey":
                // Handed to the window directly: an AppKit control (the
                // workspace's outline) acts on keys only through its window,
                // and a queued event does not reach a window of an app in
                // the background.
                if let w = (replacement ?? window)() { postKey(w, arg, direct: true) }
            case "type":
                if let w = window() { for ch in arg { postKey(w, String(ch)) } }
            case "state":
                if let w = (replacement ?? window)() { logState(session, w, label: arg) }
            case "disclose", "discloseall", "fold":
                // A folder by its path in the archive, opened or closed in place.
                if let s = session, let n = s.current?.tree.node(at: arg) {
                    s.setExpanded(n, parts[0] != "fold", all: parts[0] == "discloseall")
                }
            case "qlsnap":
                // The space-bar preview's view, drawn here for the archive
                // open: the Quick Look panel itself is the system's.
                if let info = session?.levels.first?.info {
                    let content = PreviewContent.listed(info)
                    let w = NSWindow(contentViewController: NSHostingController(rootView: PreviewView(content: content)
                        .frame(width: content.preferredSize.width, height: content.preferredSize.height)))
                    w.orderFront(nil)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        write(w, name: arg)
                        w.close()
                    }
                }
            case "chooseformats":
                // What the welcome window's "Choose Formats…" button runs.
                AppDelegate.shared.showSettings(tab: "formats")
            case "windows":
                // Every window shown, and the Settings tab.
                guard let dir else { break }
                let titles = NSApp.windows.filter(\.isVisible).map { $0.title.isEmpty ? String(describing: type(of: $0)) : $0.title }
                let f = URL(fileURLWithPath: dir).appendingPathComponent("state.txt")
                let old = (try? String(contentsOf: f, encoding: .utf8)) ?? ""
                let tab = UserDefaults.standard.string(forKey: "settingsTab") ?? "-"
                try? (old + "\(arg)\twindows=\(titles.joined(separator: "|"))\ttab=\(tab)\n").write(to: f, atomically: true, encoding: .utf8)
            case "back": session?.goBack()
            case "close": (replacement ?? window)()?.performClose(nil)
            case "forward": session?.goForward()
            case "click2":
                // The second click of a double click, posted as its own step.
                if let w = window(), let i = Int(arg) {
                    postMouse(w, at: NSPoint(x: 120, y: rowY(w, session, i)), flags: [], count: 2)
                }
            case "menu":
                // Trigger a menu item by title path, e.g. menu:显示/文件名编码/繁体中文（Big5）
                var menu = NSApp.mainMenu
                let titles = arg.split(separator: "/").map(String.init)
                var found: [String] = []
                for (k, t) in titles.enumerated() {
                    guard let m = menu else { break }
                    // SwiftUI fills submenus when they open; ask for that first.
                    m.delegate?.menuNeedsUpdate?(m)
                    m.update()
                    found = m.items.map(\.title)
                    guard let idx = m.items.firstIndex(where: { $0.title == t }) else { break }
                    if k == titles.count - 1 { m.performActionForItem(at: idx); found = ["performed"] } else { menu = m.items[idx].submenu }
                }
                if let dir { try? found.joined(separator: "\n").write(toFile: dir + "/menu-step.txt", atomically: true, encoding: .utf8) }
            case "menus":
                var out = ""
                func dump(_ m: NSMenu, _ depth: Int) {
                    for item in m.items where !item.isSeparatorItem {
                        out += String(repeating: "  ", count: depth) + item.title + (item.isEnabled ? "" : " [disabled]") + "\n"
                        if let sub = item.submenu, depth < 2 { m.update(); dump(sub, depth + 1) }
                    }
                }
                if let main = NSApp.mainMenu {
                    // Let SwiftUI rebuild menus the way opening them would.
                    for item in main.items { if let sub = item.submenu { sub.delegate?.menuNeedsUpdate?(sub); sub.update() } }
                    dump(main, 0)
                }
                if let dir { try? out.write(toFile: dir + "/menus-\(arg).txt", atomically: true, encoding: .utf8) }
            case "add":
                // What a drop does: the window settles name clashes, then adds.
                let spec = arg.split(separator: ">", maxSplits: 1).map(String.init)
                let urls = spec[0].split(separator: "|").map { URL(fileURLWithPath: String($0)) }
                session?.onAddRequest?(urls, spec.count > 1 ? spec[1] : (session?.current?.folder ?? ""))
            case "delete":
                if let s = session, let n = s.current?.tree.node(at: arg) { s.delete([n]) }
            case "rename":
                let spec = arg.split(separator: "=", maxSplits: 1).map(String.init)
                if let s = session, let n = s.current?.tree.node(at: spec[0]) { s.rename(n, to: spec[1]) }
            case "renameui":
                // 重新命名 as the menu starts it: in place, in every view.
                session?.selection = [arg]
                (workspace((replacement ?? window)()))?.renameSelected()
            case "typename":
                // Types into the name being edited and ends the editing with Return.
                if let w = (replacement ?? window)(), let editor = w.firstResponder as? NSTextView {
                    editor.string = arg
                    editor.insertNewline(nil)
                } else if let sheet = (replacement ?? window)()?.attachedSheet,
                          let field = views(in: sheet.contentView).compactMap({ $0 as? NSTextField }).first(where: \.isEditable) {
                    field.stringValue = arg
                }
            case "newfolder": workspace((replacement ?? window)())?.newFolder()
            case "move", "copyto":
                // move:<path|path…>><folder>, as a drag inside the window does (copyto: with Option).
                let spec = arg.split(separator: ">", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                session?.onMoveRequest?(spec[0].split(separator: "|").map(String.init), spec[1], parts[0] == "copyto")
            case "cmdc":
                let w = (replacement ?? window)()
                if let ws = workspace(w) { ws.copy(nil) } else { (w?.windowController as? MiniWindowController)?.copy(nil) }
            case "cmdv": workspace((replacement ?? window)())?.paste(nil)
            case "clipfile":
                // A file put on the harness's own pasteboard, as Finder's 拷贝 would.
                guard let name = ProcessInfo.processInfo.environment["PZ_PASTEBOARD"] else { fatalError("clipfile needs PZ_PASTEBOARD") }
                let pb = NSPasteboard(name: .init(name))
                pb.clearContents()
                pb.writeObjects([URL(fileURLWithPath: arg) as NSURL])
            case "clipout":
                // What pasting in Finder does: read the file URLs, copy them into a folder.
                guard let name = ProcessInfo.processInfo.environment["PZ_PASTEBOARD"] else { fatalError("clipout needs PZ_PASTEBOARD") }
                let urls = NSPasteboard(name: .init(name)).readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
                for url in urls {
                    do {
                        try FileManager.default.copyItem(at: url, to: URL(fileURLWithPath: arg).appendingPathComponent(url.lastPathComponent))
                    } catch {
                        NSLog("Snapshot: pasting %@ failed: %@", url.path, String(describing: error))
                    }
                }
            case "dup":
                if let s = session, let n = s.current?.tree.node(at: arg) { s.duplicate([n]) }
            case "openfile":
                // Opens an item in its default app, as a double click does.
                if let s = session, let n = s.current?.tree.node(at: arg) { s.open(n) }
            case "setpw":
                // setpw:<password>[:aes|:names]
                let parts = arg.split(separator: ":").map(String.init)
                let zip = session?.current?.info.format == "zip"
                session?.setProtection(UpdateRequest.Protection(
                    password: parts[0], encryption: zip ? (parts.contains("aes") ? .aes256 : .standard) : nil,
                    encryptNames: parts.contains("names")))
            case "removepw": session?.removePassword()
            case "pwsheet": workspace((replacement ?? window)())?.askPassword()
            case "snapsheet":
                if let s = (replacement ?? window)()?.attachedSheet { write(s, name: arg) }
            case "relocate": session?.relocate(to: URL(fileURLWithPath: arg))
            case "titlemenu":
                // The title's menu as it would open: each item, - when disabled.
                if let ws = workspace((replacement ?? window)()), let dir {
                    let items = ws.titleMenu().items.map { $0.isSeparatorItem ? "|" : ($0.isEnabled ? "" : "-") + $0.title }
                    try? items.joined(separator: "\n").write(toFile: dir + "/titlemenu-\(arg).txt", atomically: true, encoding: .utf8)
                }
            case "save": session?.save()
            case "saveas":
                // saveas:<file>[:zip|:7z]: 存储为… with that name, place and format, else as it opens.
                let parts = arg.split(separator: ":").map(String.init)
                let ws = workspace((replacement ?? window)())
                ws?.saveAs()
                if let m = ws?.saveAsModel {
                    let url = URL(fileURLWithPath: parts[0])
                    m.folder = url.deletingLastPathComponent()
                    m.name = url.deletingPathExtension().lastPathComponent
                    if parts.count > 1 {
                        guard let f = CompressRequest.Format(rawValue: parts[1]) else { preconditionFailure("saveas format \(parts[1])") }
                        m.options.format = f
                    }
                    m.submit()
                }
            case "saveasopen": workspace((replacement ?? window)())?.saveAs()
            case "saset":
                // saset:<key>=<value> on the 存储为… panel shown: format, preset,
                // level, pw (a password, off, or keep), split (MB), name, folder.
                guard let m = workspace((replacement ?? window)())?.saveAsModel else { break }
                let kv = arg.split(separator: "=", maxSplits: 1).map(String.init)
                switch kv[0] {
                case "format":
                    guard let f = CompressRequest.Format(rawValue: kv[1]) else { preconditionFailure("saset format \(kv[1])") }
                    m.options.format = f
                case "preset":
                    guard let p = PresetStore.shared.preset(kv[1]) else { preconditionFailure("saset preset \(kv[1])") }
                    m.choose(p)
                case "level": m.options.level = kv[1] == "small" ? .small : kv[1] == "fast" ? .fast : .normal
                case "pw":
                    switch kv[1] {
                    case "off": m.options.usePassword = false
                    case "keep": m.options.usePassword = true; m.password = ""
                    default: m.options.usePassword = true; m.password = kv[1]
                    }
                case "split":
                    guard let mb = Int(kv[1]) else { preconditionFailure("saset split \(kv[1])") }
                    m.options.split = true
                    m.options.volumeSize = mb
                case "name": m.name = kv[1]
                case "folder": m.folder = URL(fileURLWithPath: kv[1])
                default: preconditionFailure("saset \(kv[0])")
                }
            case "sasubmit": workspace((replacement ?? window)())?.saveAsModel?.submit()
            case "saresolve":
                workspace((replacement ?? window)())?.saveAsModel?.resolveConflict(arg == "replace" ? .replace : .keepBoth)
            case "revert": session?.revert()
            case "undo": session?.undoManager.undo()
            case "redo": session?.undoManager.redo()
            case "sheetbtn":
                if let sheet = (replacement ?? window)()?.attachedSheet ?? NSApp.windows.compactMap(\.attachedSheet).first,
                   let button = views(in: sheet.contentView).compactMap({ $0 as? NSButton }).first(where: { $0.title == arg }) {
                    button.performClick(nil)
                } else {
                    NSLog("Snapshot: no sheet button %@", arg)
                }
            case "endsheet":
                // Closes the sheet shown: the app does not quit under one.
                let w = (replacement ?? window)()
                if let m = workspace(w)?.saveAsModel {
                    m.cancel()
                } else if let w, let sheet = w.attachedSheet {
                    w.endSheet(sheet)
                }
            case "width":
                if let w = (replacement ?? window)() {
                    w.setFrame(NSRect(x: w.frame.minX, y: w.frame.minY, width: Double(arg)!, height: w.frame.height), display: true)
                }
            case "wait": break
            case "activate":
                // For pictures of the windows as they look in use.
                NSApp.activate(ignoringOtherApps: true)
                (replacement ?? window)()?.makeKeyAndOrderFront(nil)
            case "quit": NSApp.terminate(nil)
            default: NSLog("Snapshot: unknown step %@", step)
            }
            run(session: session, window: window)
        }
    }

    private static func workspace(_ w: NSWindow?) -> WorkspaceWindowController? {
        w?.windowController as? WorkspaceWindowController
    }

    private static func views(in root: NSView?) -> [NSView] {
        guard let root else { return [] }
        return [root] + root.subviews.flatMap { views(in: $0) }
    }

    /// Window y of row `i`, accounting for the path bar and encoding banner.
    private static func rowY(_ w: NSWindow, _ session: ArchiveSession?, _ i: Int) -> CGFloat {
        var top: CGFloat = 56 + 2
        if session?.isAtRoot == false { top += 21 }
        if session?.encoding?.unsure == true { top += 42 }
        return (w.contentView?.bounds.height ?? 0) - (top + CGFloat(i) * 38 + 18)
    }

    private static func postMouse(_ w: NSWindow, at p: NSPoint, flags: NSEvent.ModifierFlags, count: Int) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1)
            if let e { NSApp.postEvent(e, atStart: false) }
        }
    }

    private static func postKey(_ w: NSWindow, _ key: String, direct: Bool = false) {
        let (chars, code, flags): (String, UInt16, NSEvent.ModifierFlags) = switch key {
        case "return": ("\r", 36, [])
        case "esc": ("\u{1b}", 53, [])
        case "space": (" ", 49, [])
        case "cmda": ("a", 0, .command)
        case "cmdw": ("w", 13, .command)
        case "down": ("\u{F701}", 125, [.numericPad, .function])
        case "up": ("\u{F700}", 126, [.numericPad, .function])
        case "left": ("\u{F702}", 123, [.numericPad, .function])
        case "right": ("\u{F703}", 124, [.numericPad, .function])
        case "optright": ("\u{F703}", 124, [.option, .numericPad, .function])
        case "shiftdown": ("\u{F701}", 125, [.shift, .numericPad, .function])
        case "shiftup": ("\u{F700}", 126, [.shift, .numericPad, .function])
        case "cmddown": ("\u{F701}", 125, [.command, .numericPad, .function])
        case "cmdup": ("\u{F700}", 126, [.command, .numericPad, .function])
        default: (key, 0, [])
        }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                     windowNumber: w.windowNumber, context: nil, characters: chars,
                                     charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)
            guard let e else { continue }
            if direct { w.sendEvent(e) } else { NSApp.postEvent(e, atStart: false) }
        }
    }

    private static func logState(_ session: ArchiveSession?, _ w: NSWindow, label: String) {
        guard let dir else { return }
        let phase = session.map { String(describing: $0.phase) } ?? "-"
        let sel = session.map { $0.selection.sorted().joined(separator: "|") } ?? "-"
        let folder = session.map { ($0.location.nested + [$0.location.folder]).joined(separator: " > ") } ?? "-"
        let thumbs = session.map { "\($0.thumbnails.loaded)/\($0.thumbnails.failures)" } ?? "-"
        let rows = session.map { "\($0.listRows.count) cursor=\($0.cursor ?? "-") trail=\($0.columnTrail.joined(separator: "|"))" } ?? "-"
        // Editing: whether there are edits, every item of the archive shown (pending ones
        // marked *), and what a sheet over the window says.
        let edited = session.map { $0.isEdited ? "yes" : "no" } ?? "-"
        let tree = session?.current.map { l in
            l.tree.descendants(of: "").map { $0.path + ($0.pending ? "*" : "") }.sorted().joined(separator: "|")
        } ?? "-"
        let sheet = w.attachedSheet.map { s in
            views(in: s.contentView).compactMap { ($0 as? NSTextField).flatMap { $0.isEditable ? nil : $0.stringValue } }
                .filter { !$0.isEmpty }.joined(separator: " / ")
        } ?? "-"
        // Hidden items (存储 with nothing to save) marked -.
        let toolbar = w.toolbar?.items.map { ($0.isHidden ? "-" : "") + $0.itemIdentifier.rawValue }.joined(separator: "|") ?? "-"
        // The width the toolbar gives the title, and what the title needs.
        let title = w.toolbar?.items.compactMap { $0.view as? TitleControl }.first.map { "\($0.bounds.width)/\($0.fittingSize.width)" } ?? "-"
        let line = "\(label)\tedited=\(edited)\ttoolbar=\(toolbar)\ttitle=\(w.title)|\(w.subtitle)\ttitleWidth=\(title)\ttree=\(tree)\tsheet=\(sheet)\tphase=\(phase)\tsel=\(sel)\tfolder=\(folder)\tthumbs=\(thumbs)\trows=\(rows)\tfocus=\(w.firstResponder.map { String(describing: type(of: $0)) } ?? "-")\tvisible=\(w.isVisible)\tactive=\(NSApp.isActive)\tlang=\(Bundle.main.preferredLocalizations.first ?? "-"):\(String(localized: "Cancel"))\tframe=\(NSStringFromRect(w.frame))\tenc=\(session.flatMap { $0.encryption.map { "\($0)" } } ?? "-")\n"
        let f = URL(fileURLWithPath: dir).appendingPathComponent("state.txt")
        let old = (try? String(contentsOf: f, encoding: .utf8)) ?? ""
        try? (old + line).write(to: f, atomically: true, encoding: .utf8)
    }

    static func write(_ window: NSWindow, name: String) {
        guard let view = window.contentView else { return }
        write(view, name: name)
    }

    static func write(_ view: NSView, name: String) {
        guard let dir else { return }
        counter += 1
        let bounds = view.bounds
        guard let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else { return }
        view.cacheDisplay(in: bounds, to: rep)
        let file = URL(fileURLWithPath: dir).appendingPathComponent(String(format: "%02d-%@.png", counter, name.isEmpty ? "snap" : name))
        do {
            try rep.representation(using: .png, properties: [:])?.write(to: file)
        } catch {
            NSLog("Snapshot: cannot write %@: %@", file.path, error.localizedDescription)
        }
    }
}
#endif
