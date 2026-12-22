import Foundation

/// A name made to pass for another kind of file: a program with the
/// extension of a document before its own (“photo.jpg.app”), or one written
/// partly backwards (“photo\u{202E}gpj.exe” is displayed as “photoexe.jpg”).
struct Disguise {
    /// What it is, and what it passes for.
    let ext: String
    let seems: String
    /// The name as written, with nothing that changes its direction.
    let name: String

    /// Text after it is displayed from right to left.
    private static let backwards: Character = "\u{202E}"
    private static let direction = CharacterSet(charactersIn: "\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}")

    /// What a double-click runs or installs, or takes elsewhere, on this
    /// Mac or in Windows.
    private static let runs: Set<String> = [
        "command", "tool", "terminal", "scpt", "applescript", "workflow", "action", "shortcut", "pkg", "mpkg", "mobileconfig",
        "fileloc", "inetloc",
        "exe", "scr", "com", "pif", "bat", "cmd", "msi", "vbs", "vbe", "jse", "wsf", "hta", "lnk",
    ]
    private static let documents: Set<String> = [
        "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "txt", "rtf", "csv", "epub",
        "jpg", "jpeg", "png", "gif", "heic", "webp", "bmp", "tif", "tiff", "mp3", "m4a", "wav", "flac", "mp4", "mov", "avi", "mkv",
    ]

    /// nil for a name that hides nothing.
    init?(name: String, isDir: Bool) {
        self.name = String(String.UnicodeScalarView(name.unicodeScalars.filter { !Self.direction.contains($0) }))
        ext = (self.name as NSString).pathExtension.lowercased()
        if let i = name.firstIndex(of: Self.backwards) {
            let shown = name[..<i] + String(name[name.index(after: i)...].reversed())
            seems = (String(shown) as NSString).pathExtension.lowercased()
            guard !ext.isEmpty, !seems.isEmpty, seems != ext else { return nil }
        } else {
            guard isDir ? ext == "app" : Self.runs.contains(ext) else { return nil }
            // Spaces may push the last extension out of sight.
            let before = (self.name as NSString).deletingPathExtension.trimmingCharacters(in: .whitespaces)
            seems = (before as NSString).pathExtension.lowercased()
            guard Self.documents.contains(seems) else { return nil }
        }
    }
}
