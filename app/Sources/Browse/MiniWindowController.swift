import AppKit
import Combine
import Quartz
import SwiftUI

/// Borderless-looking panel that can take keyboard focus and grows downward.
final class MiniPanel: NSPanel {
    var onCancel: (() -> Void)?
    var onKey: ((NSEvent) -> Bool)?
    var onSelectAll: (() -> Void)?

    /// 编辑 › 全选 (⌘A) arrives here through the responder chain.
    override func selectAll(_ sender: Any?) {
        if let onSelectAll { onSelectAll() } else { super.selectAll(sender) }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    override func keyDown(with event: NSEvent) {
        if onKey?(event) == true { return }
        super.keyDown(with: event)
    }

    /// Keep the top edge fixed when the content changes height, so the
    /// window stays where it appeared next to the pointer.
    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        var r = frameRect
        if isVisible, r.size.height != frame.size.height, r.origin.x == frame.origin.x {
            r.origin.y = frame.maxY - r.size.height
            if let screen = screen ?? NSScreen.main, r.minY < screen.visibleFrame.minY {
                r.origin.y = screen.visibleFrame.minY
            }
        }
        // Widened for a disk image's layout: still all on the screen.
        if isVisible, r.size.width > frame.size.width, r.origin.x == frame.origin.x, let vf = (screen ?? NSScreen.main)?.visibleFrame {
            r.origin.x = max(vf.minX + 8, min(r.origin.x, vf.maxX - r.size.width - 8))
        }
        super.setFrame(r, display: flag)
    }
}

@MainActor
final class MiniWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    let session: ArchiveSession
    private let quickLook = QuickLookSource()
    var onClosed: ((MiniWindowController) -> Void)?
    /// 展开为完整窗口: the app opens a workspace on this session, then calls handOver().
    var onExpand: ((MiniWindowController) -> Void)? {
        didSet {
            session.onExpand = onExpand == nil ? nil : { [weak self] in
                guard let self else { return }
                self.onExpand?(self)
            }
        }
    }
    /// The session now belongs to a workspace window: closing this panel
    /// must not end it.
    private var handedOver = false
    /// Set while a right-click extraction runs with the window not yet shown.
    private var pendingReveal: AnyCancellable?
    private var revealOccupied: [NSRect] = []

    init(session: ArchiveSession) {
        self.session = session
        let panel = MiniPanel(contentRect: NSRect(x: 0, y: 0, width: Metrics.width, height: 200),
                              styleMask: [.titled, .closable, .fullSizeContentView],
                              backing: .buffered, defer: true)
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.title = session.displayName
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .utilityWindow
        for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(b)?.isHidden = true
        }
        let host = NSHostingController(rootView: MiniWindowView(session: session))
        host.sizingOptions = [.preferredContentSize]
        // The title bar is transparent and empty: no inset, content starts at the top.
        host.safeAreaRegions = []
        panel.contentViewController = host
        super.init(window: panel)
        panel.delegate = self
        panel.onCancel = { [weak session] in session?.cancel() }
        panel.onKey = { [weak self] e in self?.handleKey(e) ?? false }
        panel.onSelectAll = { [weak session] in
            guard let session, case .browsing = session.phase else { return }
            session.selection = Set(session.items.map(\.path))
        }
        session.onClose = { [weak self] in self?.close() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// 编辑 › 拷贝: the selection, to paste in Finder or another archive.
    @objc func copy(_ sender: Any?) {
        guard case .browsing = session.phase else { return }
        Clipboard.copy(session.selectedNodes, from: session)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard item.action == #selector(copy(_:)) else { return true }
        if case .browsing = session.phase { return !session.selection.isEmpty }
        return false
    }

    /// Appear next to the pointer, kept on the pointer's screen.
    /// Appears next to the pointer. Several archives opened together would
    /// land on one spot, so a window whose top-left corner would sit on an
    /// `occupied` window's steps down and right until it is clear.
    func showNearPointer(occupied: [NSRect] = []) {
        guard let panel = window else { return }
        panel.layoutIfNeeded()
        let size = panel.frame.size
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        var origin = NSPoint(x: mouse.x + 14, y: mouse.y - 10 - size.height)
        let clamp = { (o: NSPoint) -> NSPoint in
            guard let vf = screen?.visibleFrame else { return o }
            return NSPoint(x: min(max(o.x, vf.minX + 8), vf.maxX - size.width - 8),
                           y: min(max(o.y, vf.minY + 8), vf.maxY - size.height - 8))
        }
        origin = clamp(origin)
        let step: CGFloat = 24
        let taken = { (o: NSPoint) in
            occupied.contains { abs($0.minX - o.x) < step / 2 && abs($0.maxY - (o.y + size.height)) < step / 2 }
        }
        for _ in 0..<occupied.count where taken(origin) {
            let next = clamp(NSPoint(x: origin.x + step, y: origin.y - step))
            // Pinned against the screen's corner: stop rather than loop in place.
            if next == origin { break }
            origin = next
        }
        panel.setFrameOrigin(origin)
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            panel.animator().alphaValue = 1
        }
    }

    private func handleKey(_ e: NSEvent) -> Bool {
        let flags = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard case .browsing = session.phase else { return false }
        if e.keyCode == 49, flags.isEmpty {  // space
            toggleQuickLook()
            return true
        }
        // Arrow keys as in Finder: up/down move (shift extends), left/right
        // move between tiles in icon view, ⌘↓ opens. ⌘↑ is 前往 › 上层文件夹.
        let columns = session.shownMode.inMiniWindow == .icons ? 4 : 1
        // Arrow keys always carry .numericPad and .function; only the real
        // modifiers decide.
        let mods = flags.intersection([.command, .shift, .option, .control])
        let shift = mods == .shift
        let plain = mods.isEmpty || shift
        switch (e.keyCode, mods) {
        case (125, .command): session.openCursor()
        case (125, _) where plain: session.moveSelection(by: columns, extend: shift, in: session.visibleNodes)
        case (126, _) where plain: session.moveSelection(by: -columns, extend: shift, in: session.visibleNodes)
        case (124, _) where plain && columns > 1: session.moveSelection(by: 1, extend: shift, in: session.visibleNodes)
        case (123, _) where plain && columns > 1: session.moveSelection(by: -1, extend: shift, in: session.visibleNodes)
        // In the list, → opens the folder at the cursor in place and ←
        // closes it, or goes to the folder holding the row; Option: all
        // folders inside too. As in Finder's list view.
        case (124, []), (124, .option):
            guard columns == 1, let node = cursorNode, node.isDir, !session.isSearching else { return false }
            session.setExpanded(node, true, all: mods == .option)
        case (123, []), (123, .option):
            guard columns == 1, let node = cursorNode, !session.isSearching else { return false }
            if node.isDir && session.isExpanded(node) {
                session.setExpanded(node, false, all: mods == .option)
            } else if let parent = session.visibleNodes.first(where: { $0.path == node.parent }) {
                session.selection = [parent.path]
                session.anchor = parent.path
                session.cursor = parent.path
            }
        default: return false
        }
        return true
    }

    private var cursorNode: Node? {
        session.cursor.flatMap { c in session.visibleNodes.first { $0.path == c } }
    }

    /// For a right-click 解压: the extraction runs with no window. It appears
    /// when the user must decide something (password, conflict, a doubtful
    /// encoding, a problem), or after a second so progress can be seen; a
    /// quick extraction ends with only the result selected in Finder.
    func showWhenNeeded(occupied: [NSRect]) {
        revealOccupied = occupied
        pendingReveal = session.$phase.sink { [weak self] _ in
            // The phase passes through browsing on its way to extracting
            // within one turn of the run loop: judge it once that settles.
            DispatchQueue.main.async { self?.reveal(force: false) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.reveal(force: true) }
    }

    private func reveal(force: Bool) {
        guard pendingReveal != nil else { return }
        if !force {
            switch session.phase {
            case .loading, .extracting, .saving, .testing, .installing: return
            default: break
            }
        }
        pendingReveal = nil
        showNearPointer(occupied: revealOccupied)
        // Finder stays active after a right-click and does not hand over
        // activation, so the cooperative activate() is refused; the user
        // must be able to type a password or press Return here.
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Closes the panel, leaving the session (handle, password, temporary
    /// copies) to the workspace that now shows it.
    func handOver() {
        handedOver = true
        session.onExpand = nil
        close()
    }

    func windowWillClose(_ notification: Notification) {
        pendingReveal = nil
        QuickLookSource.closePanel()
        // Every way of closing ends here: Esc, ⌘W, a finished extraction.
        if !handedOver { session.windowTemps.removeAll() }
        onClosed?(self)
    }

    // MARK: Quick Look

    #if DEBUG
    func debugToggleQuickLook() { toggleQuickLook() }
    #endif

    private func toggleQuickLook() {
        quickLook.toggle(session.selectedNodes, in: session)
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { quickLook.begin(panel) }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { quickLook.end(panel) }
}
