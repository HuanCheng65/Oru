//! ZIP backend on the `zip` crate: raw names, own encoding handling,
//! parallel extraction through `Sink`.
use std::collections::HashSet;
use std::fs::{self, File};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::os::unix::fs::FileExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use rayon::prelude::*;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipArchive, ZipWriter};

use crate::archive::{fit_sample, FIT_BYTES};
use crate::compress::{self, tempfile_in, write_items, Item};
use crate::encoding;
use crate::error::{ArcError, Result};
use crate::model::{ArchiveInfo, EncodingInfo, Entry, ExtractRequest, ExtractResult, UpdateRequest, UpdateResult, ZipEncryption, TestResult};
use crate::update::{self, Existing, Step};
use crate::select::{plan, Planned};
use crate::macmeta;
use crate::sink::{ensure_space, read_error, whole_seconds, Progress, Sink};

/// A cheaply clonable positioned reader: clones share one file descriptor
/// and read with `pread`, so every worker thread can hold its own cursor.
#[derive(Clone)]
pub struct SharedFile {
    file: Arc<File>,
    pos: u64,
    len: u64,
    /// Read after the file's own `len` bytes (see `salvage`).
    tail: Arc<[u8]>,
}

impl SharedFile {
    pub(crate) fn open(p: &Path) -> io::Result<Self> {
        let file = File::open(p)?;
        let len = file.metadata()?.len();
        Ok(SharedFile { file: Arc::new(file), pos: 0, len, tail: Arc::new([]) })
    }

    /// The length of the file itself.
    pub(crate) fn len(&self) -> u64 {
        self.len
    }

    /// The file as if it ended with `tail`.
    pub(crate) fn with_tail(&self, tail: Vec<u8>) -> Self {
        SharedFile { file: self.file.clone(), pos: 0, len: self.len, tail: tail.into() }
    }
}

impl Read for SharedFile {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = match self.pos.checked_sub(self.len) {
            None => {
                // What the file has gained since it was opened is not read.
                let left = usize::try_from(self.len - self.pos).unwrap_or(usize::MAX).min(buf.len());
                self.file.read_at(&mut buf[..left], self.pos)?
            }
            Some(at) => {
                let rest = self.tail.get(usize::try_from(at).unwrap_or(usize::MAX)..).unwrap_or_default();
                let n = rest.len().min(buf.len());
                buf[..n].copy_from_slice(&rest[..n]);
                n
            }
        };
        self.pos += n as u64;
        Ok(n)
    }
}

impl Seek for SharedFile {
    fn seek(&mut self, to: SeekFrom) -> io::Result<u64> {
        let new = match to {
            SeekFrom::Start(o) => o as i128,
            SeekFrom::End(o) => (self.len + self.tail.len() as u64) as i128 + o as i128,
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
    path: PathBuf,
    archive: ZipArchive<SharedFile>,
    metas: Vec<Meta>,
    encoding: Option<EncodingInfo>,
    /// How the first encrypted file is encrypted; None when none is.
    encryption: Option<ZipEncryption>,
    /// Made of what was found in a damaged file, which is left as it is.
    salvaged: bool,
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

pub(crate) fn is_junk_name(raw: &[u8]) -> bool {
    let s = String::from_utf8_lossy(raw);
    let s = s.trim_end_matches('/');
    s == "__MACOSX" || s.starts_with("__MACOSX/")
        || s.rsplit('/').next().is_some_and(|b| b == ".DS_Store" || b.starts_with("._"))
}

impl ZipBackend {
    pub fn open(path: &Path) -> Result<Self> {
        Self::read(path, SharedFile::open(path)?, false)
    }

    /// See `salvage`.
    pub(crate) fn salvaged(path: &Path, file: SharedFile) -> Result<Self> {
        Self::read(path, file, true)
    }

    fn read(path: &Path, file: SharedFile, salvaged: bool) -> Result<Self> {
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
        let encryption = match metas.iter().position(|m| !m.junk && m.encrypted) {
            None => None,
            Some(i) if archive.get_aes_verification_key_and_salt(i)?.is_some() => Some(ZipEncryption::Aes256),
            Some(_) => Some(ZipEncryption::Standard),
        };
        Ok(ZipBackend { path: path.to_owned(), archive, metas, encoding, encryption, salvaged })
    }

    /// Every stored name, in order, when two files have the very same one:
    /// the `zip` crate keeps only the last, so the 7-Zip backend, which
    /// lists both, reads the archive. Folders and hidden files listed twice
    /// lose nothing.
    pub fn names_if_repeated(&self) -> Result<Option<Vec<Vec<u8>>>> {
        if !self.archive.has_duplicate_names() {
            return Ok(None);
        }
        let file = SharedFile::open(&self.path)?;
        let mut names = Vec::new();
        for entry in zip::unstable::read::ZipIterable::try_new(file, zip::read::Config::default())?.files()? {
            names.push(entry?.name_raw().to_vec());
        }
        let mut seen = std::collections::HashSet::new();
        let repeated = names.iter().any(|n| !n.ends_with(b"/") && !is_junk_name(n) && !seen.insert(n));
        Ok(repeated.then_some(names))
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
                link: m.is_symlink,
            })
            .collect();
        ArchiveInfo {
            format: "zip".into(),
            needs_password: entries.iter().any(|e| e.encrypted),
            total_size: Some(entries.iter().filter(|e| !e.is_dir).filter_map(|e| e.size).sum()),
            entries,
            encoding: self.encoding.clone(),
            editable: !self.salvaged,
            volumes: 1,
            zip_encryption: self.encryption,
            names_encrypted: false,
            comment: self.comment(),
        }
    }

    /// The archive's comment, in the encoding the names are read in; one
    /// that is not UTF-8 beside UTF-8 names gets its own guess.
    fn comment(&self) -> Option<String> {
        let raw = self.archive.comment();
        let id = match (std::str::from_utf8(raw), &self.encoding) {
            (Ok(_), _) => "utf-8".to_owned(),
            (Err(_), Some(e)) => e.current.clone(),
            (Err(_), None) => encoding::detect(&[raw]).expect("text that is not UTF-8 always gets a guess").current,
        };
        let text = encoding::decode_text(raw, &id);
        (!text.trim().is_empty()).then_some(text)
    }

    pub fn set_encoding(&mut self, id: &str) -> Result<()> {
        encoding::choose(&mut self.encoding, id)
    }

    pub fn extract(&mut self, req: &ExtractRequest, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<ExtractResult> {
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
        // The outer error ends the extraction, the inner one is one file's
        // damage.
        let written = rest
            .par_iter()
            .map_init(
                || archive.clone(),
                |z, (i, rel)| -> Result<Result<()>> {
                    let m = &metas[*i as usize];
                    let opened = match password {
                        Some(pw) if m.encrypted => z.by_index_decrypt(*i as usize, pw.as_bytes()),
                        _ => z.by_index(*i as usize),
                    };
                    let mut f = match opened.map_err(ArcError::from) {
                        Err(e) if req.skip_damaged && e.is_damage() => return Ok(Err(e)),
                        f => f?,
                    };
                    if m.is_symlink {
                        let mut target = Vec::new();
                        return match f.read_to_end(&mut target).map_err(read_error) {
                            Err(e) if req.skip_damaged && e.is_damage() => Ok(Err(e)),
                            r => {
                                r?;
                                sink.symlink(rel, String::from_utf8(target).map_err(ArcError::other)?).map(Ok)
                            }
                        };
                    }
                    match sink.file(rel, &mut f, m.size, m.mode, m.mtime.map(whole_seconds), &progress) {
                        Err(e) if req.skip_damaged && e.is_damage() => {
                            sink.remove(rel)?;
                            Ok(Err(e))
                        }
                        r => r.map(Ok),
                    }
                },
            )
            .collect::<Result<Vec<Result<()>>>>()?;
        let mut damaged = Vec::new();
        let mut absent = HashSet::new();
        let mut first = None;
        for ((i, rel), r) in rest.iter().zip(written) {
            if let Err(e) = r {
                damaged.push(*i);
                absent.insert(rel.clone());
                first.get_or_insert(e);
            }
        }
        // With no file extracted there is nothing to go on with.
        if let Some(e) = first
            && rest.iter().all(|(i, rel)| metas[*i as usize].junk || absent.contains(rel))
        {
            return Err(e);
        }
        damaged.sort_unstable();
        let damaged = damaged.into_iter().map(|i| encoding::decode_name(&metas[i as usize].raw, self.enc_id())).collect();
        // After finish: symlinks are made there, and may carry metadata too.
        sink.finish()?;
        macmeta::restore(root, &meta, &absent)?;
        progress.finish()?;
        Ok(ExtractResult { damaged, unsure: false })
    }

    /// Reads every entry, hidden ones too, and writes none of them.
    pub fn test(&self, password: Option<&str>, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<TestResult> {
        if password.is_none() && self.metas.iter().any(|m| m.encrypted) {
            return Err(ArcError::NeedPassword);
        }
        let files: Vec<usize> = (0..self.metas.len()).filter(|&i| !self.metas[i].is_dir).collect();
        let progress = Progress::new(files.iter().map(|&i| self.metas[i].size).sum(), cb);
        let sink = Sink::discard();
        let damaged: Vec<Option<usize>> = files
            .par_iter()
            .map_init(
                || self.archive.clone(),
                |z, &i| -> Result<Option<usize>> {
                    let m = &self.metas[i];
                    let read = match password {
                        Some(pw) if m.encrypted => z.by_index_decrypt(i, pw.as_bytes()),
                        _ => z.by_index(i),
                    }
                    .map_err(ArcError::from)
                    .and_then(|mut f| sink.file(Path::new(""), &mut f, m.size, None, None, &progress));
                    match read {
                        Ok(()) => Ok(None),
                        Err(ArcError::Other(_) | ArcError::Damaged(_) | ArcError::Truncated(_)) => Ok(Some(i)),
                        Err(e) => Err(e),
                    }
                },
            )
            .collect::<Result<_>>()?;
        progress.finish()?;
        let id = self.enc_id();
        Ok(TestResult {
            files: files.iter().filter(|&&i| !self.metas[i].junk).count() as u64,
            damaged: damaged.into_iter().flatten().map(|i| encoding::decode_name(&self.metas[i].raw, id)).collect(),
            stopped: false,
        })
    }
}

impl ZipBackend {
    /// See `Archive::fitting`.
    pub fn fits(&self, pw: &str) -> Result<bool> {
        let sample = fit_sample(self.metas.iter().enumerate().filter(|(_, m)| m.encrypted).map(|(i, m)| (i, m.size, m.size)))?;
        let mut z = self.archive.clone();
        let read = z
            .by_index_decrypt(sample, pw.as_bytes())
            .map_err(ArcError::from)
            .and_then(|f| io::copy(&mut f.take(FIT_BYTES), &mut io::sink()).map_err(ArcError::from));
        match read {
            Ok(_) => Ok(true),
            // A wrong password that passes the header's check decrypts to
            // data that reads as damaged.
            Err(ArcError::WrongPassword | ArcError::Other(_) | ArcError::Damaged(_) | ArcError::Truncated(_)) => Ok(false),
            Err(e) => Err(e),
        }
    }

    /// Writes the edited archive beside this one. Kept entries are copied
    /// as stored (encrypted ones stay encrypted without the password);
    /// added files are encrypted like the archive's smallest encrypted
    /// entry, after the password has opened that entry.
    pub fn update(&mut self, req: &UpdateRequest, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<UpdateResult> {
        let id = self.enc_id().to_owned();
        let existing: Vec<Existing> = self
            .metas
            .iter()
            .enumerate()
            .map(|(i, m)| Existing {
                index: i as u32,
                path: encoding::decode_name(&m.raw, &id).trim_matches('/').to_owned(),
                is_dir: m.is_dir,
                hidden: m.junk,
            })
            .collect();
        let plan = update::plan(req, &existing)?;
        let encrypted: Vec<usize> = (0..self.metas.len()).filter(|&i| !self.metas[i].junk && self.metas[i].encrypted).collect();
        if req.password.is_some() && encrypted.is_empty() {
            return Err(ArcError::Other("update request has a password but nothing in the archive is encrypted".into()));
        }
        if req.protection.as_ref().is_some_and(|p| p.encrypt_names) {
            return Err(ArcError::Other("ZIP cannot encrypt file names".into()));
        }
        // With a new protection every file kept is read and written again,
        // so the encrypted ones need the current password; otherwise only
        // files added need it, to be encrypted like the rest.
        let rewriting = req.protection.is_some();
        let needs_password = if rewriting {
            plan.steps.iter().any(|s| match s {
                Step::Keep { index, .. } | Step::Copy { index, .. } => self.metas[*index as usize].encrypted,
                Step::New(_) => false,
            })
        } else {
            plan.adds_data() && !encrypted.is_empty()
        };
        if needs_password && req.password.is_none() {
            return Err(ArcError::NeedPassword);
        }
        let base = SimpleFileOptions::default()
            .compression_method(CompressionMethod::Deflated)
            .compression_level(Some(compress::NORMAL_ZIP_LEVEL));
        let mut opts = match &req.protection {
            Some(p) => compress::encrypted(base, p.password.as_deref(), p.encryption)?,
            None => base,
        };
        // A password given is proven, whether or not it is used: the app
        // remembers one that saving accepted.
        if let Some(pw) = req.password.as_deref() {
            let sample = *encrypted.iter().min_by_key(|&&i| self.metas[i].packed).expect("checked above");
            let mut z = self.archive.clone();
            // The whole entry is read: its CRC (ZipCrypto) or MAC (AES)
            // proves the password, which the header check alone does not.
            let mut f = z.by_index_decrypt(sample, pw.as_bytes())?;
            io::copy(&mut f, &mut io::sink()).map_err(ArcError::from)?;
            drop(f);
            if needs_password && !rewriting {
                opts = match z.get_aes_verification_key_and_salt(sample)? {
                    Some(aes) => opts.with_aes_encryption(aes.aes_mode, pw),
                    None => {
                        use zip::unstable::write::FileOptionsExt;
                        opts.with_deprecated_encryption(pw.as_bytes())?
                    }
                };
            }
        }
        // The crate's parallel path cannot encrypt.
        let parallel = match &req.protection {
            Some(p) => p.password.is_none(),
            None => !needs_password,
        };
        // Names stored in a legacy encoding are written as UTF-8, read as
        // they are shown: a renamed entry gets a UTF-8 name, and readers
        // guess one encoding per archive, so mixing the two would garble
        // either the renamed names or the rest.
        let rename_all = self.encoding.is_some();
        let total: u64 = plan
            .steps
            .iter()
            .map(|s| match s {
                Step::Keep { index, .. } | Step::Copy { index, .. } => self.metas[*index as usize].packed,
                Step::New(Item::File { size, .. }) => *size,
                Step::New(_) => 0,
            })
            .sum();
        let progress = crate::sink::Progress::new(total.max(1), cb);
        let tmp = tempfile_in(&self.path)?;
        let file = fs::OpenOptions::new().write(true).create_new(true).open(&tmp)?;
        let mut zw: ZipWriter<io::BufWriter<fs::File>> = ZipWriter::new(io::BufWriter::with_capacity(1 << 20, file));
        let current = req.password.as_deref();
        let written = (|| -> Result<()> {
            zw.set_raw_comment(self.archive.comment().into())?;
            let mut z = self.archive.clone();
            let mut run: Vec<Item> = Vec::new();
            for step in plan.steps {
                match step {
                    Step::New(item) => run.push(item),
                    Step::Keep { index, path, is_dir, renamed } => {
                        write_items(&mut zw, &run, opts, Some(compress::NORMAL_ZIP_LEVEL), parallel, &progress)?;
                        run.clear();
                        progress.check()?;
                        let packed = self.metas[index as usize].packed;
                        let path = if is_dir { format!("{path}/") } else { path };
                        if rewriting {
                            rewrite(&mut zw, &mut z, index, self.metas[index as usize].encrypted, &path, current, opts, &progress)?;
                        } else if renamed || rename_all {
                            zw.raw_copy_file_rename(z.by_index_raw(index as usize)?, path)?;
                        } else {
                            zw.raw_copy_file(z.by_index_raw(index as usize)?)?;
                        }
                        progress.add(packed)?;
                    }
                    Step::Copy { index, path } => {
                        write_items(&mut zw, &run, opts, Some(compress::NORMAL_ZIP_LEVEL), parallel, &progress)?;
                        run.clear();
                        progress.check()?;
                        let packed = self.metas[index as usize].packed;
                        if rewriting {
                            rewrite(&mut zw, &mut z, index, self.metas[index as usize].encrypted, &path, current, opts, &progress)?;
                        } else {
                            zw.raw_copy_file_rename(z.by_index_raw(index as usize)?, path)?;
                        }
                        progress.add(packed)?;
                    }
                }
            }
            write_items(&mut zw, &run, opts, Some(compress::NORMAL_ZIP_LEVEL), parallel, &progress)?;
            let mut inner = zw.finish()?;
            inner.flush()?;
            inner.get_ref().sync_all()?;
            progress.finish()
        })();
        if let Err(e) = written {
            fs::remove_file(&tmp)?;
            return Err(e);
        }
        Ok(UpdateResult { output: tmp.to_string_lossy().into_owned(), renamed: plan.renamed })
    }
}

/// Entry `index` written again at `path` with `opts` (a new protection):
/// decrypted with `password` when `encrypted`, decompressed, and stored
/// as it was (stored or deflated), with its dates, permissions and, for a
/// link, its target.
#[allow(clippy::too_many_arguments)]
fn rewrite<R: Read + Seek>(
    zw: &mut ZipWriter<io::BufWriter<fs::File>>,
    z: &mut ZipArchive<R>,
    index: u32,
    encrypted: bool,
    path: &str,
    password: Option<&str>,
    opts: zip::write::FileOptions<'_, 'static, ()>,
    progress: &Progress,
) -> Result<()> {
    let mut f = if encrypted {
        let pw = password.expect("checked before writing: encrypted entries kept need the password");
        z.by_index_decrypt(index as usize, pw.as_bytes())?
    } else {
        z.by_index(index as usize)?
    };
    let mut o = opts;
    if let Some(t) = f.last_modified() {
        o = o.last_modified_time(t);
    }
    if let Some(mode) = f.unix_mode() {
        o = o.unix_permissions(mode);
    }
    // The DOS date has two-second steps; the exact times, when the entry
    // has them, are in these extra fields, carried over. Info-ZIP's first
    // Unix field (which ditto writes) is reserved by the zip crate, so its
    // modification time goes into the field that replaced it.
    let mut o = o.into_full_options();
    let extra = f.extra_data().unwrap_or_default();
    let fields = extra_fields(&extra);
    let has_timestamp = fields.iter().any(|(id, _)| *id == EXTENDED_TIMESTAMP);
    for (id, data) in fields {
        match id {
            EXTENDED_TIMESTAMP | NTFS_TIMES => o.add_extra_field(id, data, false)?,
            // Access time, then modification time, each 4 bytes.
            OLD_UNIX_TIMES if !has_timestamp && data.len() >= 8 => {
                let mut ut = vec![1u8];
                ut.extend_from_slice(&data[4..8]);
                o.add_extra_field(EXTENDED_TIMESTAMP, ut, false)?;
            }
            _ => {}
        }
    }
    if f.is_dir() {
        zw.add_directory(path, o)?;
        return Ok(());
    }
    if f.is_symlink() {
        let mut target = String::new();
        f.read_to_string(&mut target)?;
        zw.add_symlink(path, target, o)?;
        return Ok(());
    }
    let stored = f.compression() == CompressionMethod::Stored;
    let o = o
        .compression_method(if stored { CompressionMethod::Stored } else { CompressionMethod::Deflated })
        .compression_level(if stored { None } else { Some(compress::NORMAL_ZIP_LEVEL) })
        .large_file(f.size() >= u32::MAX as u64 - (1 << 20));
    zw.start_file(path, o)?;
    let mut buf = vec![0u8; 1 << 20];
    loop {
        progress.check()?;
        let n = f.read(&mut buf)?;
        if n == 0 {
            return Ok(());
        }
        zw.write_all(&buf[..n])?;
    }
}

const EXTENDED_TIMESTAMP: u16 = 0x5455;
const NTFS_TIMES: u16 = 0x000a;
/// Info-ZIP's first Unix field, which ditto writes.
const OLD_UNIX_TIMES: u16 = 0x5855;

/// The (id, data) fields of an extra block as the zip crate writes it out
/// from the fields it parsed, so each is whole.
fn extra_fields(mut b: &[u8]) -> Vec<(u16, &[u8])> {
    let mut out = Vec::new();
    while b.len() >= 4 {
        let id = u16::from_le_bytes([b[0], b[1]]);
        let len = u16::from_le_bytes([b[2], b[3]]) as usize;
        let data = b.get(4..4 + len).expect("the zip crate writes whole extra fields");
        out.push((id, data));
        b = &b[4 + len..];
    }
    out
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
