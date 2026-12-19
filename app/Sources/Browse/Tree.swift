import Foundation

/// One row in the browser: a file, or a folder that may exist only
/// implicitly (as the parent of entries).
struct Node: Identifiable, Hashable {
    /// Full path inside the archive.
    let path: String
    let name: String
    let isDir: Bool
    let size: UInt64
    let mtime: Int64?
    /// The archive entry; nil for implicit folders.
    let entryIndex: UInt32?
    var id: String { path }

    var ext: String { (name as NSString).pathExtension.lowercased() }
    var isArchive: Bool { !isDir && Icons.archiveExtensions.contains(ext) }
    var isImage: Bool { !isDir && Icons.imageExtensions.contains(ext) }
}

/// Folder structure built from the flat entry list.
struct Tree {
    private(set) var children: [String: [Node]] = [:]
    private(set) var fileCount = 0
    private var dirIndex: [String: UInt32] = [:]
    private var subtree: [String: [UInt32]] = [:]

    init(entries: [ArcEntry]) {
        var folders: [String: [String: Node]] = ["": [:]]
        var dirsSeen = Set<String>()

        func ensureFolder(_ path: String) {
            guard !path.isEmpty, !dirsSeen.contains(path) else { return }
            dirsSeen.insert(path)
            let parent = (path as NSString).deletingLastPathComponent
            ensureFolder(parent)
            let name = (path as NSString).lastPathComponent
            folders[parent, default: [:]][name] = Node(path: path, name: name, isDir: true, size: 0, mtime: nil, entryIndex: nil)
            folders[path, default: [:]] = folders[path] ?? [:]
        }

        for e in entries where !e.path.isEmpty {
            let parent = (e.path as NSString).deletingLastPathComponent
            ensureFolder(parent)
            // Every entry, including folders with their own entry, belongs to
            // the subtree of each ancestor (for extracting a folder).
            var anc = parent
            while true {
                subtree[anc, default: []].append(e.index)
                if anc.isEmpty { break }
                anc = (anc as NSString).deletingLastPathComponent
            }
            if e.isDir {
                ensureFolder(e.path)
                dirIndex[e.path] = e.index
                subtree[e.path, default: []].append(e.index)
                continue
            }
            fileCount += 1
            let name = (e.path as NSString).lastPathComponent
            folders[parent, default: [:]][name] = Node(path: e.path, name: name, isDir: false, size: e.size, mtime: e.mtime, entryIndex: e.index)
        }
        for (folder, nodes) in folders {
            children[folder] = nodes.values.sorted { a, b in
                if a.isDir != b.isDir { return a.isDir }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
    }

    func items(in folder: String) -> [Node] { children[folder] ?? [] }

    func childCount(of folder: String) -> Int { children[folder]?.count ?? 0 }

    /// Entry indices to extract for `nodes`: files themselves, folders with
    /// everything below them.
    func indices(for nodes: [Node]) -> [UInt32] {
        var out: [UInt32] = []
        for n in nodes {
            if n.isDir {
                out += subtree[n.path] ?? []
            } else if let i = n.entryIndex {
                out.append(i)
            }
        }
        return Array(Set(out)).sorted()
    }

    /// True when most files at the top are images (default to icon view).
    var isMostlyImages: Bool {
        let files = children.values.flatMap { $0 }.filter { !$0.isDir }
        guard files.count >= 4 else { return false }
        return Double(files.filter(\.isImage).count) / Double(files.count) >= 0.6
    }
}
