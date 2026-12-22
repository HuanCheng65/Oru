import AppKit
import SwiftUI

/// The workspace's column view, as Finder's: the folder shown first, then
/// each folder chosen in a column opened in the next. Choosing a file ends
/// the trail there; a double click opens what it is on.
struct ColumnsView: View {
    @ObservedObject var session: ArchiveSession
    let toggleQuickLook: () -> Void
    let menu: (Set<String>) -> AnyView

    private static let width: CGFloat = 240
    private static let minWidth: CGFloat = 120
    private static let rowHeight: CGFloat = 24
    private static let inset: CGFloat = 4
    /// Taken when the view appears, so arrow keys work right after a switch.
    @FocusState private var focused: Bool
    /// The widths columns were dragged to, by their place.
    @State private var widths: [Int: CGFloat] = [:]
    /// The box being drawn round items, and the folder of its column.
    @State private var box: CGRect?
    @State private var boxFolder: String?

    var body: some View {
        let folders = session.columnFolders
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    ForEach(Array(folders.enumerated()), id: \.element) { i, folder in
                        column(i, folder: folder, next: i + 1 < folders.count ? folders[i + 1] : nil)
                            .frame(width: widths[i] ?? Self.width)
                            .id(folder)
                        ColumnEdge(width: Binding(get: { widths[i] ?? Self.width }, set: { widths[i] = max($0, Self.minWidth) }),
                                   fitting: { Self.fitting(session.items(in: folder)) })
                    }
                }
            }
            .onChange(of: folders) { _, now in
                // The newest column comes into view, as in Finder.
                if let last = now.last { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(last, anchor: .trailing) } }
            }
        }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onAppear { focused = true }
        .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow]) { press in
            let mods = press.modifiers.intersection([.command, .shift, .option, .control])
            if mods == .shift, press.key == .upArrow || press.key == .downArrow {
                extend(by: press.key == .upArrow ? -1 : 1)
                return .handled
            }
            guard mods.isEmpty else { return .ignored }
            move(press.key)
            return .handled
        }
        .browseKeys(session, toggleQuickLook: toggleQuickLook, among: { session.items(in: place.folder) }) {
            choose($0, trail: place.trail)
        }
    }

    /// The column the keyboard is in, the first until something is chosen,
    /// and the folders opened before it.
    private var place: (folder: String, trail: [String]) {
        let folders = session.columnFolders
        let folder = session.cursor.map { ($0 as NSString).deletingLastPathComponent }
        let column = folder.flatMap(folders.firstIndex(of:)) ?? 0
        return (folders.isEmpty ? "" : folders[column], Array(folders.dropFirst().prefix(column)))
    }

    private func column(_ index: Int, folder: String, next: String?) -> some View {
        let nodes = session.items(in: folder)
        return GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(nodes) { node in
                            row(node, column: index, onTrail: node.path == next)
                        }
                    }
                    .padding(.vertical, Self.inset)
                    .frame(minHeight: geo.size.height, alignment: .top)
                    .background(EmptySpace(session: session, folder: folder, onPress: {
                        focused = true
                        // The trail ends where the click is.
                        session.columnTrail = trail(before: index)
                        boxFolder = folder
                    }, box: $box) { box, _ in
                        let first = max(Int((box.minY - Self.inset) / Self.rowHeight), 0)
                        let last = min(Int(((box.maxY - Self.inset) / Self.rowHeight).rounded(.up)), nodes.count)
                        return first < last ? Array(nodes[first..<last]) : []
                    })
                    .overlay(alignment: .topLeading) { SelectionBox(box: boxFolder == folder ? box : nil) }
                }
                .onChange(of: session.cursor) { _, cursor in
                    // Arrow keys keep the item they reach in view.
                    if let cursor, (cursor as NSString).deletingLastPathComponent == folder { proxy.scrollTo(cursor) }
                }
            }
        }
        .dropsIn(session, folder: folder)
    }

    private func trail(before column: Int) -> [String] {
        Array(session.columnFolders.dropFirst().prefix(column))
    }

    /// Wide enough for the longest name, with its icon and arrow.
    private static func fitting(_ nodes: [Node]) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 13)
        let longest = nodes.map { ($0.name as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        return longest.rounded(.up) + 70
    }

    private func row(_ node: Node, column: Int, onTrail: Bool) -> some View {
        let selected = session.selection.contains(node.path)
        return HStack(spacing: 6) {
            Image(nsImage: session.icon(for: node))
                .resizable()
                .frame(width: 16, height: 16)
            if session.renaming == node.path {
                RenameField(session: session, node: node) { $focused.refocus() }
            } else {
                Text(node.name)
                    .font(.system(size: 13))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 4)
            if node.isDir || node.isArchive {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(selected ? AnyShapeStyle(.white) : AnyShapeStyle(.tertiary))
            }
        }
        .foregroundStyle(selected ? Color.white : Color.primary)
        .padding(.horizontal, 8)
        .frame(height: Self.rowHeight)
        .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(selected ? Color.accentColor : onTrail ? Color.primary.opacity(0.1) : .clear))
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
        .onTapGesture { click(node, column: column) }
        .dragsOut(node, in: session)
        .dropsIn(session, folder: node.isDir ? node.path : node.parent)
        .contextMenu { menu(selected ? session.selection : [node.path]) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
    }

    private func click(_ node: Node, column: Int) {
        let event = NSApp.currentEvent
        focused = true
        if (event?.clickCount ?? 1) >= 2 { return session.open(node) }
        let flags = event?.modifierFlags ?? []
        let before = trail(before: column)
        if flags.isDisjoint(with: [.command, .shift]) {
            choose(node, trail: before)
        } else {
            // Several items of one column; the trail ends at that column.
            session.columnTrail = before
            session.click(node, in: session.items(in: node.parent), flags: flags)
        }
    }

    /// ⇧↑ and ⇧↓: several items of the keyboard's column.
    private func extend(by step: Int) {
        let (folder, trail) = place
        session.columnTrail = trail
        session.moveSelection(by: step, extend: true, in: session.items(in: folder))
    }

    /// Selects `node`; a folder opens in the next column.
    private func choose(_ node: Node, trail: [String]) {
        session.columnTrail = node.isDir ? trail + [node.path] : trail
        session.select(node)
    }

    /// Arrow keys as in Finder's columns: up and down within the cursor's
    /// column, right into the folder chosen, left back to its folder.
    private func move(_ key: KeyEquivalent) {
        guard let tree = session.current?.tree else { return }
        let folders = session.columnFolders
        guard let cursor = session.cursor.flatMap(tree.node(at:)),
              let column = folders.firstIndex(of: cursor.parent) else {
            // Nothing chosen yet: start at the top of the first column.
            if let first = session.items(in: folders[0]).first { choose(first, trail: []) }
            return
        }
        let trail = Array(folders.dropFirst().prefix(column))
        switch key {
        case .upArrow, .downArrow:
            let siblings = session.items(in: cursor.parent)
            guard let i = siblings.firstIndex(of: cursor) else { return }
            let j = min(max(i + (key == .downArrow ? 1 : -1), 0), siblings.count - 1)
            choose(siblings[j], trail: trail)
        case .rightArrow:
            guard cursor.isDir, let first = session.items(in: cursor.path).first else { return }
            choose(first, trail: trail + [cursor.path])
        default:
            guard column > 0, let parent = tree.node(at: folders[column]) else { return }
            choose(parent, trail: Array(trail.dropLast()))
        }
    }
}

/// The line between two columns: dragged, it sets the width of the one
/// before it; a double click fits that to its names.
private struct ColumnEdge: View {
    @Binding var width: CGFloat
    let fitting: () -> CGFloat
    /// The column's width when the drag began.
    @State private var from: CGFloat?

    var body: some View {
        Divider()
            .overlay {
                Color.clear
                    .frame(width: 9)
                    .contentShape(Rectangle())
                    .pointerStyle(.columnResize)
                    .onTapGesture(count: 2) { width = fitting() }
                    // Measured in the window: the line itself moves along.
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { drag in
                            let start = from ?? width
                            from = start
                            width = start + drag.translation.width
                        }
                        .onEnded { _ in from = nil })
            }
            .zIndex(1)
    }
}
