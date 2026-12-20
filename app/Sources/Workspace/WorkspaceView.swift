import AppKit
import SwiftUI

/// The workspace's listing: a sortable table of the current folder, folders
/// first as in the mini window.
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
                table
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
            // The rows right-clicked, which need not be the selection: the
            // command acts on them, and selects them as Finder does.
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
