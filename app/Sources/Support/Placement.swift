import AppKit

/// Staging and final placement of extracted files.
///
/// Extraction always writes into a hidden folder next to the destination
/// (same volume, so the final move is a rename). Then:
/// - one top-level item: it is moved out as is;
/// - several: the staging folder becomes a folder named after the archive.
enum Placement {
    struct Pending {
        let staging: URL
        /// What will be moved, and where to.
        let source: URL
        let target: URL
    }

    /// A hidden folder next to `output` that a compression writes into, so a
    /// failed or interrupted run leaves nothing beside the user's files once
    /// the folder is removed. The engine service also removes it, by this
    /// suffix, when the app is gone mid-run.
    static func makeCompressStaging(for output: URL) throws -> URL {
        let url = output.deletingLastPathComponent()
            .appendingPathComponent(".\(output.lastPathComponent).\(UUID().uuidString.prefix(8)).compressing")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    static func makeStaging(in dest: URL, for archive: URL) throws -> URL {
        let url = dest.appendingPathComponent(".\(archive.lastPathComponent).\(UUID().uuidString.prefix(8)).extracting")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    /// Name for a folder holding the contents of `archive`: its name without
    /// archive extensions ("资料.tar.gz" → "资料", "资料.part1.rar" → "资料").
    static func baseName(of archive: URL) -> String {
        var name = archive.lastPathComponent
        let suffixes = ArchiveFiles.extensions.union(["001"]).map { "." + $0 }
        var changed = true
        while changed {
            changed = false
            for s in suffixes where name.lowercased().hasSuffix(s) && name.count > s.count {
                name = String(name.dropLast(s.count))
                changed = true
            }
            if let r = name.range(of: #"\.(part\d+|z\d\d)$"#, options: [.regularExpression, .caseInsensitive]) {
                name.removeSubrange(r)
                changed = true
            }
        }
        return name
    }

    /// Name, with no extension, for an archive made of `sources`: the item's,
    /// or for several that of the folder they are in.
    static func archiveName(for sources: [URL]) -> String {
        guard sources.count == 1 else { return sources[0].deletingLastPathComponent().lastPathComponent }
        let url = sources[0]
        return url.hasDirectoryPath ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
    }

    /// `base`, or Finder's "base 2"… if `base.ext` is taken in `folder`.
    static func freeName(_ base: String, ext: String, in folder: URL) -> String {
        let first = folder.appendingPathComponent(base + "." + ext)
        guard exists(first) else { return base }
        return String(uniqueTarget(first).lastPathComponent.dropLast(ext.count + 1))
    }

    static func plan(staging: URL, archive: URL, dest: URL) throws -> Pending {
        let items = try FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)
        if items.count == 1 {
            return Pending(staging: staging, source: items[0], target: dest.appendingPathComponent(items[0].lastPathComponent))
        }
        return Pending(staging: staging, source: staging, target: dest.appendingPathComponent(baseName(of: archive)))
    }

    /// lstat-based, so a dangling symlink also counts as taken.
    static func exists(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }

    /// "名称 2", "名称 3"… as Finder names copies. `alsoTaken`: other names a
    /// candidate rules out (the first volume of a split archive).
    static func uniqueTarget(_ url: URL, alsoTaken: (URL) -> Bool = { _ in false }) -> URL {
        let dir = url.deletingLastPathComponent()
        var ext = url.pathExtension
        var stem = ext.isEmpty ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
        // "a 2.tar.gz", not "a.tar 2.gz".
        if stem.hasSuffix(".tar") {
            stem = String(stem.dropLast(4))
            ext = "tar." + ext
        }
        var n = 2
        while true {
            let name = ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)"
            let candidate = dir.appendingPathComponent(name)
            if !exists(candidate) && !alsoTaken(candidate) { return candidate }
            n += 1
        }
    }

    enum Resolution { case keepBoth, replace }

    /// Move into place. `resolution` is required when the target exists.
    @discardableResult
    static func commit(_ p: Pending, resolution: Resolution?) throws -> URL {
        var target = p.target
        if exists(target) {
            switch resolution {
            case .keepBoth:
                target = uniqueTarget(target)
            case .replace:
                // The replaced item goes to the Trash, recoverable like in Finder.
                try FileManager.default.trashItem(at: target, resultingItemURL: nil)
            case nil:
                preconditionFailure("commit called on an existing target without a resolution")
            }
        }
        try FileManager.default.moveItem(at: p.source, to: target)
        if p.source != p.staging {
            try FileManager.default.removeItem(at: p.staging)
        }
        return target
    }

    static func discard(_ staging: URL) {
        // Leftovers would be hidden clutter next to the user's files; a failure
        // to delete them is reported, not ignored.
        guard exists(staging) else { return }
        do {
            try FileManager.default.removeItem(at: staging)
        } catch {
            NSLog("Oru: could not remove %@: %@", staging.path, error.localizedDescription)
        }
    }
}
