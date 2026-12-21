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
    /// Taken when the view appears, so arrow keys work right after a switch.
    @FocusState private var focused: Bool

    var body: some View {
        let folders = session.columnFolders
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    ForEach(Array(folders.enumerated()), id: \.element) { i, folder in
                        column(i, folder: folder, next: i + 1 < folders.count ? folders[i + 1] : nil)
                            .frame(width: Self.width)
                            .id(folder)
                        Divider()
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
        .onKeyPress(.space) {
            toggleQuickLook()
            return .handled
        }
        .onKeyPress(.return) {
            let nodes = session.selectedNodes
            if nodes.count == 1 { session.open(nodes[0]) }
            return .handled
        }
        .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow]) { press in
            guard press.modifiers.intersection([.command, .shift, .option, .control]).isEmpty else { return .ignored }
            move(press.key)
            return .handled
        }
    }

    private func column(_ index: Int, folder: String, next: String?) -> some View {
        let nodes = session.current?.tree.items(in: folder) ?? []
        return ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(nodes) { node in
                    row(node, column: index, onTrail: node.path == next)
                }
            }
            .padding(.vertical, 4)
        }
        .background(Color.clear.contentShape(Rectangle()).onTapGesture {
            // A click on a column's empty space ends the trail there.
            session.columnTrail = Array(session.columnFolders.dropFirst().prefix(index))
            session.selection = []
        })
        .dropsIn(session, folder: folder)
    }

    private func row(_ node: Node, column: Int, onTrail: Bool) -> some View {
        let selected = session.selection.contains(node.path)
        return HStack(spacing: 6) {
            Image(nsImage: Icons.forEntry(name: node.name, isDir: node.isDir))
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
        .frame(height: 24)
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
        if (event?.clickCount ?? 1) >= 2 {
            session.open(node)
            return
        }
        let before = Array(session.columnFolders.dropFirst().prefix(column))
        if event?.modifierFlags.contains(.command) == true {
            // Several items of one column; the trail ends at that column.
            let sameColumn = session.selection.filter { (($0 as NSString).deletingLastPathComponent) == node.parent }
            var chosen = Set(sameColumn)
            if chosen.contains(node.path) { chosen.remove(node.path) } else { chosen.insert(node.path) }
            session.columnTrail = before
            session.selection = chosen
        } else {
            choose(node, trail: before)
        }
        session.cursor = node.path
    }

    /// Selects `node`; a folder opens in the next column.
    private func choose(_ node: Node, trail: [String]) {
        session.columnTrail = node.isDir ? trail + [node.path] : trail
        session.selection = [node.path]
        session.anchor = node.path
        session.cursor = node.path
    }

    /// Arrow keys as in Finder's columns: up and down within the cursor's
    /// column, right into the folder chosen, left back to its folder.
    private func move(_ key: KeyEquivalent) {
        guard let tree = session.current?.tree else { return }
        let folders = session.columnFolders
        guard let cursor = session.cursor.flatMap(tree.node(at:)),
              let column = folders.firstIndex(of: cursor.parent) else {
            // Nothing chosen yet: start at the top of the first column.
            if let first = tree.items(in: folders[0]).first { choose(first, trail: []) }
            return
        }
        let trail = Array(folders.dropFirst().prefix(column))
        switch key {
        case .upArrow, .downArrow:
            let siblings = tree.items(in: cursor.parent)
            guard let i = siblings.firstIndex(of: cursor) else { return }
            let j = min(max(i + (key == .downArrow ? 1 : -1), 0), siblings.count - 1)
            choose(siblings[j], trail: trail)
        case .rightArrow:
            guard cursor.isDir, let first = tree.items(in: cursor.path).first else { return }
            choose(first, trail: trail + [cursor.path])
        default:
            guard column > 0, let parent = tree.node(at: folders[column]) else { return }
            choose(parent, trail: Array(trail.dropLast()))
        }
    }
}
