import CoreText
import Foundation

/// Puts fonts in the user's own fonts folder, where macOS turns them on.
enum FontInstall {
    /// A file with a font's extension that macOS reads no font from.
    struct Unusable: Error {
        let name: String
    }

    static let folder: URL = {
        #if DEBUG
        // The snapshot harness installs into a folder of its own.
        if let path = ProcessInfo.processInfo.environment["PZ_FONTS"] { return URL(fileURLWithPath: path, isDirectory: true) }
        #endif
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Fonts", isDirectory: true)
    }()

    static func isInstalled(_ name: String) -> Bool {
        Placement.exists(folder.appendingPathComponent(name))
    }

    /// Moves `files` in, over any of the same name, and returns how many
    /// were. Every one is read first, so one that is no font stops it all.
    ///
    /// Packages often hold a font twice: as OTF and TTF, or variable and
    /// again as one file per weight. Both installed would clash, so a file
    /// that adds no font to those before it, nearest the top first, is left out.
    static func run(_ files: [URL]) throws -> Int {
        let ordered = files.sorted { a, b in
            let (x, y) = (a.pathComponents.count, b.pathComponents.count)
            return x == y ? a.path.localizedStandardCompare(b.path) == .orderedAscending : x < y
        }
        var seen: Set<String> = []
        var chosen: [URL] = []
        for file in ordered {
            let names = try names(in: file)
            if !names.isSubset(of: seen) { chosen.append(file) }
            seen.formUnion(names)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var placed: Set<String> = []
        for file in chosen {
            let target = target(for: file.lastPathComponent, besides: placed)
            placed.insert(target.lastPathComponent.lowercased())
            if Placement.exists(target) {
                _ = try fm.replaceItemAt(target, withItemAt: file)
            } else {
                try fm.moveItem(at: file, to: target)
            }
        }
        return chosen.count
    }

    /// The PostScript names of the fonts in a file, which tell them apart.
    private static func names(in file: URL) throws -> Set<String> {
        let fonts = CTFontManagerCreateFontDescriptorsFromURL(file as CFURL) as? [CTFontDescriptor] ?? []
        let names = fonts.compactMap { CTFontDescriptorCopyAttribute($0, kCTFontNameAttribute) as? String }
        guard !names.isEmpty else { throw Unusable(name: file.lastPathComponent) }
        return Set(names)
    }

    /// Different fonts of one package may share a file name, in folders of
    /// their own there: the later ones are numbered.
    private static func target(for name: String, besides placed: Set<String>) -> URL {
        let (base, ext) = ((name as NSString).deletingPathExtension, (name as NSString).pathExtension)
        var free = name
        var n = 2
        while placed.contains(free.lowercased()) {
            free = "\(base) \(n).\(ext)"
            n += 1
        }
        return folder.appendingPathComponent(free)
    }
}
