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

    /// Fonts of one format in one folder of a package.
    struct Version: Equatable {
        /// The folder's name, or the format's where that says nothing.
        var title: String
        let files: [URL]
        /// Every file is in the fonts folder already, by name.
        let isInstalled: Bool
        fileprivate let names: Set<String>
        fileprivate let families: Set<String>
        fileprivate let folder: [String]
        fileprivate let format: String
        fileprivate let isVariable: Bool

        /// Both hold a font alike, so only one of them is to be installed.
        func repeats(_ other: Version) -> Bool {
            if !names.isDisjoint(with: other.names) { return true }
            // A variable font may go by a name of its own, “MiSans VF”
            // beside “MiSans”.
            guard isVariable != other.isVariable else { return false }
            return !Set(families.map(Self.plain)).isDisjoint(with: other.families.map(Self.plain))
        }

        private static func plain(_ family: String) -> String {
            for mark in [" VF", " Variable", " Var"] where family.hasSuffix(mark) { return String(family.dropLast(mark.count)) }
            return family
        }
    }

    /// The versions among `files`, nearest the top first; empty when none
    /// repeats another, and there is nothing to choose.
    static func versions(of files: [URL]) throws -> [Version] {
        let groups = Dictionary(grouping: files) { [$0.deletingLastPathComponent().path, $0.pathExtension.lowercased()] }
        let folders = Set(groups.keys.map { $0[0] }).map { ($0 as NSString).pathComponents }
        // What all the folders have in common says nothing about any.
        var shared = folders[0]
        for f in folders { shared = Array(zip(shared, f).prefix { $0 == $1 }.map(\.0)) }
        var out = try groups.map { key, files in
            var names: Set<String> = [], families: Set<String> = [], variable = false
            for file in files {
                for font in try fonts(in: file) {
                    if let name = CTFontDescriptorCopyAttribute(font, kCTFontNameAttribute) as? String { names.insert(name) }
                    if let family = CTFontDescriptorCopyAttribute(font, kCTFontFamilyNameAttribute) as? String { families.insert(family) }
                    if CTFontCopyVariationAxes(CTFontCreateWithFontDescriptor(font, 0, nil)) != nil { variable = true }
                }
            }
            return Version(title: "", files: files, isInstalled: files.allSatisfy { isInstalled($0.lastPathComponent) },
                           names: names, families: families, folder: Array((key[0] as NSString).pathComponents.dropFirst(shared.count)),
                           format: key[1].uppercased(), isVariable: variable)
        }
        guard out.indices.contains(where: { i in out[..<i].contains { $0.repeats(out[i]) } }) else { return [] }
        for i in out.indices { out[i].title = title(of: out[i], among: out) }
        return out.sorted { a, b in
            if a.folder.count != b.folder.count { return a.folder.count < b.folder.count }
            // Not every app can use the weights of a variable font.
            if a.isVariable != b.isVariable { return b.isVariable }
            return a.title.localizedStandardCompare(b.title) == .orderedAscending
        }
    }

    private static func title(of version: Version, among all: [Version]) -> String {
        let formats = all.filter { $0.folder == version.folder }.count
        guard let name = version.folder.last else {
            return formats == 1 && version.isVariable ? String(localized: "Variable Font") : version.format
        }
        let folder = Set(all.filter { $0.folder.last == name }.map(\.folder)).count == 1 ? name : version.folder.joined(separator: "/")
        return formats == 1 ? folder : "\(folder) \(version.format)"
    }

    /// What is chosen at first: one of those that repeat each other, the
    /// one installed before if any.
    static func suggested(_ versions: [Version]) -> Set<Int> {
        var chosen: Set<Int> = []
        for i in versions.indices.sorted(by: { versions[$0].isInstalled && !versions[$1].isInstalled || versions[$0].isInstalled == versions[$1].isInstalled && $0 < $1 })
        where !chosen.contains(where: { versions[$0].repeats(versions[i]) }) {
            chosen.insert(i)
        }
        return chosen
    }

    /// Moves `files` in, over any of the same name, and returns how many
    /// were. Every one is read first, so one that is no font stops it all.
    ///
    /// The same font twice would clash, so a file that adds no font to
    /// those before it, nearest the top first, is left out.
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
        let names = try fonts(in: file).compactMap { CTFontDescriptorCopyAttribute($0, kCTFontNameAttribute) as? String }
        guard !names.isEmpty else { throw Unusable(name: file.lastPathComponent) }
        return Set(names)
    }

    private static func fonts(in file: URL) throws -> [CTFontDescriptor] {
        let fonts = CTFontManagerCreateFontDescriptorsFromURL(file as CFURL) as? [CTFontDescriptor] ?? []
        guard !fonts.isEmpty else { throw Unusable(name: file.lastPathComponent) }
        return fonts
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
