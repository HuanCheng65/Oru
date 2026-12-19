import AppKit
import UniformTypeIdentifiers

/// Finder's own icons for entries that are not on disk yet.
enum Icons {
    private static var cache: [String: NSImage] = [:]

    static func forEntry(name: String, isDir: Bool) -> NSImage {
        let ext = isDir ? "/" : (name as NSString).pathExtension.lowercased()
        if let cached = cache[ext] { return cached }
        let type: UTType
        if isDir {
            type = .folder
        } else {
            type = UTType(filenameExtension: ext) ?? .data
        }
        let image = NSWorkspace.shared.icon(for: type)
        cache[ext] = image
        return image
    }

    static func forFile(_ url: URL) -> NSImage {
        NSWorkspace.shared.icon(forFile: url.path)
    }

    static let archiveExtensions: Set<String> = ["zip", "7z", "rar", "tar", "gz", "tgz", "bz2", "xz", "zst", "tbz2", "txz"]

    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "gif", "heic", "webp", "tif", "tiff", "bmp", "avif"]
}
