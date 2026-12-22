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
            if let l = session.current, !l.tree.disguised.isEmpty {
                DisguiseBanner(files: l.tree.disguised) { session.showDisguised() }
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
    private static let tileHeight: CGFloat = 114
    private static let tileSpacing: CGFloat = 8
    private static let gridPadding: CGFloat = 12
    /// The box being drawn round items.
    @State private var box: CGRect?

    /// The items whose tiles `box` touches. Worked out from the grid's
    /// measures: it makes only the tiles near those on screen.
    private static func tiles(_ items: [Node], touching box: CGRect, columns: Int, width: CGFloat) -> [Node] {
        let grid = CGFloat(columns) * (tileWidth + tileSpacing) - tileSpacing
        let left = (width - grid) / 2
        // Inside a tile's own margin nothing is touched yet.
        let margin: CGFloat = 8
        func span(_ from: CGFloat, _ to: CGFloat, start: CGFloat, size: CGFloat) -> ClosedRange<Int>? {
            let step = size + tileSpacing
            let first = Int(((from - start - size + margin) / step).rounded(.up))
            let last = Int(((to - start - margin) / step).rounded(.down))
            return max(first, 0) <= last ? max(first, 0)...last : nil
        }
        guard let across = span(box.minX, box.maxX, start: left, size: tileWidth),
              let down = span(box.minY, box.maxY, start: gridPadding, size: tileHeight) else { return [] }
        return down.flatMap { row in
            across.filter { $0 < columns }.map { row * columns + $0 }.filter { $0 < items.count }.map { items[$0] }
        }
    }

    private var grid: some View {
        GeometryReader { geo in
            let columns = max(1, Int((geo.size.width - 24 + Self.tileSpacing) / (Self.tileWidth + Self.tileSpacing)))
            ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(Self.tileWidth), spacing: Self.tileSpacing), count: columns),
                          spacing: Self.tileSpacing) {
                    // The session's order, which arrow keys follow.
                    ForEach(session.items) { node in
                        tile(node)
                    }
                }
                .padding(Self.gridPadding)
                .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .top)
                .background(EmptySpace(session: session, folder: here, onPress: { gridFocused = true }, box: $box) { box, width in
                    Self.tiles(session.items, touching: box, columns: columns, width: width)
                })
                .overlay(alignment: .topLeading) { SelectionBox(box: box) }
            }
            .onChange(of: session.cursor) { _, cursor in
                // Arrow keys keep the item they reach in view.
                if let cursor { proxy.scrollTo(cursor) }
            }
            }
            .dropsIn(session, folder: here)
            .focusable()
            .focused($gridFocused)
            .onAppear { gridFocused = true }
            .focusEffectDisabled()
            .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow]) { press in
                let mods = press.modifiers.intersection([.command, .shift, .option, .control])
                guard mods.isEmpty || mods == .shift else { return .ignored }
                let step: Int = switch press.key {
                case .upArrow: -columns
                case .downArrow: columns
                case .leftArrow: -1
                default: 1
                }
                session.moveSelection(by: step, extend: mods == .shift, in: session.items)
                return .handled
            }
            .browseKeys(session, toggleQuickLook: toggleQuickLook, among: { session.items }) { session.select($0) }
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
        .frame(width: Self.tileWidth, height: Self.tileHeight)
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

    /// As in Finder: a click selects, a double click opens.
    private func click(_ node: Node) {
        let event = NSApp.currentEvent
        gridFocused = true
        if (event?.clickCount ?? 1) >= 2 { return session.open(node) }
        session.click(node, in: session.items, flags: event?.modifierFlags ?? [])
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

    /// A damaged archive shows only what was found in it. A split archive is read-only whatever its format. A ZIP in one file
    /// is only so when files in it repeat a name.
    private var title: String {
        if info.volumes > 1 { return String(localized: "Archives in parts can’t be edited") }
        if session.levels.first?.salvaged == true { return String(localized: "Damaged archives can’t be edited") }
        if info.format == "zip" { return String(localized: "ZIP archives with duplicate file names can’t be edited") }
        return String(localized: "\(InspectorView.kind(of: info, disk: session.levels.first?.disk != nil)) can’t be edited")
    }
}
