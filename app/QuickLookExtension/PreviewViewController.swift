import AppKit
import Quartz
import SwiftUI

/// Space-bar preview of an archive: what is inside, as a folder tree. The
/// engine runs in this process (the extension is already its own sandboxed
/// process); nothing is extracted.
final class PreviewViewController: NSViewController, QLPreviewingController {
    override func loadView() {
        view = NSView()
    }

    func preparePreviewOfFile(at url: URL) async throws {
        let content: PreviewContent
        if PreviewContent.isVolume(url) {
            content = .volume
        } else if let cap = try PreviewContent.streamCap(for: url) {
            content = .tooLarge(cap)
        } else {
            // Listing reads the archive: keep it off the main thread.
            let r = await Task.detached(priority: .userInitiated) { Result { try LocalEngine.list(url) } }.value
            switch r {
            case .success(let info):
                content = .listed(info)
            case .failure(let e as EngineError) where e.kind == .needPassword:
                content = .namesEncrypted
            case .failure(let e):
                // Quick Look shows its generic preview (icon, size, date).
                throw e
            }
        }
        let host = NSHostingView(rootView: PreviewView(content: content))
        host.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.topAnchor.constraint(equalTo: view.topAnchor),
            host.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        preferredContentSize = content.preferredSize
    }
}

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
        let streamed = [".tar.gz", ".tgz", ".tar.bz2", ".tbz2", ".tbz", ".tar.xz", ".txz", ".tar.zst", ".tzst"]
        guard streamed.contains(where: name.hasSuffix) else { return nil }
        guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
            throw EngineError(.other, "no size for \(url.path)")
        }
        return UInt64(size) > streamLimit ? streamLimit : nil
    }

    var preferredSize: NSSize {
        switch self {
        case .listed: NSSize(width: 560, height: 440)
        case .namesEncrypted, .tooLarge, .volume: NSSize(width: 420, height: 200)
        }
    }
}

/// arccore called directly, as the engine service does.
enum LocalEngine {
    /// The extension's own copy of the 7-Zip library (see project.yml).
    private static let loaded: Result<Void, EngineError> = {
        let lib = Bundle.main.privateFrameworksURL!.appendingPathComponent("lib7zarc.dylib")
        do {
            _ = try decode(take(arc_load_sevenzip(lib.path)), as: Nothing.self)
            return .success(())
        } catch let e as EngineError {
            return .failure(e)
        } catch {
            return .failure(EngineError(.other, "loading \(lib.path): \(error)"))
        }
    }()

    static func list(_ url: URL) throws -> ArchiveInfo {
        try loaded.get()
        var handle: OpaquePointer?
        let envelope = take(url.path.withCString { arc_open($0, nil, &handle) })
        defer { if let handle { arc_close(handle) } }
        guard let info = try decode(envelope, as: ArchiveInfo.self) else {
            throw EngineError(.other, "open returned no archive")
        }
        return info
    }

    private static func take(_ raw: UnsafeMutablePointer<CChar>?) -> Data {
        // The engine answers every call with a string; nil is a broken build.
        guard let raw else { fatalError("arccore returned no result") }
        defer { arc_string_free(raw) }
        return Data(bytes: raw, count: strlen(raw))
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

/// One row of the outline; a folder's children are made when it is expanded.
private struct Row: Identifiable {
    let node: Node
    let tree: Tree
    var id: String { node.path }
    var children: [Row]? {
        node.isDir ? tree.items(in: node.path).map { Row(node: $0, tree: tree) } : nil
    }
}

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
            List(tree.items(in: "").map { Row(node: $0, tree: tree) }, children: \.children) { row in
                HStack(spacing: 8) {
                    Image(nsImage: Icons.forEntry(name: row.node.name, isDir: row.node.isDir))
                        .resizable()
                        .frame(width: 18, height: 18)
                    Text(row.node.name).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 12)
                    Text(detail(row.node))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .listStyle(.inset)
        }
    }

    private func detail(_ node: Node) -> String {
        if node.isDir { return Format.items(tree.childCount(of: node.path)) }
        return node.size.map(Format.size) ?? ""
    }
}
