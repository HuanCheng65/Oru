import AppKit
import SwiftUI

/// The workspace's listing of the current folder, as a sortable table or as
/// icons; folders first, as in the mini window.
struct WorkspaceView: View {
    @ObservedObject var session: ArchiveSession
    let toggleQuickLook: () -> Void
    @State private var sortOrder = [KeyPathComparator(\Node.name, comparator: .localizedStandard)]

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
                    if session.viewMode == .icons { grid } else { table }
                }
                    .overlay {
                        if session.isSearching, session.items.isEmpty {
                            Text("没有结果")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                        }
                    }
            }
        }
        .frame(minWidth: 480, minHeight: 300)
    }

    private var rows: [Node] {
        let sorted = session.items.sorted(using: sortOrder)
        return sorted.filter(\.isDir) + sorted.filter { !$0.isDir }
    }

    private var table: some View {
        Table(of: Node.self, selection: $session.selection, sortOrder: $sortOrder) {
            TableColumn("名称", value: \.name, comparator: .localizedStandard) { node in
                HStack(spacing: 8) {
                    Image(nsImage: Icons.forEntry(name: node.name, isDir: node.isDir))
                        .resizable()
                        .frame(width: 16, height: 16)
                    Text(node.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    // A search finds files anywhere: say which folder.
                    if session.isSearching, let place = location(node) {
                        Text(place)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
            }
            TableColumn("大小", value: \.sortSize) { node in
                Text(sizeText(node))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 70, ideal: 100, max: 160)
            TableColumn("修改日期", value: \.sortDate) { node in
                Text(dateText(node))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .width(min: 120, ideal: 170, max: 240)
        } rows: {
            ForEach(rows) { node in
                TableRow(node)
                    .itemProvider { DragOut.provider(for: node, session: session) }
            }
        }
        .contextMenu(forSelectionType: String.self) { paths in
            menu(for: paths)
        } primaryAction: { paths in
            // Double click or Return on one row opens it, as in Finder.
            guard paths.count == 1, let node = session.items.first(where: { paths.contains($0.path) }) else { return }
            session.open(node)
        }
        .onKeyPress(.space) {
            toggleQuickLook()
            return .handled
        }
        .disabled(!isBrowsing)
    }

    /// Commands for the items right-clicked, which need not be the
    /// selection: they act on them, and select them as Finder does.
    @ViewBuilder private func menu(for paths: Set<String>) -> some View {
        let nodes = session.items.filter { paths.contains($0.path) }
        if nodes.count == 1 {
            Button("打开") { session.open(nodes[0]) }
        }
        if nodes.contains(where: { !$0.isDir }) {
            Button("快速查看") {
                session.selection = paths
                toggleQuickLook()
            }
        }
        if !nodes.isEmpty {
            Button("解压所选") {
                session.selection = paths
                session.extractSelected()
            }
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
            .focusable()
            .focusEffectDisabled()
            .onKeyPress(.space) {
                toggleQuickLook()
                return .handled
            }
            .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow]) { press in
                let mods = press.modifiers.subtracting([.numericPad, .function])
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
            Image(nsImage: Icons.forEntry(name: node.name, isDir: node.isDir))
                .resizable()
                .interpolation(.high)
                .frame(width: 64, height: 64)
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
        .onDrag { DragOut.provider(for: node, session: session) }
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

    /// The folder a search result is in, as a path from the archive's top;
    /// nil for one at the top.
    private func location(_ node: Node) -> String? {
        node.parent.isEmpty ? nil : node.parent.replacingOccurrences(of: "/", with: " › ")
    }

    private func sizeText(_ node: Node) -> String {
        if node.isDir { return Format.items(session.current?.tree.childCount(of: node.path) ?? 0) }
        // A size the archive does not record is left blank rather than guessed.
        return node.size.map(Format.size) ?? ""
    }

    /// Date and time in the system's own format, as Finder shows them; the
    /// same instant the extracted file will carry.
    private func dateText(_ node: Node) -> String {
        guard let t = node.mtime else { return "" }
        return Date(timeIntervalSince1970: TimeInterval(t)).formatted(date: .long, time: .shortened)
    }
}

private extension Node {
    /// Sort keys for the table: a folder or an unrecorded size sorts as 0.
    var sortSize: UInt64 { size ?? 0 }
    var sortDate: Int64 { mtime ?? 0 }
}
