//! Types shared by every format backend and serialized across the C ABI.
use serde::{Deserialize, Serialize};

/// One file or folder inside an archive.
#[derive(Debug, Clone, Serialize)]
pub struct Entry {
    /// Backend-specific stable identifier; extraction selects by this, never by name.
    pub index: u32,
    /// Decoded path with `/` separators, NFC, no leading `/`, no trailing `/`.
    pub path: String,
    pub is_dir: bool,
    /// Uncompressed size; `None` when the format does not record it (a bare
    /// .bz2 or .gz stream, or a .zst one whose frames do not all record it).
    pub size: Option<u64>,
    pub packed_size: u64,
    /// Modification time, seconds since the Unix epoch, when the archive records one.
    pub mtime: Option<i64>,
    pub encrypted: bool,
    /// A symbolic link; its size is then that of the target's path, or 0.
    pub link: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct EncodingChoice {
    pub id: String,
    pub label: String,
    /// A file name from this archive as it reads under this encoding.
    pub sample: String,
}

/// Filename-encoding state; only present when names are stored as legacy bytes.
#[derive(Debug, Clone, Serialize)]
pub struct EncodingInfo {
    pub current: String,
    /// True when the detector could not settle on one reading.
    pub unsure: bool,
    pub choices: Vec<EncodingChoice>,
}

#[derive(Debug, Clone, Serialize)]
pub struct ArchiveInfo {
    pub format: String,
    pub entries: Vec<Entry>,
    pub encoding: Option<EncodingInfo>,
    /// Some entries are encrypted; extraction will need a password.
    pub needs_password: bool,
    /// Sum of uncompressed sizes of all files; `None` when any is unknown.
    pub total_size: Option<u64>,
    /// `update` can write an edited copy: a ZIP, or a 7z that is not split.
    pub editable: bool,
    /// Files the archive spans: 1, or its parts (a split, a multi-part RAR).
    pub volumes: u32,
    /// A ZIP's encryption, read from its first encrypted file: what a new
    /// password keeps unless the user picks another.
    pub zip_encryption: Option<ZipEncryption>,
    /// A 7z's file list is encrypted: names need the password.
    pub names_encrypted: bool,
    /// The comment stored for the whole archive (ZIP, RAR), if it has one.
    pub comment: Option<String>,
}

/// What reading every file of an archive showed.
#[derive(Debug, Serialize)]
pub struct TestResult {
    /// Files the archive holds.
    pub files: u64,
    /// Paths of the files that do not match their checksum or cannot be read.
    pub damaged: Vec<String>,
    /// Reading stopped at the last of `damaged`: what follows is not known.
    pub stopped: bool,
}

#[derive(Debug, Deserialize)]
pub struct ExtractRequest {
    /// Entries to extract; `None` means all. Exactly these entries are written:
    /// the caller expands a folder into its descendants (folders may be implicit,
    /// with no entry of their own).
    pub indices: Option<Vec<u32>>,
    /// Existing, empty directory on the destination volume. The caller owns it.
    pub dest: String,
    /// Path prefix (folder inside the archive) to strip from extracted paths.
    #[serde(default)]
    pub strip_prefix: String,
    pub password: Option<String>,
    /// File whose quarantine attribute is copied onto every extracted file.
    pub quarantine_from: Option<String>,
    /// Two files whose names differ only in case cannot share a folder on
    /// a case-insensitive volume. False: refuse before writing anything.
    /// True: the later one in the archive gets " 2" (or 3, …) added.
    pub rename_case_collisions: bool,
    /// Free space, in bytes, that writing a file of unknown size may not
    /// bring the destination below. Files of known size were checked against
    /// free space before anything was written. `None`: no floor, and a full
    /// disk ends the extraction with DiskFull.
    #[serde(default)]
    pub space_floor: Option<u64>,
    /// At the floor, ask once through the low-space callback whether to go
    /// on (no ends the extraction as Cancelled). False: stop with DiskFull,
    /// for extractions with no one to ask (previews, opening, drag-out).
    #[serde(default)]
    pub ask_low_space: bool,
    /// Leave out files whose data is damaged and extract the rest, unless
    /// no file could be extracted. False: the first one ends the extraction.
    #[serde(default)]
    pub skip_damaged: bool,
}

/// What could be found in a damaged archive.
#[derive(Debug, Serialize)]
pub struct SalvageResult {
    /// Of an archive holding the files that are whole, maybe none.
    pub info: ArchiveInfo,
    /// Paths of files known of that are damaged or missing.
    pub lost: Vec<String>,
    /// Nothing after the damage could be read, so there may be more.
    pub stopped: bool,
    /// The archive has no checksums for its files, so some of those found
    /// may be damaged.
    pub unsure: bool,
    /// Only pictures and PDFs could be found, and not what they were called.
    pub nameless: bool,
}

#[derive(Debug, Default, Serialize)]
pub struct ExtractResult {
    /// Paths of the files left out, their data being damaged.
    pub damaged: Vec<String>,
    /// The archive has one checksum for everything in it and it does not
    /// match, so some of the files extracted may be damaged.
    pub unsure: bool,
}

#[derive(Debug, Serialize, Deserialize, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum ZipEncryption {
    /// ZipCrypto: opens in Windows Explorer, weak.
    Standard,
    Aes256,
}

#[derive(Debug, Deserialize, Clone, Copy)]
#[serde(rename_all = "snake_case")]
pub enum Level {
    /// Only packed, not compressed.
    Store,
    Fast,
    Normal,
    Small,
}

#[derive(Debug, Deserialize, Clone, Copy, PartialEq, Eq)]
pub enum ArchiveFormat {
    #[serde(rename = "zip")]
    Zip,
    #[serde(rename = "7z")]
    SevenZ,
    #[serde(rename = "tar")]
    Tar,
    #[serde(rename = "tar.gz")]
    TarGz,
    #[serde(rename = "tar.xz")]
    TarXz,
    #[serde(rename = "tar.zst")]
    TarZst,
}

#[derive(Debug, Deserialize)]
pub struct CompressRequest {
    /// Files and folders to add; each becomes a top-level item in the archive.
    pub sources: Vec<String>,
    /// Final archive path. Written via a temporary file in the same folder;
    /// with `volume_size`, the volumes are this path plus ".001", ".002", ….
    pub output: String,
    pub format: ArchiveFormat,
    pub password: Option<String>,
    /// ZIP only, and required with a password.
    pub encryption: Option<ZipEncryption>,
    /// 7z only: encrypt the file list too, so names need the password.
    pub encrypt_names: bool,
    /// Split into volumes of this many bytes.
    pub volume_size: Option<u64>,
    pub level: Level,
    /// Extended attributes (Finder tags, colour labels, custom icons…) are
    /// stored as AppleDouble entries, where Apple's own tools put them:
    /// under `__MACOSX/`, in a tar beside each file. .DS_Store files are kept.
    pub keep_mac_metadata: bool,
    /// Names Windows cannot use are changed; otherwise every name is kept
    /// exactly as it is.
    pub windows_names: bool,
    #[serde(default)]
    pub filter: Filter,
    /// ZIP only: the archive's comment, written as UTF-8 (an archive saved
    /// in another format keeps the one it had).
    pub comment: Option<String>,
}

/// What to leave out (see `filter`).
#[derive(Debug, Default, Clone, PartialEq, Eq, Deserialize)]
pub struct Filter {
    pub git_ignored: bool,
    pub version_control: bool,
    pub sensitive: bool,
    /// Patterns as in a .gitignore, for each folder compressed.
    pub names: Vec<String>,
    /// Items compressed whole whatever the rest says, by their full paths.
    pub keep: Vec<String>,
}

#[derive(Debug, Deserialize)]
pub struct ScanRequest {
    pub sources: Vec<String>,
    pub filter: Filter,
    pub keep_mac_metadata: bool,
}

#[derive(Debug, Default, Serialize)]
pub struct ScanResult {
    /// Files compressed, their size, and the size with those left out.
    pub files: u64,
    pub size: u64,
    pub total_size: u64,
    /// A folder left out is one item.
    pub excluded: Vec<Excluded>,
    /// Sensitive files that are compressed.
    pub sensitive: Vec<Sensitive>,
    /// Whether there is anything of the kind, left out or not.
    pub has_git_ignored: bool,
    pub has_version_control: bool,
    /// Names of folders of generated files found.
    pub generated: Vec<String>,
}

/// One item that compressing would write.
#[derive(Debug, PartialEq, Serialize)]
pub struct Listed {
    /// Where it goes in the archive.
    pub path: String,
    /// None for a folder.
    pub source: Option<String>,
    pub size: u64,
    /// Seconds since the Unix epoch.
    pub mtime: i64,
}

#[derive(Debug, Serialize)]
pub struct Excluded {
    pub path: String,
    pub is_dir: bool,
    pub size: u64,
    pub by: ExcludedBy,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ExcludedBy {
    Git,
    VersionControl,
    Name,
    Sensitive,
}

#[derive(Debug, Serialize)]
pub struct Sensitive {
    pub path: String,
    pub size: u64,
    pub kind: SensitiveKind,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum SensitiveKind {
    Environment,
    SshKey,
    Certificate,
    Passwords,
    Credentials,
    Terraform,
}

#[derive(Debug, Serialize)]
pub struct CompressResult {
    /// Names changed so Windows can use them: (original, written).
    pub renamed: Vec<(String, String)>,
    pub files: u64,
    /// The files written: the archive, or its volumes in order.
    pub outputs: Vec<String>,
}

/// One item of an edited archive.
#[derive(Debug, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum UpdateItem {
    /// An entry of the archive (`Entry::index`), copied as it is stored,
    /// at `path`: its own, or a new one when renamed.
    Keep { index: u32, path: String },
    /// A file or folder from disk, with everything inside it, added as
    /// compressing adds it (Finder files left out, names made usable on
    /// Windows); `path` is where it goes in the archive.
    Add { source: String, path: String },
    /// An empty folder.
    Folder { path: String },
    /// A second copy of a file entry at `path`; the entry itself may be
    /// kept too. A ZIP copies it as stored; a 7z, whose items cannot share
    /// stored data, extracts it and compresses it again.
    Copy { index: u32, path: String },
}

#[derive(Debug, Deserialize)]
pub struct UpdateRequest {
    /// Everything the edited archive holds, in order. Entries not kept are
    /// left out; the hidden Finder entries follow the entries they belong to.
    pub items: Vec<UpdateItem>,
    /// The archive's current password. Needed when it has encrypted
    /// entries: a ZIP's to encrypt added files the same way (or, with
    /// `protection`, to read the encrypted entries kept), a 7z's for every
    /// edit (encrypted solid blocks may be repacked). Refused when nothing
    /// is encrypted.
    pub password: Option<String>,
    /// A new password for the whole archive, or none: every file kept is
    /// decrypted and written again under it, and files added use it.
    #[serde(default)]
    pub protection: Option<Protection>,
}

#[derive(Debug, Deserialize)]
pub struct Protection {
    /// None writes every file unencrypted.
    pub password: Option<String>,
    /// ZIP only, and required with a password.
    pub encryption: Option<ZipEncryption>,
    /// 7z only, with a password: encrypt the file list too.
    pub encrypt_names: bool,
}

#[derive(Debug, Serialize)]
pub struct UpdateResult {
    /// The edited archive, a hidden file beside the original; the caller
    /// moves it into place.
    pub output: String,
    /// Added names changed so Windows can use them: (original, written).
    pub renamed: Vec<(String, String)>,
}
