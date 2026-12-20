import AppKit
import Combine
import Quartz
import SwiftUI

/// The full window for an archive (prototype Workspace.dc.html): a native
/// toolbar with 全部解压, the listing, and an inspector on the right. What
/// needs the user (password, progress, conflict, problem) comes up as a
/// card showing the mini window's own content for it. Opened from the mini window, it takes over
/// the same session: handle, password, encoding and folder.
@MainActor
final class WorkspaceWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSToolbarItemValidation {
    let session: ArchiveSession
    var onClosed: ((WorkspaceWindowController) -> Void)?
    private let quickLook = QuickLookSource()
    /// The card over the window. A child window, not a sheet: AppKit will
    /// neither quit nor close a window while a sheet is attached to it, so
    /// a sheet would trap the user in a long extraction or a conflict.
    private var card: MiniPanel?
    private var observers: Set<AnyCancellable> = []

    private static let navigationItem = NSToolbarItem.Identifier("navigation")
    private static let viewModeItem = NSToolbarItem.Identifier("viewMode")
    private weak var viewModes: NSToolbarItemGroup?
    private static let extractAllItem = NSToolbarItem.Identifier("extractAll")
    private weak var navigation: NSToolbarItemGroup?
    private static let searchItem = NSToolbarItem.Identifier("search")
    private weak var searchField: NSSearchField?

    init(session: ArchiveSession) {
        self.session = session
        session.closesAfterExtract = false
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1064, height: 664),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        // The list's minimum and the inspector's.
        window.minSize = NSSize(width: 760, height: 360)
        window.toolbarStyle = .unified
        super.init(window: window)
        let list = NSHostingController(rootView: WorkspaceView(session: session) { [weak self] in
            self?.toggleQuickLook()
        })
        let inspector = NSSplitViewItem(inspectorWithViewController: NSHostingController(rootView: InspectorView(session: session)))
        inspector.minimumThickness = 260
        inspector.maximumThickness = 380
        // Nothing in the window brings a collapsed inspector back.
        inspector.canCollapse = false
        let split = NSSplitViewController()
        split.splitViewItems = [NSSplitViewItem(viewController: list), inspector]
        window.contentViewController = split
        window.setContentSize(NSSize(width: 1064, height: 664))
        window.delegate = self
        let toolbar = NSToolbar(identifier: "workspace")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        session.onClose = { [weak self] in self?.close() }
        // Changes land after the publisher fires: read the new state on the next turn.
        session.$phase.sink { [weak self] _ in DispatchQueue.main.async { self?.phaseChanged() } }.store(in: &observers)
        session.$levels.sink { [weak self] _ in DispatchQueue.main.async { self?.updateTitle() } }.store(in: &observers)
        // History and phase change what 返回 and 前进 can do.
        Publishers.CombineLatest3(session.$backStack, session.$forwardStack, session.$phase)
            .sink { [weak self] _ in DispatchQueue.main.async { self?.updateNavigation() } }
            .store(in: &observers)
        // The mini window may have changed it before handing over.
        session.$viewMode.sink { [weak self] mode in
            self?.viewModes?.selectedIndex = ArchiveSession.ViewMode.allCases.firstIndex(of: mode)!
        }
            .store(in: &observers)
        // Moving to another folder clears the search: the field follows.
        session.$searchText.sink { [weak self] text in
            if let field = self?.searchField, field.stringValue != text { field.stringValue = text }
        }.store(in: &observers)
        updateTitle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Centered on the screen the mini window was on.
    func show(over frame: NSRect?) {
        guard let window else { return }
        let screen = frame.flatMap { f in NSScreen.screens.first { $0.frame.intersects(f) } } ?? NSScreen.main
        if let vf = screen?.visibleFrame {
            let size = window.frame.size
            window.setFrameOrigin(NSPoint(x: vf.midX - size.width / 2, y: vf.midY - size.height / 2))
        }
        window.makeKeyAndOrderFront(nil)
        phaseChanged()
    }

    /// The title is where the list is: the archive, or the folder (with the
    /// archive as subtitle) once inside one.
    private func updateTitle() {
        guard let window else { return }
        let crumbs = session.crumbs
        if crumbs.count > 1, let here = crumbs.last {
            window.title = here.title
            window.subtitle = session.displayName
        } else {
            window.title = session.displayName
            window.subtitle = ""
        }
    }

    // MARK: Card

    private var needsCard: Bool {
        switch session.phase {
        case .password, .extracting, .lowSpace, .conflict, .caseCollision, .problem: return true
        case .loading, .browsing: return false
        }
    }

    private func phaseChanged() {
        guard let window, window.isVisible else { return }
        if needsCard, card == nil {
            let panel = MiniPanel(contentRect: NSRect(x: 0, y: 0, width: Metrics.width, height: 160),
                                  styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: true)
            panel.titlebarAppearsTransparent = true
            panel.titleVisibility = .hidden
            for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                panel.standardWindowButton(b)?.isHidden = true
            }
            panel.isReleasedWhenClosed = false
            let host = NSHostingController(rootView: MiniWindowView(session: session, inSheet: true))
            host.sizingOptions = [.preferredContentSize]
            host.safeAreaRegions = []
            panel.contentViewController = host
            panel.onCancel = { [weak session] in session?.cancel() }
            panel.layoutIfNeeded()
            // Where a sheet would drop: centered, just below the toolbar.
            let frame = window.frame
            let top = window.contentLayoutRect.maxY + frame.minY
            panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: top - 12 - panel.frame.height))
            window.addChildWindow(panel, ordered: .above)
            panel.makeKeyAndOrderFront(nil)
            card = panel
        } else if !needsCard {
            dismissCard()
        }
    }

    private func dismissCard() {
        guard let panel = card, let window else { return }
        card = nil
        window.removeChildWindow(panel)
        panel.orderOut(nil)
        window.makeKey()
    }

    // MARK: Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.navigationItem, .flexibleSpace, Self.viewModeItem, Self.searchItem, Self.extractAllItem]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch id {
        case Self.navigationItem:
            let group = NSToolbarItemGroup(
                itemIdentifier: id,
                images: [NSImage(systemSymbolName: "chevron.left", accessibilityDescription: String(localized: "Back"))!,
                         NSImage(systemSymbolName: "chevron.right", accessibilityDescription: String(localized: "Forward"))!],
                selectionMode: .momentary, labels: [String(localized: "Back"), String(localized: "Forward")], target: self, action: #selector(navigate(_:)))
            group.isNavigational = true
            group.autovalidates = false
            navigation = group
            updateNavigation()
            return group
        case Self.viewModeItem:
            // In ViewMode.allCases order, as Finder orders them.
            let modes: [(String, String)] = [("square.grid.2x2", String(localized: "Icons")),
                                             ("list.bullet", String(localized: "List")),
                                             ("rectangle.split.3x1", String(localized: "Columns")),
                                             ("squares.below.rectangle", String(localized: "Gallery"))]
            let group = NSToolbarItemGroup(
                itemIdentifier: id,
                images: modes.map { NSImage(systemSymbolName: $0.0, accessibilityDescription: $0.1)! },
                selectionMode: .selectOne, labels: modes.map(\.1), target: self, action: #selector(chooseViewMode(_:)))
            group.selectedIndex = ArchiveSession.ViewMode.allCases.firstIndex(of: session.viewMode)!
            viewModes = group
            return group
        case Self.searchItem:
            let item = NSSearchToolbarItem(itemIdentifier: id)
            item.searchField.placeholderString = String(localized: "Search")
            item.searchField.target = self
            item.searchField.action = #selector(search(_:))
            item.preferredWidthForSearchField = 210
            searchField = item.searchField
            return item
        case Self.extractAllItem:
            let item = NSToolbarItem(itemIdentifier: id)
            item.title = String(localized: "Extract All")
            item.label = String(localized: "Extract All")
            item.isBordered = true
            item.style = .prominent
            item.target = self
            item.action = #selector(extractAll)
            return item
        default:
            return nil
        }
    }

    @objc private func extractAll() { session.extractAll() }

    @objc private func chooseViewMode(_ sender: NSToolbarItemGroup) {
        session.setViewMode(ArchiveSession.ViewMode.allCases[sender.selectedIndex])
    }

    @objc private func navigate(_ sender: NSToolbarItemGroup) {
        if sender.selectedIndex == 0 { session.goBack() } else { session.goForward() }
    }

    private func updateNavigation() {
        guard let group = navigation, group.subitems.count == 2 else { return }
        group.subitems[0].isEnabled = session.canGoBack
        group.subitems[1].isEnabled = session.canGoForward
    }

    @objc private func search(_ sender: NSSearchField) {
        session.searchText = sender.stringValue
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        if item.itemIdentifier == Self.searchItem { return session.current != nil }
        if case .browsing = session.phase { return session.current != nil }
        return false
    }

    // MARK: Quick Look

    private func toggleQuickLook() {
        quickLook.toggle(session.selectedNodes, in: session)
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { quickLook.begin(panel) }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { quickLook.end(panel) }

    // MARK: Closing

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // Closing ends the session: a running extraction is cancelled and
        // cleans up, as quitting does.
        session.close()
        return false
    }

    func windowWillClose(_ notification: Notification) {
        QuickLookSource.closePanel()
        dismissCard()
        session.windowTemps.removeAll()
        onClosed?(self)
    }
}
