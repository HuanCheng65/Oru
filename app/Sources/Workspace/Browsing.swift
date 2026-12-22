import AppKit
import SwiftUI

// What the views of a folder share, so that choosing items works alike in
// all of them: clicks, the keyboard, dragging a box round items, the order
// they are in, and the menu of the empty space around them.

/// The order of a folder's items, in every view.
struct SortOrder: Equatable {
    enum Key: String, CaseIterable {
        case name, size, date

        var title: String {
            switch self {
            case .name: String(localized: "Name")
            case .size: String(localized: "Size")
            case .date: String(localized: "Date Modified")
            }
        }
    }

    var key = Key.name
    var ascending = true

    /// As Finder's Sort By orders them: the largest and the newest first.
    static func choosing(_ key: Key) -> SortOrder { SortOrder(key: key, ascending: key == .name) }

    /// `nodes` in this order, folders first.
    func sorted(_ nodes: [Node]) -> [Node] {
        nodes.sorted { a, b in
            if a.isDir != b.isDir { return a.isDir }
            let order: ComparisonResult = switch key {
            case .name: .orderedSame
            case .size: Self.compare(a.size ?? 0, b.size ?? 0)
            case .date: Self.compare(a.mtime ?? 0, b.mtime ?? 0)
            }
            let settled = order == .orderedSame ? a.name.localizedStandardCompare(b.name) : order
            return ascending ? settled == .orderedAscending : settled == .orderedDescending
        }
    }

    private static func compare<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult {
        a < b ? .orderedAscending : a > b ? .orderedDescending : .orderedSame
    }
}

extension ArchiveSession {
    /// Chooses `node` alone.
    func select(_ node: Node) {
        selection = [node.path]
        anchor = node.path
        cursor = node.path
    }

    /// A click on `node`, one of `list`: chooses it alone, with ⌘ adds or
    /// removes it, with ⇧ chooses all from the last one clicked to it.
    func click(_ node: Node, in list: [Node], flags: NSEvent.ModifierFlags) {
        if flags.contains(.command) {
            // Only what `list` holds is chosen together: one column's items.
            var chosen = selection.intersection(list.map(\.path))
            chosen.formSymmetricDifference([node.path])
            selection = chosen
            if chosen.isEmpty { return }
            anchor = node.path
        } else if flags.contains(.shift),
                  let from = list.firstIndex(where: { $0.path == anchor }) ?? list.firstIndex(where: { selection.contains($0.path) }),
                  let here = list.firstIndex(of: node) {
            selection = Set(list[min(from, here)...max(from, here)].map(\.path))
            anchor = list[from].path
        } else {
            return select(node)
        }
        cursor = node.path
    }

    /// ⌘A: everything in the folder shown; in columns, in the last
    /// column where something is chosen.
    func selectAll() {
        guard case .browsing = phase else { return }
        var list = items
        if shownMode == .columns, !isSearching {
            let folder = cursor.map { ($0 as NSString).deletingLastPathComponent } ?? ""
            if let column = columnFolders.firstIndex(of: folder) {
                list = items(in: folder)
                columnTrail = Array(columnFolders.dropFirst().prefix(column))
            }
        }
        selection = Set(list.map(\.path))
        anchor = list.first?.path
        // The keyboard goes on from where it was, if anywhere.
        cursor = cursor ?? list.first?.path
    }

    /// The first of `nodes` whose name starts with what has been typed:
    /// letters typed in quick succession spell one name. Names in Chinese
    /// are found by their pinyin too, and so on for other scripts.
    func typed(_ characters: String, among nodes: [Node]) -> Node? {
        let now = Date()
        if now.timeIntervalSince(typing.at) > 1 { typing.text = "" }
        typing = (typing.text + characters, now)
        let text = typing.text
        let options: String.CompareOptions = [.anchored, .caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        if let match = nodes.first(where: { $0.name.range(of: text, options: options) != nil }) { return match }
        return nodes.first { node in
            // No script spells a letter with more than one character.
            let start = String(node.name.prefix(text.count))
            guard !start.allSatisfy(\.isASCII), let latin = start.applyingTransform(.toLatin, reverse: false) else { return false }
            return latin.replacingOccurrences(of: " ", with: "").range(of: text, options: options) != nil
        }
    }

    /// Letters are being typed to find a name: a space is one of them.
    var isTyping: Bool { !typing.text.isEmpty && Date().timeIntervalSince(typing.at) <= 1 }

    /// Whether `characters`, of a key pressed, are ones a name may have.
    static func isText(_ characters: String) -> Bool {
        !characters.isEmpty && characters.unicodeScalars.allSatisfy {
            // Arrow and function keys come as private characters from U+F700.
            !CharacterSet.controlCharacters.contains($0) && !(0xF700...0xF8FF).contains($0.value)
        }
    }

    /// Return and ⌘↓.
    func openSelected() {
        let nodes = selectedNodes
        if nodes.count == 1 { open(nodes[0]) }
    }
}

extension View {
    /// The keys that work alike in the icon, column and gallery views: space
    /// previews, Return and ⌘↓ open, letters find a name among `nodes`.
    func browseKeys(_ session: ArchiveSession, toggleQuickLook: @escaping () -> Void,
                    among nodes: @escaping () -> [Node], choose: @escaping (Node) -> Void) -> some View {
        onKeyPress(phases: [.down, .repeat]) { press in
            let mods = press.modifiers.intersection([.command, .shift, .option, .control])
            if press.key == .downArrow, mods == .command {
                session.openSelected()
                return .handled
            }
            if press.key == .return, mods.isEmpty {
                session.openSelected()
                return .handled
            }
            if press.key == .space, mods.isEmpty, !session.isTyping {
                toggleQuickLook()
                return .handled
            }
            guard mods.isEmpty || mods == .shift, ArchiveSession.isText(press.characters) else { return .ignored }
            if let node = session.typed(press.characters, among: nodes()) { choose(node) }
            return .handled
        }
    }
}

/// The empty space of a view, behind its items: a click there chooses
/// nothing, a drag draws a box that chooses what it touches, and a right
/// click offers what applies to the folder.
struct EmptySpace: NSViewRepresentable {
    let session: ArchiveSession
    let folder: String
    /// Takes the keyboard for the view, before anything is chosen.
    let onPress: () -> Void
    /// The box drawn, to show; nil once it ends.
    var box: Binding<CGRect?>?
    /// The items a box touches, in a space of the width given.
    var items: (CGRect, CGFloat) -> [Node] = { _, _ in [] }

    func makeNSView(context: Context) -> Area { Area(self) }
    func updateNSView(_ area: Area, context: Context) { area.space = self }

    final class Area: NSView {
        var space: EmptySpace
        private var start: NSPoint?
        private var before: Set<String> = []
        private var last: NSEvent?
        private var scrolling: Timer?

        init(_ space: EmptySpace) {
            self.space = space
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not used") }

        // As SwiftUI counts: from the top.
        override var isFlipped: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }

        override func mouseDown(with event: NSEvent) {
            guard case .browsing = space.session.phase else { return }
            space.onPress()
            let adds = !event.modifierFlags.isDisjoint(with: [.command, .shift])
            before = adds ? space.session.selection : []
            if !adds { space.session.selection = [] }
            start = space.box == nil ? nil : convert(event.locationInWindow, from: nil)
        }

        override func mouseDragged(with event: NSEvent) {
            guard start != nil else { return }
            last = event
            if scrolling == nil {
                // Held past the edge the pointer sends nothing, yet it scrolls on.
                let timer = Timer(timeInterval: 0.03, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.follow() }
                }
                RunLoop.main.add(timer, forMode: .common)
                scrolling = timer
            }
            follow()
        }

        private func follow() {
            guard let start, let last else { return }
            autoscroll(with: last)
            let at = convert(last.locationInWindow, from: nil)
            let box = CGRect(x: min(start.x, at.x), y: min(start.y, at.y), width: abs(at.x - start.x), height: abs(at.y - start.y))
                .intersection(bounds)
            guard !box.isNull else { return }
            if space.box?.wrappedValue != box { space.box?.wrappedValue = box }
            let touched = space.items(box, bounds.width).map(\.path)
            // ⌘ takes out what was chosen before, as Finder does.
            let chosen = last.modifierFlags.contains(.command) ? before.symmetricDifference(touched) : before.union(touched)
            if chosen != space.session.selection { space.session.selection = chosen }
        }

        override func mouseUp(with event: NSEvent) { end() }

        override func viewWillMove(toWindow window: NSWindow?) {
            if window == nil { end() }
        }

        private func end() {
            scrolling?.invalidate()
            scrolling = nil
            last = nil
            guard start != nil else { return }
            start = nil
            space.box?.wrappedValue = nil
            // The keyboard goes on from the first of them.
            if let first = space.session.selectedNodes.first {
                space.session.anchor = first.path
                space.session.cursor = first.path
            }
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let menu = NSMenu()
            FolderMenu.fill(menu, for: space.folder, in: space.session)
            return menu
        }
    }
}

/// The box drawn round items, as macOS draws it.
struct SelectionBox: View {
    let box: CGRect?

    var body: some View {
        if let box {
            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .strokeBorder(Color.primary.opacity(0.3), lineWidth: 1)
                .frame(width: box.width, height: box.height)
                .offset(x: box.minX, y: box.minY)
                .allowsHitTesting(false)
        }
    }
}

/// The menu of the empty space around a folder's items.
@MainActor
enum FolderMenu {
    static func fill(_ menu: NSMenu, for folder: String, in session: ArchiveSession) {
        menu.autoenablesItems = false
        if session.canEdit, !session.isSearching {
            menu.addItem(ClosureItem(String(localized: "New Folder")) {
                if let path = session.newFolder(in: folder) { session.renaming = path }
            })
            if Clipboard.hasFiles {
                menu.addItem(ClosureItem(String(localized: "Paste")) { session.onPasteRequest?(folder) })
            }
            menu.addItem(.separator())
        }
        let sort = NSMenuItem(title: String(localized: "Sort By"), action: nil, keyEquivalent: "")
        let keys = NSMenu()
        for key in SortOrder.Key.allCases {
            let item = ClosureItem(key.title) { session.sort = .choosing(key) }
            item.state = session.sort.key == key ? .on : .off
            keys.addItem(item)
        }
        sort.submenu = keys
        menu.addItem(sort)
    }
}

/// A menu item that runs a closure.
final class ClosureItem: NSMenuItem {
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
