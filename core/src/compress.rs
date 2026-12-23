//! Creating archives.
//!
//! Always applied: AppleDouble files and system bookkeeping are left out,
//! and a ZIP stores data that is already compressed rather than deflate it.
//! Unless asked to keep names exactly, they are NFC and use look-alike
//! full-width characters where Windows forbids the ASCII ones.
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{self, Read, Seek, Write};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use rayon::prelude::*;
use unicode_normalization::UnicodeNormalization;
use zip::write::{FileOptions, SimpleFileOptions};
use zip::{AesMode, CompressionMethod, ZipWriter};

use crate::error::{ArcError, Result};
use crate::filter;
use crate::macmeta;
use crate::model::{ArchiveFormat, CompressRequest, CompressResult, Filter, Level, Listed, ScanRequest, ZipEncryption};
use crate::sevenzip::{self, Create7z, NewItem};
use crate::tarwrite;
use crate::sink::Progress;
use crate::volumes::Output;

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
/// unless the archive keeps Mac metadata.
pub(crate) fn is_junk(name: &str, keep_mac: bool) -> bool {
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
    Symlink { name: String, path: PathBuf, target: String, mode: u32, mtime: SystemTime },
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
pub(crate) fn at(path: &Path) -> impl Fn(io::Error) -> ArcError + '_ {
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
    /// CompressRequest::keep_mac_metadata.
    keep_mac: bool,
    windows_names: bool,
    /// Items left out, with all they hold.
    skip: HashSet<PathBuf>,
    /// With `keep_mac`: each item's extended attributes, by archive name.
    meta: Vec<(String, macmeta::Attrs)>,
}

impl Walk {
    /// For what is added to an archive being edited.
    pub(crate) fn plain() -> Walk {
        Walk { items: Vec::new(), renamed: Vec::new(), used: HashMap::new(), keep_mac: false,
               windows_names: true, skip: HashSet::new(), meta: Vec::new() }
    }

    fn add(&mut self, fs_path: &Path, arc_parent: &str) -> Result<()> {
        let file_name = fs_path.file_name().ok_or_else(|| ArcError::Other(format!("{}: no name", fs_path.display())))?;
        self.add_as(fs_path, arc_parent, &file_name.to_string_lossy())
    }

    /// `fs_path` and what it holds, under `name` in `arc_parent`.
    pub(crate) fn add_as(&mut self, fs_path: &Path, arc_parent: &str, name: &str) -> Result<()> {
        let orig = name.to_owned();
        if is_junk(&orig, self.keep_mac) || self.skip.contains(fs_path) {
            return Ok(());
        }
        let fixed = if self.windows_names { windows_safe(&orig) } else { orig.clone() };
        let name = if arc_parent.is_empty() { fixed.clone() } else { format!("{arc_parent}/{fixed}") };
        if self.windows_names && fixed != orig.nfc().collect::<String>() {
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
            self.items.push(Item::Symlink { name, path: fs_path.to_owned(), target, mode, mtime });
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

/// Deflate's level; None only packs.
fn level(req: &CompressRequest) -> Option<i64> {
    match req.level {
        Level::Store => None,
        Level::Fast => Some(1),
        Level::Normal => Some(NORMAL_ZIP_LEVEL),
        Level::Small => Some(9),
    }
}

/// Options borrow the password, hence the lifetime.
fn options<'a>(req: &'a CompressRequest) -> Result<FileOptions<'a, 'static, ()>> {
    let base = SimpleFileOptions::default().compression_method(CompressionMethod::Stored);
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
        }
        ArchiveFormat::Tar | ArchiveFormat::TarGz | ArchiveFormat::TarXz | ArchiveFormat::TarZst => {
            if req.password.is_some() || req.encryption.is_some() || req.encrypt_names {
                return bad("tar has no encryption");
            }
            if req.comment.is_some() {
                return bad("tar has no comment");
            }
            match (req.format, req.level) {
                (ArchiveFormat::Tar, Level::Store) | (ArchiveFormat::TarGz, _) => {}
                (ArchiveFormat::Tar, _) => return bad("plain tar does not compress"),
                (_, Level::Store) => return bad("xz and zstd always compress"),
                _ => {}
            }
        }
    }
    if req.volume_size == Some(0) {
        return bad("volume size must be more than 0 bytes");
    }
    Ok(())
}

fn left_out(scan: &ScanRequest, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<HashSet<PathBuf>> {
    if scan.filter == Filter::default() {
        return Ok(HashSet::new());
    }
    // Only a cancel passes: its counts are not the compressing's progress.
    let found = filter::scan(scan, &|_, _| cb(0, 1))?;
    Ok(found.excluded.into_iter().map(|e| e.path.into()).collect())
}

/// What compressing `req` writes, under the names an archive being edited
/// gives added files (`Walk::plain`).
pub fn list(req: &ScanRequest, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<Vec<Listed>> {
    let mut walk = Walk { skip: left_out(req, cb)?, ..Walk::plain() };
    for s in &req.sources {
        walk.add(Path::new(s), "")?;
    }
    let seconds = |t: SystemTime| match t.duration_since(SystemTime::UNIX_EPOCH) {
        Ok(d) => d.as_secs() as i64,
        Err(e) => -(e.duration().as_secs() as i64),
    };
    Ok(walk
        .items
        .into_iter()
        .map(|i| match i {
            // The folder alone: what it holds is listed too.
            Item::Dir { name, mtime, .. } => Listed { path: name, source: None, size: 0, mtime: seconds(mtime) },
            Item::File { name, path, size, mtime, .. } => {
                Listed { path: name, source: Some(path.to_string_lossy().into_owned()), size, mtime: seconds(mtime) }
            }
            Item::Symlink { name, path, target, mtime, .. } => {
                Listed { path: name, source: Some(path.to_string_lossy().into_owned()), size: target.len() as u64, mtime: seconds(mtime) }
            }
        })
        .collect())
}

pub fn compress(req: &CompressRequest, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<CompressResult> {
    validate(req)?;
    let mut walk = Walk {
        items: Vec::new(),
        renamed: Vec::new(),
        used: HashMap::new(),
        keep_mac: req.keep_mac_metadata,
        windows_names: req.windows_names,
        skip: left_out(
            &ScanRequest { sources: req.sources.clone(), filter: req.filter.clone(), keep_mac_metadata: req.keep_mac_metadata },
            cb,
        )?,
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
    let mut to = Output::create(out, req.volume_size)?;
    let result = if req.format == ArchiveFormat::Zip {
        write_zip(&mut to, req, &walk, &progress)
    } else {
        tarwrite::write(&mut to, req.format, req.level, &walk.items, &walk.meta, &progress)
    };
    if let Err(e) = result {
        to.discard()?;
        return Err(e);
    }
    let outputs = to.finish(out)?;
    progress.finish()?;
    Ok(CompressResult {
        renamed: walk.renamed,
        files,
        outputs: outputs.iter().map(|p| p.to_string_lossy().into_owned()).collect(),
    })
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
        Level::Store => 0,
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

fn write_zip(out: &mut Output, req: &CompressRequest, walk: &Walk, progress: &Progress) -> Result<()> {
    let opts = options(req)?;
    let mut zw = ZipWriter::new(io::BufWriter::with_capacity(1 << 20, out));
    if let Some(c) = &req.comment {
        zw.set_comment(c.as_str())?;
    }
    // The crate's parallel path cannot encrypt; encrypted archives are written
    // one file at a time.
    write_items(&mut zw, &walk.items, opts, level(req), req.password.is_none(), progress)?;
    let now = dos_time(SystemTime::now());
    for (name, attrs) in &walk.meta {
        let Some(bytes) = macmeta::encode(attrs)? else { continue };
        progress.check()?;
        zw.start_file(macmeta::companion_path(name), opts.unix_permissions(0o644).last_modified_time(now))?;
        zw.write_all(&bytes)?;
    }
    zw.finish()?.flush()?;
    Ok(())
}

/// Adds `items` to `zw`, reading files as they go.
pub(crate) fn write_items<'a, W: Write + Seek + Send>(
    zw: &mut ZipWriter<W>,
    items: &[Item],
    opts: FileOptions<'a, 'static, ()>,
    level: Option<i64>,
    parallel: bool,
    progress: &Progress,
) -> Result<()> {
    let mut batch: Vec<(&str, FileOptions<'a, 'static, ()>, Vec<u8>)> = Vec::new();
    let mut batch_bytes = 0u64;

    let flush = |zw: &mut ZipWriter<W>, batch: &mut Vec<(&str, FileOptions<'a, 'static, ()>, Vec<u8>)>| -> Result<()> {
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
            Item::Symlink { name, target, mtime, .. } => {
                zw.add_symlink(name.as_str(), target.as_str(), opts.last_modified_time(dos_time(*mtime)))?;
            }
            Item::File { name, path, size, mode, mtime } => {
                let mut src = File::open(path).map_err(at(path))?;
                let mut head = vec![0u8; (*size).min(64 * 1024) as usize];
                src.read_exact(&mut head)?;
                let method = if level.is_some() && worth_deflating(path, &head) { CompressionMethod::Deflated } else { CompressionMethod::Stored };
                let o = opts
                    .compression_method(method)
                    .compression_level(if method == CompressionMethod::Stored { None } else { level })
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

    fn request(source: &Path, output: &Path, format: &str, more: serde_json::Value) -> CompressRequest {
        let mut r = serde_json::json!({
            "sources": [source], "output": output, "format": format, "encrypt_names": false,
            "level": if format == "tar" { "store" } else { "fast" },
            "keep_mac_metadata": false, "windows_names": false,
        });
        r.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        serde_json::from_value(r).unwrap()
    }

    #[test]
    fn lists_what_it_would_write() {
        let t = tempfile::tempdir().unwrap();
        let d = t.path().join("项目");
        fs::create_dir_all(d.join("空")).unwrap();
        fs::write(d.join("a:b.txt"), "123").unwrap();
        fs::write(d.join("x.tmp"), "1").unwrap();
        fs::write(d.join(".DS_Store"), "1").unwrap();
        std::os::unix::fs::symlink("a", d.join("链接")).unwrap();
        let req = ScanRequest {
            sources: vec![d.to_string_lossy().into_owned()],
            filter: Filter { names: vec!["*.tmp".into()], ..Filter::default() },
            keep_mac_metadata: false,
        };
        let r = list(&req, &|_, _| true).unwrap();
        let source = |name: &str| Some(d.join(name).to_string_lossy().into_owned());
        let found: Vec<_> = r.iter().map(|l| (l.path.as_str(), l.source.clone(), l.size)).collect();
        assert_eq!(found, [("项目", None, 0), ("项目/a：b.txt", source("a:b.txt"), 3), ("项目/空", None, 0), ("项目/链接", source("链接"), 1)]);
    }

    /// Everything Oru writes comes back as it was, whole or in volumes.
    #[test]
    fn every_format_round_trips() {
        crate::sevenzip::tests::load_test_library();
        let t = tempfile::tempdir().unwrap();
        let source = t.path().join("资料");
        fs::create_dir(&source).unwrap();
        let text: String = (0..60_000).map(|n| format!("{n}\n")).collect();
        let long = "n".repeat(150);
        fs::write(source.join("a:b.txt"), &text).unwrap();
        fs::write(source.join(&long), "long").unwrap();
        fs::write(source.join("run.sh"), "x").unwrap();
        fs::set_permissions(source.join("run.sh"), fs::Permissions::from_mode(0o755)).unwrap();
        std::os::unix::fs::symlink("run.sh", source.join("link")).unwrap();
        for format in ["zip", "7z", "tar", "tar.gz", "tar.xz", "tar.zst"] {
            for volume in [None, Some(2_000u64)] {
                let dir = tempfile::tempdir().unwrap();
                let out = dir.path().join("a").with_extension(format);
                let req = request(&source, &out, format, serde_json::json!({ "volume_size": volume, "keep_mac_metadata": true }));
                let first = PathBuf::from(&compress(&req, &|_, _| true).unwrap().outputs[0]);
                assert_eq!(first.extension().unwrap() == "001", volume.is_some(), "{format}");
                let mut archive = crate::archive::Archive::open(&first, None).unwrap();
                let to = dir.path().join("out");
                fs::create_dir(&to).unwrap();
                let req = serde_json::from_value(serde_json::json!({ "dest": to, "rename_case_collisions": false })).unwrap();
                archive.extract(&req, &|_, _| true, &|_| true).unwrap();
                let got = to.join("资料");
                assert_eq!(fs::read_to_string(got.join("a:b.txt")).unwrap(), text, "{format}");
                assert_eq!(fs::read_to_string(got.join(&long)).unwrap(), "long");
                assert_eq!(fs::metadata(got.join("run.sh")).unwrap().permissions().mode() & 0o777, 0o755);
                assert_eq!(fs::read_link(got.join("link")).unwrap(), Path::new("run.sh"));
            }
        }
    }

    #[test]
    fn a_cancelled_tar_leaves_nothing() {
        let t = tempfile::tempdir().unwrap();
        let source = t.path().join("a.bin");
        fs::write(&source, vec![7u8; 3 << 20]).unwrap();
        let req = request(&source, &t.path().join("a.tar.gz"), "tar.gz", serde_json::json!({}));
        assert!(matches!(compress(&req, &|done, _| done == 0), Err(ArcError::Cancelled)));
        assert_eq!(fs::read_dir(t.path()).unwrap().count(), 1);
    }
}
