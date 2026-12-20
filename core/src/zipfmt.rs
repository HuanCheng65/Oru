//! ZIP backend on the `zip` crate: raw names, own encoding handling,
//! parallel extraction through `Sink`.
use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom};
use std::os::unix::fs::FileExt;
use std::path::Path;
use std::sync::Arc;

use rayon::prelude::*;
use zip::ZipArchive;

use crate::encoding;
use crate::error::{ArcError, Result};
use crate::model::{ArchiveInfo, EncodingInfo, Entry, ExtractRequest};
use crate::select::{plan, Planned};
use crate::macmeta;
use crate::sink::{ensure_space, whole_seconds, Progress, Sink};

/// A cheaply clonable positioned reader: clones share one file descriptor
/// and read with `pread`, so every worker thread can hold its own cursor.
#[derive(Clone)]
pub struct SharedFile {
    file: Arc<File>,
    pos: u64,
    len: u64,
}

impl SharedFile {
    fn open(p: &Path) -> io::Result<Self> {
        let file = File::open(p)?;
        let len = file.metadata()?.len();
        Ok(SharedFile { file: Arc::new(file), pos: 0, len })
    }
}

impl Read for SharedFile {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = self.file.read_at(buf, self.pos)?;
        self.pos += n as u64;
        Ok(n)
    }
}

impl Seek for SharedFile {
    fn seek(&mut self, to: SeekFrom) -> io::Result<u64> {
        let new = match to {
            SeekFrom::Start(o) => o as i128,
            SeekFrom::End(o) => self.len as i128 + o as i128,
            SeekFrom::Current(o) => self.pos as i128 + o as i128,
        };
        if new < 0 {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "seek before start"));
        }
        self.pos = new as u64;
        Ok(self.pos)
    }
}

struct Meta {
    raw: Vec<u8>,
    is_dir: bool,
    is_symlink: bool,
    size: u64,
    packed: u64,
    mtime: Option<i64>,
    mode: Option<u32>,
    encrypted: bool,
    /// macOS resource-fork companions and Finder files: never shown or written.
    junk: bool,
}

pub struct ZipBackend {
    archive: ZipArchive<SharedFile>,
    metas: Vec<Meta>,
    encoding: Option<EncodingInfo>,
}

/// ZIP stores DOS local time; interpret it in the Mac's time zone, as Finder does.
fn dos_to_unix(dt: zip::DateTime) -> Option<i64> {
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    tm.tm_year = dt.year() as i32 - 1900;
    tm.tm_mon = dt.month() as i32 - 1;
    tm.tm_mday = dt.day() as i32;
    tm.tm_hour = dt.hour() as i32;
    tm.tm_min = dt.minute() as i32;
    tm.tm_sec = dt.second() as i32;
    tm.tm_isdst = -1;
    // SAFETY: tm is fully initialized above.
    let t = unsafe { libc::mktime(&mut tm) };
    (t != -1).then_some(t)
}

fn is_junk_name(raw: &[u8]) -> bool {
    let s = String::from_utf8_lossy(raw);
    let s = s.trim_end_matches('/');
    s == "__MACOSX" || s.starts_with("__MACOSX/")
        || s.rsplit('/').next().is_some_and(|b| b == ".DS_Store" || b.starts_with("._"))
}

impl ZipBackend {
    pub fn open(path: &Path) -> Result<Self> {
        let file = SharedFile::open(path)?;
        let mut archive = ZipArchive::new(file).map_err(open_error)?;
        let mut metas = Vec::with_capacity(archive.len());
        for i in 0..archive.len() {
            let f = archive.by_index_raw(i)?;
            let raw = f.name_raw().to_vec();
            metas.push(Meta {
                junk: is_junk_name(&raw),
                raw,
                is_dir: f.is_dir(),
                is_symlink: f.is_symlink(),
                size: f.size(),
                packed: f.compressed_size(),
                mtime: f.last_modified().and_then(dos_to_unix),
                mode: f.unix_mode(),
                encrypted: f.encrypted(),
            });
        }
        let names: Vec<&[u8]> = metas.iter().filter(|m| !m.junk).map(|m| m.raw.as_slice()).collect();
        let encoding = encoding::detect(&names);
        Ok(ZipBackend { archive, metas, encoding })
    }

    fn enc_id(&self) -> &str {
        self.encoding.as_ref().map(|e| e.current.as_str()).unwrap_or("utf-8")
    }

    pub fn info(&self) -> ArchiveInfo {
        let id = self.enc_id();
        let entries: Vec<Entry> = self
            .metas
            .iter()
            .enumerate()
            .filter(|(_, m)| !m.junk)
            .map(|(i, m)| Entry {
                index: i as u32,
                path: encoding::decode_name(&m.raw, id).trim_matches('/').to_owned(),
                is_dir: m.is_dir,
                size: Some(m.size),
                packed_size: m.packed,
                mtime: m.mtime,
                encrypted: m.encrypted,
            })
            .collect();
        ArchiveInfo {
            format: "zip".into(),
            needs_password: entries.iter().any(|e| e.encrypted),
            total_size: Some(entries.iter().filter(|e| !e.is_dir).filter_map(|e| e.size).sum()),
            entries,
            encoding: self.encoding.clone(),
        }
    }

    pub fn set_encoding(&mut self, id: &str) -> Result<()> {
        if !encoding::is_known(id) {
            return Err(ArcError::Other(format!("unknown encoding {id}")));
        }
        let enc = self.encoding.as_mut().ok_or_else(|| {
            ArcError::Other("archive has no legacy file names".into())
        })?;
        enc.current = id.to_owned();
        // An explicit choice settles the question.
        enc.unsure = false;
        Ok(())
    }

    pub fn extract(&mut self, req: &ExtractRequest, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<()> {
        let info = self.info();
        let id = self.enc_id();
        let names: Vec<(String, u32)> = self.metas.iter().enumerate()
            .filter(|(_, m)| m.junk)
            .map(|(i, m)| (encoding::decode_name(&m.raw, id).trim_matches('/').to_owned(), i as u32))
            .collect();
        let hidden = macmeta::Hidden::find(names.iter().map(|(n, i)| (n.as_str(), *i)));
        let Planned { items, total, meta } = plan(&info.entries, &hidden, req)?;
        let root = Path::new(&req.dest);
        ensure_space(root, total)?;
        let password = req.password.as_deref();
        if password.is_none() && items.iter().any(|(i, _)| self.metas[*i as usize].encrypted) {
            return Err(ArcError::NeedPassword);
        }
        let progress = Progress::new(total, cb);
        let sink = Sink::new(root, req.quarantine_from.as_deref())?;

        let (dirs, rest): (Vec<_>, Vec<_>) =
            items.into_iter().partition(|(i, _)| self.metas[*i as usize].is_dir);
        for (i, rel) in &dirs {
            sink.dir(rel, self.metas[*i as usize].mtime.map(whole_seconds))?;
        }
        let metas = &self.metas;
        let archive = &self.archive;
        // Large files first so the slowest work starts earliest.
        let mut rest = rest;
        rest.sort_by_key(|(i, _)| std::cmp::Reverse(metas[*i as usize].size));
        rest.par_iter()
            .map_init(
                || archive.clone(),
                |z, (i, rel)| -> Result<()> {
                    let m = &metas[*i as usize];
                    let mut f = match password {
                        Some(pw) if m.encrypted => z.by_index_decrypt(*i as usize, pw.as_bytes())?,
                        _ => z.by_index(*i as usize)?,
                    };
                    if m.is_symlink {
                        let mut target = String::new();
                        f.read_to_string(&mut target).map_err(ArcError::other)?;
                        return sink.symlink(rel, target);
                    }
                    sink.file(rel, &mut f, m.size, m.mode, m.mtime.map(whole_seconds), &progress)
                },
            )
            .collect::<Result<Vec<()>>>()?;
        // After finish: symlinks are made there, and may carry metadata too.
        sink.finish()?;
        macmeta::restore(root, &meta)?;
        progress.finish()
    }
}

fn open_error(e: zip::result::ZipError) -> ArcError {
    use zip::result::ZipError as Z;
    match e {
        // No end-of-central-directory record: the file was cut off.
        Z::InvalidArchive(ref m) if m.contains("end of central directory") || m.contains("EOCD") => {
            ArcError::Truncated(m.to_string())
        }
        other => other.into(),
    }
}

/// True when this file is a multi-disk ZIP the `zip` crate cannot read;
/// those are routed to the 7-Zip backend.
pub fn is_multi_disk(path: &Path) -> bool {
    match SharedFile::open(path) {
        // The crate reports this as InvalidArchive("Multi-disk ZIP files are not supported").
        Ok(f) => matches!(ZipArchive::new(f), Err(e) if e.to_string().contains("ulti-disk")),
        Err(_) => false,
    }
}
