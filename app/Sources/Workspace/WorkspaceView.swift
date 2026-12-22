import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The workspace's listing of the current folder, as a sortable table or as
/// icons; folders first, as in the mini window.
struct WorkspaceView: View {
    @ObservedObject var session: ArchiveSession
    let toggleQuickLook: () -> Void
    /// 存储为…, which the read-only banner offers.
    let saveAs: () -> Void
    /// The icon grid takes it when it appears, so arrow keys work right after a switch.
    @FocusState private var gridFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if let enc = session.encoding, enc.unsure, session.current != nil {
                EncodingBanner(session: session, info: enc)
            }
            if session.readOnlyHint, let root = session.levels.first {
                ReadOnlyBanner(session: session, info: root.info, saveAs: saveAs)
            }
            // The layout has it below the window it draws.
            if session.installSignature == .invalid, session.shownMode != .layout {
                InstallNote(session: session, warningsOnly: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                Divider()
            }
            if session.current == nil {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Group {
                    switch session.shownMode {
                    case .list: table
                    case .icons: grid
                    case .layout: layout
                    // Search results come from many folders: listed flat.
                    case .columns where session.isSearching: table
                    case .columns:
                        ColumnsView(session: session, toggleQuickLook: toggleQuickLook) { AnyView(menu(for: $0)) }
                    case .gallery:
                        GalleryView(session: session, toggleQuickLook: toggleQuickLook) { AnyView(menu(for: $0)) }
                            .dropsIn(session, folder: here)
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
            if session.current != nil {
                Divider()
                WorkspacePathBar(session: session)
            }
        }
        .frame(minWidth: 480, minHeight: 300)
    }

    /// The folder shown, where drops on no folder of its own go.
    private var here: String { session.current?.folder ?? "" }

    /// In the middle of the list's place, with what installing would replace.
    @ViewBuilder private var layout: some View {
        if let layout = session.current?.disk?.layout {
            ScrollView([.horizontal, .vertical]) {
                VStack(spacing: 14) {
                    LayoutView(session: session, layout: layout)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.12), radius: 12, y: 6)
                    InstallNote(session: session)
                }
                .padding(24)
                .disabled(!isBrowsing)
            }
            .defaultScrollAnchor(.center)
            .background(Color.primary.opacity(0.03))
        }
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
            Button("Duplicate") { session.duplicate(nodes) }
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
            .dropsIn(session, folder: here)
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
            if session.renaming == node.path {
                RenameField(session: session, node: node, size: 12, alignment: .center) { $gridFocused.refocus() }
                    .frame(width: Self.tileWidth - 8)
                    .frame(height: 32, alignment: .top)
            } else {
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
        }
        .padding(.vertical, 6)
        .frame(width: Self.tileWidth)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(selected ? Color.primary.opacity(0.08) : .clear))
        .contentShape(Rectangle())
        .onTapGesture { click(node) }
        .dragsOut(node, in: session)
        .dropsIn(session, folder: node.isDir ? node.path : (session.current?.folder ?? ""))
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

/// Finder's path bar at the foot of the window: where the list is, each
/// part a way back there and a place to drop files or the archive's own
/// items (moving one up a level, say).
private struct WorkspacePathBar: View {
    @ObservedObject var session: ArchiveSession

    var body: some View {
        let crumbs = session.crumbs
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                ForEach(Array(crumbs.enumerated()), id: \.offset) { i, c in
                    if i > 0 {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    PathBarItem(session: session, crumb: c, archive: c.folder.isEmpty, last: i == crumbs.count - 1)
                }
            }
            .padding(.horizontal, 10)
        }
        .frame(height: 26)
    }
}

private struct PathBarItem: View {
    @ObservedObject var session: ArchiveSession
    let crumb: ArchiveSession.Crumb
    /// The archive's own top, not a folder in it.
    let archive: Bool
    let last: Bool
    @State private var targeted = false

    var body: some View {
        HStack(spacing: 4) {
            Image(nsImage: archive ? Icons.forEntry(name: session.displayName, isDir: false) : Icons.forEntry(name: crumb.title, isDir: true))
                .resizable()
                .frame(width: 14, height: 14)
            Text(crumb.title)
                .font(.system(size: 11))
                .lineLimit(1)
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 4).fill(targeted ? Color.accentColor.opacity(0.25) : .clear))
        .contentShape(Rectangle())
        .onTapGesture { if !last { session.go(to: crumb) } }
        // Inside an archive in this one nothing is edited, so nothing is taken.
        .dropsIn(session, folder: crumb.folder, level: crumb.level, targeted: $targeted)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(last ? [] : .isButton)
    }
}

/// An edit was refused because the opened file's format cannot be
/// written: 存储为 ZIP or 7z is how to edit it.
private struct ReadOnlyBanner: View {
    @ObservedObject var session: ArchiveSession
    let info: ArchiveInfo
    let saveAs: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                Text("Save it as ZIP or 7z to edit it.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Save As…", action: saveAs)
                .disabled(!session.canSaveAs)
            Button {
                session.closeReadOnlyHint()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel(Text("Close"))
        }
        .padding(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.05)))
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    /// A split archive is read-only whatever its format. A ZIP in one file
    /// is only so when files in it repeat a name.
    private var title: String {
        if info.volumes > 1 { return String(localized: "Archives in parts can’t be edited") }
        if info.format == "zip" { return String(localized: "ZIP archives with duplicate file names can’t be edited") }
        return String(localized: "\(InspectorView.kind(of: info, disk: session.levels.first?.disk != nil)) can’t be edited")
    }
}
