import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The workspace's list view: an NSTableView, which draws only the rows in
/// view and changes selection without touching the others. SwiftUI's Table
/// re-compared every row on each click, which lagged in a folder of tens
/// of thousands of files.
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
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        private let session: ArchiveSession
        private let toggleQuickLook: () -> Void
        private let table = KeyTableView()
        private var rows: [Node] = []
        private var rowOf: [String: Int] = [:]
        private var listing: Listing?
        /// Set while the selection is copied from the session to the table,
        /// so that the table's notice is not copied back.
        private var syncing = false
        private let drags = DragPromises()

        /// What decides the rows: the place, the search, the names' encoding.
        private struct Listing: Equatable {
            let level: Int
            let folder: String?
            let search: String
            let encoding: String?
        }

        private enum Column: String {
            case name, size, date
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
            }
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
                              search: session.searchText, encoding: session.encoding?.current)
            if now != listing {
                listing = now
                reloadRows()
            }
            syncSelection()
            if case .browsing = session.phase { table.isEnabled = true } else { table.isEnabled = false }
        }

        private func reloadRows() {
            // The columns carry the only sort descriptors the table has.
            guard let descriptor = table.sortDescriptors.first,
                  let key = descriptor.key.flatMap(Column.init(rawValue:)) else {
                preconditionFailure("unexpected sort descriptors \(table.sortDescriptors)")
            }
            let up = descriptor.ascending
            let sorted = session.items.sorted { a, b in
                if a.isDir != b.isDir { return a.isDir }
                let order: ComparisonResult = switch key {
                case .name: a.name.localizedStandardCompare(b.name)
                case .size: Self.compare(a.size ?? 0, b.size ?? 0)
                case .date: Self.compare(a.mtime ?? 0, b.mtime ?? 0)
                }
                let byName = order == .orderedSame ? a.name.localizedStandardCompare(b.name) : order
                return up ? byName == .orderedAscending : byName == .orderedDescending
            }
            rows = sorted
            rowOf = Dictionary(uniqueKeysWithValues: sorted.enumerated().map { ($1.path, $0) })
            table.reloadData()
        }

        private static func compare<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult {
            a < b ? .orderedAscending : a > b ? .orderedDescending : .orderedSame
        }

        private func syncSelection() {
            let wanted = IndexSet(session.selection.compactMap { rowOf[$0] })
            guard wanted != table.selectedRowIndexes else { return }
            syncing = true
            table.selectRowIndexes(wanted, byExtendingSelection: false)
            syncing = false
            if let first = wanted.first { table.scrollRowToVisible(first) }
        }

        // MARK: Data

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let column, let id = Column(rawValue: column.identifier.rawValue) else { return nil }
            let node = rows[row]
            switch id {
            case .name:
                let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? NameCell ?? NameCell(id: column.identifier)
                cell.show(node, location: session.isSearching ? location(node) : nil)
                return cell
            case .size, .date:
                let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? TextCell
                    ?? TextCell(id: column.identifier, alignment: id == .size ? .right : .left)
                cell.text.stringValue = id == .size ? sizeText(node) : dateText(node)
                return cell
            }
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange old: [NSSortDescriptor]) {
            reloadRows()
            syncSelection()
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !syncing else { return }
            let paths = table.selectedRowIndexes.map { rows[$0].path }
            session.selection = Set(paths)
            session.cursor = paths.last
        }

        // MARK: Actions

        @objc private func doubleClicked() {
            let row = table.clickedRow
            guard row >= 0, row < rows.count else { return }
            session.open(rows[row])
        }

        private func openSelected() {
            let nodes = session.selectedNodes
            if nodes.count == 1 { session.open(nodes[0]) }
        }

        /// The right-clicked row's commands act on it, or on the selection
        /// when it is part of it, and select it as Finder does.
        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            let row = table.clickedRow
            guard row >= 0, row < rows.count else { return }
            let clicked = rows[row]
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
        }

        // MARK: Drag out

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            drags.promise(for: rows[row], in: session)
        }

        // MARK: Text

        /// The folder a search result is in, from the archive's top; nil at the top.
        private func location(_ node: Node) -> String? {
            node.parent.isEmpty ? nil : node.parent.replacingOccurrences(of: "/", with: " › ")
        }

        private func sizeText(_ node: Node) -> String {
            if node.isDir { return Format.items(session.current?.tree.childCount(of: node.path) ?? 0) }
            // A size the archive does not record is left blank rather than guessed.
            return node.size.map(Format.size) ?? ""
        }

        /// Date and time in the system's own format, as Finder shows them;
        /// the same instant the extracted file will carry.
        private func dateText(_ node: Node) -> String {
            guard let t = node.mtime else { return "" }
            return Date(timeIntervalSince1970: TimeInterval(t)).formatted(date: .long, time: .shortened)
        }
    }
}

/// Space previews and Return opens, as in Finder's list.
final class KeyTableView: NSTableView {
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

    func show(_ node: Node, location: String?) {
        icon.image = Icons.forEntry(name: node.name, isDir: node.isDir)
        name.stringValue = node.name
        place.stringValue = location ?? ""
        place.isHidden = location == nil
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
