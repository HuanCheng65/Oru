import Foundation

struct CompressRequest: Encodable {
    enum Format: String, Codable {
        case zip, tar
        case sevenZ = "7z", tarGz = "tar.gz", tarXz = "tar.xz", tarZst = "tar.zst"
    }
    enum Encryption: String, Codable { case standard, aes256 = "aes256" }
    /// `store` only packs.
    enum Level: String, Codable { case store, fast, normal, small }
    /// What to leave out.
    struct Filter: Encodable, Equatable {
        var gitIgnored = false
        var versionControl = false
        var sensitive = false
        /// Patterns as in a .gitignore, for each folder compressed.
        var names: [String] = []
        /// Items compressed whole whatever the rest says, by their full paths.
        var keep: [String] = []
    }
    var sources: [String]
    var output: String
    var format: Format
    var password: String?
    /// ZIP only, and required with a password.
    var encryption: Encryption?
    /// 7z only.
    var encryptNames: Bool
    /// Split into volumes of this many bytes.
    var volumeSize: UInt64?
    var level: Level
    /// Keeps extended attributes (Finder tags, labels, icons) and .DS_Store.
    var keepMacMetadata: Bool
    /// Changes names Windows cannot use; otherwise all are kept exactly.
    var windowsNames: Bool
    var filter = Filter()
    /// ZIP only: the archive's comment (存储为… keeps the one it had).
    var comment: String?
}
