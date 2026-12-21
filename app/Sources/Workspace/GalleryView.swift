import AppKit
import SwiftUI

/// The workspace's gallery view, as Finder's: the chosen item large, the
/// folder's items in a strip below. The large picture is the inspector's
/// preview, extracted once for both.
struct GalleryView: View {
    @ObservedObject var session: ArchiveSession
    @ObservedObject var preview: InspectorPreview
    let toggleQuickLook: () -> Void
    let menu: (Set<String>) -> AnyView
    /// Taken when the view appears, so arrow keys work right after a switch.
    @FocusState private var focused: Bool

    init(session: ArchiveSession, toggleQuickLook: @escaping () -> Void, menu: @escaping (Set<String>) -> AnyView) {
        self.session = session
        self.preview = session.preview
        self.toggleQuickLook = toggleQuickLook
        self.menu = menu
    }

    var body: some View {
        VStack(spacing: 0) {
            stage
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            // The gallery shows no names: the one renamed is typed below the picture.
            if let path = session.renaming, let node = session.current?.tree.node(at: path) {
                RenameField(session: session, node: node, alignment: .center) { $focused.refocus() }
                    .frame(width: 280)
                    .padding(.bottom, 12)
            }
            Divider()
            strip
                .frame(height: 104)
        }
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(.space) {
            toggleQuickLook()
            return .handled
        }
        .onKeyPress(.return) {
            let nodes = session.selectedNodes
            if nodes.count == 1 { session.open(nodes[0]) }
            return .handled
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
            let mods = press.modifiers.intersection([.command, .shift, .option, .control])
            guard mods.isEmpty || mods == .shift else { return .ignored }
            session.moveSelection(by: press.key == .leftArrow ? -1 : 1, extend: mods == .shift)
            return .handled
        }
        .onAppear {
            focused = true
            // Finder's gallery always shows something: the first item.
            if session.selection.isEmpty { session.moveSelection(by: 1, extend: false) }
        }
    }

    /// The single item chosen, large; its icon until the preview is read.
    @ViewBuilder private var stage: some View {
        let nodes = session.selectedNodes
        Group {
            if nodes.count == 1, let picture = preview.thumbnail {
                Image(nsImage: picture)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else if nodes.count == 1 {
                Image(nsImage: Icons.forEntry(name: nodes[0].name, isDir: nodes[0].isDir))
                    .resizable()
                    .frame(width: 128, height: 128)
            } else if nodes.count > 1 {
                Image(systemName: "square.stack")
                    .font(.system(size: 64, weight: .light))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(24)
        .accessibilityHidden(true)
    }

    private var strip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 6) {
                    ForEach(session.items) { node in
                        tile(node)
                    }
                }
                .padding(.horizontal, 12)
            }
            .onChange(of: session.cursor) { _, cursor in
                if let cursor { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(cursor, anchor: .center) } }
            }
        }
    }

    private func tile(_ node: Node) -> some View {
        let selected = session.selection.contains(node.path)
        return EntryIcon(thumbnails: session.thumbnails, node: node, size: 64)
            .padding(6)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(selected ? Color.accentColor.opacity(0.18) : .clear))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2))
            .contentShape(Rectangle())
            .id(node.path)
            .help(node.name)
            .onTapGesture { click(node) }
            .dragsOut(node, in: session)
            .dropsIn(session, folder: node.isDir ? node.path : node.parent)
            .contextMenu { menu(selected ? session.selection : [node.path]) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: node.name))
            .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
    }

    private func click(_ node: Node) {
        let event = NSApp.currentEvent
        if (event?.clickCount ?? 1) >= 2 {
            session.open(node)
            return
        }
        if event?.modifierFlags.contains(.command) == true {
            if session.selection.contains(node.path) { session.selection.remove(node.path) } else { session.selection.insert(node.path) }
        } else {
            session.selection = [node.path]
            session.anchor = node.path
        }
        session.cursor = node.path
    }
}
