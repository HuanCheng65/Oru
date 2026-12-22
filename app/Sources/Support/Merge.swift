import Foundation

/// 合并: what an extraction made, put into a folder that is there already.
/// Only what is missing is added; what is there stays, except where the
/// user chose otherwise for the files that differ.
struct Merge: Equatable {
    /// A file (or a package, taken as one) that is there with other contents.
    struct Clash: Equatable {
        /// From the folder merged into.
        let path: String
        let new: URL
        let old: URL
        /// The one extracted is the later one; nil if the dates do not tell.
        let isNewer: Bool?
    }

    enum Choice { case skip, replace, keepBoth }

    private struct Addition: Equatable { let from: URL; let to: URL }

    private var additions: [Addition] = []
    private(set) var clashes: [Clash] = []

    /// Two folders can be merged: not links to one, nor packages, which
    /// are only whole as they are.
    static func applies(to p: Placement.Pending) -> Bool {
        // What was extracted may be the hidden staging folder itself.
        isFolder(p.source) && isFolder(p.target)
    }

    /// Compares the contents of files of one size, so it may take a while.
    init(_ p: Placement.Pending, isCancelled: () -> Bool) throws {
        try compare(p.source, p.target, path: "", isCancelled: isCancelled)
    }

    private mutating func compare(_ from: URL, _ to: URL, path: String, isCancelled: () -> Bool) throws {
        let fm = FileManager.default
        for name in try fm.contentsOfDirectory(atPath: from.path).sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            if isCancelled() { throw CancellationError() }
            let (new, old) = (from.appendingPathComponent(name), to.appendingPathComponent(name))
            if !Placement.exists(old) {
                additions.append(Addition(from: new, to: old))
            } else if Self.isFolder(new), Self.isFolder(old) {
                try compare(new, old, path: path + name + "/", isCancelled: isCancelled)
            } else if !fm.contentsEqual(atPath: new.path, andPath: old.path) {
                clashes.append(Clash(path: path + name, new: new, old: old, isNewer: try Self.isNewer(new, than: old)))
            }
        }
    }

    private static func isFolder(_ url: URL) -> Bool {
        // Made anew, as a URL keeps what it was once asked.
        let v = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey])
        return v?.isDirectory == true && v?.isSymbolicLink != true && v?.isPackage != true
    }

    private static func isNewer(_ new: URL, than old: URL) throws -> Bool? {
        let date = { (u: URL) in try FileManager.default.attributesOfItem(atPath: u.path)[.modificationDate] as? Date }
        // ZIP keeps times to two seconds.
        guard let n = try date(new), let o = try date(old), abs(n.timeIntervalSince(o)) > 2 else { return nil }
        return n > o
    }

    /// Puts everything in place. Files replaced go to the Trash.
    func commit(_ choice: Choice) throws {
        let fm = FileManager.default
        for c in clashes {
            switch choice {
            case .skip:
                break
            case .replace:
                try fm.trashItem(at: c.old, resultingItemURL: nil)
                try fm.moveItem(at: c.new, to: c.old)
            case .keepBoth:
                try fm.moveItem(at: c.new, to: Placement.uniqueTarget(c.old))
            }
        }
        for a in additions { try fm.moveItem(at: a.from, to: a.to) }
    }
}
