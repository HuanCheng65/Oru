import Foundation
import UniformTypeIdentifiers

/// Which files the app treats as archives: what a double-click opens in the
/// mini window and what Finder's right-click offers 解压 for.
enum ArchiveFiles {
    static let extensions: Set<String> = [
        "zip", "7z", "rar", "tar", "dmg", "iso", "cab", "lzh", "lha", "arj", "cpio", "xar", "deb", "rpm", "ar",
        "gz", "tgz", "bz2", "tbz2", "xz", "txz", "zst", "tzst", "lzma", "tlz", "lz", "lz4", "tlz4", "br", "tbr", "z", "taz",
        // ZIP, 7z, RAR and tar under other names.
        "jar", "war", "apk", "cbz", "cbr", "cb7", "cbt",
    ]

    /// Archives that are used as they are, and so are what was sent rather
    /// than what it was packed in.
    static let usedWhole: Set<String> = ["jar", "war", "apk", "cbz", "cbr", "cb7", "cbt", "iso", "deb", "rpm", "ar"]

    /// Names that ZIP archives go by.
    static let zipExtensions: Set<String> = ["zip", "jar", "war", "apk", "cbz"]

    /// Whether 找回文件 can look into an archive of this name, once it does
    /// not open: a ZIP, a tar, a RAR or a 7z.
    static func canSalvage(_ name: String) -> Bool {
        zipExtensions.contains((name as NSString).pathExtension.lowercased())
            || name.range(of: #"\.(tar(\.(gz|bz2|xz|zst|lzma|lz|lz4|br))?|rar|cbr|7z|cb7|tgz|tbz2|txz|tzst|tlz|tlz4|tbr|cbt)$"#,
                          options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func isArchive(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        if name.range(of: #"\.(part\d+\.rar|[zr]\d\d|\d{3})$"#, options: .regularExpression) != nil { return true }
        if extensions.contains(url.pathExtension.lowercased()) { return true }
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .archive) && !type.conforms(to: .diskImage) && !type.conforms(to: .package)
    }
}
