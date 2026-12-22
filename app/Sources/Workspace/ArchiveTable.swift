import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The workspace's list view: an NSOutlineView, which draws only the rows in
/// view and changes selection without touching the others. SwiftUI's Table
/// re-compared every row on each click, which lagged in a folder of tens
/// of thousands of files. Folders open in place with their triangles; which
/// are open is kept in the session, shared with the mini window.
struct ArchiveTable: NSViewRepresentable {
    @ObservedObject var session: ArchiveSession
    let toggleQuickLook: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(session: session, toggleQuickLook: toggleQuickLook)
    }

    func makeNSView(context: Context) -> NSScrollView {
        context.coordinator.makeView()
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        context.coordinator.update()
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate, NSTextFieldDelegate {
        private let session: ArchiveSession
        private let toggleQuickLook: () -> Void
        private let table = KeyOutlineView()
        /// The rows at the top: the folder's items, or the search results.
        private var roots: [Item] = []
        /// Every row made so far, by path; a folder's rows are made when it opens.
        private var made: [String: Item] = [:]
        private var listing: Listing?
        /// The open folders last applied, to notice changes made elsewhere.
        private var applied: Set<String> = []
        /// Set while the session's open folders are applied to the outline,
        /// so that its notices are not copied back.
        private var expanding = false
        /// Set while the selection is copied from the session to the table,
        /// so that the table's notice is not copied back.
        private var syncing = false
        private let drags = DragFiles()

        /// What decides the rows: the place, the search, the names' encoding,
        /// the edits.
        private struct Listing: Equatable {
            let level: Int
            let folder: String?
            let search: String
            let encoding: String?
            let revision: Int
        }

        private enum Column: String {
            case name, size, date
        }

        /// The outline keeps its rows by identity: one object per node, kept
        /// while the listing stays, so open folders stay open across reloads.
        final class Item: NSObject {
            let node: Node
            var children: [Item]?
            init(_ node: Node) { self.node = node }
        }

        init(session: ArchiveSession, toggleQuickLook: @escaping () -> Void) {
            self.session = session
            self.toggleQuickLook = toggleQuickLook
        }

        func makeView() -> NSScrollView {
            for (id, title, width) in [(Column.name, String(localized: "Name"), CGFloat(360)), (.size, String(localized: "Size"), 100), (.date, String(localized: "Date Modified"), 180)] {
                let col = NSTableColumn(identifier: .init(id.rawValue))
                col.title = title
                col.width = width
                col.sortDescriptorPrototype = NSSortDescriptor(key: id.rawValue, ascending: true)
                if id != .name {
                    col.minWidth = 70
                    col.headerCell.alignment = id == .size ? .right : .left
                } else {
                    col.minWidth = 160
                    col.resizingMask = [.autoresizingMask, .userResizingMask]
                }
                table.addTableColumn(col)
                if id == .name { table.outlineTableColumn = col }
            }
            table.indentationPerLevel = 14
            table.autoresizesOutlineColumn = false
            table.sortDescriptors = [NSSortDescriptor(key: Column.name.rawValue, ascending: true)]
            table.style = .inset
            table.usesAlternatingRowBackgroundColors = true
            table.allowsMultipleSelection = true
            table.allowsEmptySelection = true
            table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
            table.dataSource = self
            table.delegate = self
            table.target = self
            table.doubleAction = #selector(doubleClicked)
            table.menu = NSMenu()
            table.menu?.delegate = self
            table.setDraggingSourceOperationMask(.copy, forLocal: false)
            // Inside the app a drag moves, or copies with Option.
            table.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
            // Files dropped from elsewhere are added to the archive.
            table.registerForDraggedTypes([.fileURL])
            table.onSpace = { [weak self] in self?.toggleQuickLook() }
            table.onReturn = { [weak self] in self?.openSelected() }
            let scroll = NSScrollView()
            scroll.documentView = table
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.drawsBackground = false
            update()
            return scroll
        }

        func update() {
            let now = Listing(level: session.levels.count, folder: session.current?.folder,
                              search: session.searchText, encoding: session.encoding?.current,
                              revision: session.revision)
            if now != listing {
                listing = now
                reloadRows()
            }
            if session.expanded != applied { applyExpansion() }
            syncSelection()
            if let path = session.renaming {
                // After this update: the session is not changed from inside one.
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.session.renaming == path else { return }
                    self.session.renaming = nil
                    self.beginEditing(path)
                }
            }
            if case .browsing = session.phase { table.isEnabled = true } else { table.isEnabled = false }
        }

        private func reloadRows() {
            // The columns carry the only sort descriptors the table has.
            guard let descriptor = table.sortDescriptors.first,
                  let key = descriptor.key.flatMap(Column.init(rawValue:)) else {
                preconditionFailure("unexpected sort descriptors \(table.sortDescriptors)")
            }
            sortKey = (key, descriptor.ascending)
            made = [:]
            roots = items(for: session.items)
            table.reloadData()
            applyExpansion()
        }

        private var sortKey: (Column, Bool) = (.name, true)

        /// Rows for `nodes` in the table's order, folders first as in Finder.
        private func items(for nodes: [Node]) -> [Item] {
            let (key, up) = sortKey
            let sorted = nodes.sorted { a, b in
                if a.isDir != b.isDir { return a.isDir }
                let order: ComparisonResult = switch key {
                case .name: a.name.localizedStandardCompare(b.name)
                case .size: Self.compare(a.size ?? 0, b.size ?? 0)
                case .date: Self.compare(a.mtime ?? 0, b.mtime ?? 0)
                }
                let byName = order == .orderedSame ? a.name.localizedStandardCompare(b.name) : order
                return up ? byName == .orderedAscending : byName == .orderedDescending
            }
            return sorted.map { n in
                let item = Item(n)
                made[n.path] = item
                return item
            }
        }

        private func children(of item: Item) -> [Item] {
            if let c = item.children { return c }
            let c = items(for: session.current?.tree.items(in: item.node.path) ?? [])
            item.children = c
            return c
        }

        /// Opens the folders the session has open and closes the others,
        /// parents before children.
        private func applyExpansion() {
            expanding = true
            func walk(_ list: [Item]) {
                for item in list where item.node.isDir {
                    if session.isExpanded(item.node) {
                        if !table.isItemExpanded(item) { table.expandItem(item) }
                        walk(children(of: item))
                    } else if table.isItemExpanded(item) {
                        table.collapseItem(item)
                    }
                }
            }
            if !session.isSearching { walk(roots) }
            expanding = false
            applied = session.expanded
        }

        private static func compare<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult {
            a < b ? .orderedAscending : a > b ? .orderedDescending : .orderedSame
        }

        private func syncSelection() {
            let wanted = IndexSet(session.selection.compactMap { made[$0] }.map { table.row(forItem: $0) }.filter { $0 >= 0 })
            guard wanted != table.selectedRowIndexes else { return }
            syncing = true
            table.selectRowIndexes(wanted, byExtendingSelection: false)
            syncing = false
            if let first = wanted.first { table.scrollRowToVisible(first) }
        }

        // MARK: Data

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            guard let item = item as? Item else { return roots.count }
            return children(of: item).count
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            guard let item = item as? Item else { return roots[index] }
            return children(of: item)[index]
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            // Search results are listed flat.
            (item as! Item).node.isDir && !session.isSearching
        }

        func outlineView(_ outlineView: NSOutlineView, viewFor column: NSTableColumn?, item: Any) -> NSView? {
            guard let column, let id = Column(rawValue: column.identifier.rawValue) else { return nil }
            let node = (item as! Item).node
            let tableView = outlineView
            switch id {
            case .name:
                let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? NameCell ?? NameCell(id: column.identifier)
                cell.show(node, icon: session.icon(for: node), location: session.isSearching ? location(node) : nil)
                return cell
            case .size, .date:
                let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? TextCell
                    ?? TextCell(id: column.identifier, alignment: id == .size ? .right : .left)
                cell.text.stringValue = id == .size ? sizeText(node) : dateText(node)
                // Added or renamed and not saved yet, as the prototype marks it.
                cell.text.textColor = id == .date && node.pending ? .controlAccentColor : .secondaryLabelColor
                return cell
            }
        }

        func outlineView(_ outlineView: NSOutlineView, sortDescriptorsDidChange old: [NSSortDescriptor]) {
            reloadRows()
            syncSelection()
        }

        func outlineViewItemDidExpand(_ notification: Notification) {
            guard !expanding, let item = notification.userInfo?["NSObject"] as? Item else { return }
            session.setExpanded(item.node, true)
            applied = session.expanded
        }

        func outlineViewItemDidCollapse(_ notification: Notification) {
            guard !expanding, let item = notification.userInfo?["NSObject"] as? Item else { return }
            session.setExpanded(item.node, false)
            applied = session.expanded
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !syncing else { return }
            let paths = table.selectedRowIndexes.compactMap { (table.item(atRow: $0) as? Item)?.node.path }
            session.selection = Set(paths)
            session.cursor = paths.last
        }

        // MARK: Actions

        @objc private func doubleClicked() {
            guard let item = table.item(atRow: table.clickedRow) as? Item else { return }
            session.open(item.node)
        }

        private func openSelected() {
            let nodes = session.selectedNodes
            if nodes.count == 1 { session.open(nodes[0]) }
        }

        /// The right-clicked row's commands act on it, or on the selection
        /// when it is part of it, and select it as Finder does.
        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let clicked = (table.item(atRow: table.clickedRow) as? Item)?.node else {
                // Below the rows: what applies to the folder shown.
                if session.canEdit, !session.isSearching {
                    menu.addItem(ClosureItem(String(localized: "New Folder")) { [weak self] in
                        guard let self, let folder = self.session.current?.folder,
                              let path = self.session.newFolder(in: folder) else { return }
                        self.session.renaming = path
                    })
                }
                return
            }
            let paths = session.selection.contains(clicked.path) ? session.selection : [clicked.path]
            let nodes = paths.compactMap { session.current?.tree.node(at: $0) }
            if nodes.count == 1 {
                menu.addItem(ClosureItem(String(localized: "Open")) { [weak self] in self?.session.open(nodes[0]) })
            }
            if nodes.contains(where: { !$0.isDir }) {
                menu.addItem(ClosureItem(String(localized: "Quick Look")) { [weak self] in
                    self?.session.selection = paths
                    self?.toggleQuickLook()
                })
            }
            menu.addItem(ClosureItem(String(localized: "Extract Selected")) { [weak self] in
                self?.session.selection = paths
                self?.session.extractSelected()
            })
            guard session.canEdit else { return }
            menu.addItem(.separator())
            menu.addItem(ClosureItem(String(localized: "Duplicate")) { [weak self] in
                self?.session.duplicate(nodes)
            })
            if nodes.count == 1 {
                menu.addItem(ClosureItem(String(localized: "Rename")) { [weak self] in
                    self?.session.selection = paths
                    self?.session.renaming = nodes[0].path
                })
            }
            menu.addItem(ClosureItem(String(localized: "Delete")) { [weak self] in
                self?.session.delete(nodes)
            })
        }

        // MARK: Drag out

        func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
            drags.item(for: (item as! Item).node, in: session)
        }

        func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint, forItems draggedItems: [Any]) {
            DragFiles.draggingOut = true
            DragFiles.current = (self.session, self.session.current?.key, draggedItems.compactMap { ($0 as? Item)?.node.path })
        }

        func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            DragFiles.draggingOut = false
            DragFiles.current = nil
        }

        // MARK: Drop in

        /// Onto a folder's row: into that folder; anywhere else: into the
        /// folder shown. Entries dragged out of an archive window are not
        /// taken back in.
        /// The folder a drop on `item` goes into: a folder row's own, else
        /// the one the row is in.
        private func dropFolder(_ outlineView: NSOutlineView, _ item: Any?) -> (Item?, String)? {
            var target = item as? Item
            if let t = target, !t.node.isDir { target = outlineView.parent(forItem: t) as? Item }
            guard let folder = target?.node.path ?? session.current?.folder else { return nil }
            return (target, folder)
        }

        func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
            guard session.canEdit else {
                // Files from elsewhere, refused for the archive's format alone.
                if info.draggingSource == nil, !DragFiles.draggingOut { session.explainReadOnly() }
                return []
            }
            guard !session.isSearching, let (target, folder) = dropFolder(outlineView, item) else { return [] }
            if let paths = DragFiles.paths(from: session) {
                // The archive's own items: moved, or copied with Option.
                let copy = DragFiles.copiesInside
                guard !session.movable(paths, into: folder, copy: copy).isEmpty else { return [] }
                outlineView.setDropItem(target, dropChildIndex: NSOutlineViewDropOnItemIndex)
                return copy ? .copy : .move
            }
            guard info.draggingSource == nil, !DragFiles.draggingOut else { return [] }
            outlineView.setDropItem(target, dropChildIndex: NSOutlineViewDropOnItemIndex)
            return .copy
        }

        func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
            guard let (_, folder) = dropFolder(outlineView, item) else { return false }
            if let paths = DragFiles.paths(from: session) {
                session.onMoveRequest?(paths, folder, DragFiles.copiesInside)
                return true
            }
            let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
            guard !urls.isEmpty else { return false }
            session.onAddRequest?(urls, folder)
            return true
        }

        // MARK: Rename in place

        private func beginEditing(_ path: String) {
            guard let item = made[path] else { return }
            let row = table.row(forItem: item)
            guard row >= 0, let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NameCell else { return }
            table.scrollRowToVisible(row)
            table.selectRowIndexes([row], byExtendingSelection: false)
            cell.beginEditing(delegate: self)
            // The name without its extension is chosen, as Finder does.
            let name = item.node.name
            let stem = item.node.isDir ? name : (name as NSString).deletingPathExtension
            cell.textField?.currentEditor()?.selectedRange = NSRange(location: 0, length: (stem as NSString).length)
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            guard let field = obj.object as? NSTextField, let cell = field.superview?.superview as? NameCell else { return }
            let row = table.row(for: cell)
            let name = field.stringValue
            cell.endEditing()
            guard row >= 0, let node = (table.item(atRow: row) as? Item)?.node else { return }
            // Esc keeps the name it had.
            if (obj.userInfo?["NSTextMovement"] as? Int) == NSTextMovement.cancel.rawValue || name == node.name {
                field.stringValue = node.name
                return
            }
            if let problem = session.check(name, for: node) {
                field.stringValue = node.name
                guard problem != .empty, let window = table.window else { return }
                WorkspaceWindowController.explain(problem, name: name, in: window) { [weak self] in
                    self?.session.renaming = node.path
                }
                return
            }
            session.rename(node, to: name)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            // Esc ends editing as a cancel rather than reaching the window.
            if selector == #selector(NSResponder.cancelOperation(_:)) {
                (control as? NSTextField)?.abortEditing()
                if let cell = control.superview?.superview as? NameCell { cell.endEditing() }
                return true
            }
            return false
        }

        // MARK: Text

        /// The folder a search result is in, from the archive's top; nil at the top.
        private func location(_ node: Node) -> String? {
            node.parent.isEmpty ? nil : node.parent.replacingOccurrences(of: "/", with: " › ")
        }

        private func sizeText(_ node: Node) -> String {
            if node.link { return String(localized: "Alias", comment: "A symbolic link in an archive, in place of its size") }
            if node.isDir { return Format.items(session.current?.tree.childCount(of: node.path) ?? 0) }
            // A size the archive does not record is left blank rather than guessed.
            return node.size.map(Format.size) ?? ""
        }

        /// Date and time in the system's own format, as Finder shows them;
        /// the same instant the extracted file will carry.
        private func dateText(_ node: Node) -> String {
            if node.pending { return String(localized: "Not Saved") }
            guard let t = node.mtime else { return "" }
            return Date(timeIntervalSince1970: TimeInterval(t)).formatted(date: .long, time: .shortened)
        }
    }
}

/// Space previews and Return opens, as in Finder's list.
final class KeyOutlineView: NSOutlineView {
    var onSpace: (() -> Void)?
    var onReturn: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        switch (event.keyCode, mods.isEmpty) {
        case (49, true): onSpace?()
        case (36, true), (76, true): onReturn?()
        default: super.keyDown(with: event)
        }
    }
}

private final class NameCell: NSTableCellView {
    private let icon = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let place = NSTextField(labelWithString: "")

    init(id: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        identifier = id
        name.lineBreakMode = .byTruncatingMiddle
        place.lineBreakMode = .byTruncatingHead
        place.textColor = .secondaryLabelColor
        name.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        place.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let stack = NSStackView(views: [icon, name, place])
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        imageView = icon
        textField = name
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -2),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ node: Node, icon image: NSImage, location: String?) {
        icon.image = image
        name.stringValue = node.name
        place.stringValue = location ?? ""
        place.isHidden = location == nil
    }

    /// The name becomes a field to type a new one in.
    func beginEditing(delegate: NSTextFieldDelegate) {
        name.isEditable = true
        name.isBordered = true
        name.drawsBackground = true
        name.delegate = delegate
        window?.makeFirstResponder(name)
    }

    func endEditing() {
        name.isEditable = false
        name.isBordered = false
        name.drawsBackground = false
        name.delegate = nil
    }
}

private final class TextCell: NSTableCellView {
    let text = NSTextField(labelWithString: "")

    init(id: NSUserInterfaceItemIdentifier, alignment: NSTextAlignment) {
        super.init(frame: .zero)
        identifier = id
        text.alignment = alignment
        text.textColor = .secondaryLabelColor
        text.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        text.lineBreakMode = .byTruncatingTail
        text.translatesAutoresizingMaskIntoConstraints = false
        addSubview(text)
        textField = text
        NSLayoutConstraint.activate([
            text.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            text.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            text.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }
}

/// A menu item that runs a closure.
private final class ClosureItem: NSMenuItem {
    private let run: () -> Void

    init(_ title: String, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func fire() { run() }
}
