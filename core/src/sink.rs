//! Writing extracted entries safely into a destination folder.
//!
//! Invariants enforced here, for every backend that writes through `Sink`:
//! - no entry is written outside `root` (no `..`, no absolute paths, symlinks
//!   are created last and only when their target stays inside `root`);
//! - no existing file is overwritten: `root` is a fresh folder owned by the
//!   caller, and two entries mapping to the same name is an error;
//! - every created item carries the archive's quarantine attribute.
use std::collections::HashSet;
use std::ffi::CString;
use std::fs::{self, OpenOptions};
use std::io::{self, Read, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Component, Path, PathBuf};
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, Instant};

use filetime::FileTime;

use crate::error::{ArcError, Result};

const QUARANTINE: &str = "com.apple.quarantine";

/// Progress reporting with cancellation. The callback returns `false` to cancel.
pub struct Progress<'a> {
    total: u64,
    done: AtomicU64,
    cancelled: AtomicBool,
    last: Mutex<Instant>,
    cb: &'a (dyn Fn(u64, u64) -> bool + Sync),
}

impl<'a> Progress<'a> {
    pub fn new(total: u64, cb: &'a (dyn Fn(u64, u64) -> bool + Sync)) -> Self {
        Progress {
            total,
            done: AtomicU64::new(0),
            cancelled: AtomicBool::new(false),
            last: Mutex::new(Instant::now() - Duration::from_secs(1)),
            cb,
        }
    }

    /// Record `n` more bytes. Calls back at most every 30 ms (and once at the end
    /// via `finish`); fails with `Cancelled` once the callback has asked to stop.
    pub fn add(&self, n: u64) -> Result<()> {
        let done = self.done.fetch_add(n, Ordering::Relaxed) + n;
        self.tick(done, false)
    }

    /// Report an absolute position (used by backends that only know a fraction).
    pub fn set(&self, done: u64) -> Result<()> {
        self.done.store(done, Ordering::Relaxed);
        self.tick(done, false)
    }

    pub fn finish(&self) -> Result<()> {
        self.tick(self.total, true)
    }

    pub fn check(&self) -> Result<()> {
        if self.cancelled.load(Ordering::Relaxed) { Err(ArcError::Cancelled) } else { Ok(()) }
    }

    fn tick(&self, done: u64, force: bool) -> Result<()> {
        self.check()?;
        let call = {
            let mut last = self.last.lock().expect("progress lock");
            if force || last.elapsed() >= Duration::from_millis(30) {
                *last = Instant::now();
                true
            } else {
                false
            }
        };
        if call && !(self.cb)(done.min(self.total), self.total) {
            self.cancelled.store(true, Ordering::Relaxed);
            return Err(ArcError::Cancelled);
        }
        Ok(())
    }
}

/// Turn an archive path into a relative path below the root, or refuse it.
pub fn safe_relative(path: &str) -> Result<PathBuf> {
    if path.starts_with('/') || path.contains('\0') {
        return Err(ArcError::UnsafePath(path.to_owned()));
    }
    let mut out = PathBuf::new();
    for c in Path::new(path).components() {
        match c {
            Component::Normal(p) => out.push(p),
            Component::CurDir => {}
            _ => return Err(ArcError::UnsafePath(path.to_owned())),
        }
    }
    if out.as_os_str().is_empty() {
        return Err(ArcError::UnsafePath(path.to_owned()));
    }
    Ok(out)
}

pub struct Sink {
    root: PathBuf,
    /// Testing: everything is checked as when extracting, nothing is written.
    discard: bool,
    quarantine: Option<Vec<u8>>,
    /// Lower-cased relative paths already created (APFS is case-insensitive).
    seen: Mutex<HashSet<String>>,
    symlinks: Mutex<Vec<(PathBuf, String)>>,
}

impl Sink {
    pub fn new(root: &Path, quarantine_from: Option<&str>) -> Result<Self> {
        let quarantine = match quarantine_from {
            Some(p) => get_xattr(Path::new(p), QUARANTINE)?,
            None => None,
        };
        Ok(Sink {
            root: root.to_owned(),
            discard: false,
            quarantine,
            seen: Mutex::new(HashSet::new()),
            symlinks: Mutex::new(Vec::new()),
        })
    }

    /// For testing an archive: sizes are checked as when extracting, and
    /// the data goes nowhere.
    pub fn discard() -> Self {
        Sink {
            root: PathBuf::new(),
            discard: true,
            quarantine: None,
            seen: Mutex::new(HashSet::new()),
            symlinks: Mutex::new(Vec::new()),
        }
    }

    fn claim(&self, rel: &Path, allow_existing_dir: bool) -> Result<PathBuf> {
        let key = rel.to_string_lossy().to_lowercase();
        let fresh = self.seen.lock().expect("seen lock").insert(key);
        if !fresh && !allow_existing_dir {
            return Err(ArcError::NameCollision(rel.to_string_lossy().into_owned()));
        }
        Ok(self.root.join(rel))
    }

    fn mark(&self, p: &Path) -> Result<()> {
        if let Some(q) = &self.quarantine {
            set_xattr(p, QUARANTINE, q)?;
        }
        Ok(())
    }

    /// Create `dir` and its missing parents under `root`, marking each folder
    /// this call creates, so folders that exist only as parents of entries
    /// carry the quarantine too. Parallel workers may race to create the
    /// same folder; the one whose create_dir succeeds marks it.
    fn make_dirs(&self, dir: &Path) -> Result<()> {
        let rel = dir.strip_prefix(&self.root).expect("paths are joined onto root");
        let mut cur = self.root.clone();
        for c in rel.components() {
            cur.push(c);
            match fs::create_dir(&cur) {
                Ok(()) => self.mark(&cur)?,
                Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {}
                Err(e) => return Err(e.into()),
            }
        }
        Ok(())
    }

    pub fn dir(&self, rel: &Path, mtime: Option<FileTime>) -> Result<()> {
        if self.discard {
            return Ok(());
        }
        let p = self.claim(rel, true)?;
        self.make_dirs(&p)?;
        // An entry for a folder created earlier as a parent: mark it anyway.
        self.mark(&p)?;
        if let Some(t) = mtime {
            filetime::set_file_mtime(&p, t)?;
        }
        Ok(())
    }

    /// Write one file from `data`, which must yield exactly `size` bytes.
    pub fn file(
        &self,
        rel: &Path,
        data: &mut dyn Read,
        size: u64,
        mode: Option<u32>,
        mtime: Option<FileTime>,
        progress: &Progress,
    ) -> Result<()> {
        let mut out = self.create(rel, Some(size), mode, mtime)?;
        if size >= OVERLAP_MIN {
            return write_overlapped(data, out, progress);
        }
        let mut buf = vec![0u8; 256 * 1024];
        loop {
            let n = data.read(&mut buf).map_err(read_error)?;
            if n == 0 {
                break;
            }
            out.write(&buf[..n])?;
            progress.add(n as u64)?;
        }
        out.finish()
    }

    /// Start a file whose data the backend pushes in with `FileOut::write`.
    /// `size` is the size the archive declares; `None` when the format does
    /// not record it (a bare .bz2 or .gz stream, or a .zst one whose frames
    /// do not all record it), which leaves the output unbounded: the
    /// backend then watches free space itself (`FileOut::is_unbounded`).
    pub fn create(&self, rel: &Path, size: Option<u64>, mode: Option<u32>, mtime: Option<FileTime>) -> Result<FileOut<'_>> {
        if self.discard {
            let f = OpenOptions::new().write(true).open("/dev/null")?;
            return Ok(FileOut { sink: self, f, path: PathBuf::new(), rel: rel.to_owned(), size, written: 0, mode, mtime });
        }
        let path = self.claim(rel, false)?;
        self.make_dirs(path.parent().expect("an entry path has a parent: root"))?;
        let f = OpenOptions::new()
            .write(true)
            .create_new(true)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&path)?;
        Ok(FileOut { sink: self, f, path, rel: rel.to_owned(), size, written: 0, mode, mtime })
    }

    /// Takes away the partial file a damaged entry left at `rel`.
    pub fn remove(&self, rel: &Path) -> Result<()> {
        Ok(fs::remove_file(self.root.join(rel))?)
    }

    /// Record a symlink; it is created by `finish` after every regular file.
    /// A link to /Applications, which installer disk images carry for
    /// dragging the app onto, is not part of what they hold: left out.
    pub fn symlink(&self, rel: &Path, target: String) -> Result<()> {
        if self.discard || target.trim_end_matches('/') == "/Applications" {
            return Ok(());
        }
        let rel = self.claim(rel, false)?.strip_prefix(&self.root).expect("under root").to_owned();
        let escapes = target.starts_with('/') || {
            let mut depth: i64 = rel.components().count() as i64 - 1;
            let mut out = false;
            for c in Path::new(&target).components() {
                match c {
                    Component::ParentDir => depth -= 1,
                    Component::Normal(_) => depth += 1,
                    _ => {}
                }
                if depth < 0 {
                    out = true;
                    break;
                }
            }
            out
        };
        if escapes {
            return Err(ArcError::UnsafePath(format!("{} -> {target}", rel.display())));
        }
        self.symlinks.lock().expect("symlink lock").push((rel, target));
        Ok(())
    }

    pub fn finish(self) -> Result<()> {
        let links = std::mem::take(&mut *self.symlinks.lock().expect("symlink lock"));
        for (rel, target) in links {
            let p = self.root.join(&rel);
            self.make_dirs(p.parent().expect("an entry path has a parent: root"))?;
            std::os::unix::fs::symlink(&target, &p)?;
        }
        Ok(())
    }
}

/// A file being written through `Sink::create`. Dropping it without
/// `finish` leaves a partial file, which the caller's staging folder
/// cleanup removes.
pub struct FileOut<'s> {
    sink: &'s Sink,
    f: fs::File,
    path: PathBuf,
    rel: PathBuf,
    size: Option<u64>,
    written: u64,
    mode: Option<u32>,
    mtime: Option<FileTime>,
}

impl FileOut<'_> {
    /// The archive declares no size for this file.
    pub fn is_unbounded(&self) -> bool {
        self.size.is_none()
    }

    pub fn write(&mut self, data: &[u8]) -> Result<()> {
        self.written += data.len() as u64;
        // Declared size bounds the output: guards against decompression bombs
        // whose headers understate the real size.
        if let Some(size) = self.size {
            if self.written > size {
                return Err(ArcError::Damaged(format!(
                    "{}: more data than the declared {size} bytes", self.rel.display())));
            }
        }
        self.f.write_all(data)?;
        Ok(())
    }

    /// Takes away the file: its entry turned out damaged.
    pub fn discard(self) -> Result<()> {
        if self.sink.discard { Ok(()) } else { self.sink.remove(&self.rel) }
    }

    pub fn finish(self) -> Result<()> {
        if let Some(size) = self.size {
            if self.written != size {
                return Err(ArcError::Truncated(format!(
                    "{}: {} of {size} bytes", self.rel.display(), self.written)));
            }
        }
        if self.sink.discard {
            return Ok(());
        }
        if let Some(m) = self.mode {
            // Keep permission bits only; never setuid/setgid/sticky from an archive.
            self.f.set_permissions(fs::Permissions::from_mode(m & 0o777))?;
        }
        drop(self.f);
        self.sink.mark(&self.path)?;
        if let Some(t) = self.mtime {
            filetime::set_file_mtime(&self.path, t)?;
        }
        Ok(())
    }
}

/// Files at least this large are decoded and written on two threads.
const OVERLAP_MIN: u64 = 64 << 20;
const OVERLAP_CHUNK: usize = 1 << 20;

/// Decode on this thread while another writes. One entry's decode is
/// single-threaded, so for a large file the write time would otherwise add
/// to it in full; overlapped, the slower of the two sets the pace.
fn write_overlapped(data: &mut dyn Read, out: FileOut<'_>, progress: &Progress) -> Result<()> {
    std::thread::scope(|s| {
        let (tx, rx) = std::sync::mpsc::sync_channel::<Vec<u8>>(4);
        let writer = s.spawn(move || -> Result<FileOut<'_>> {
            let mut out = out;
            for chunk in rx {
                out.write(&chunk)?;
            }
            Ok(out)
        });
        let decoded = (|| -> Result<()> {
            loop {
                let mut chunk = vec![0u8; OVERLAP_CHUNK];
                let mut filled = 0;
                while filled < chunk.len() {
                    let n = data.read(&mut chunk[filled..]).map_err(read_error)?;
                    if n == 0 {
                        break;
                    }
                    filled += n;
                }
                if filled == 0 {
                    return Ok(());
                }
                chunk.truncate(filled);
                progress.add(filled as u64)?;
                // A closed channel means the writer failed; its error is
                // collected below.
                if tx.send(chunk).is_err() {
                    return Ok(());
                }
            }
        })();
        drop(tx);
        let written = writer.join().expect("writer thread panicked");
        // A write error is what closed the channel, so it is reported first.
        let out = written?;
        decoded?;
        out.finish()
    })
}

/// A modification time stored in whole seconds (ZIP's DOS time, a tar
/// header): the formats that keep finer times pass a FileTime directly.
pub fn whole_seconds(secs: i64) -> FileTime {
    FileTime::from_unix_time(secs, 0)
}

pub(crate) fn read_error(e: io::Error) -> ArcError {
    if e.kind() == io::ErrorKind::UnexpectedEof {
        ArcError::Truncated(e.to_string())
    } else if e.raw_os_error().is_some() {
        // The disk, not the data on it.
        e.into()
    } else {
        ArcError::Damaged(e.to_string())
    }
}

pub fn get_xattr(p: &Path, name: &str) -> Result<Option<Vec<u8>>> {
    let cp = CString::new(p.as_os_str().as_bytes()).map_err(ArcError::other)?;
    let cn = CString::new(name).expect("static name");
    // SAFETY: valid NUL-terminated strings; buffer length matches the pointer.
    let len = unsafe { libc::getxattr(cp.as_ptr(), cn.as_ptr(), std::ptr::null_mut(), 0, 0, 0) };
    if len < 0 {
        let e = io::Error::last_os_error();
        return if e.raw_os_error() == Some(libc::ENOATTR) { Ok(None) } else { Err(e.into()) };
    }
    let mut buf = vec![0u8; len as usize];
    let got = unsafe {
        libc::getxattr(cp.as_ptr(), cn.as_ptr(), buf.as_mut_ptr().cast(), buf.len(), 0, 0)
    };
    if got < 0 {
        return Err(io::Error::last_os_error().into());
    }
    buf.truncate(got as usize);
    Ok(Some(buf))
}

pub fn set_xattr(p: &Path, name: &str, value: &[u8]) -> Result<()> {
    let cp = CString::new(p.as_os_str().as_bytes()).map_err(ArcError::other)?;
    let cn = CString::new(name).expect("static name");
    // SAFETY: valid NUL-terminated strings; value pointer/length pair is valid.
    let r = unsafe {
        libc::setxattr(cp.as_ptr(), cn.as_ptr(), value.as_ptr().cast(), value.len(), 0,
                       libc::XATTR_NOFOLLOW)
    };
    if r < 0 { Err(io::Error::last_os_error().into()) } else { Ok(()) }
}

/// Fail early when the destination volume cannot hold `needed` bytes.
pub fn ensure_space(dir: &Path, needed: u64) -> Result<()> {
    if needed > free_space(dir)? { Err(ArcError::DiskFull) } else { Ok(()) }
}

/// Bytes available to this user on the volume holding `dir`. APFS purgeable
/// space is not counted, so Finder may show more.
pub fn free_space(dir: &Path) -> Result<u64> {
    let cp = CString::new(dir.as_os_str().as_bytes()).map_err(ArcError::other)?;
    // SAFETY: statfs fills the zeroed struct; path is NUL-terminated.
    let mut st: libc::statfs = unsafe { std::mem::zeroed() };
    if unsafe { libc::statfs(cp.as_ptr(), &mut st) } != 0 {
        return Err(io::Error::last_os_error().into());
    }
    Ok(st.f_bavail as u64 * st.f_bsize as u64)
}

/// Free space is read again after this many bytes of unknown-size output.
const SPACE_CHECK_EVERY: u64 = 64 << 20;

/// Follows the files whose size the archive does not declare, which nothing
/// checked before writing (see `ExtractRequest::space_floor`).
pub(crate) struct SpaceWatch<'a> {
    dest: &'a Path,
    floor: Option<u64>,
    /// `None`: reaching the floor ends the extraction with DiskFull.
    ask: Option<&'a (dyn Fn(u64) -> bool + Sync)>,
    /// Bytes written since free space was last read; whether the user was asked.
    state: Mutex<(u64, bool)>,
}

impl<'a> SpaceWatch<'a> {
    pub(crate) fn new(dest: &'a Path, floor: Option<u64>, ask: Option<&'a (dyn Fn(u64) -> bool + Sync)>) -> Self {
        SpaceWatch { dest, floor, ask, state: Mutex::new((0, false)) }
    }

    pub(crate) fn wrote(&self, n: u64) -> Result<()> {
        let Some(floor) = self.floor else { return Ok(()) };
        let mut st = self.state.lock().expect("space lock");
        // Asked once per extraction: after a yes, a full disk ends it with DiskFull.
        if st.1 {
            return Ok(());
        }
        st.0 += n;
        if st.0 < SPACE_CHECK_EVERY {
            return Ok(());
        }
        st.0 = 0;
        let free = free_space(self.dest)?;
        if free >= floor {
            return Ok(());
        }
        let Some(ask) = self.ask else { return Err(ArcError::DiskFull) };
        st.1 = true;
        if ask(free) { Ok(()) } else { Err(ArcError::Cancelled) }
    }
}

/// Apply the quarantine attribute to everything below `root` (for backends
/// that write through an external tool instead of `Sink`).
#[cfg(test)]
mod tests {
    use super::*;

    fn quiet() -> impl Fn(u64, u64) -> bool + Sync {
        |_, _| true
    }

    #[test]
    fn overlapped_write_keeps_every_byte() {
        let dir = tempfile::tempdir().expect("tempdir");
        let data: Vec<u8> = (0..OVERLAP_MIN as usize + 12345).map(|i| (i * 31 % 251) as u8).collect();
        let cb = quiet();
        let progress = Progress::new(data.len() as u64, &cb);
        let sink = Sink::new(dir.path(), None).expect("sink");
        sink.file(Path::new("big.bin"), &mut data.as_slice(), data.len() as u64, None, None, &progress)
            .expect("write");
        assert_eq!(fs::read(dir.path().join("big.bin")).expect("read back"), data);
    }

    #[test]
    fn overlapped_write_rejects_more_than_declared() {
        let dir = tempfile::tempdir().expect("tempdir");
        let data = vec![7u8; OVERLAP_MIN as usize + 1];
        let cb = quiet();
        let progress = Progress::new(data.len() as u64, &cb);
        let sink = Sink::new(dir.path(), None).expect("sink");
        let r = sink.file(Path::new("big.bin"), &mut data.as_slice(), OVERLAP_MIN, None, None, &progress);
        assert!(matches!(r, Err(ArcError::Damaged(m)) if m.contains("more data than the declared")));
    }
}
