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

use rayon::prelude::*;
use unicode_normalization::UnicodeNormalization;
use zip::write::{FileOptions, SimpleFileOptions};
use zip::{AesMode, CompressionMethod, ZipWriter};

use crate::error::{ArcError, Result};
use crate::model::{CompressRequest, CompressResult, Level, ZipEncryption};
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

fn is_junk(name: &str) -> bool {
    name == ".DS_Store" || name.starts_with("._") || name == "__MACOSX"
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

enum Item {
    Dir { name: String, mtime: zip::DateTime },
    File { name: String, path: PathBuf, size: u64, mode: u32, mtime: zip::DateTime },
    Symlink { name: String, target: String },
}

fn dos_time(t: std::time::SystemTime) -> zip::DateTime {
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

struct Walk {
    items: Vec<Item>,
    renamed: Vec<(String, String)>,
    /// Lower-cased names already used: Windows and APFS ignore case.
    used: HashMap<String, String>,
}

impl Walk {
    fn add(&mut self, fs_path: &Path, arc_parent: &str) -> Result<()> {
        let file_name = fs_path.file_name().ok_or_else(|| ArcError::Other(format!("{}: no name", fs_path.display())))?;
        let orig = file_name.to_string_lossy().into_owned();
        if is_junk(&orig) {
            return Ok(());
        }
        let fixed = windows_safe(&orig);
        let name = if arc_parent.is_empty() { fixed.clone() } else { format!("{arc_parent}/{fixed}") };
        if fixed != orig.nfc().collect::<String>() {
            self.renamed.push((orig.clone(), fixed.clone()));
        }
        if let Some(prev) = self.used.insert(name.to_lowercase(), orig.clone()) {
            return Err(ArcError::NameCollision(format!("{prev} / {orig}")));
        }
        let md = fs::symlink_metadata(fs_path)?;
        let mtime = dos_time(md.modified()?);
        if md.file_type().is_symlink() {
            let target = fs::read_link(fs_path)?.to_string_lossy().into_owned();
            self.items.push(Item::Symlink { name, target });
        } else if md.is_dir() {
            self.items.push(Item::Dir { name: name.clone(), mtime });
            let mut children: Vec<PathBuf> = fs::read_dir(fs_path)?.map(|e| e.map(|e| e.path())).collect::<io::Result<_>>()?;
            children.sort();
            for c in children {
                self.add(&c, &name)?;
            }
        } else if md.is_file() {
            self.items.push(Item::File {
                name,
                path: fs_path.to_owned(),
                size: md.len(),
                mode: md.permissions().mode() & 0o777,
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

fn level(req: &CompressRequest) -> i64 {
    match req.level {
        Level::Fast => 1,
        Level::Normal => 6,
        Level::Small => 9,
    }
}

/// Options borrow the password, hence the lifetime.
fn options<'a>(req: &'a CompressRequest) -> Result<FileOptions<'a, 'static, ()>> {
    let base = SimpleFileOptions::default()
        .compression_method(CompressionMethod::Deflated)
        .compression_level(Some(level(req)));
    Ok(match (&req.password, req.encryption) {
        (None, _) => base,
        (Some(pw), Some(ZipEncryption::Aes256)) => base.with_aes_encryption(AesMode::Aes256, pw),
        (Some(pw), Some(ZipEncryption::Standard)) => {
            use zip::unstable::write::FileOptionsExt;
            base.with_deprecated_encryption(pw.as_bytes()).map_err(ArcError::from)?
        }
        (Some(_), None) => return Err(ArcError::Other("password given without encryption method".into())),
    })
}

pub fn compress(req: &CompressRequest, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<CompressResult> {
    let mut walk = Walk { items: Vec::new(), renamed: Vec::new(), used: HashMap::new() };
    for s in &req.sources {
        walk.add(Path::new(s), "")?;
    }
    let total: u64 = walk.items.iter().map(|i| if let Item::File { size, .. } = i { *size } else { 0 }).sum();
    let progress = Progress::new(total.max(1), cb);
    let opts = options(req)?;

    let out = Path::new(&req.output);
    let dir = out.parent().ok_or_else(|| ArcError::Other("output has no folder".into()))?;
    let tmp = tempfile_in(dir, out)?;
    // The crate's parallel path cannot encrypt; encrypted archives are written
    // one file at a time.
    let parallel = req.password.is_none();
    let result = write_all(&walk.items, opts, level(req), parallel, &tmp, &progress);
    if let Err(e) = result {
        fs::remove_file(&tmp)?;
        return Err(e);
    }
    fs::rename(&tmp, out)?;
    progress.finish()?;
    let files = walk.items.iter().filter(|i| matches!(i, Item::File { .. })).count() as u64;
    Ok(CompressResult { renamed: walk.renamed, files })
}

fn tempfile_in(dir: &Path, out: &Path) -> Result<PathBuf> {
    let base = out.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    for i in 0..1000 {
        let p = dir.join(format!(".{base}.{}.{i}.partial", std::process::id()));
        if !p.exists() {
            return Ok(p);
        }
    }
    Err(ArcError::Other("cannot pick a temporary file name".into()))
}

fn write_all<'a>(items: &[Item], opts: FileOptions<'a, 'static, ()>, level: i64, parallel: bool, tmp: &Path, progress: &Progress) -> Result<()> {
    let f = File::create(tmp)?;
    let mut zw = ZipWriter::new(io::BufWriter::with_capacity(1 << 20, f));
    let mut batch: Vec<(&str, FileOptions<'a, 'static, ()>, Vec<u8>)> = Vec::new();
    let mut batch_bytes = 0u64;

    let flush = |zw: &mut ZipWriter<io::BufWriter<File>>, batch: &mut Vec<(&str, FileOptions<'a, 'static, ()>, Vec<u8>)>| -> Result<()> {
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
            Item::Dir { name, mtime } => {
                zw.add_directory(name.as_str(), opts.last_modified_time(*mtime))?;
            }
            Item::Symlink { name, target } => {
                zw.add_symlink(name.as_str(), target.as_str(), opts)?;
            }
            Item::File { name, path, size, mode, mtime } => {
                let mut src = File::open(path)?;
                let mut head = vec![0u8; (*size).min(64 * 1024) as usize];
                src.read_exact(&mut head)?;
                let method = if worth_deflating(path, &head) { CompressionMethod::Deflated } else { CompressionMethod::Stored };
                let o = opts
                    .compression_method(method)
                    .compression_level(if method == CompressionMethod::Stored { None } else { Some(level) })
                    .unix_permissions(*mode)
                    .last_modified_time(*mtime)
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
                        flush(&mut zw, &mut batch)?;
                        batch_bytes = 0;
                    }
                } else {
                    flush(&mut zw, &mut batch)?;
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
    flush(&mut zw, &mut batch)?;
    let mut inner = zw.finish()?;
    inner.flush()?;
    inner.get_ref().sync_all()?;
    Ok(())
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
