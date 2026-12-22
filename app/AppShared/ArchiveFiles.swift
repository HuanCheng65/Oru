import Foundation
import UniformTypeIdentifiers

/// Which files the app treats as archives: what a double-click opens in the
/// mini window and what Finder's right-click offers 解压 for.
enum ArchiveFiles {
    static let extensions: Set<String> = ["zip", "7z", "rar", "tar", "gz", "tgz", "bz2", "xz", "zst", "tbz2", "txz", "dmg"]

    static func isArchive(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        if name.range(of: #"\.(part\d+\.rar|z\d\d|\d{3})$"#, options: .regularExpression) != nil { return true }
        if extensions.contains(url.pathExtension.lowercased()) { return true }
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .archive) && !type.conforms(to: .diskImage) && !type.conforms(to: .package)
    }
}
