import AppKit
import SwiftUI

// The space-bar preview of an archive (QuickLookExtension), shared with
// the app so its test harness can draw the same view.

enum PreviewContent {
    case listed(ArchiveInfo)
    /// A 7z whose file names are encrypted: nothing to list without the password.
    case namesEncrypted
    /// A compressed tar over the cap (bytes): listing it means decompressing all of it.
    case tooLarge(UInt64)
    /// One part of a split RAR. The sandbox lets a preview read only the
    /// file it shows, never the other parts, so it is not opened at all.
    case volume

    static func isVolume(_ url: URL) -> Bool {
        url.lastPathComponent.lowercased().range(of: #"\.part\d+\.rar$"#, options: .regularExpression) != nil
    }

    /// A .tar.gz and its kin keep no index: listing reads and decompresses
    /// the whole file. Above this size the preview does not try, as the
    /// product doc asks; BetterZip does the same.
    static let streamLimit: UInt64 = 256_000_000

    /// Throws when the file's size cannot be read: Quick Look then shows
    /// its generic preview rather than one that may read gigabytes.
    static func streamCap(for url: URL) throws -> UInt64? {
        let name = url.lastPathComponent.lowercased()
        let streamed = [".tar.gz", ".tgz", ".tar.bz2", ".tbz2", ".tbz", ".tar.xz", ".txz", ".tar.zst", ".tzst",
                        ".tar.lzma", ".tar.lz", ".tlz", ".tar.lz4", ".tlz4", ".tar.br", ".tbr"]
        guard streamed.contains(where: name.hasSuffix) else { return nil }
        guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
            throw EngineError(.other, "no size for \(url.path)")
        }
        return UInt64(size) > streamLimit ? streamLimit : nil
    }

    var preferredSize: NSSize {
        switch self {
        case .listed: NSSize(width: 640, height: 460)
        case .namesEncrypted, .tooLarge, .volume: NSSize(width: 420, height: 200)
        }
    }
}

struct PreviewView: View {
    let content: PreviewContent

    var body: some View {
        switch content {
        case .listed(let info):
            ListedView(info: info, tree: Tree(entries: info.entries))
        case .namesEncrypted:
            Notice(symbol: "lock", title: "File names are encrypted")
        case .tooLarge:
            Notice(symbol: "archivebox", title: "Archive too large to list")
        case .volume:
            Notice(symbol: "square.stack", title: "Split archive, contents not listed")
        }
    }
}

private struct Notice: View {
    let symbol: String
    let title: LocalizedStringKey

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(.secondary)
            Text(title).font(.headline)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// One row of the table; a folder's rows are made when it is expanded.
private struct Row: Identifiable {
    let node: Node
    let tree: Tree
    var id: String { node.path }
    var children: [Row]? {
        node.isDir ? tree.items(in: node.path).map { Row(node: $0, tree: tree) } : nil
    }
}

/// The archive's folders and files with the columns of the workspace's
/// list (name, size, date modified), folders opening in place.
private struct ListedView: View {
    let info: ArchiveInfo
    let tree: Tree

    private var summary: String {
        guard let total = info.totalSize else { return Format.files(tree.fileCount) }
        return Format.joined(Format.files(tree.fileCount), Format.size(total))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(summary)
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            Divider()
            Table(tree.items(in: "").map { Row(node: $0, tree: tree) }, children: \.children) {
                TableColumn("Name") { row in
                    HStack(spacing: 6) {
                        Image(nsImage: Icons.forEntry(name: row.node.name, isDir: row.node.isDir))
                            .resizable()
                            .frame(width: 16, height: 16)
                        Text(row.node.name).lineLimit(1).truncationMode(.middle)
                    }
                }
                .width(min: 160, ideal: 260)
                TableColumn("Size") { row in
                    Text(size(row.node))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .width(min: 60, ideal: 80)
                .alignment(.numeric)
                TableColumn("Date Modified") { row in
                    Text(date(row.node))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .width(min: 100, ideal: 150)
            }
            .tableStyle(.inset(alternatesRowBackgrounds: true))
        }
    }

    /// As the workspace's list shows it: items in a folder, a file's size,
    /// nothing where the archive records no size.
    private func size(_ node: Node) -> String {
        if node.isDir { return Format.items(tree.childCount(of: node.path)) }
        return node.size.map(Format.size) ?? ""
    }

    /// The system's own date format, shorter than the workspace's to fit.
    private func date(_ node: Node) -> String {
        guard let t = node.mtime else { return "" }
        return Date(timeIntervalSince1970: TimeInterval(t)).formatted(date: .abbreviated, time: .shortened)
    }
}
