//! 7z, RAR, byte splits (.001) and every other format 7-Zip reads, through
//! 7-Zip's own format library with the arc7 shim linked in
//! (`lib7zarc.dylib`, built by vendor/7zip/build-lib.sh; see
//! vendor/7zip/shim/arc7.h). The library is loaded at runtime from the
//! path the app sets, so it stays a separately replaceable LGPL component.
//!
//! 7-Zip reports most failures outside the call's HRESULT, so this module
//! classifies them from what the shim records: whether a password was
//! asked for, per-item operation results, the archive's error flags and
//! missing volumes (experiments/7z-dylib-spike/README.md).
use std::collections::{HashMap, HashSet};
use std::ffi::{c_char, c_void, CStr, CString};
use std::os::unix::ffi::OsStrExt;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};

use crate::error::{ArcError, Result};
use crate::model::{ArchiveInfo, Entry, ExtractRequest};
use crate::select::{plan, Planned};
use crate::sink::{ensure_space, FileOut, Progress, Sink};

// ---------------------------------------------------------------------------
// The shim's C interface (vendor/7zip/shim/arc7.h)

#[repr(C)]
struct Status {
    hresult: i32,
    password_asked: i32,
    error_flags: u32,
    missing_volume: [c_char; 512],
    format: [c_char; 32],
    inner_format: [c_char; 32],
    message: [c_char; 256],
}

#[repr(C)]
struct Item {
    path: *const c_char,
    symlink: *const c_char,
    hardlink: *const c_char,
    size: u64,
    pack_size: u64,
    mtime: i64,
    posix_mode: u32,
    size_defined: u8,
    pack_size_defined: u8,
    mtime_defined: u8,
    posix_mode_defined: u8,
    is_dir: u8,
    encrypted: u8,
}

#[repr(C)]
struct Callbacks {
    ctx: *mut c_void,
    progress: extern "C" fn(*mut c_void, u64, u64) -> i32,
    begin: extern "C" fn(*mut c_void, u32) -> i32,
    write: extern "C" fn(*mut c_void, *const u8, usize) -> i32,
    end: extern "C" fn(*mut c_void, u32, i32, i32) -> i32,
}

type OpenFn = unsafe extern "C" fn(*const c_char, *const c_char, *mut *mut c_void, *mut Status) -> i32;
type CountFn = unsafe extern "C" fn(*const c_void) -> u32;
type ItemFn = unsafe extern "C" fn(*const c_void, u32, *mut Item) -> i32;
type ExtractFn =
    unsafe extern "C" fn(*mut c_void, *const u32, u32, *const c_char, *const Callbacks, *mut Status) -> i32;
type CloseFn = unsafe extern "C" fn(*mut c_void);

struct Lib {
    path: PathBuf,
    open: OpenFn,
    count: CountFn,
    item: ItemFn,
    extract: ExtractFn,
    close: CloseFn,
}

static LIB: OnceLock<Lib> = OnceLock::new();

fn dlerror() -> String {
    // SAFETY: dlerror returns NULL or a NUL-terminated string owned by libdl.
    let e = unsafe { libc::dlerror() };
    if e.is_null() {
        "unknown dlopen error".into()
    } else {
        unsafe { CStr::from_ptr(e) }.to_string_lossy().into_owned()
    }
}

/// Load the 7-Zip library. Called once at startup; loading a second,
/// different library is a programming error.
pub fn load_library(path: &Path) -> Result<()> {
    if let Some(lib) = LIB.get() {
        assert_eq!(lib.path, path, "7-Zip library loaded twice from different paths");
        return Ok(());
    }
    let c = CString::new(path.as_os_str().as_bytes()).map_err(ArcError::other)?;
    // SAFETY: c is a valid path string; the handle is kept for the process lifetime.
    let h = unsafe { libc::dlopen(c.as_ptr(), libc::RTLD_NOW | libc::RTLD_LOCAL) };
    if h.is_null() {
        return Err(ArcError::Other(format!("cannot load {}: {}", path.display(), dlerror())));
    }
    let sym = |name: &str| -> Result<*mut c_void> {
        let n = CString::new(name).expect("symbol name");
        // SAFETY: h is a live handle from dlopen.
        let p = unsafe { libc::dlsym(h, n.as_ptr()) };
        if p.is_null() {
            Err(ArcError::Other(format!("{name} missing from {}: {}", path.display(), dlerror())))
        } else {
            Ok(p)
        }
    };
    // SAFETY: each symbol is the arc7.h function of the matching signature.
    let lib = unsafe {
        Lib {
            path: path.to_owned(),
            open: std::mem::transmute::<*mut c_void, OpenFn>(sym("arc7_open")?),
            count: std::mem::transmute::<*mut c_void, CountFn>(sym("arc7_count")?),
            item: std::mem::transmute::<*mut c_void, ItemFn>(sym("arc7_item_info")?),
            extract: std::mem::transmute::<*mut c_void, ExtractFn>(sym("arc7_extract")?),
            close: std::mem::transmute::<*mut c_void, CloseFn>(sym("arc7_close")?),
        }
    };
    if LIB.set(lib).is_err() {
        // Another thread loaded it first; it must have been the same library.
        assert_eq!(LIB.get().expect("set").path, path, "7-Zip library loaded twice from different paths");
    }
    Ok(())
}

fn lib() -> Result<&'static Lib> {
    LIB.get().ok_or_else(|| ArcError::Other("7-Zip library not loaded".into()))
}

// ---------------------------------------------------------------------------
// 7-Zip constants (CPP/7zip/PropID.h, Archive/IArchive.h)

const S_OK: i32 = 0;
const S_FALSE: i32 = 1;
const E_ABORT: i32 = 0x8000_4004_u32 as i32;

const FLAG_IS_NOT_ARC: u32 = 1 << 0;
const FLAG_UNCONFIRMED_START: u32 = 1 << 4;
const FLAG_UNEXPECTED_END: u32 = 1 << 5;
const FLAG_DATA_AFTER_END: u32 = 1 << 6;

const ASK_EXTRACT: i32 = 0;
const ASK_SKIP: i32 = 2;

const OP_OK: i32 = 0;
const OP_DATA_ERROR: i32 = 2;
const OP_CRC_ERROR: i32 = 3;
const OP_UNAVAILABLE: i32 = 4;
const OP_UNEXPECTED_END: i32 = 5;
const OP_WRONG_PASSWORD: i32 = 9;

const S_IFMT: u32 = 0o170000;
const S_IFDIR: u32 = 0o040000;
const S_IFLNK: u32 = 0o120000;

fn cstr(buf: &[c_char]) -> String {
    // SAFETY: the shim always NUL-terminates these fixed buffers.
    unsafe { CStr::from_ptr(buf.as_ptr()) }.to_string_lossy().into_owned()
}

fn opt_cstr(p: *const c_char) -> Option<String> {
    // SAFETY: the shim's strings live until arc7_close.
    (!p.is_null()).then(|| unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned())
}

fn new_status() -> Status {
    // SAFETY: Status is plain data; all-zero is its empty state.
    unsafe { std::mem::zeroed() }
}

fn describe(st: &Status) -> String {
    format!(
        "7-Zip: hresult {:#010x}, error flags {:#x}, format {:?}",
        st.hresult as u32,
        st.error_flags,
        cstr(&st.format)
    )
}

/// Error flags that mean the archive is damaged. Data after the end and an
/// unconfirmed start are 7-Zip's warnings about extra bytes around an
/// intact archive; extraction is unaffected, so they are not failures.
fn damage(flags: u32) -> u32 {
    flags & !(FLAG_DATA_AFTER_END | FLAG_UNCONFIRMED_START)
}

fn is_split(st: &Status) -> bool {
    cstr(&st.format) == "Split"
}

fn classify_open(st: &Status, had_password: bool) -> ArcError {
    let message = cstr(&st.message);
    if !message.is_empty() {
        return ArcError::Other(message);
    }
    let missing = cstr(&st.missing_volume);
    if !missing.is_empty() && !is_split(st) {
        return ArcError::MissingVolume(missing);
    }
    if st.password_asked != 0 {
        if st.hresult == E_ABORT && !had_password {
            return ArcError::NeedPassword;
        }
        if had_password {
            return ArcError::WrongPassword;
        }
    }
    if damage(st.error_flags) & FLAG_UNEXPECTED_END != 0 {
        // A split that ends early is short of its next part, which the
        // Split handler looked for and did not find.
        if is_split(st) && !missing.is_empty() {
            return ArcError::MissingVolume(missing);
        }
        return ArcError::Truncated(describe(st));
    }
    if st.hresult == S_FALSE && damage(st.error_flags) == FLAG_IS_NOT_ARC {
        return ArcError::Unsupported(describe(st));
    }
    ArcError::Other(describe(st))
}

// ---------------------------------------------------------------------------
// Backend

struct Meta {
    path: String,
    is_dir: bool,
    size: Option<u64>,
    mtime: Option<i64>,
    mode: Option<u32>,
    encrypted: bool,
    symlink: Option<String>,
    hardlink: Option<String>,
}

pub struct SevenBackend {
    handle: *mut c_void,
    format: String,
    entries: Vec<Entry>,
    metas: Vec<Meta>,
    password: Option<String>,
}

// The handle moves between threads with its owner; the app never uses one
// archive from two threads at once (Engine.swift's ArchiveHandle lock).
unsafe impl Send for SevenBackend {}

impl Drop for SevenBackend {
    fn drop(&mut self) {
        let lib = LIB.get().expect("a SevenBackend exists only after the library loaded");
        // SAFETY: handle came from arc7_open and is closed exactly once.
        unsafe { (lib.close)(self.handle) };
    }
}

/// Name for an item the format stores without one (a bare .xz stream):
/// the archive's file name without its last extension, as 7-Zip does.
fn unnamed(archive: &Path) -> Result<String> {
    archive
        .file_stem()
        .map(|s| s.to_string_lossy().into_owned())
        .ok_or_else(|| ArcError::Other(format!("{} has no file name", archive.display())))
}

impl SevenBackend {
    pub fn open(path: &Path, password: Option<&str>) -> Result<Self> {
        let lib = lib()?;
        let cpath = CString::new(path.as_os_str().as_bytes()).map_err(ArcError::other)?;
        let cpw = password.map(CString::new).transpose().map_err(ArcError::other)?;
        let mut handle: *mut c_void = std::ptr::null_mut();
        let mut st = new_status();
        // SAFETY: valid strings and out-pointers; see arc7.h.
        let rc = unsafe {
            (lib.open)(cpath.as_ptr(), cpw.as_ref().map_or(std::ptr::null(), |c| c.as_ptr()), &mut handle, &mut st)
        };
        if rc != 0 {
            return Err(classify_open(&st, password.is_some()));
        }
        let inner = cstr(&st.inner_format);
        let mut backend = SevenBackend {
            handle,
            format: if inner.is_empty() { cstr(&st.format) } else { inner }.to_lowercase(),
            entries: Vec::new(),
            metas: Vec::new(),
            password: password.map(str::to_owned),
        };
        // Opened, but 7-Zip noticed damage or a missing volume on the way:
        // the item list is incomplete, so this is an error, not an archive.
        if (!cstr(&st.missing_volume).is_empty() && !is_split(&st)) || damage(st.error_flags) != 0 {
            return Err(classify_open(&st, password.is_some()));
        }
        // SAFETY: handle is open.
        let n = unsafe { (lib.count)(handle) };
        for i in 0..n {
            // SAFETY: Item is plain data; the shim fills it.
            let mut it: Item = unsafe { std::mem::zeroed() };
            if unsafe { (lib.item)(handle, i, &mut it) } != 0 {
                return Err(ArcError::Other(format!("7-Zip: no item {i} of {n}")));
            }
            let raw = opt_cstr(it.path).ok_or_else(|| ArcError::Other(format!("7-Zip: item {i} has no path")))?;
            let mut p = raw.replace('\\', "/").trim_matches('/').to_owned();
            if p.is_empty() {
                p = unnamed(path)?;
            }
            let mode = (it.posix_mode_defined != 0).then_some(it.posix_mode);
            let is_dir = it.is_dir != 0 || mode.is_some_and(|m| m & S_IFMT == S_IFDIR);
            let size = if is_dir { Some(0) } else { (it.size_defined != 0).then_some(it.size) };
            let mtime = (it.mtime_defined != 0).then_some(it.mtime);
            backend.entries.push(Entry {
                index: i,
                path: p.clone(),
                is_dir,
                size,
                // Unrecorded for all but the first entry of a solid block.
                packed_size: if it.pack_size_defined != 0 { it.pack_size } else { 0 },
                mtime,
                encrypted: it.encrypted != 0,
            });
            backend.metas.push(Meta {
                path: p,
                is_dir,
                size,
                mtime,
                mode,
                encrypted: it.encrypted != 0,
                symlink: opt_cstr(it.symlink),
                hardlink: opt_cstr(it.hardlink).map(|t| t.replace('\\', "/").trim_matches('/').to_owned()),
            });
        }
        Ok(backend)
    }

    pub fn info(&self) -> ArchiveInfo {
        ArchiveInfo {
            format: self.format.clone(),
            needs_password: self.entries.iter().any(|e| e.encrypted),
            total_size: self.entries.iter().filter(|e| !e.is_dir).map(|e| e.size).sum(),
            entries: self.entries.clone(),
            encoding: None,
        }
    }

    pub fn extract(&mut self, req: &ExtractRequest, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<()> {
        let lib = lib()?;
        let Planned { items, total } = plan(&self.entries, req)?;
        let dest = Path::new(&req.dest);
        // Entries of unknown size (bare .bz2/.zst streams) cannot be checked
        // ahead; a full disk then surfaces as DiskFull while writing.
        ensure_space(dest, total)?;
        let password = req.password.as_deref().or(self.password.as_deref());
        if password.is_none() && items.iter().any(|(i, _)| self.metas[*i as usize].encrypted) {
            return Err(ArcError::NeedPassword);
        }
        // Progress is 7-Zip's own count of bytes decoded out of the bytes it
        // must decode (which includes solid-block data ahead of the wanted
        // entries), reported as a fraction.
        let progress = Progress::new(PROGRESS_SCALE, cb);
        let sink = Sink::new(dest, req.quarantine_from.as_deref())?;
        let mut wanted: HashMap<u32, PathBuf> = items.into_iter().collect();
        // A hard link's data lives in its target entry. When the target was
        // not requested, it is decoded anyway and written under the link's
        // own name; other links to it then point at that file.
        let index_of: HashMap<&str, u32> =
            self.metas.iter().enumerate().map(|(i, m)| (m.path.as_str(), i as u32)).collect();
        let mut links: Vec<u32> = wanted.keys().copied().filter(|i| self.metas[*i as usize].hardlink.is_some()).collect();
        links.sort_unstable();
        let mut link_targets = HashMap::new();
        for i in links {
            let target = self.metas[i as usize].hardlink.as_deref().expect("filtered on hardlink");
            let ti = *index_of.get(target).ok_or_else(|| {
                ArcError::Other(format!("{}: hard link to {target}, which is not in the archive", self.metas[i as usize].path))
            })?;
            link_targets.insert(i, ti);
            if !wanted.contains_key(&ti) {
                let rel = wanted[&i].clone();
                wanted.insert(ti, rel);
            }
        }
        let mut indices: Vec<u32> = wanted.keys().copied().collect();
        indices.sort_unstable();
        let ctx = ExtractCtx {
            metas: &self.metas,
            link_targets,
            wanted,
            sink: &sink,
            progress: &progress,
            current: Mutex::new(Current::Idle),
            failure: Mutex::new(None),
            item_errors: Mutex::new(Vec::new()),
            done: Mutex::new(Vec::new()),
            hardlinks: Mutex::new(Vec::new()),
            no_data: Mutex::new(HashSet::new()),
        };
        let callbacks = Callbacks {
            ctx: &ctx as *const ExtractCtx as *mut c_void,
            progress: on_progress,
            begin: on_begin,
            write: on_write,
            end: on_end,
        };
        let cpw = password.map(CString::new).transpose().map_err(ArcError::other)?;
        let mut st = new_status();
        // The return code repeats st.hresult, which classify_extract reads.
        // SAFETY: handle is open; ctx outlives the call; the shim calls the
        // callbacks only during it.
        unsafe {
            (lib.extract)(
                self.handle,
                indices.as_ptr(),
                indices.len() as u32,
                cpw.as_ref().map_or(std::ptr::null(), |c| c.as_ptr()),
                &callbacks,
                &mut st,
            )
        };
        // One owner per error: a failure raised in our callbacks (disk,
        // unsafe path, cancel) is what stopped 7-Zip, so it comes first.
        if let Some(e) = ctx.failure.lock().expect("failure lock").take() {
            return Err(e);
        }
        self.classify_extract(&st, password.is_some(), &ctx)?;
        let ExtractCtx { done, hardlinks, .. } = ctx;
        let done = done.into_inner().expect("done lock");
        if done.len() != indices.len() {
            let missing: Vec<&str> = indices
                .iter()
                .filter(|i| !done.contains(i))
                .map(|i| self.metas[*i as usize].path.as_str())
                .take(3)
                .collect();
            return Err(ArcError::Other(format!(
                "7-Zip did not deliver {} of the requested entries, e.g. {missing:?}",
                indices.len() - done.len()
            )));
        }
        sink.finish()?;
        // Hard links point at files written above; both ends are inside dest.
        for (rel, target) in hardlinks.into_inner().expect("hardlink lock") {
            std::fs::hard_link(dest.join(&target), dest.join(&rel))?;
        }
        progress.finish()
    }

    fn classify_extract(&self, st: &Status, had_password: bool, ctx: &ExtractCtx) -> Result<()> {
        let message = cstr(&st.message);
        if !message.is_empty() {
            return Err(ArcError::Other(message));
        }
        if st.hresult == E_ABORT && st.password_asked != 0 && !had_password {
            return Err(ArcError::NeedPassword);
        }
        if st.hresult != S_OK {
            return Err(ArcError::Other(describe(st)));
        }
        let errors = ctx.item_errors.lock().expect("item errors lock");
        for &(i, op) in errors.iter() {
            let m = &self.metas[i as usize];
            // 7z reports a wrong password as a data or CRC error on the
            // encrypted entry; RAR5 reports it directly.
            if op == OP_WRONG_PASSWORD || (m.encrypted && (op == OP_DATA_ERROR || op == OP_CRC_ERROR)) {
                return Err(if had_password { ArcError::WrongPassword } else { ArcError::NeedPassword });
            }
        }
        if let Some(&(i, op)) = errors.first() {
            let path = &self.metas[i as usize].path;
            return Err(match op {
                OP_UNEXPECTED_END | OP_UNAVAILABLE => ArcError::Truncated(format!("{path}: operation result {op}")),
                _ => ArcError::Other(format!("{path}: 7-Zip operation result {op}")),
            });
        }
        if damage(st.error_flags) & FLAG_UNEXPECTED_END != 0 {
            return Err(ArcError::Truncated(describe(st)));
        }
        if damage(st.error_flags) != 0 {
            return Err(ArcError::Other(describe(st)));
        }
        Ok(())
    }
}

const PROGRESS_SCALE: u64 = 1 << 20;

// ---------------------------------------------------------------------------
// Extraction callbacks. 7-Zip calls begin/write/end on the extracting
// thread and progress on its decoder threads too; everything they share
// is behind a Mutex or inside the thread-safe Progress.

enum Current<'s> {
    Idle,
    File(FileOut<'s>),
    /// A symlink whose target arrives as the entry's data.
    LinkData(PathBuf, Vec<u8>),
    /// Directory, hard link, or symlink whose target came as a property.
    NoData,
}

struct ExtractCtx<'a> {
    metas: &'a [Meta],
    /// Hard-link entry -> the entry holding its data.
    link_targets: HashMap<u32, u32>,
    /// Entry -> where it is written. Includes the targets of requested hard
    /// links, written under the first link's name when not requested.
    wanted: HashMap<u32, PathBuf>,
    sink: &'a Sink,
    progress: &'a Progress<'a>,
    current: Mutex<Current<'a>>,
    failure: Mutex<Option<ArcError>>,
    item_errors: Mutex<Vec<(u32, i32)>>,
    done: Mutex<Vec<u32>>,
    hardlinks: Mutex<Vec<(PathBuf, PathBuf)>>,
    /// Entries created without their data (hard links); 7-Zip may skip
    /// end() for them.
    no_data: Mutex<HashSet<u32>>,
}

/// begin() answers that the caller creates the entry without its data.
const ARC7_NO_DATA: i32 = 2;

impl ExtractCtx<'_> {
    fn fail(&self, e: ArcError) -> i32 {
        let mut f = self.failure.lock().expect("failure lock");
        if f.is_none() {
            *f = Some(e);
        }
        1
    }

    /// Returns true when the entry needs no data from 7-Zip.
    fn begin(&self, index: u32) -> Result<bool> {
        let rel = self
            .wanted
            .get(&index)
            .ok_or_else(|| ArcError::Other(format!("7-Zip offered entry {index}, which was not requested")))?;
        let m = &self.metas[index as usize];
        let next = if m.is_dir {
            self.sink.dir(rel, m.mtime)?;
            Current::NoData
        } else if m.hardlink.is_some() {
            // Created after every file, from the copy of its target; 7-Zip
            // hands out no data for it (Rar5Handler: NeedUse_as_HardLink).
            // When the target was redirected to this link's name, the
            // target's data already is this entry.
            let target = &self.wanted[&self.link_targets[&index]];
            if target != rel {
                self.hardlinks.lock().expect("hardlink lock").push((rel.clone(), target.clone()));
            }
            self.no_data.lock().expect("no-data lock").insert(index);
            self.done.lock().expect("done lock").push(index);
            return Ok(true);
        } else if let Some(target) = &m.symlink {
            self.sink.symlink(rel, target.clone())?;
            Current::NoData
        } else if m.mode.is_some_and(|md| md & S_IFMT == S_IFLNK) {
            Current::LinkData(rel.clone(), Vec::new())
        } else {
            Current::File(self.sink.create(rel, m.size, m.mode, m.mtime)?)
        };
        *self.current.lock().expect("current lock") = next;
        Ok(false)
    }

    fn write(&self, data: &[u8]) -> Result<()> {
        // 7-Zip reports progress per block; checking here too makes a cancel
        // take effect within one write.
        self.progress.check()?;
        match &mut *self.current.lock().expect("current lock") {
            Current::File(f) => f.write(data),
            Current::LinkData(_, buf) => {
                buf.extend_from_slice(data);
                Ok(())
            }
            // The link target already came as a property; 7-Zip repeats it as data.
            Current::NoData => Ok(()),
            Current::Idle => Err(ArcError::Other("7-Zip wrote data outside an entry".into())),
        }
    }

    fn end(&self, index: u32, op: i32, ask_mode: i32) -> Result<()> {
        if ask_mode == ASK_SKIP {
            // Decoded on the way to a requested entry of the same solid
            // block. Its failure still explains why the rest failed.
            if op != OP_OK {
                self.item_errors.lock().expect("item errors lock").push((index, op));
            }
            return Ok(());
        }
        if self.no_data.lock().expect("no-data lock").contains(&index) {
            if op != OP_OK {
                self.item_errors.lock().expect("item errors lock").push((index, op));
            }
            return Ok(());
        }
        let cur = std::mem::replace(&mut *self.current.lock().expect("current lock"), Current::Idle);
        if op != OP_OK {
            // The partial output stays in the staging folder, which the
            // caller removes when extraction fails.
            self.item_errors.lock().expect("item errors lock").push((index, op));
            return Ok(());
        }
        if ask_mode != ASK_EXTRACT {
            return Err(ArcError::Other(format!("7-Zip tested entry {index} instead of extracting it")));
        }
        match cur {
            Current::File(f) => f.finish()?,
            Current::LinkData(rel, buf) => {
                let target = String::from_utf8(buf)
                    .map_err(|_| ArcError::Other(format!("{}: link target is not UTF-8", rel.display())))?;
                self.sink.symlink(&rel, target)?;
            }
            Current::NoData => {}
            Current::Idle => return Err(ArcError::Other(format!("7-Zip ended entry {index} it never began"))),
        }
        self.done.lock().expect("done lock").push(index);
        Ok(())
    }
}

fn with_ctx(ctx: *mut c_void, f: impl FnOnce(&ExtractCtx) -> Result<()>) -> i32 {
    // SAFETY: ctx is the &ExtractCtx passed to arc7_extract, alive for the call.
    let ctx = unsafe { &*(ctx as *const ExtractCtx) };
    match catch_unwind(AssertUnwindSafe(|| f(ctx))) {
        Ok(Ok(())) => 0,
        Ok(Err(e)) => ctx.fail(e),
        Err(_) => ctx.fail(ArcError::Other("internal error in an extraction callback".into())),
    }
}

extern "C" fn on_progress(ctx: *mut c_void, done: u64, total: u64) -> i32 {
    with_ctx(ctx, |c| {
        // 7-Zip reports total 0 until it knows the size; nothing to show yet.
        if total == 0 {
            return c.progress.check();
        }
        let frac = (done as u128 * PROGRESS_SCALE as u128 / total as u128).min(PROGRESS_SCALE as u128);
        c.progress.set(frac as u64)
    })
}

extern "C" fn on_begin(ctx: *mut c_void, index: u32) -> i32 {
    let mut no_data = false;
    let rc = with_ctx(ctx, |c| {
        no_data = c.begin(index)?;
        Ok(())
    });
    if rc == 0 && no_data { ARC7_NO_DATA } else { rc }
}

extern "C" fn on_write(ctx: *mut c_void, data: *const u8, len: usize) -> i32 {
    // SAFETY: the shim passes a buffer of `len` bytes valid for this call.
    let slice = unsafe { std::slice::from_raw_parts(data, len) };
    with_ctx(ctx, |c| c.write(slice))
}

extern "C" fn on_end(ctx: *mut c_void, index: u32, op: i32, ask_mode: i32) -> i32 {
    with_ctx(ctx, |c| c.end(index, op, ask_mode))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn status(hresult: i32, asked: bool, flags: u32, missing: &str, format: &str) -> Status {
        let mut st = new_status();
        st.hresult = hresult;
        st.password_asked = asked as i32;
        st.error_flags = flags;
        for (dst, src) in [(&mut st.missing_volume[..], missing), (&mut st.format[..], format)] {
            for (d, b) in dst.iter_mut().zip(src.bytes()) {
                *d = b as c_char;
            }
        }
        st
    }

    fn kind(e: ArcError) -> String {
        serde_json::to_value(&e).expect("json")["kind"].as_str().expect("kind").to_owned()
    }

    #[test]
    fn classifies_open_failures() {
        assert_eq!(kind(classify_open(&status(E_ABORT, true, 0, "", "7z"), false)), "need_password");
        assert_eq!(kind(classify_open(&status(S_FALSE, true, 4, "", "Rar"), true)), "wrong_password");
        assert_eq!(kind(classify_open(&status(S_FALSE, false, FLAG_UNEXPECTED_END, "", "7z"), false)), "truncated");
        assert_eq!(kind(classify_open(&status(S_FALSE, false, FLAG_IS_NOT_ARC, "", ""), false)), "unsupported");
        assert_eq!(kind(classify_open(&status(S_OK, false, 0, "a.part3.rar", "Rar"), false)), "missing_volume");
        // A split's next part is always looked for and missing at the end;
        // only a short inner archive turns that into an error.
        assert_eq!(
            kind(classify_open(&status(S_FALSE, false, FLAG_UNEXPECTED_END, "x.7z.002", "Split"), false)),
            "missing_volume"
        );
    }

    #[test]
    fn names_unnamed_streams_after_the_archive() {
        assert_eq!(unnamed(Path::new("/a/plain.txt.xz")).expect("name"), "plain.txt");
    }
}
