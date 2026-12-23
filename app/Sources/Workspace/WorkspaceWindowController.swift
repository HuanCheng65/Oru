import AppKit
import Combine
import Quartz
import SwiftUI
import UniformTypeIdentifiers

/// The full window for an archive (prototypes Workspace.dc.html and
/// LayoutEdited.dc.html): a native toolbar with the title and its menu and
/// 全部解压, the listing, and an inspector on the right. What
/// needs the user (password, progress, conflict, problem) comes up as a
/// card showing the mini window's own content for it. Opened from the mini window, it takes over
/// the same session: handle, password, encoding and folder.
@MainActor
final class WorkspaceWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSToolbarItemValidation, NSMenuItemValidation {
    let session: ArchiveSession
    var onClosed: ((WorkspaceWindowController) -> Void)?
    /// Opens a copy saved with 存储为… in a workspace of its own.
    var onOpenCopy: ((URL, NSRect?) -> Void)?
    private let quickLook = QuickLookSource()
    /// The card over the window. A child window, not a sheet: AppKit will
    /// neither quit nor close a window while a sheet is attached to it, so
    /// a sheet would trap the user in a long extraction or a conflict.
    private var card: MiniPanel?
    /// What had the keyboard when the card came up, given it back after.
    private weak var focusBeforeCard: NSResponder?
    private var observers: Set<AnyCancellable> = []

    private static let navigationItem = NSToolbarItem.Identifier("navigation")
    private static let viewModeItem = NSToolbarItem.Identifier("viewMode")
    private weak var viewModes: NSToolbarItemGroup?
    private static let titleItem = NSToolbarItem.Identifier("title")
    private weak var titleControl: TitleControl?
    private static let extractAllItem = NSToolbarItem.Identifier("extractAll")
    private weak var extractAllButton: NSToolbarItem?
    /// With edits not yet saved, 存储 joins 全部解压 and takes its emphasis;
    /// 复原 is in the title's menu and the File menu.
    private static let saveItem = NSToolbarItem.Identifier("save")
    /// 安装, shown only for a disk image it installs from.
    private static let installItem = NSToolbarItem.Identifier("install")
    // Offered in 自定义工具栏… only.
    private static let extractToItem = NSToolbarItem.Identifier("extractTo")
    private static let newFolderItem = NSToolbarItem.Identifier("newFolder")
    private static let deleteItem = NSToolbarItem.Identifier("delete")
    private static let quickLookItem = NSToolbarItem.Identifier("quickLook")
    private static let passwordItem = NSToolbarItem.Identifier("password")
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
        // The toolbar's title item shows it, with a menu.
        window.titleVisibility = .hidden
        super.init(window: window)
        let list = NSHostingController(rootView: WorkspaceView(session: session, toggleQuickLook: { [weak self] in
            self?.toggleQuickLook()
        }, saveAs: { [weak self] in self?.saveAs() }))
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
        toolbar.allowsUserCustomization = true
        toolbar.autosavesConfiguration = true
        window.toolbar = toolbar
        session.onClose = { [weak self] in self?.close() }
        session.onAddRequest = { [weak self] urls, folder in self?.add(urls, into: folder) }
        session.onMoveRequest = { [weak self] paths, folder, copy in self?.move(paths, into: folder, copy: copy) }
        session.onRenameRequest = { [weak self] path in self?.beginRename(path) }
        session.onPasteRequest = { [weak self] folder in self?.paste(into: folder) }
        session.onPasswordRequest = { [weak self] in self?.askPassword() }
        session.onSavedAs = { [weak self] url in self?.openSavedCopy(url) }
        session.watchesOpenedFiles = true
        session.onOpenedFileChanged = { [weak self] name, update in self?.askToPutBack(name, update) ?? false }
        NotificationCenter.default.publisher(for: NSWindow.didResizeNotification, object: window)
            .sink { [weak self] _ in self?.fitTitle() }
            .store(in: &observers)
        // A copy saved while another sheet was up is offered once it ends.
        NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification, object: window)
            .sink { [weak session] _ in DispatchQueue.main.async { session?.openedCopiesChanged() } }
            .store(in: &observers)
        session.$drafts.sink { [weak self] _ in DispatchQueue.main.async { self?.editsChanged() } }.store(in: &observers)
        session.$protection.sink { [weak self] _ in DispatchQueue.main.async { self?.editsChanged() } }.store(in: &observers)
        // Changes land after the publisher fires: read the new state on the next turn.
        session.$phase.sink { [weak self] _ in DispatchQueue.main.async { self?.phaseChanged() } }.store(in: &observers)
        session.$levels.sink { [weak self] _ in DispatchQueue.main.async { self?.updateTitle() } }.store(in: &observers)
        session.$archiveURL.sink { [weak self] _ in DispatchQueue.main.async { self?.updateTitle() } }.store(in: &observers)
        // History and phase change what 返回 and 前进 can do.
        Publishers.CombineLatest3(session.$backStack, session.$forwardStack, session.$phase)
            .sink { [weak self] _ in DispatchQueue.main.async { self?.updateNavigation() } }
            .store(in: &observers)
        // The mini window may have changed it before handing over.
        session.$viewMode.sink { [weak self] _ in DispatchQueue.main.async { self?.updateViewModes() } }.store(in: &observers)
        // Moving to another folder clears the search: the field follows.
        session.$searchText.sink { [weak self] text in
            if let field = self?.searchField, field.stringValue != text { field.stringValue = text }
        }.store(in: &observers)
        Publishers.CombineLatest3(session.$levels, session.$selection, session.$signatures)
            .sink { [weak self] _ in DispatchQueue.main.async { self?.installChanged() } }
            .store(in: &observers)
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
        // The list has the keyboard, as the icon grid takes it, so arrows and
        // space work at once: left to AppKit, the toolbar's search field
        // would. The list is laid out on the next turn.
        DispatchQueue.main.async { [weak window] in
            guard let window, let list = Self.descendant(KeyOutlineView.self, of: window.contentView) else { return }
            window.makeFirstResponder(list)
        }
        phaseChanged()
        // Dropped on the mini window this came from.
        if let drop = session.pendingAdd {
            session.pendingAdd = nil
            add(drop.urls, into: drop.folder)
        }
    }

    private static func descendant<V: NSView>(_ type: V.Type, of view: NSView?) -> V? {
        guard let view else { return nil }
        if let v = view as? V { return v }
        for sub in view.subviews { if let v = descendant(type, of: sub) { return v } }
        return nil
    }

    /// The other items take 760 pt with the search field open. A narrow
    /// window folds that into a button, which leaves the title 180.
    private func fitTitle() {
        guard let window else { return }
        titleControl?.maxWidth = max(180, window.frame.width - 760)
    }

    /// The title is where the list is: the archive, or the archive inside
    /// it once in one (with the archive opened after it). The window keeps
    /// it too, hidden, for the Window menu and Mission Control.
    private func updateTitle() {
        guard let window else { return }
        let crumbs = session.crumbs
        // 已编辑 beside the archive's name, as a document's title says it.
        let edited = session.isEdited
        let mark = String(localized: "Edited", comment: "Window subtitle while an archive has edits not yet saved")
        window.isDocumentEdited = edited
        if crumbs.count > 1, let here = crumbs.last {
            window.title = here.title
            window.subtitle = edited ? session.displayName + " — " + mark : session.displayName
        } else {
            window.title = session.displayName
            window.subtitle = edited ? mark : ""
        }
        titleControl?.set(name: window.title, detail: window.subtitle.isEmpty ? "" : "— " + window.subtitle)
    }

    /// The title's menu: what can be done with the archive file itself.
    func titleMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let rename = menu.addItem(withTitle: String(localized: "Rename…"), action: #selector(renameArchive), keyEquivalent: "")
        let move = menu.addItem(withTitle: String(localized: "Move To…"), action: #selector(moveArchive), keyEquivalent: "")
        for item in [rename, move] {
            item.target = self
            item.isEnabled = session.canRelocate
        }
        let show = menu.addItem(withTitle: String(localized: "Show in Finder"), action: #selector(showInFinder), keyEquivalent: "")
        show.target = self
        if session.isEdited {
            menu.addItem(.separator())
            let revert = menu.addItem(withTitle: String(localized: "Revert to Saved"), action: #selector(revert), keyEquivalent: "")
            revert.target = self
            revert.isEnabled = session.canSave
        }
        return menu
    }

    @objc private func showInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([session.archiveURL])
    }

    @objc private func renameArchive() {
        askArchiveName(proposed: session.displayName)
    }

    private func askArchiveName(proposed: String) {
        guard let window, session.canRelocate else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Rename \(Format.quoted(session.displayName))")
        let field = NSTextField(string: proposed)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 22)
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "Rename"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            let name = field.stringValue
            guard !name.isEmpty, name != self.session.displayName else { return }
            let url = self.session.archiveURL.deletingLastPathComponent().appendingPathComponent(name)
            // A name ending in .001 is read as the first part of a split
            // (Archive::open), which would list the archive differently.
            let problem: ArchiveSession.NameProblem? =
                name.contains("/") || name == "." || name == ".." || name.lowercased().hasSuffix(".001") ? .invalid
                : Placement.exists(url) ? .taken : nil
            if let problem {
                Self.explain(problem, name: name, in: window) { self.askArchiveName(proposed: name) }
                return
            }
            self.session.relocate(to: url)
        }
        // The name without its extensions is chosen, as Finder does.
        let stem = Placement.baseName(of: URL(fileURLWithPath: proposed))
        field.currentEditor()?.selectedRange = NSRange(location: 0, length: (stem as NSString).length)
    }

    @objc private func moveArchive() {
        guard let window, session.canRelocate else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = String(localized: "Move")
        panel.directoryURL = session.archiveURL.deletingLastPathComponent()
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let dir = panel.url else { return }
            let url = dir.appendingPathComponent(self.session.displayName)
            guard url.standardizedFileURL != self.session.archiveURL.standardizedFileURL else { return }
            if Placement.exists(url) {
                Self.explain(.taken, name: self.session.displayName, in: window) {}
                return
            }
            self.session.relocate(to: url)
        }
    }

    private func editsChanged() {
        updateTitle()
        guard let toolbar = window?.toolbar else { return }
        let edited = session.isEdited
        extractAllButton?.setProminent(!edited && !session.offersInstall)
        // Kept in the toolbar, where the user may have moved it, and shown
        // while there is something to save.
        toolbar.items.first { $0.itemIdentifier == Self.saveItem }?.isHidden = !edited
    }

    // MARK: Installing

    /// What is chosen, and what its signature says, change what 安装 does.
    private func installChanged() {
        extractAllButton?.setProminent(!session.isEdited && !session.offersInstall)
        if let item = window?.toolbar?.items.first(where: { $0.itemIdentifier == Self.installItem }) { describeInstall(item) }
        if let app = session.installable { session.readSignature(of: app) }
        updateViewModes()
    }

    private func describeInstall(_ item: NSToolbarItem) {
        let title = session.installerPackage != nil ? String(localized: "Open with Installer")
            : session.installSignature == .invalid ? String(localized: "Install Anyway")
            : !session.installableFonts.isEmpty ? session.mayChooseFonts ? String(localized: "Install Fonts…") : String(localized: "Install Fonts") : String(localized: "Install")
        item.title = title
        item.label = title
        item.setProminent(session.installSignature != .invalid)
        item.isHidden = !session.offersInstall
    }

    @objc private func install() {
        if session.installerPackage != nil { session.openInstallerPackage() } else { session.install() }
    }

    // MARK: Card

    private var needsCard: Bool {
        switch session.phase {
        case .password, .extracting, .saving, .testing, .tested, .extractedPartly, .lowSpace, .conflict, .caseCollision, .problem,
             .license, .installing, .appRunning, .installDenied, .installed, .installedFonts, .choosingFonts, .merging, .mergeClash, .salvaging, .salvaged, .ejectBusy: return true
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
            focusBeforeCard = window.firstResponder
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
        if let focus = focusBeforeCard as? NSView, focus.window === window { window.makeFirstResponder(focus) }
        focusBeforeCard = nil
    }

    // MARK: Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.navigationItem, Self.titleItem, .flexibleSpace, Self.viewModeItem, Self.searchItem, Self.extractAllItem, Self.saveItem, Self.installItem]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
            + [Self.extractToItem, Self.newFolderItem, Self.deleteItem, Self.quickLookItem, Self.passwordItem,
               .toggleInspector, .space, .flexibleSpace]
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
            let modes = session.viewModes.map(Self.describe)
            let group = NSToolbarItemGroup(
                itemIdentifier: id,
                images: modes.map { NSImage(systemSymbolName: $0.0, accessibilityDescription: $0.1)! },
                selectionMode: .selectOne, labels: modes.map(\.1), target: self, action: #selector(chooseViewMode(_:)))
            group.selectedIndex = shownModeIndex
            viewModes = group
            return group
        case Self.titleItem:
            let item = NSToolbarItem(itemIdentifier: id)
            let control = TitleControl()
            control.makeMenu = { [weak self] in self?.titleMenu() ?? NSMenu() }
            item.view = control
            item.isBordered = false
            titleControl = control
            updateTitle()
            fitTitle()
            return item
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
            item.setProminent(!session.isEdited && !session.offersInstall)
            item.target = self
            item.action = #selector(extractAll)
            extractAllButton = item
            return item
        case Self.saveItem:
            let item = NSToolbarItem(itemIdentifier: id)
            item.title = String(localized: "Save")
            item.label = String(localized: "Save")
            item.isBordered = true
            item.setProminent(true)
            item.target = self
            item.action = #selector(save)
            item.isHidden = !session.isEdited
            return item
        case Self.installItem:
            let item = NSToolbarItem(itemIdentifier: id)
            item.isBordered = true
            item.target = self
            item.action = #selector(install)
            describeInstall(item)
            return item
        case Self.extractToItem:
            return button(id, symbol: "square.and.arrow.down", label: String(localized: "Extract To…"), action: #selector(extractTo))
        case Self.newFolderItem:
            return button(id, symbol: "folder.badge.plus", label: String(localized: "New Folder"), action: #selector(newFolderFromToolbar))
        case Self.deleteItem:
            return button(id, symbol: "trash", label: String(localized: "Delete"), action: #selector(deleteFromToolbar))
        case Self.quickLookItem:
            return button(id, symbol: "eye", label: String(localized: "Quick Look"), action: #selector(quickLookFromToolbar))
        case Self.passwordItem:
            return button(id, symbol: "lock", label: String(localized: "Set Password…"), action: #selector(passwordFromToolbar))
        default:
            return nil
        }
    }

    /// A toolbar button for a command also in a menu.
    private func button(_ id: NSToolbarItem.Identifier, symbol: String, label: String, action: Selector) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label) else {
            preconditionFailure("no symbol \(symbol)")
        }
        item.image = image
        item.label = label
        item.toolTip = label
        item.isBordered = true
        item.target = self
        item.action = action
        return item
    }

    @objc private func extractTo() { extractSelected(of: session) }
    @objc private func newFolderFromToolbar() { newFolder() }
    @objc private func deleteFromToolbar() { deleteSelected() }
    @objc private func quickLookFromToolbar() { toggleQuickLook() }
    @objc private func passwordFromToolbar() { askPassword() }

    @objc private func extractAll() { session.extractAll() }
    @objc private func revert() { session.revert() }
    @objc private func save() { session.save() }

    @objc private func chooseViewMode(_ sender: NSToolbarItemGroup) {
        session.setViewMode(session.viewModes[sender.selectedIndex])
    }

    private static func describe(_ mode: ArchiveSession.ViewMode) -> (String, String) {
        switch mode {
        case .icons: ("square.grid.2x2", String(localized: "Icons"))
        case .list: ("list.bullet", String(localized: "List"))
        case .columns: ("rectangle.split.3x1", String(localized: "Columns"))
        case .gallery: ("squares.below.rectangle", String(localized: "Gallery"))
        case .layout: (ArchiveSession.ViewMode.layoutSymbol, String(localized: "Layout"))
        }
    }

    private var shownModeIndex: Int {
        guard let i = session.viewModes.firstIndex(of: session.shownMode) else {
            preconditionFailure("\(session.shownMode) is shown but cannot be chosen")
        }
        return i
    }

    /// The views to choose from follow the archive shown: only a disk
    /// image has a layout. A group's items are fixed, so it is made anew.
    private func updateViewModes() {
        guard let group = viewModes, let toolbar = window?.toolbar else { return }
        if group.subitems.count != session.viewModes.count, let i = toolbar.items.firstIndex(of: group) {
            toolbar.removeItem(at: i)
            toolbar.insertItem(withItemIdentifier: Self.viewModeItem, at: i)
        } else {
            group.selectedIndex = shownModeIndex
        }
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
        guard case .browsing = session.phase, session.current != nil else { return false }
        switch item.itemIdentifier {
        // Where edits are refused for the format alone, they say how to edit it.
        case Self.newFolderItem: return session.canEdit || session.explainsReadOnly
        case Self.deleteItem: return (session.canEdit || session.explainsReadOnly) && !session.selection.isEmpty
        case Self.extractToItem, Self.quickLookItem: return !session.selection.isEmpty
        case Self.passwordItem: return session.canSetPassword
        default: return true
        }
    }

    // MARK: Quick Look

    private func toggleQuickLook() {
        quickLook.toggle(session.selectedNodes, in: session)
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { quickLook.begin(panel) }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { quickLook.end(panel) }

    // MARK: Editing

    /// The edits' undo manager, only while edits can be made: an undo
    /// chosen meanwhile (inside an archive in this one, a card up) would
    /// have nothing to act on.
    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? {
        session.canUndo ? session.undoManager : nil
    }

    func newFolder() {
        guard session.canEdit, let l = session.current else { return session.explainReadOnly() }
        // A search shows no folder of its own: the new one goes where the search began.
        session.searchText = ""
        if let path = session.newFolder(in: l.folder) { beginRename(path) }
    }

    func renameSelected() {
        let nodes = session.selectedNodes
        guard session.canEdit else { return session.explainReadOnly() }
        guard nodes.count == 1 else { return }
        beginRename(nodes[0].path)
    }

    // 编辑 › 拷贝 and 粘贴, through the responder chain: a text field being
    // typed in takes them first.

    @objc func copy(_ sender: Any?) {
        guard case .browsing = session.phase else { return }
        Clipboard.copy(session.selectedNodes, from: session)
    }

    /// 编辑 › 全选, in the views that are not AppKit's own.
    override func selectAll(_ sender: Any?) { session.selectAll() }

    /// Into the folder shown: the archive's own copied items are copied
    /// inside it, files (or items of another archive) added.
    @objc func paste(_ sender: Any?) {
        guard session.canEdit, let folder = session.current?.folder else { return session.explainReadOnly() }
        paste(into: folder)
    }

    private func paste(into folder: String) {
        if let paths = Clipboard.paths(of: session) {
            move(paths, into: folder, copy: true)
        } else {
            let urls = Clipboard.fileURLs()
            if !urls.isEmpty { add(urls, into: folder) }
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)):
            if case .browsing = session.phase { return !session.selection.isEmpty }
            return false
        case #selector(paste(_:)):
            // Offered where edits are refused for the format, to say so.
            return (session.canEdit || session.explainsReadOnly) && Clipboard.hasFiles
        default:
            return true
        }
    }

    func duplicateSelected() {
        guard session.canEdit else { return session.explainReadOnly() }
        session.duplicate(session.selectedNodes)
    }

    func deleteSelected() {
        // ⌘⌫ while typing (a name, the search) deletes text, as in Finder.
        if let editor = window?.firstResponder as? NSTextView, editor.isFieldEditor {
            editor.deleteToBeginningOfLine(nil)
            return
        }
        guard session.canEdit else { return session.explainReadOnly() }
        session.delete(session.selectedNodes)
    }

    /// Every view renames in place, as Finder's do (see `RenameField`).
    private func beginRename(_ path: String) {
        guard session.canEdit, session.current?.tree.node(at: path) != nil else { return }
        session.renaming = path
    }

    /// Why a name was refused; `then` runs once it is read.
    static func explain(_ problem: ArchiveSession.NameProblem, name: String, in window: NSWindow, then: @escaping () -> Void) {
        let alert = NSAlert()
        switch problem {
        case .taken:
            alert.messageText = String(localized: "\(Format.quoted(name)) is already taken")
        case .invalid:
            alert.messageText = String(localized: "Can’t use \(Format.quoted(name)) as a name")
            if name.contains("/") { alert.informativeText = String(localized: "Names can’t contain “/”.") }
        case .empty:
            preconditionFailure("an empty name is dropped, not explained")
        }
        alert.beginSheetModal(for: window) { _ in then() }
    }

    /// Adds dropped files to `folder`, asking first when names are taken.
    private func add(_ urls: [URL], into folder: String) {
        guard session.canEdit else { return }
        settle(session.clashes(urls, in: folder)) { [weak self] clash in
            self?.session.add(urls, into: folder, onClash: clash)
        }
    }

    /// Runs `then` at once when nothing is `taken`; else asks about each
    /// name in turn, as Finder does: 保留两者 / 替换 / 取消, with 合并 first
    /// for a folder meeting a folder, and 应用到全部 for the rest. 取消
    /// does nothing at all.
    private func settle(_ taken: [ArchiveSession.Clashing], then: @escaping ((String) -> ArchiveSession.Clash) -> Void) {
        var chosen: [String: ArchiveSession.Clash] = [:]
        // Names taken only among what arrives together (two of them alike,
        // neither there before) were never asked about: both are kept.
        let finish = { then { chosen[$0.lowercased()] ?? .keepBoth } }
        var rest = taken[...]
        func ask() {
            guard let window, let clash = rest.first else { return finish() }
            let alert = NSAlert()
            alert.messageText = String(localized: "\(Format.quoted(clash.name)) already exists")
            var choices: [ArchiveSession.Clash] = []
            if clash.folders {
                alert.addButton(withTitle: String(localized: "Merge"))
                choices.append(.merge)
            }
            alert.addButton(withTitle: String(localized: "Keep Both"))
            alert.addButton(withTitle: String(localized: "Replace"))
            choices += [.keepBoth, .replace]
            alert.addButton(withTitle: String(localized: "Cancel"))
            if rest.count > 1 {
                alert.showsSuppressionButton = true
                alert.suppressionButton?.title = String(localized: "Apply to All")
            }
            alert.beginSheetModal(for: window) { response in
                let i = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                guard i >= 0 && i < choices.count else { return }
                let choice = choices[i]
                let all = alert.suppressionButton?.state == .on
                for c in all ? Array(rest) : [clash] {
                    // 合并 is for folders; a file meeting a file gives way, as 合并 has it.
                    chosen[c.name.lowercased()] = choice == .merge && !c.folders ? .replace : choice
                }
                rest = all ? [] : rest.dropFirst()
                ask()
            }
        }
        ask()
    }

    /// A file opened from the archive was saved in its app. False when a
    /// sheet is already up: asked again once it ends.
    private func askToPutBack(_ name: String, _ update: @escaping () -> Void) -> Bool {
        guard let window, window.attachedSheet == nil else { return false }
        let alert = NSAlert()
        alert.messageText = String(localized: "Update \(Format.quoted(name)) in the archive?")
        alert.addButton(withTitle: String(localized: "Update"))
        alert.addButton(withTitle: String(localized: "Don’t Update"))
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { update() }
        }
        return true
    }

    /// Moves (copies) items of the archive into `folder`, asking first when
    /// names there are taken.
    private func move(_ paths: [String], into folder: String, copy: Bool) {
        guard session.canEdit else { return }
        settle(session.clashes(moving: paths, into: folder, copy: copy)) { [weak self] clash in
            self?.session.move(paths, into: folder, copy: copy, onClash: clash)
        }
    }

    /// 设置密码…: recorded as an edit, written by 存储.
    func askPassword() {
        guard let window, session.canSetPassword, let encryption = session.encryption, let l = session.current else { return }
        let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        let close = { [weak window, weak sheet] in
            if let sheet { window?.endSheet(sheet) }
        }
        // What a new password keeps: the one last chosen, else the archive's
        // own; the encryption anyone can open when it has none, as the
        // compress panel starts.
        let pending = session.protection.flatMap { $0.password == nil ? nil : $0 }
        let method = pending?.encryption
            ?? l.info.zipEncryption.map { $0 == .aes256 ? CompressRequest.Encryption.aes256 : .standard }
            ?? .standard
        let view = PasswordSheet(
            name: session.displayName,
            changing: encryption != .unencrypted,
            isZip: l.info.format == "zip",
            encryption: method,
            encryptNames: pending?.encryptNames ?? l.info.namesEncrypted,
            onSet: { [weak self] p in
                close()
                self?.session.setProtection(p)
            },
            onRemove: encryption == .unencrypted ? nil : { [weak self] in
                close()
                self?.session.removePassword()
            },
            onCancel: close)
        let host = NSHostingController(rootView: view)
        // Its size is set once: while the sheet slides in, a controller that
        // keeps the window at its content's size asks for layout from within
        // layout until AppKit ends the app.
        host.sizingOptions = []
        sheet.contentViewController = host
        sheet.setContentSize(host.sizeThatFits(in: CGSize(width: 420, height: CGFloat.greatestFiniteMagnitude)))
        window.beginSheet(sheet)
    }

    // MARK: Saving

    /// The 存储为… panel shown over the window, if any.
    private(set) var saveAsModel: CompressModel?

    /// 存储为…: the compress panel, for what the archive holds, a
    /// read-only archive included, which is how it gets edited.
    func saveAs() {
        guard let window, session.canSaveAs, saveAsModel == nil else { return }
        let model = CompressModel(archive: session)
        let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        let host = NSHostingController(rootView: CompressView(model: model))
        host.sizingOptions = [.preferredContentSize]
        sheet.contentViewController = host
        let close = { [weak self, weak window, weak sheet] in
            if let sheet { window?.endSheet(sheet) }
            self?.saveAsModel = nil
        }
        model.onClose = close
        model.onSaveAs = { [weak self] plan in
            close()
            self?.session.saveAs(plan)
        }
        saveAsModel = model
        window.beginSheet(sheet)
    }

    /// 存储为… wrote the edits to a copy; the archive itself is unchanged.
    /// The copy is what the user goes on with, as with a document.
    private func openSavedCopy(_ url: URL) {
        let frame = window?.frame
        session.revert()
        session.close()
        onOpenCopy?(url, frame)
    }

    /// 存储 / 不存储 / 取消 for edits not yet saved; `then` runs once they
    /// are saved or dropped, never on 取消 or a failed save.
    func confirmEdits(then: @escaping () -> Void) {
        guard let window else { return }
        guard case .browsing = session.phase else {
            // A card is up (a problem, a password, saving): it comes first.
            NSSound.beep()
            return
        }
        let alert = NSAlert()
        alert.messageText = String(localized: "Do you want to save the changes to \(Format.quoted(session.displayName))?")
        alert.addButton(withTitle: String(localized: "Save"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        let dont = alert.addButton(withTitle: String(localized: "Don’t Save"))
        dont.keyEquivalent = "d"
        dont.keyEquivalentModifierMask = .command
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            switch response {
            case .alertFirstButtonReturn:
                self.session.afterSave = then
                self.session.save()
            case .alertThirdButtonReturn:
                self.session.revert()
                then()
            default:
                break
            }
        }
    }

    // MARK: Closing

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if session.isEdited {
            confirmEdits { [weak self] in self?.session.close() }
            return false
        }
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

private extension NSToolbarItem {
    /// The button for what is most likely wanted next. Before macOS 26 no
    /// button in a toolbar stands out.
    func setProminent(_ prominent: Bool) {
        if #available(macOS 26.0, *) { style = prominent ? .prominent : .plain }
    }
}
