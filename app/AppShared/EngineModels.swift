import Foundation

// What the engine (arccore) answers, shared by the app, which reaches it
// through the engine service, and the Quick Look extension, which calls it
// in its own process.

struct ArcEntry: Decodable, Hashable {
    let index: UInt32
    let path: String
    let isDir: Bool
    /// nil when the format does not record it (a bare .bz2 or .zst stream).
    let size: UInt64?
    let packedSize: UInt64
    let mtime: Int64?
    let encrypted: Bool
    /// A symbolic link.
    let link: Bool
}

struct EncodingChoice: Decodable, Hashable, Identifiable {
    let id: String
    let label: String
    let sample: String
}

struct EncodingInfo: Decodable, Hashable {
    let current: String
    let unsure: Bool
    let choices: [EncodingChoice]
}

struct ArchiveInfo: Decodable {
    let format: String
    let entries: [ArcEntry]
    let encoding: EncodingInfo?
    let needsPassword: Bool
    /// nil when any entry's size is unknown.
    let totalSize: UInt64?
    /// The engine can write an edited copy (a ZIP, or a 7z not split into parts).
    let editable: Bool
    /// Files the archive spans: 1, or its parts (a split, a multi-part RAR).
    let volumes: UInt32
    /// A ZIP's encryption, from its first encrypted file.
    let zipEncryption: ZipEncryption?
    /// A 7z's file list is encrypted.
    let namesEncrypted: Bool
    /// The comment stored for the whole archive (ZIP, RAR), if any.
    let comment: String?

    enum ZipEncryption: String, Decodable { case standard, aes256 }
}

/// What reading every file of an archive showed.
struct TestResult: Decodable, Equatable {
    let files: UInt64
    /// Paths of the damaged files.
    let damaged: [String]
    /// Reading stopped at the last of `damaged`: what follows is not known.
    let stopped: Bool

    var isGood: Bool { damaged.isEmpty && !stopped }
}

/// What could be found in a damaged archive.
struct SalvageResult: Decodable {
    /// Of an archive holding the files that are whole, maybe none.
    let info: ArchiveInfo
    /// Paths of files known of that are damaged or missing.
    let lost: [String]
    /// Nothing after the damage could be read, so there may be more.
    let stopped: Bool
    /// The archive has no checksums for its files, so some of those found
    /// may be damaged.
    let unsure: Bool
    /// Only pictures and PDFs could be found, and not what they were called.
    let nameless: Bool
}

/// One item that compressing would write.
struct Listed: Decodable {
    /// Where it goes in the archive.
    let path: String
    /// nil for a folder.
    let source: String?
    let size: UInt64
    let mtime: Int64

    var isDir: Bool { source == nil }
}

struct ExtractResult: Decodable, Equatable {
    /// Paths of the damaged files left out.
    let damaged: [String]
    /// The archive has one checksum for everything in it and it does not
    /// match, so some of the files extracted may be damaged.
    let unsure: Bool

    var isGood: Bool { damaged.isEmpty && !unsure }
}

struct UpdateResult: Decodable {
    /// The edited archive: a hidden file beside the original.
    let output: String
    /// Added names changed so Windows can use them: [original, written].
    let renamed: [[String]]
}

/// What compressing would leave out, and what there is to leave out.
struct ScanResult: Decodable, Equatable {
    /// Files compressed, their size, and the size with those left out.
    let files: UInt64
    let size: UInt64
    let totalSize: UInt64
    let excluded: [ExcludedItem]
    /// Sensitive files that are compressed.
    let sensitive: [SensitiveFile]
    let hasGitIgnored: Bool
    let hasVersionControl: Bool
    /// Names of folders of downloaded or generated files found.
    let generated: [String]
}

/// An item left out; a folder with all it holds.
struct ExcludedItem: Decodable, Equatable, Identifiable {
    enum Rule: String, Decodable {
        case git, name, sensitive
        case versionControl = "version_control"
    }

    let path: String
    let isDir: Bool
    let size: UInt64
    let by: Rule
    var id: String { path }
}

struct SensitiveFile: Decodable, Equatable, Identifiable {
    enum Kind: String, Decodable {
        case environment, certificate, passwords, credentials, terraform
        case sshKey = "ssh_key"
    }

    let path: String
    let size: UInt64
    let kind: Kind
    var id: String { path }
}

struct CompressResult: Decodable {
    let files: UInt64
    /// The files written: the archive, or its volumes in order.
    let outputs: [String]
}

struct EngineError: Error, Decodable {
    enum Kind: String, Decodable {
        case needPassword = "need_password"
        case wrongPassword = "wrong_password"
        case truncated
        case missingVolume = "missing_volume"
        case unsupported
        case unsafePath = "unsafe_path"
        case nameCollision = "name_collision"
        case diskFull = "disk_full"
        case cancelled
        case other
        /// The engine service ended mid-call (a decoder crashed); never sent by the engine.
        case serviceLost = "service_lost"
        /// The archive was opened by an engine service that has since ended
        /// (while working on another archive); never sent by the engine.
        case handleLost = "handle_lost"
    }

    let kind: Kind
    let detail: String?

    init(_ kind: Kind, _ detail: String? = nil) {
        self.kind = kind
        self.detail = detail
    }
}

struct Envelope<T: Decodable>: Decodable {
    let ok: T?
    let err: EngineError?
}

/// Decodes `null` (the `ok` value of calls that return nothing).
struct Nothing: Decodable {}

private let envelopeDecoder: JSONDecoder = {
    let d = JSONDecoder()
    d.keyDecodingStrategy = .convertFromSnakeCase
    return d
}()

/// The engine answers every call with {"ok": …} or {"err": …}.
func decode<T: Decodable>(_ envelope: Data, as: T.Type) throws -> T? {
    let env = try envelopeDecoder.decode(Envelope<T>.self, from: envelope)
    if let err = env.err { throw err }
    return env.ok
}
