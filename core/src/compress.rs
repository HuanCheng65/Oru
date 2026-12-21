//! Creating ZIP files that open everywhere.
//!
//! Always applied: Finder/AppleDouble files are left out, names are NFC and
//! use look-alike full-width characters where Windows forbids the ASCII ones,
//! and data that is already compressed is stored rather than deflated.
use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{self, Read, Write};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use rayon::prelude::*;
use unicode_normalization::UnicodeNormalization;
use zip::write::{FileOptions, SimpleFileOptions};
use zip::{AesMode, CompressionMethod, ZipWriter};

use crate::error::{ArcError, Result};
use crate::macmeta;
use crate::model::{ArchiveFormat, CompressRequest, CompressResult, Level, ZipEncryption};
use crate::sevenzip::{self, Create7z, NewItem};
use crate::sink::Progress;

/// Files larger than this are streamed one at a time; smaller ones are
/// compressed in parallel in memory.
const SMALL: u64 = 8 << 20;
/// Bytes of small files compressed per parallel batch.
const BATCH_BYTES: u64 = 128 << 20;

const STORED_EXT: &[&str] = &[
    "jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "avif", "jxl", "mp4", "m4v", "mov",
    "mkv", "webm", "avi", "mp3", "m4a", "aac", "ogg", "opus", "flac", "zip", "7z", "rar", "gz",
    "tgz", "bz2", "xz", "zst", "lz4", "dmg", "pkg", "ipa", "apk", "jar", "docx", "xlsx", "pptx",
    "pages", "numbers", "key", "epub", "woff", "woff2",
];

/// Left out of every archive: AppleDouble files (their metadata is read
/// from the files themselves) and volume bookkeeping. .DS_Store goes too,
/// unless the archive is a Mac backup.
fn is_junk(name: &str, keep_mac: bool) -> bool {
    (name == ".DS_Store" && !keep_mac) || name.starts_with("._") || name == "__MACOSX"
        || name == ".Spotlight-V100" || name == ".Trashes" || name == ".fseventsd"
}

/// Replace characters Windows cannot use in a file name with full-width
/// look-alikes; trailing dots and spaces (stripped by Windows) likewise.
pub fn windows_safe(component: &str) -> String {
    let mut s: String = component
        .nfc()
        .map(|c| match c {
            ':' => '：',
            '*' => '＊',
            '?' => '？',
            '"' => '＂',
            '<' => '＜',
            '>' => '＞',
            '|' => '｜',
            '\\' => '＼',
            c if (c as u32) < 0x20 => '_',
            c => c,
        })
        .collect();
    if s.ends_with('.') {
        s.pop();
        s.push('．');
    } else if s.ends_with(' ') {
        s.pop();
        s.push('\u{a0}');
    }
    s
}

pub(crate) enum Item {
    Dir { name: String, mode: u32, mtime: SystemTime },
    File { name: String, path: PathBuf, size: u64, mode: u32, mtime: SystemTime },
    Symlink { name: String, target: String, mode: u32, mtime: SystemTime },
}

fn dos_time(t: SystemTime) -> zip::DateTime {
    // Files dated before 1970 are clamped to the epoch; the DOS range below
    // clamps them again to 1980 anyway.
    let secs = t.duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs() as i64);
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    let tt = secs as libc::time_t;
    // SAFETY: valid pointers to locals.
    unsafe { libc::localtime_r(&tt, &mut tm) };
    // DOS time covers 1980..=2107; dates outside are clamped to the range.
    let year = (tm.tm_year + 1900).clamp(1980, 2107) as u16;
    zip::DateTime::from_date_and_time(
        year,
        (tm.tm_mon + 1) as u8,
        tm.tm_mday as u8,
        tm.tm_hour as u8,
        tm.tm_min as u8,
        tm.tm_sec.min(59) as u8,
    )
    .expect("clamped fields form a valid DOS date")
}

/// An I/O error on a source, naming the file (the OS error alone does not).
fn at(path: &Path) -> impl Fn(io::Error) -> ArcError + '_ {
    move |e| {
        let e = ArcError::from(e);
        match e {
            ArcError::Other(m) => ArcError::Other(format!("{}: {m}", path.display())),
            other => other,
        }
    }
}

pub(crate) struct Walk {
    pub(crate) items: Vec<Item>,
    pub(crate) renamed: Vec<(String, String)>,
    /// Lower-cased names already used: Windows and APFS ignore case.
    used: HashMap<String, String>,
    /// A Mac backup (CompressRequest::keep_mac_metadata).
    keep_mac: bool,
    /// For a Mac backup: each item's extended attributes, by archive name.
    meta: Vec<(String, macmeta::Attrs)>,
}

impl Walk {
    /// For anything but a Mac backup.
    pub(crate) fn plain() -> Walk {
        Walk { items: Vec::new(), renamed: Vec::new(), used: HashMap::new(), keep_mac: false, meta: Vec::new() }
    }

    fn add(&mut self, fs_path: &Path, arc_parent: &str) -> Result<()> {
        let file_name = fs_path.file_name().ok_or_else(|| ArcError::Other(format!("{}: no name", fs_path.display())))?;
        self.add_as(fs_path, arc_parent, &file_name.to_string_lossy())
    }

    /// `fs_path` and what it holds, under `name` in `arc_parent`.
    pub(crate) fn add_as(&mut self, fs_path: &Path, arc_parent: &str, name: &str) -> Result<()> {
        let orig = name.to_owned();
        if is_junk(&orig, self.keep_mac) {
            return Ok(());
        }
        // A backup restores names exactly; anything else must open on Windows.
        let fixed = if self.keep_mac { orig.clone() } else { windows_safe(&orig) };
        let name = if arc_parent.is_empty() { fixed.clone() } else { format!("{arc_parent}/{fixed}") };
        if fixed != orig.nfc().collect::<String>() {
            self.renamed.push((orig.clone(), fixed.clone()));
        }
        if let Some(prev) = self.used.insert(name.to_lowercase(), orig.clone()) {
            return Err(ArcError::NameCollision(format!("{prev} / {orig}")));
        }
        let md = fs::symlink_metadata(fs_path).map_err(at(fs_path))?;
        if self.keep_mac {
            let attrs = macmeta::read(fs_path).map_err(|e| match e {
                ArcError::Other(m) => ArcError::Other(format!("{}: {m}", fs_path.display())),
                other => other,
            })?;
            if !attrs.is_empty() {
                self.meta.push((name.clone(), attrs));
            }
        }
        let mtime = md.modified().map_err(at(fs_path))?;
        let mode = md.permissions().mode() & 0o777;
        if md.file_type().is_symlink() {
            let target = fs::read_link(fs_path).map_err(at(fs_path))?.to_string_lossy().into_owned();
            self.items.push(Item::Symlink { name, target, mode, mtime });
        } else if md.is_dir() {
            self.items.push(Item::Dir { name: name.clone(), mode, mtime });
            let mut children: Vec<PathBuf> = fs::read_dir(fs_path)
                .map_err(at(fs_path))?
                .map(|e| e.map(|e| e.path()))
                .collect::<io::Result<_>>()
                .map_err(at(fs_path))?;
            children.sort();
            for c in children {
                self.add(&c, &name)?;
            }
        } else if md.is_file() {
            self.items.push(Item::File {
                name,
                path: fs_path.to_owned(),
                size: md.len(),
                mode,
                mtime,
            });
        }
        // Sockets, FIFOs and devices have no place in an archive; skipped.
        Ok(())
    }
}

/// Decide whether deflate is worth it: known compressed types are stored,
/// otherwise a 64 KiB sample must shrink by at least 3 %.
fn worth_deflating(path: &Path, head: &[u8]) -> bool {
    let ext = path.extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default();
    if STORED_EXT.contains(&ext.as_str()) {
        return false;
    }
    if head.len() < 512 {
        return true;
    }
    let mut enc = flate2::write::DeflateEncoder::new(Vec::new(), flate2::Compression::fast());
    enc.write_all(head).expect("in-memory write");
    let out = enc.finish().expect("in-memory write");
    (out.len() as f64) < head.len() as f64 * 0.97
}

/// ZIP's deflate level and 7-Zip's level for 标准.
pub(crate) const NORMAL_ZIP_LEVEL: i64 = 6;
pub(crate) const NORMAL_7Z_LEVEL: i32 = 5;

fn level(req: &CompressRequest) -> i64 {
    match req.level {
        Level::Fast => 1,
        Level::Normal => NORMAL_ZIP_LEVEL,
        Level::Small => 9,
    }
}

/// Options borrow the password, hence the lifetime.
fn options<'a>(req: &'a CompressRequest) -> Result<FileOptions<'a, 'static, ()>> {
    let base = SimpleFileOptions::default()
        .compression_method(CompressionMethod::Deflated)
        .compression_level(Some(level(req)));
    encrypted(base, req.password.as_deref(), req.encryption)
}

/// `base` encrypted with `password` by `encryption`; unchanged without a password.
pub(crate) fn encrypted<'a>(
    base: FileOptions<'a, 'static, ()>,
    password: Option<&'a str>,
    encryption: Option<ZipEncryption>,
) -> Result<FileOptions<'a, 'static, ()>> {
    Ok(match (password, encryption) {
        (None, None) => base,
        (None, Some(_)) => return Err(ArcError::Other("encryption method given without a password".into())),
        (Some(pw), Some(ZipEncryption::Aes256)) => base.with_aes_encryption(AesMode::Aes256, pw),
        (Some(pw), Some(ZipEncryption::Standard)) => {
            use zip::unstable::write::FileOptionsExt;
            base.with_deprecated_encryption(pw.as_bytes()).map_err(ArcError::from)?
        }
        (Some(_), None) => return Err(ArcError::Other("password given without encryption method".into())),
    })
}

/// Options that only make sense for the other format are refused, not
/// ignored: a request carrying them was built for something else.
fn validate(req: &CompressRequest) -> Result<()> {
    let bad = |why: &str| Err(ArcError::Other(format!("invalid compress request: {why}")));
    match req.format {
        ArchiveFormat::Zip => {
            if req.encrypt_names {
                return bad("ZIP cannot encrypt file names");
            }
            if req.volume_size.is_some() {
                return bad("ZIP volumes are not supported");
            }
            if req.keep_mac_metadata {
                return bad("Mac backups are 7z");
            }
        }
        ArchiveFormat::SevenZ => {
            if req.comment.is_some() {
                return bad("7z archives have no comment");
            }
            if req.encryption.is_some() {
                return bad("7z has one encryption method; `encryption` is for ZIP");
            }
            if req.encrypt_names && req.password.is_none() {
                return bad("encrypting names needs a password");
            }
            if req.volume_size == Some(0) {
                return bad("volume size must be more than 0 bytes");
            }
        }
    }
    Ok(())
}

pub fn compress(req: &CompressRequest, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<CompressResult> {
    validate(req)?;
    let mut walk = Walk {
        items: Vec::new(),
        renamed: Vec::new(),
        used: HashMap::new(),
        keep_mac: req.keep_mac_metadata,
        meta: Vec::new(),
    };
    for s in &req.sources {
        walk.add(Path::new(s), "")?;
    }
    let files = walk.items.iter().filter(|i| matches!(i, Item::File { .. })).count() as u64;
    let out = Path::new(&req.output);
    if req.format == ArchiveFormat::SevenZ {
        let outputs = compress_7z(req, &walk.items, &walk.meta, out, cb)?;
        return Ok(CompressResult {
            renamed: walk.renamed,
            files,
            outputs: outputs.iter().map(|p| p.to_string_lossy().into_owned()).collect(),
        });
    }
    let total: u64 = walk.items.iter().map(|i| if let Item::File { size, .. } = i { *size } else { 0 }).sum();
    let progress = Progress::new(total.max(1), cb);
    let opts = options(req)?;
    let tmp = tempfile_in(out)?;
    // The crate's parallel path cannot encrypt; encrypted archives are written
    // one file at a time.
    let parallel = req.password.is_none();
    let result = write_all(&walk.items, opts, level(req), parallel, req.comment.as_deref(), &tmp, &progress);
    if let Err(e) = result {
        fs::remove_file(&tmp)?;
        return Err(e);
    }
    fs::rename(&tmp, out)?;
    progress.finish()?;
    Ok(CompressResult { renamed: walk.renamed, files, outputs: vec![req.output.clone()] })
}

fn compress_7z(
    req: &CompressRequest,
    items: &[Item],
    meta: &[(String, macmeta::Attrs)],
    out: &Path,
    cb: &(dyn Fn(u64, u64) -> bool + Sync),
) -> Result<Vec<PathBuf>> {
    const S_IFREG: u32 = 0o100000;
    let mut new_items: Vec<NewItem> = items.iter().map(sevenzip::walk_item).collect();
    let level = match req.level {
        Level::Fast => 1,
        Level::Normal => NORMAL_7Z_LEVEL,
        Level::Small => 9,
    };
    // 7-Zip reads every item's data from a file: the AppleDouble entries are
    // written to a hidden folder beside the output first, removed after.
    let blobs = if meta.is_empty() { None } else { Some(tempfile_in(out)?) };
    if let Some(dir) = &blobs {
        fs::create_dir(dir)?;
        let when = SystemTime::now();
        for (n, (name, attrs)) in meta.iter().enumerate() {
            let Some(bytes) = macmeta::encode(attrs)? else { continue };
            let file = dir.join(n.to_string());
            fs::write(&file, &bytes)?;
            new_items.push(NewItem {
                path: macmeta::companion_path(name),
                source: Some(file),
                link_target: None,
                size: bytes.len() as u64,
                mtime: when,
                mode: S_IFREG | 0o644,
                is_dir: false,
            });
        }
    }
    let result = sevenzip::create_7z(
        &new_items,
        out,
        &Create7z {
            password: req.password.as_deref(),
            level,
            encrypt_names: req.encrypt_names,
            volume_size: req.volume_size,
        },
        cb,
    );
    // The archive's own error comes first; a failed cleanup is reported
    // only when the archive was written.
    let cleanup = blobs.as_ref().map(fs::remove_dir_all).transpose();
    let outputs = result?;
    cleanup?;
    Ok(outputs)
}

/// A free hidden name next to `out` for writing before the final rename.
pub fn tempfile_in(out: &Path) -> Result<PathBuf> {
    let dir = out.parent().ok_or_else(|| ArcError::Other("output has no folder".into()))?;
    let base = out.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    for i in 0..1000 {
        let p = dir.join(format!(".{base}.{}.{i}.partial", std::process::id()));
        if !p.exists() {
            return Ok(p);
        }
    }
    Err(ArcError::Other("cannot pick a temporary file name".into()))
}

fn write_all<'a>(
    items: &[Item],
    opts: FileOptions<'a, 'static, ()>,
    level: i64,
    parallel: bool,
    comment: Option<&str>,
    tmp: &Path,
    progress: &Progress,
) -> Result<()> {
    let f = File::create(tmp)?;
    let mut zw = ZipWriter::new(io::BufWriter::with_capacity(1 << 20, f));
    if let Some(c) = comment {
        zw.set_comment(c)?;
    }
    write_items(&mut zw, items, opts, level, parallel, progress)?;
    let mut inner = zw.finish()?;
    inner.flush()?;
    inner.get_ref().sync_all()?;
    Ok(())
}

/// Adds `items` to `zw`, reading files as they go.
pub(crate) type Zw = ZipWriter<io::BufWriter<File>>;

pub(crate) fn write_items<'a>(
    zw: &mut Zw,
    items: &[Item],
    opts: FileOptions<'a, 'static, ()>,
    level: i64,
    parallel: bool,
    progress: &Progress,
) -> Result<()> {
    let mut batch: Vec<(&str, FileOptions<'a, 'static, ()>, Vec<u8>)> = Vec::new();
    let mut batch_bytes = 0u64;

    let flush = |zw: &mut Zw, batch: &mut Vec<(&str, FileOptions<'a, 'static, ()>, Vec<u8>)>| -> Result<()> {
        if batch.is_empty() {
            return Ok(());
        }
        let n: u64 = batch.iter().map(|b| b.2.len() as u64).sum();
        let taken = std::mem::take(batch);
        zw.par_append_data(taken.into_par_iter())?;
        progress.add(n)
    };

    for item in items {
        progress.check()?;
        match item {
            Item::Dir { name, mtime, .. } => {
                zw.add_directory(name.as_str(), opts.last_modified_time(dos_time(*mtime)))?;
            }
            Item::Symlink { name, target, .. } => {
                zw.add_symlink(name.as_str(), target.as_str(), opts)?;
            }
            Item::File { name, path, size, mode, mtime } => {
                let mut src = File::open(path).map_err(at(path))?;
                let mut head = vec![0u8; (*size).min(64 * 1024) as usize];
                src.read_exact(&mut head)?;
                let method = if worth_deflating(path, &head) { CompressionMethod::Deflated } else { CompressionMethod::Stored };
                let o = opts
                    .compression_method(method)
                    .compression_level(if method == CompressionMethod::Stored { None } else { Some(level) })
                    .unix_permissions(*mode)
                    .last_modified_time(dos_time(*mtime))
                    .large_file(*size >= u32::MAX as u64 - (1 << 20));
                if parallel && *size <= SMALL {
                    let mut data = head;
                    src.read_to_end(&mut data)?;
                    if data.len() as u64 != *size {
                        return Err(ArcError::Other(format!("{} changed while compressing", path.display())));
                    }
                    batch_bytes += *size;
                    batch.push((name.as_str(), o, data));
                    if batch_bytes >= BATCH_BYTES {
                        flush(zw, &mut batch)?;
                        batch_bytes = 0;
                    }
                } else {
                    flush(zw, &mut batch)?;
                    batch_bytes = 0;
                    zw.start_file(name.as_str(), o)?;
                    zw.write_all(&head)?;
                    progress.add(head.len() as u64)?;
                    let mut buf = vec![0u8; 1 << 20];
                    loop {
                        let n = src.read(&mut buf)?;
                        if n == 0 {
                            break;
                        }
                        zw.write_all(&buf[..n])?;
                        progress.add(n as u64)?;
                    }
                }
            }
        }
    }
    flush(zw, &mut batch)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn windows_names() {
        assert_eq!(windows_safe("会议记录: 第1版?"), "会议记录： 第1版？");
        assert_eq!(windows_safe("draft."), "draft．");
        // macOS stores Finder's "/" as ":" on disk.
        assert_eq!(windows_safe("a:b"), "a：b");
    }
}
