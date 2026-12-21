import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The workspace's listing of the current folder, as a sortable table or as
/// icons; folders first, as in the mini window.
struct WorkspaceView: View {
    @ObservedObject var session: ArchiveSession
    let toggleQuickLook: () -> Void
    /// The icon grid takes it when it appears, so arrow keys work right after a switch.
    @FocusState private var gridFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if let enc = session.encoding, enc.unsure, session.current != nil {
                EncodingBanner(session: session, info: enc)
            }
            if session.current == nil {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Group {
                    switch session.viewMode {
                    case .list: table
                    case .icons: grid
                    // Search results come from many folders: listed flat.
                    case .columns where session.isSearching: table
                    case .columns:
                        ColumnsView(session: session, toggleQuickLook: toggleQuickLook) { AnyView(menu(for: $0)) }
                            .onDrop(of: [.fileURL], delegate: drop)
                    case .gallery:
                        GalleryView(session: session, toggleQuickLook: toggleQuickLook) { AnyView(menu(for: $0)) }
                            .onDrop(of: [.fileURL], delegate: drop)
                    }
                }
                    .overlay {
                        if session.isSearching, session.items.isEmpty {
                            Text("No Results")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                        }
                    }
            }
        }
        .frame(minWidth: 480, minHeight: 300)
    }

    /// Dropped files go to the folder shown (the list takes them onto its
    /// folder rows itself).
    private var drop: AddDrop {
        let folder = session.current?.folder ?? ""
        return AddDrop(session: session) { [session] urls in session.onAddRequest?(urls, folder) }
    }

    private var table: some View {
        ArchiveTable(session: session, toggleQuickLook: toggleQuickLook)
    }

    /// Commands for the items right-clicked, which need not be the
    /// selection: they act on them, and select them as Finder does.
    @ViewBuilder private func menu(for paths: Set<String>) -> some View {
        // By path: in column view they need not be in the folder shown.
        let nodes = paths.sorted().compactMap { session.current?.tree.node(at: $0) }
        if nodes.count == 1 {
            Button("Open") { session.open(nodes[0]) }
        }
        if nodes.contains(where: { !$0.isDir }) {
            Button("Quick Look") {
                session.selection = paths
                toggleQuickLook()
            }
        }
        if !nodes.isEmpty {
            Button("Extract Selected") {
                session.selection = paths
                session.extractSelected()
            }
        }
        if session.canEdit, !nodes.isEmpty {
            Divider()
            if nodes.count == 1 {
                Button("Rename") {
                    session.selection = paths
                    session.onRenameRequest?(nodes[0].path)
                }
            }
            Button("Delete") { session.delete(nodes) }
        }
    }

    // MARK: Icons

    private static let tileWidth: CGFloat = 104
    private static let tileSpacing: CGFloat = 8

    private var grid: some View {
        GeometryReader { geo in
            let columns = max(1, Int((geo.size.width - 24 + Self.tileSpacing) / (Self.tileWidth + Self.tileSpacing)))
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(Self.tileWidth), spacing: Self.tileSpacing), count: columns),
                          spacing: Self.tileSpacing) {
                    // The session's order, which arrow keys follow; the
                    // table's sort columns are the list's alone.
                    ForEach(session.items) { node in
                        tile(node)
                    }
                }
                .padding(12)
            }
            .background(Color.clear.contentShape(Rectangle()).onTapGesture { session.selection = [] })
            .onDrop(of: [.fileURL], delegate: drop)
            .focusable()
            .focused($gridFocused)
            .onAppear { gridFocused = true }
            .focusEffectDisabled()
            .onKeyPress(.space) {
                toggleQuickLook()
                return .handled
            }
            .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow]) { press in
                let mods = press.modifiers.intersection([.command, .shift, .option, .control])
                guard mods.isEmpty || mods == .shift else { return .ignored }
                let step: Int = switch press.key {
                case .upArrow: -columns
                case .downArrow: columns
                case .leftArrow: -1
                default: 1
                }
                session.moveSelection(by: step, extend: mods == .shift)
                return .handled
            }
        }
        .disabled(!isBrowsing)
    }

    private func tile(_ node: Node) -> some View {
        let selected = session.selection.contains(node.path)
        return VStack(spacing: 6) {
            EntryIcon(thumbnails: session.thumbnails, node: node, size: 64)
            Text(node.name)
                .font(.system(size: 12))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .truncationMode(.middle)
                .padding(.horizontal, 4)
                // The highlight hugs the name, one line or two, as in Finder.
                .background(RoundedRectangle(cornerRadius: 4).fill(selected ? Color.accentColor : .clear))
                .foregroundStyle(selected ? Color.white : Color.primary)
                .frame(height: 32, alignment: .top)
        }
        .padding(.vertical, 6)
        .frame(width: Self.tileWidth)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(selected ? Color.primary.opacity(0.08) : .clear))
        .contentShape(Rectangle())
        .onTapGesture { click(node) }
        .dragsOut(node, in: session)
        .contextMenu { menu(for: selected ? session.selection : [node.path]) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// As in Finder: a click selects (⌘ toggles, ⇧ extends), a double
    /// click opens.
    private func click(_ node: Node) {
        let event = NSApp.currentEvent
        if (event?.clickCount ?? 1) >= 2 {
            session.open(node)
            return
        }
        let flags = event?.modifierFlags ?? []
        let list = session.items
        if flags.contains(.command) {
            if session.selection.contains(node.path) {
                session.selection.remove(node.path)
            } else {
                session.selection.insert(node.path)
            }
        } else if flags.contains(.shift),
                  let from = session.anchor.flatMap({ a in list.firstIndex { $0.path == a } }),
                  let here = list.firstIndex(of: node) {
            session.selection = Set(list[min(from, here)...max(from, here)].map(\.path))
        } else {
            session.selection = [node.path]
            session.anchor = node.path
        }
        session.cursor = node.path
    }

    private var isBrowsing: Bool {
        if case .browsing = session.phase { return true }
        return false
    }
}
