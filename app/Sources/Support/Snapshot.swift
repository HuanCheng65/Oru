#if DEBUG
import AppKit
import Combine

/// Debug-only visual check: with PZ_SNAPSHOT=<dir> the app runs the steps in
/// PZ_SCRIPT (comma separated) against the first window, writes a PNG of the
/// window's content after each `snap`, then quits.
///
/// Steps: snap[:name] · icons · list · select:N · open:N · extract · extractsel ·
///        keepboth · replace · pw:<password> · cancel · encoding:<id> · wait · quit
@MainActor
enum Snapshot {
    static let dir: String? = ProcessInfo.processInfo.environment["PZ_SNAPSHOT"]
    private static var steps: [String] = []
    private static var counter = 0

    static var enabled: Bool { dir != nil }

    static var compress: CompressModel?

    static func start(session: ArchiveSession?, window: @escaping () -> NSWindow?) {
        guard enabled else { return }
        switch ProcessInfo.processInfo.environment["PZ_APPEARANCE"] {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: break
        }
        steps = (ProcessInfo.processInfo.environment["PZ_SCRIPT"] ?? "snap,quit")
            .split(separator: ",").map(String.init)
        run(session: session, window: window)
    }

    private static func run(session: ArchiveSession?, window: @escaping () -> NSWindow?) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            guard !steps.isEmpty else { NSApp.terminate(nil); return }
            let step = steps.removeFirst()
            let parts = step.split(separator: ":", maxSplits: 1).map(String.init)
            let arg = parts.count > 1 ? parts[1] : ""
            switch parts[0] {
            case "snap":
                if let w = window() { write(w, name: arg) }
            case "icons": session?.setViewMode(.icons)
            case "list": session?.setViewMode(.list)
            case "select":
                if let s = session, let i = Int(arg), i < s.items.count { s.selection.insert(s.items[i].path) }
            case "open":
                if let s = session, let i = Int(arg), i < s.items.count { s.open(s.items[i]) }
            case "extract": session?.extractAll()
            case "extractsel": session?.extractSelected()
            case "keepboth": session?.resolveConflict(.keepBoth)
            case "replace": session?.resolveConflict(.replace)
            case "pw": session?.submitPassword(arg)
            case "cancel": session?.cancel()
            case "submit": compress?.submit()
            case "password": compress?.usePassword = true; compress?.password = "secret"
            case "more": compress?.showMore = true
            case "encoding": session?.setEncoding(arg)
            case "snapall":
                for (i, w) in NSApp.windows.enumerated() where w.isVisible { write(w, name: "\(arg)-w\(i)") }
            case "encmenu": NotificationCenter.default.post(name: .showEncodingMenu, object: nil)
            case "dragtest":
                // Load the drag provider's file the way a drop target would.
                if let s = session, let i = Int(arg), i < s.items.count {
                    let provider = DragOut.provider(for: s.items[i], session: s)
                    let type = provider.registeredTypeIdentifiers.first ?? "public.data"
                    _ = provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                        let size = url.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] }
                        let line = "dragtest \(url?.lastPathComponent ?? "nil") size=\(String(describing: size)) error=\(String(describing: error))\n"
                        if let dir = Snapshot.dir {
                            let f = URL(fileURLWithPath: dir).appendingPathComponent("dragtest.txt")
                            let old = (try? String(contentsOf: f, encoding: .utf8)) ?? ""
                            try? (old + line).write(to: f, atomically: true, encoding: .utf8)
                        }
                    }
                }
            case "ql":
                if let w = window(), let wc = w.windowController as? MiniWindowController { wc.debugToggleQuickLook() }
            case "settings":
                // The SwiftUI Settings scene is reached through its menu item (⌘,).
                if let menu = NSApp.mainMenu?.items.first?.submenu,
                   let i = menu.items.firstIndex(where: { $0.keyEquivalent == "," }) {
                    menu.performActionForItem(at: i)
                }
            case "wait": break
            case "quit": NSApp.terminate(nil)
            default: NSLog("Snapshot: unknown step %@", step)
            }
            run(session: session, window: window)
        }
    }

    static func write(_ window: NSWindow, name: String) {
        guard let dir, let view = window.contentView else { return }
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
