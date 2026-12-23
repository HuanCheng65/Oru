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
    /// The archive entry; nil for folders and for files added by an edit.
    let entryIndex: UInt32?
    /// Where the entry's data is stored in the archive, which a rename
    /// not yet saved makes differ from `path`.
    var storedPath: String? = nil
    /// The file or folder on disk an edit not yet saved adds.
    var source: URL? = nil
    /// Added or renamed by an edit not yet saved (未存储).
    var pending = false
    /// A symbolic link, 替身 to the user.
    var link = false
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
    var isWebPage: Bool { !isDir && !link && ["html", "htm", "xhtml"].contains(ext) }
    /// One macOS can install; web fonts it cannot.
    var isFont: Bool { !isDir && !link && ["otf", "ttf", "ttc", "otc", "dfont"].contains(ext) }
}

/// One item a tree is built from: an archive entry, or what an edit put
/// in its place (see `Node` for the fields).
struct TreeItem: Hashable {
    var path: String
    var isDir: Bool
    var size: UInt64?
    var mtime: Int64?
    var entryIndex: UInt32?
    var storedPath: String?
    var source: URL?
    var pending = false
    var link: Bool

    init(path: String, isDir: Bool, size: UInt64?, mtime: Int64?, entryIndex: UInt32?,
         storedPath: String?, source: URL? = nil, pending: Bool = false, link: Bool = false) {
        self.path = path
        self.isDir = isDir
        self.size = size
        self.mtime = mtime
        self.entryIndex = entryIndex
        self.storedPath = storedPath
        self.source = source
        self.pending = pending
        self.link = link
    }

    init(_ e: ArcEntry) {
        self.init(path: e.path, isDir: e.isDir, size: e.size, mtime: e.mtime, entryIndex: e.index, storedPath: e.path, link: e.link)
    }
}

/// Folder structure built from the flat entry list.
struct Tree {
    private(set) var children: [String: [Node]] = [:]
    /// Every node by its path, for looking up a selection without scanning.
    private(set) var byPath: [String: Node] = [:]
    private(set) var fileCount = 0
    /// The fonts of a package of fonts: one with nothing else but what
    /// comes with them. Empty for any other archive.
    private(set) var fontPackage: [Node] = []
    /// Files that pass for another kind (`Disguise`), by path.
    private(set) var disguised: [Node] = []
    private var subtree: [String: [UInt32]] = [:]

    init(entries: [ArcEntry]) {
        self.init(items: entries.map(TreeItem.init))
    }

    init(items entries: [TreeItem]) {
        var folders: [String: [String: Node]] = ["": [:]]
        var dirsSeen = Set<String>()
        // Folders with an item of their own: what an edit says about them.
        var dirItems: [String: TreeItem] = [:]
        for e in entries where e.isDir { dirItems[e.path] = e }

        func ensureFolder(_ path: String) {
            guard !path.isEmpty, !dirsSeen.contains(path) else { return }
            dirsSeen.insert(path)
            let parent = (path as NSString).deletingLastPathComponent
            ensureFolder(parent)
            let name = (path as NSString).lastPathComponent
            let item = dirItems[path]
            folders[parent, default: [:]][name] = Node(path: path, name: name, isDir: true, size: nil, mtime: nil, entryIndex: nil,
                                                       source: item?.source, pending: item?.pending ?? false)
            folders[path, default: [:]] = folders[path] ?? [:]
        }

        for e in entries where !e.path.isEmpty {
            let parent = (e.path as NSString).deletingLastPathComponent
            ensureFolder(parent)
            // Every entry, including folders with their own entry, belongs to
            // the subtree of each ancestor (for extracting a folder).
            if let index = e.entryIndex {
                var anc = parent
                while true {
                    subtree[anc, default: []].append(index)
                    if anc.isEmpty { break }
                    anc = (anc as NSString).deletingLastPathComponent
                }
            }
            if e.isDir {
                ensureFolder(e.path)
                if let index = e.entryIndex { subtree[e.path, default: []].append(index) }
                continue
            }
            fileCount += 1
            let name = (e.path as NSString).lastPathComponent
            folders[parent, default: [:]][name] = Node(path: e.path, name: name, isDir: false, size: e.size, mtime: e.mtime,
                                                       entryIndex: e.entryIndex, storedPath: e.storedPath,
                                                       source: e.source, pending: e.pending, link: e.link)
        }
        for nodes in folders.values {
            for n in nodes.values { byPath[n.path] = n }
        }
        disguised = byPath.values.filter { Disguise(name: $0.name, isDir: $0.isDir) != nil }.sorted { $0.path < $1.path }
        let files = byPath.values.filter { !$0.isDir }
        if files.allSatisfy({ $0.isFont || Self.besideFonts.contains($0.ext) }) { fontPackage = files.filter(\.isFont) }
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

    /// Every node inside `folder`, at any depth.
    func descendants(of folder: String) -> [Node] {
        var out: [Node] = []
        var queue = [folder]
        while let f = queue.popLast() {
            for n in items(in: f) {
                out.append(n)
                if n.isDir { queue.append(n.path) }
            }
        }
        return out
    }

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

    /// Licenses, samples and web versions, and files without an extension.
    private static let besideFonts: Set<String> = [
        "", "txt", "md", "rtf", "pdf", "html", "htm", "css", "url", "webloc", "json", "yml", "yaml",
        "png", "jpg", "jpeg", "gif", "webp", "svg", "woff", "woff2", "eot",
    ]

    /// A Mac app: a folder as macOS lays one out, not just named so.
    func isApp(_ node: Node) -> Bool {
        node.isDir && node.ext == "app" && byPath[node.path + "/Contents/Info.plist"] != nil
    }

    /// The app this is the package of: at the top or in the only folder
    /// there, with no other folder beside it.
    var packagedApp: Node? {
        var here = items(in: "")
        if here.count == 1, here[0].isDir, !isApp(here[0]) { here = items(in: here[0].path) }
        let folders = here.filter(\.isDir)
        return folders.count == 1 && isApp(folders[0]) ? folders[0] : nil
    }

    /// The archive this one only wraps: nothing else is in it but notes.
    var wrapped: Node? {
        let files = byPath.values.filter { !$0.isDir }
        let archives = files.filter { $0.isArchive && !$0.link && !ArchiveFiles.usedWhole.contains($0.ext) }
        guard archives.count == 1, files.allSatisfy({ $0 == archives[0] || Self.notes.contains($0.ext) }) else { return nil }
        return archives[0]
    }

    private static let notes: Set<String> = ["txt", "md", "rtf", "nfo", "url", "webloc"]

    /// True when most files at the top are images (default to icon view).
    var isMostlyImages: Bool {
        let files = children.values.flatMap { $0 }.filter { !$0.isDir }
        guard files.count >= 4 else { return false }
        return Double(files.filter(\.isImage).count) / Double(files.count) >= 0.6
    }
}
