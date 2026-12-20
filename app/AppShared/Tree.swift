import Foundation

/// One row in the browser: a file, or a folder that may exist only
/// implicitly (as the parent of entries).
struct Node: Identifiable, Hashable {
    /// Full path inside the archive.
    let path: String
    let name: String
    let isDir: Bool
    /// nil for folders and for files whose size the archive does not record.
    let size: UInt64?
    let mtime: Int64?
    /// The archive entry; nil for implicit folders.
    let entryIndex: UInt32?
    var id: String { path }

    var ext: String { (name as NSString).pathExtension.lowercased() }
    /// The folder it is in; "" at the top.
    var parent: String { (path as NSString).deletingLastPathComponent }

    /// The deepest folder holding all of `nodes`: what extraction strips
    /// so they land as they appear, whichever folders they come from.
    static func commonFolder(_ nodes: [Node]) -> String {
        guard let first = nodes.first else { return "" }
        var common = first.parent.split(separator: "/")
        for n in nodes.dropFirst() {
            let parts = n.parent.split(separator: "/")
            common = Array(zip(common, parts).prefix { $0 == $1 }.map(\.0))
        }
        return common.joined(separator: "/")
    }

    /// The path below `folder` (which holds it).
    func path(below folder: String) -> String {
        folder.isEmpty ? path : String(path.dropFirst(folder.count + 1))
    }
    var isArchive: Bool { !isDir && ArchiveFiles.extensions.contains(ext) }
    var isImage: Bool { !isDir && Icons.imageExtensions.contains(ext) }
}

/// Folder structure built from the flat entry list.
struct Tree {
    private(set) var children: [String: [Node]] = [:]
    /// Every node by its path, for looking up a selection without scanning.
    private(set) var byPath: [String: Node] = [:]
    private(set) var fileCount = 0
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
            folders[parent, default: [:]][name] = Node(path: path, name: name, isDir: true, size: nil, mtime: nil, entryIndex: nil)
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
                subtree[e.path, default: []].append(e.index)
                continue
            }
            fileCount += 1
            let name = (e.path as NSString).lastPathComponent
            folders[parent, default: [:]][name] = Node(path: e.path, name: name, isDir: false, size: e.size, mtime: e.mtime, entryIndex: e.index)
        }
        for nodes in folders.values {
            for n in nodes.values { byPath[n.path] = n }
        }
        for (folder, nodes) in folders {
            children[folder] = nodes.values.sorted { a, b in
                if a.isDir != b.isDir { return a.isDir }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
    }

    func items(in folder: String) -> [Node] { children[folder] ?? [] }

    func node(at path: String) -> Node? { byPath[path] }

    /// Files and folders anywhere in the archive whose name contains `query`.
    func search(_ query: String) -> [Node] {
        children.values.flatMap { $0 }
            .filter { $0.name.localizedStandardContains(query) }
            .sorted { a, b in
                if a.isDir != b.isDir { return a.isDir }
                let byName = a.name.localizedStandardCompare(b.name)
                return byName == .orderedSame ? a.path < b.path : byName == .orderedAscending
            }
    }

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
