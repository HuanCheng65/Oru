import Foundation

/// 更新: what compressing the same items again changes in the archive made
/// of them before. Files that are the same stay as stored; new and changed
/// ones are written. What the archive holds beside these items is not
/// touched.
struct ArchiveUpdate {
    let handle: ArchiveHandle
    private var items: [UpdateRequest.Item] = []
    private var adds = false
    /// Files the archive has under these items that are no longer
    /// compressed: deleted, renamed, or left out now.
    private(set) var gone: [String] = []
    private var goneItems: [UpdateRequest.Item] = []
    /// Folders of the archive that hold nothing compressed any more.
    private var goneFolders: [UpdateRequest.Item] = []

    init(_ handle: ArchiveHandle, _ info: ArchiveInfo, with listed: [Listed]) {
        self.handle = handle
        let now = Dictionary(uniqueKeysWithValues: listed.map { ($0.path.lowercased(), $0) })
        let roots = Set(now.keys.filter { !$0.contains("/") })
        var same = Set<String>()
        for e in info.entries {
            let key = e.path.lowercased()
            let keep = UpdateRequest.Item.keep(index: e.index, path: e.path)
            if !roots.contains(Self.root(key)) {
                items.append(keep)
            } else if let l = now[key] {
                // Otherwise it is added below, in place of this one.
                if Self.isSame(e, l) {
                    items.append(keep)
                    same.insert(key)
                }
            } else if Self.isInsideFile(key, now) {
                // Its folder is a file now: there is nowhere to keep it.
                adds = true
            } else if e.isDir {
                goneFolders.append(keep)
            } else {
                gone.append(e.path)
                goneItems.append(keep)
            }
        }
        for l in listed where !same.contains(l.path.lowercased()) {
            adds = true
            items.append(l.source.map { .add(source: $0, path: l.path) } ?? .folder(path: l.path))
        }
    }

    /// What to ask of the engine; nil when the archive would stay as it is.
    func request(removingGone: Bool, password: String?) -> UpdateRequest? {
        let removes = removingGone && !(goneItems.isEmpty && goneFolders.isEmpty)
        guard adds || removes else { return nil }
        return UpdateRequest(items: removingGone ? items : items + goneFolders + goneItems, password: password)
    }

    /// The archive holds one of `sources` at its top: it was made of them.
    static func isOf(_ sources: [URL], _ info: ArchiveInfo) -> Bool {
        let names = Set(sources.map { ArchiveSession.windowsSafe($0.lastPathComponent).lowercased() })
        return info.entries.contains { names.contains(root($0.path.lowercased())) }
    }

    private static func root(_ path: String) -> String { String(path.prefix { $0 != "/" }) }

    private static func isInsideFile(_ path: String, _ now: [String: Listed]) -> Bool {
        var up = (path as NSString).deletingLastPathComponent
        while !up.isEmpty {
            if let l = now[up] { return !l.isDir }
            up = (up as NSString).deletingLastPathComponent
        }
        return false
    }

    private static func isSame(_ e: ArcEntry, _ l: Listed) -> Bool {
        if e.isDir || l.isDir { return e.isDir == l.isDir }
        // ZIP keeps times to two seconds.
        guard e.size == l.size, let mtime = e.mtime else { return false }
        return abs(mtime - l.mtime) <= 2
    }
}
