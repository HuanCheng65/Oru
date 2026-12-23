import Foundation

/// Archives split into parts: "资料.7z.001", "资料.zip" with "资料.z01",
/// "资料.rar" with "资料.r00", and "资料.part1.rar". ZIP and others split
/// into plain pieces go by that last form too.
enum SplitArchive {
    /// "资料.part02.tar.gz", in pieces.
    private struct Numbered {
        let stem: String
        let digits: String
        let ext: String

        init?(_ name: String) {
            guard let m = name.wholeMatch(of: /(.+)\.part(\d{1,5})\.((?:tar\.)?[a-z0-9]+)/.ignoresCase()) else { return nil }
            (stem, digits, ext) = (String(m.1), String(m.2), String(m.3))
        }

        var isRAR: Bool { ext.lowercased() == "rar" }

        func name(_ n: Int, width: Int? = nil) -> String {
            "\(stem).part\(String(format: "%0\(width ?? digits.count)d", n)).\(ext)"
        }
    }

    /// The first part of the archive that `url` is a later part of, there
    /// or not; nil when its name is not that of a later part.
    static func first(of url: URL) -> URL? {
        let folder = url.deletingLastPathComponent()
        let name = url.lastPathComponent
        if let p = Numbered(name) {
            guard let n = Int(p.digits), n > 1 else { return nil }
            // Not always as many digits: "part10" may come after "part1".
            let all = (1...p.digits.count).reversed().map { folder.appendingPathComponent(p.name(1, width: $0)) }
            return all.first(where: Placement.exists) ?? all[0]
        }
        if let m = name.wholeMatch(of: /(.+)\.(\d{3})/), let n = Int(m.2), n > 1 {
            return folder.appendingPathComponent("\(m.1).001")
        }
        if let m = name.wholeMatch(of: /(.+)\.([zr])\d\d/.ignoresCase()) {
            return folder.appendingPathComponent("\(m.1).\(m.2.lowercased() == "z" ? "zip" : "rar")")
        }
        return nil
    }

    /// What to open for `url`: the first part when it is a later one.
    static func whole(_ url: URL) -> URL {
        guard let first = first(of: url), Placement.exists(first) else { return url }
        if let p = Numbered(url.lastPathComponent), !p.isRAR {
            do {
                if try isWhole(url, besides: first) { return url }
            } catch {
                // Opening it meets the same error, and says so.
                return url
            }
        }
        return first
    }

    /// What to open for `urls`, an archive once however many of its parts
    /// are among them.
    static func wholes(_ urls: [URL]) -> [URL] {
        var seen = Set<URL>()
        return urls.map(whole).filter { seen.insert($0.standardizedFileURL).inserted }
    }

    /// The files of an archive read from `count` of them, `first` the one
    /// that opens it.
    static func parts(of first: URL, count: Int) -> [URL] {
        guard count > 1 else { return [first] }
        let folder = first.deletingLastPathComponent()
        let name = first.lastPathComponent
        let stem = (name as NSString).deletingPathExtension
        let names: [String] = if let p = Numbered(name) {
            (1...count).map { p.name($0) }
        } else {
            switch first.pathExtension.lowercased() {
            case "zip": (1..<count).map { "\(stem).z\(String(format: "%02d", $0))" } + [name]
            case "rar": [name] + (0..<count - 1).map { "\(stem).r\(String(format: "%02d", $0))" }
            default: (1...count).map { "\(stem).\(String(format: "%03d", $0))" }
            }
        }
        return names.map { folder.appendingPathComponent($0) }
    }

    /// Large downloads also come as several archives numbered like parts,
    /// each to be opened by itself: those all begin alike, where a piece
    /// begins with whatever the cut fell on.
    private static func isWhole(_ later: URL, besides first: URL) throws -> Bool {
        let (a, b) = (try head(first), try head(later))
        return a.prefix(4) == b.prefix(4) || b.count >= 262 && b[257..<262] == Data("ustar".utf8)
    }

    private static func head(_ url: URL) throws -> Data {
        let f = try FileHandle(forReadingFrom: url)
        defer { f.closeFile() }
        return try f.read(upToCount: 512) ?? Data()
    }

    /// An archive cut into pieces named "资料.part1.zip", under the names
    /// the engine knows: links to them, "资料.zip.001" and on. Nil when
    /// `url` is not the first of such pieces.
    static func linked(_ url: URL) throws -> URL? {
        guard let p = Numbered(url.lastPathComponent), !p.isRAR, Int(p.digits) == 1 else { return nil }
        let folder = url.deletingLastPathComponent()
        let second = folder.appendingPathComponent(p.name(2))
        guard Placement.exists(second), try !isWhole(second, besides: url) else { return nil }
        let links = TempFiles.newFolder()
        var (n, part) = (1, url)
        while Placement.exists(part) {
            let link = links.appendingPathComponent("\(p.stem).\(p.ext).\(String(format: "%03d", n))")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: part)
            n += 1
            part = folder.appendingPathComponent(p.name(n))
        }
        return links.appendingPathComponent("\(p.stem).\(p.ext).001")
    }

    /// The name that the piece the engine misses as "资料.zip.003" has
    /// beside `url`.
    static func pieceName(_ missing: String, of url: URL) -> String {
        guard let p = Numbered(url.lastPathComponent), let n = Int((missing as NSString).pathExtension) else { return missing }
        return p.name(n)
    }
}
