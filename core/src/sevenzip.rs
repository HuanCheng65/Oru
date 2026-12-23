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
use std::io::{Seek, Write};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};

use crate::archive::{fit_sample, Archive, FIT_BYTES};
use crate::encoding;
use crate::macmeta;
use crate::error::{ArcError, Result};
use crate::compress::Item as WalkItem;
use crate::model::{ArchiveInfo, EncodingInfo, Entry, ExtractRequest, ExtractResult, Protection, UpdateRequest, UpdateResult, TestResult};
use crate::salvage::Salvaged;
use crate::update::{self, Existing, Step};
use crate::select::{plan, Planned};
use crate::sink::{ensure_space, FileOut, Progress, Sink, SpaceWatch};
use crate::volumes::Output;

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
    volumes: u32,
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
    mtime_nsec: u32,
    size_defined: u8,
    pack_size_defined: u8,
    mtime_defined: u8,
    posix_mode_defined: u8,
    is_dir: u8,
    encrypted: u8,
    alt_stream: u8,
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
type CommentFn = unsafe extern "C" fn(*const c_void) -> *const c_char;
type ItemFn = unsafe extern "C" fn(*const c_void, u32, *mut Item) -> i32;
type ExtractFn =
    unsafe extern "C" fn(*mut c_void, *const u32, u32, *const c_char, *const Callbacks, *mut Status) -> i32;
type CloseFn = unsafe extern "C" fn(*mut c_void);

#[repr(C)]
struct NewItemC {
    path: *const c_char,
    source: *const c_char,
    link_target: *const c_char,
    size: u64,
    mtime: i64,
    mtime_nsec: u32,
    posix_mode: u32,
    is_dir: u8,
}

#[repr(C)]
struct CreateOptions {
    level: i32,
    encrypt_names: i32,
}

#[repr(C)]
struct CreateCallbacks {
    ctx: *mut c_void,
    progress: extern "C" fn(*mut c_void, u64, u64) -> i32,
    write: extern "C" fn(*mut c_void, *const u8, usize) -> i32,
    seek: extern "C" fn(*mut c_void, i64, i32, *mut u64) -> i32,
    set_size: extern "C" fn(*mut c_void, u64) -> i32,
}

type Create7zFn = unsafe extern "C" fn(
    *const NewItemC,
    u32,
    *const c_char,
    *const CreateOptions,
    *const CreateCallbacks,
    *mut Status,
) -> i32;

#[repr(C)]
struct UpdateItemC {
    keep_index: i64,
    item: NewItemC,
}

type Update7zFn = unsafe extern "C" fn(
    *mut c_void,
    *const UpdateItemC,
    u32,
    *const c_char,
    *const CreateOptions,
    *const CreateCallbacks,
    *mut Status,
) -> i32;

struct Lib {
    path: PathBuf,
    open: OpenFn,
    count: CountFn,
    comment: CommentFn,
    item: ItemFn,
    extract: ExtractFn,
    close: CloseFn,
    create_7z: Create7zFn,
    update_7z: Update7zFn,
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
            comment: std::mem::transmute::<*mut c_void, CommentFn>(sym("arc7_comment")?),
            item: std::mem::transmute::<*mut c_void, ItemFn>(sym("arc7_item_info")?),
            extract: std::mem::transmute::<*mut c_void, ExtractFn>(sym("arc7_extract")?),
            close: std::mem::transmute::<*mut c_void, CloseFn>(sym("arc7_close")?),
            create_7z: std::mem::transmute::<*mut c_void, Create7zFn>(sym("arc7_create_7z")?),
            update_7z: std::mem::transmute::<*mut c_void, Update7zFn>(sym("arc7_update_7z")?),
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

/// Files at the top of a disk image's volume that Finder hides: its
/// window, background, icon and file-system bookkeeping, and what they hold.
fn volume_plumbing(path: &str) -> bool {
    const NAMES: [&str; 8] = [".fseventsd", ".DS_Store", ".VolumeIcon.icns", ".Trashes",
                              ".HFS+ Private Directory Data", "[HFS+ Private Data]", ".journal", ".journal_info_block"];
    // HFS+ names its hard-link folder with a trailing carriage return.
    let top = path.split('/').next().unwrap_or("").trim_end_matches('\r');
    // The background is a folder or, as often, the picture itself (.background.tiff).
    top == ".background" || top.starts_with(".background.") || NAMES.contains(&top)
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
    /// Full resolution (7z and RAR keep 100 ns); Entry::mtime is seconds.
    mtime: Option<filetime::FileTime>,
    mode: Option<u32>,
    encrypted: bool,
    symlink: Option<String>,
    hardlink: Option<String>,
}

pub struct SevenBackend {
    handle: *mut c_void,
    path: PathBuf,
    format: String,
    /// Opened through 7-Zip's Split handler (a .001 file).
    split: bool,
    /// Files the archive spans: 1, or its parts.
    volumes: u32,
    /// The item list itself was encrypted: opening asked for the password.
    names_encrypted: bool,
    /// The archive's comment (RAR, ZIP read by 7-Zip), if it has one.
    comment: Option<String>,
    entries: Vec<Entry>,
    metas: Vec<Meta>,
    password: Option<String>,
    /// Only for `open_zip`: how the names are read, and as they are stored.
    encoding: Option<EncodingInfo>,
    raw_names: Vec<Vec<u8>>,
    /// Items that `salvage` found damaged: neither listed nor read.
    lost: HashSet<u32>,
    /// The list is cut short by damage: only in one that `salvage` opened.
    cut: bool,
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
        Self::read(path, password, false)
    }

    /// Opens the files still whole in a damaged RAR: 7-Zip lists those it
    /// comes to before the damage, and each has a checksum to be read
    /// against. Encrypted ones are checked when they are extracted.
    pub fn salvage(path: &Path, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<Salvaged> {
        let mut backend = Self::read(path, None, true)?;
        let progress = Progress::new(PROGRESS_SCALE, cb);
        let items: Vec<(u32, PathBuf)> =
            (0u32..).zip(&backend.metas).filter(|(_, m)| !m.encrypted).map(|(i, _)| (i, PathBuf::from(i.to_string()))).collect();
        let nowhere = Path::new("");
        let mut bad = HashSet::new();
        if !items.is_empty() {
            backend.decode(items, nowhere, Sink::discard(), None, &progress, SpaceWatch::new(nowhere, None, None), Damage::Find(&mut bad), None)?;
        }
        progress.finish()?;
        let (lost, whole) = std::mem::take(&mut backend.entries).into_iter().partition(|e| bad.contains(&e.index));
        backend.entries = whole;
        backend.lost = bad;
        Ok(Salvaged {
            stopped: backend.cut,
            archive: Archive::Seven(backend),
            lost: lost.into_iter().map(|e: Entry| e.path).collect(),
            unsure: false,
        })
    }

    /// With `salvaging`, damage only cuts the list short.
    fn read(path: &Path, password: Option<&str>, salvaging: bool) -> Result<Self> {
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
            path: path.to_owned(),
            split: is_split(&st),
            volumes: st.volumes,
            names_encrypted: st.password_asked != 0,
            // SAFETY: handle is live; the string stays valid until arc7_close, and is copied now.
            comment: opt_cstr(unsafe { (lib.comment)(handle) }).filter(|c| !c.trim().is_empty()),
            format: if inner.is_empty() { cstr(&st.format) } else { inner }.to_lowercase(),
            entries: Vec::new(),
            metas: Vec::new(),
            password: password.map(str::to_owned),
            encoding: None,
            raw_names: Vec::new(),
            lost: HashSet::new(),
            // Opened, but 7-Zip noticed damage or a missing volume on the way.
            cut: (!cstr(&st.missing_volume).is_empty() && !is_split(&st)) || damage(st.error_flags) != 0,
        };
        // The item list is incomplete: this is an error, not an archive.
        if backend.cut && !salvaging {
            return Err(classify_open(&st, password.is_some()));
        }
        let file_len = std::fs::metadata(path)?.len();
        // SAFETY: handle is open.
        let n = unsafe { (lib.count)(handle) };
        let item = |i: u32| -> Result<(Item, String)> {
            // SAFETY: Item is plain data; the shim fills it.
            let mut it: Item = unsafe { std::mem::zeroed() };
            if unsafe { (lib.item)(handle, i, &mut it) } != 0 {
                return Err(ArcError::Other(format!("7-Zip: no item {i} of {n}")));
            }
            let raw = opt_cstr(it.path).ok_or_else(|| ArcError::Other(format!("7-Zip: item {i} has no path")))?;
            Ok((it, raw.replace('\\', "/").trim_matches('/').to_owned()))
        };
        // A disk image's HFS+ volume lists everything under a folder named
        // for the volume; what the image holds is that folder's content.
        let volume_root = if backend.format == "hfs" {
            let mut tops = std::collections::BTreeSet::new();
            for i in 0..n {
                let (it, p) = item(i)?;
                if it.alt_stream == 0 {
                    tops.insert(p.split('/').next().unwrap_or("").to_owned());
                }
            }
            (tops.len() == 1).then(|| tops.into_iter().next().expect("one")).map(|t| t + "/")
        } else {
            None
        };
        let disk_image = matches!(backend.format.as_str(), "hfs" | "apfs");
        for i in 0..n {
            let (it, mut p) = item(i)?;
            if let Some(root) = &volume_root {
                p = if p.len() + 1 == root.len() { String::new() } else { p.strip_prefix(root.as_str()).unwrap_or(&p).to_owned() };
            }
            // The volume's own folder, a file's extended attributes and the
            // files that run the volume are not what it holds; 7-Zip lists a
            // xar's index as a file.
            let shown = !(p.is_empty() && volume_root.is_some()) && it.alt_stream == 0 && !(disk_image && volume_plumbing(&p))
                && !(backend.format == "xar" && p == "[TOC].xml");
            if p.is_empty() {
                p = unnamed(path)?;
            }
            let mode = (it.posix_mode_defined != 0).then_some(it.posix_mode);
            let is_dir = it.is_dir != 0 || mode.is_some_and(|m| m & S_IFMT == S_IFDIR);
            // A declared size bounds the output, so it must be exact.
            // gzip records only the last member's size modulo 4 GiB: a larger
            // or concatenated stream would be cut off at that bound. zstd's
            // is the sum over the frames the shim's parse walked, which is the
            // whole stream only when that walk reached the end of the file.
            let declared = it.size_defined != 0
                && match backend.format.as_str() {
                    "gzip" => false,
                    "zstd" => it.pack_size_defined != 0 && it.pack_size == file_len,
                    _ => true,
                };
            let size = if is_dir { Some(0) } else { declared.then_some(it.size) };
            let mtime = (it.mtime_defined != 0).then_some(it.mtime);
            let exact = (it.mtime_defined != 0).then(|| filetime::FileTime::from_unix_time(it.mtime, it.mtime_nsec));
            // Finder and AppleDouble files are not shown; the latter carry
            // Mac metadata applied on extraction.
            if shown && !macmeta::is_junk(&p) {
                backend.entries.push(Entry {
                    index: i,
                    path: p.clone(),
                    is_dir,
                    size,
                    // Unrecorded for all but the first entry of a solid block.
                    packed_size: if it.pack_size_defined != 0 { it.pack_size } else { 0 },
                    mtime,
                    encrypted: it.encrypted != 0,
                    link: !it.symlink.is_null() || mode.is_some_and(|m| m & S_IFMT == S_IFLNK),
                });
            }
            backend.metas.push(Meta {
                path: p,
                is_dir,
                size,
                mtime: exact,
                mode,
                encrypted: it.encrypted != 0,
                symlink: opt_cstr(it.symlink),
                hardlink: opt_cstr(it.hardlink).map(|t| t.replace('\\', "/").trim_matches('/').to_owned()),
            });
        }
        Ok(backend)
    }

    /// Opens a ZIP in which files repeat a name. 7-Zip reads the contents;
    /// it takes names for UTF-8, so they are given here as stored (`raw`,
    /// one for each item) and read as the ZIP backend reads them.
    pub fn open_zip(path: &Path, password: Option<&str>, raw: Vec<Vec<u8>>) -> Result<Self> {
        let mut backend = Self::open(path, password)?;
        if raw.len() != backend.metas.len() {
            return Err(ArcError::Other(format!("the ZIP lists {} entries, 7-Zip {}", raw.len(), backend.metas.len())));
        }
        let shown: Vec<&[u8]> = backend.entries.iter().map(|e| raw[e.index as usize].as_slice()).collect();
        backend.encoding = encoding::detect(&shown);
        backend.raw_names = raw;
        backend.name_entries();
        Ok(backend)
    }

    fn name_entries(&mut self) {
        let id = self.encoding.as_ref().map_or("utf-8", |e| e.current.as_str());
        for (m, raw) in self.metas.iter_mut().zip(&self.raw_names) {
            m.path = encoding::decode_name(raw, id).trim_matches('/').to_owned();
        }
        for e in &mut self.entries {
            e.path = self.metas[e.index as usize].path.clone();
        }
        crate::select::number_repeats(&mut self.entries);
    }

    pub fn set_encoding(&mut self, id: &str) -> Result<()> {
        encoding::choose(&mut self.encoding, id)?;
        self.name_entries();
        Ok(())
    }

    pub fn info(&self) -> ArchiveInfo {
        ArchiveInfo {
            format: self.format.clone(),
            needs_password: self.entries.iter().any(|e| e.encrypted),
            total_size: self.entries.iter().filter(|e| !e.is_dir).map(|e| e.size).sum(),
            entries: self.entries.clone(),
            encoding: self.encoding.clone(),
            editable: self.editable(),
            volumes: self.volumes,
            zip_encryption: None,
            names_encrypted: self.names_encrypted,
            comment: self.comment.clone(),
        }
    }

    fn editable(&self) -> bool {
        self.format == "7z" && !self.split
    }

    /// Writes the edited archive beside this one: kept items are copied as
    /// stored, except that a solid block losing items is repacked. An
    /// encrypted archive needs its password for any edit (a repacked block
    /// is decrypted, added items are encrypted with it), checked first;
    /// encrypted names stay encrypted. With a new protection nothing is
    /// copied as stored, which would keep the old key: every file is
    /// decoded and written again under it.
    pub fn update(&mut self, req: &UpdateRequest, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<UpdateResult> {
        if !self.editable() {
            return Err(ArcError::Other(format!("a {} archive{} cannot be edited", self.format, if self.split { " split into parts" } else { "" })));
        }
        let existing: Vec<Existing> = self
            .metas
            .iter()
            .enumerate()
            .map(|(i, m)| Existing { index: i as u32, path: m.path.clone(), is_dir: m.is_dir, hidden: macmeta::is_junk(&m.path) })
            .collect();
        let plan = update::plan(req, &existing)?;
        let encrypted = self.names_encrypted || self.metas.iter().any(|m| m.encrypted);
        let password = match (req.password.as_deref(), encrypted) {
            (Some(_), false) => {
                return Err(ArcError::Other("update request has a password but nothing in the archive is encrypted".into()))
            }
            (None, true) => return Err(ArcError::NeedPassword),
            (pw, _) => pw,
        };
        if let Some(p) = &req.protection {
            if p.encryption.is_some() {
                return Err(ArcError::Other("7z has one encryption method; `encryption` is for ZIP".into()));
            }
            if p.encrypt_names && p.password.is_none() {
                return Err(ArcError::Other("encrypting names needs a password".into()));
            }
        }
        if let Some(pw) = password {
            self.check_password(pw)?;
        }
        // Items of a 7z cannot share stored data: a copy is decoded here,
        // beside the archive, and stored again from there; so is every file
        // kept under a new protection.
        let mut staged = plan.copies();
        if req.protection.is_some() {
            staged.extend(plan.steps.iter().filter_map(|s| match s {
                Step::Keep { index, is_dir: false, .. } => Some(*index),
                _ => None,
            }));
        }
        staged.sort_unstable();
        staged.dedup();
        let dir = if staged.is_empty() { None } else { Some(crate::compress::tempfile_in(&self.path)?) };
        let result = self.write_update(&plan, dir.as_deref(), &staged, password, req.protection.as_ref(), cb);
        // The update's own error comes first.
        let cleanup = dir.as_ref().map(std::fs::remove_dir_all).transpose();
        let output = result?;
        cleanup?;
        Ok(UpdateResult { output: output.to_string_lossy().into_owned(), renamed: plan.renamed })
    }

    /// `staged`: file entries decoded into `dir` first, each named by its
    /// index, to be written again (copies, and with `protection` every file
    /// kept).
    fn write_update(
        &mut self,
        plan: &update::Plan,
        dir: Option<&Path>,
        staged: &[u32],
        password: Option<&str>,
        protection: Option<&Protection>,
        cb: &(dyn Fn(u64, u64) -> bool + Sync),
    ) -> Result<PathBuf> {
        let lib = lib()?;
        if let Some(dir) = dir {
            // Checked up front, as extracting does: the decoded files take
            // their full size beside the archive.
            let total = staged.iter().map(|&i| self.metas[i as usize].size.unwrap_or(0)).sum();
            ensure_space(dir.parent().expect("the staging folder is beside the archive"), total)?;
            std::fs::create_dir(dir)?;
            let items = staged.iter().map(|&i| (i, PathBuf::from(i.to_string()))).collect();
            // Only a cancel is passed on: progress is the update's.
            let cancel = |_, _| cb(0, 1);
            let progress = Progress::new(PROGRESS_SCALE, &cancel);
            let space = SpaceWatch::new(dir, None, None);
            self.decode(items, dir, Sink::new(dir, None)?, password, &progress, space, Damage::Fail, None)?;
        }
        let tmp = crate::compress::tempfile_in(&self.path)?;
        let file = std::fs::OpenOptions::new().read(true).write(true).create_new(true).open(&tmp)?;
        let mut keep: Vec<CString> = Vec::new();
        let out = match protection {
            // Every item is new, so the archive is written as a new one: the
            // open archive's handler would reuse the password it was opened
            // with for an update given none (7zHandlerOut.cpp), keeping a
            // password the user removed.
            Some(p) => {
                let mut items = Vec::with_capacity(plan.steps.len());
                for step in &plan.steps {
                    let item = match step {
                        Step::Keep { index, path, is_dir: true, .. } => self.folder_item(*index, path),
                        Step::Keep { index, path, .. } | Step::Copy { index, path } => {
                            self.staged_item(*index, path, dir.expect("files kept are decoded first"))?
                        }
                        Step::New(w) => walk_item(w),
                    };
                    items.push(c_item(&mut keep, &item)?);
                }
                let options = CreateOptions { level: crate::compress::NORMAL_7Z_LEVEL, encrypt_names: p.encrypt_names as i32 };
                let cpw = p.password.as_deref().map(|p| CString::new(p).map_err(ArcError::other)).transpose()?;
                write_out(Output::File { file, tmp }, cb, |callbacks, st| {
                    // SAFETY: every pointer is valid for the call; see arc7.h.
                    unsafe {
                        (lib.create_7z)(
                            items.as_ptr(),
                            items.len() as u32,
                            cpw.as_ref().map_or(std::ptr::null(), |c| c.as_ptr()),
                            &options,
                            callbacks,
                            st,
                        )
                    }
                })?
            }
            None => {
                let mut citems = Vec::with_capacity(plan.steps.len());
                for step in &plan.steps {
                    citems.push(match step {
                        Step::Keep { index, path, renamed, .. } => {
                            let mut item = empty_item();
                            if *renamed {
                                item.path = c_ptr(&mut keep, Some(path.as_bytes()))?;
                            }
                            UpdateItemC { keep_index: *index as i64, item }
                        }
                        Step::New(w) => UpdateItemC { keep_index: -1, item: c_item(&mut keep, &walk_item(w))? },
                        Step::Copy { index, path } => {
                            let dir = dir.expect("copies are decoded first");
                            UpdateItemC { keep_index: -1, item: c_item(&mut keep, &self.staged_item(*index, path, dir)?)? }
                        }
                    });
                }
                let options = CreateOptions { level: crate::compress::NORMAL_7Z_LEVEL, encrypt_names: self.names_encrypted as i32 };
                let cpw = password.map(|p| CString::new(p).map_err(ArcError::other)).transpose()?;
                let handle = self.handle;
                write_out(Output::File { file, tmp }, cb, |callbacks, st| {
                    // SAFETY: handle is open; every pointer is valid for the call.
                    unsafe {
                        (lib.update_7z)(
                            handle,
                            citems.as_ptr(),
                            citems.len() as u32,
                            cpw.as_ref().map_or(std::ptr::null(), |c| c.as_ptr()),
                            &options,
                            callbacks,
                            st,
                        )
                    }
                })?
            }
        };
        let Output::File { file, tmp } = out else { unreachable!("written to a file") };
        file.sync_all()?;
        Ok(tmp)
    }

    fn mtime(&self, index: u32) -> std::time::SystemTime {
        self.metas[index as usize].mtime.map_or(std::time::UNIX_EPOCH, |t| {
            std::time::UNIX_EPOCH + std::time::Duration::new(t.unix_seconds().max(0) as u64, t.nanoseconds())
        })
    }

    /// Folder entry `index` as a new item at `path`.
    fn folder_item(&self, index: u32, path: &str) -> NewItem {
        const S_IFDIR: u32 = 0o040000;
        let m = &self.metas[index as usize];
        NewItem {
            path: path.to_owned(),
            source: None,
            link_target: None,
            size: 0,
            mtime: self.mtime(index),
            mode: m.mode.unwrap_or(S_IFDIR | 0o755),
            is_dir: true,
        }
    }

    /// File entry `index`, decoded into `dir` under its index, as a new
    /// item at `path`.
    fn staged_item(&self, index: u32, path: &str, dir: &Path) -> Result<NewItem> {
        const S_IFREG: u32 = 0o100000;
        let m = &self.metas[index as usize];
        let mtime = self.mtime(index);
        let staged = dir.join(index.to_string());
        // A link's target is a property in some formats, and in 7z written
        // by 7-Zip itself the entry's data: decoded, it is the link made.
        let target = match &m.symlink {
            Some(t) => Some(t.clone()),
            None if m.mode.is_some_and(|mode| mode & S_IFMT == S_IFLNK) => {
                Some(std::fs::read_link(&staged)?.to_string_lossy().into_owned())
            }
            None => None,
        };
        Ok(match target {
            Some(target) => NewItem {
                path: path.to_owned(),
                source: None,
                link_target: Some(target.clone()),
                size: target.len() as u64,
                mtime,
                mode: m.mode.unwrap_or(S_IFLNK | 0o755),
                is_dir: false,
            },
            None => NewItem {
                path: path.to_owned(),
                source: Some(staged),
                link_target: None,
                size: m.size.unwrap_or(0),
                mtime,
                mode: m.mode.unwrap_or(S_IFREG | 0o644),
                is_dir: false,
            },
        })
    }

    /// Proves `pw` before anything is written with it: encrypted names
    /// were opened with the password this backend holds; otherwise the
    /// smallest encrypted file is extracted with it, beside the archive,
    /// and removed.
    fn check_password(&mut self, pw: &str) -> Result<()> {
        if self.names_encrypted {
            return if self.password.as_deref() == Some(pw) { Ok(()) } else { Err(ArcError::WrongPassword) };
        }
        let sample = self
            .entries
            .iter()
            .filter(|e| e.encrypted && !e.is_dir)
            .min_by_key(|e| e.size.unwrap_or(u64::MAX))
            .map(|e| e.index)
            .ok_or_else(|| ArcError::Other("only hidden entries are encrypted; nothing to check the password on".into()))?;
        let dir = crate::compress::tempfile_in(&self.path)?;
        std::fs::create_dir(&dir)?;
        let req = ExtractRequest {
            indices: Some(vec![sample]),
            dest: dir.to_string_lossy().into_owned(),
            strip_prefix: String::new(),
            password: Some(pw.to_owned()),
            quarantine_from: None,
            rename_case_collisions: true,
            space_floor: None,
            ask_low_space: false,
            skip_damaged: false,
        };
        let result = self.extract(&req, &|_, _| true, &|_| false);
        // The extraction's own error comes first.
        let cleanup = std::fs::remove_dir_all(&dir);
        result?;
        cleanup?;
        Ok(())
    }

    /// See `Archive::fitting`.
    pub fn fits(&self, pw: &str) -> Result<bool> {
        // A hard link holds no data of its own. In a solid block a file is
        // read by decoding all before it, so the first one takes the least.
        let encrypted = self.metas.iter().enumerate().filter(|(_, m)| m.encrypted && !m.is_dir && m.hardlink.is_none());
        let sample = fit_sample(encrypted.map(|(i, m)| (i as u32, m.size.unwrap_or(u64::MAX), i as u64)))?;
        let progress = Progress::new(PROGRESS_SCALE, &|_, _| true);
        let mut result = TestResult { files: 1, damaged: Vec::new(), stopped: false };
        let nowhere = Path::new("");
        let read = self.decode(vec![(sample, PathBuf::from("sample"))], nowhere, Sink::discard(), Some(pw), &progress,
                               SpaceWatch::new(nowhere, None, None), Damage::Report(&mut result), Some(FIT_BYTES));
        match read {
            // Cancelled: stopped at the limit with nothing wrong so far.
            Ok(()) | Err(ArcError::Cancelled) => Ok(true),
            Err(ArcError::WrongPassword) => Ok(false),
            Err(e) => Err(e),
        }
    }

    pub fn extract(
        &mut self,
        req: &ExtractRequest,
        cb: &(dyn Fn(u64, u64) -> bool + Sync),
        low_space: &(dyn Fn(u64) -> bool + Sync),
    ) -> Result<ExtractResult> {
        let hidden = macmeta::Hidden::find(self.metas.iter().enumerate().map(|(i, m)| (m.path.as_str(), i as u32)).filter(|(_, i)| !self.lost.contains(i)));
        let Planned { items, total, meta } = plan(&self.entries, &hidden, req)?;
        let dest = Path::new(&req.dest);
        // Entries of unknown size (see Entry::size) cannot be checked
        // ahead: SpaceWatch follows them as they are written.
        ensure_space(dest, total)?;
        let password = req.password.as_deref().or(self.password.as_deref());
        // Progress is 7-Zip's own count of bytes decoded out of the bytes it
        // must decode (which includes solid-block data ahead of the wanted
        // entries), reported as a fraction.
        let progress = Progress::new(PROGRESS_SCALE, cb);
        let space = SpaceWatch::new(dest, req.space_floor, req.ask_low_space.then_some(low_space));
        let sink = Sink::new(dest, req.quarantine_from.as_deref())?;
        let mut damaged = Vec::new();
        let paths: HashMap<u32, PathBuf> = items.iter().cloned().collect();
        self.decode(items, dest, sink, password, &progress, space, if req.skip_damaged { Damage::Skip(&mut damaged) } else { Damage::Fail }, None)?;
        // Last: every entry, symlinks and hard links included, now exists.
        macmeta::restore(dest, &meta, &damaged.iter().map(|i| paths[i].clone()).collect())?;
        progress.finish()?;
        Ok(ExtractResult { damaged: damaged.iter().map(|i| self.metas[*i as usize].path.clone()).collect(), unsure: false })
    }

    /// Writes each entry of `items` at its path under `dest`, as stored:
    /// no Finder metadata is applied, and the names are the caller's.
    /// Past `limit` bytes decoded without an error it ends as cancelled.
    fn decode(
        &self,
        items: Vec<(u32, PathBuf)>,
        dest: &Path,
        sink: Sink,
        password: Option<&str>,
        progress: &Progress,
        space: SpaceWatch,
        on_damage: Damage,
        limit: Option<u64>,
    ) -> Result<()> {
        let lib = lib()?;
        if password.is_none() && items.iter().any(|(i, _)| self.metas[*i as usize].encrypted) {
            return Err(ArcError::NeedPassword);
        }
        let mut asked: Vec<u32> = items.iter().map(|(i, _)| *i).collect();
        asked.sort_unstable();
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
            progress,
            limit,
            delivered: AtomicU64::new(0),
            space,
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
        let skip = match on_damage {
            Damage::Report(result) => return self.classify_test(&st, password.is_some(), &ctx, indices.len(), result),
            Damage::Find(bad) => {
                let mut result = TestResult { files: 0, damaged: Vec::new(), stopped: false };
                self.classify_test(&st, password.is_some(), &ctx, indices.len(), &mut result)?;
                let done = ctx.done.lock().expect("done lock");
                bad.extend(asked.iter().filter(|i| !done.contains(i) || ctx.link_targets.get(i).is_some_and(|t| !done.contains(t))));
                return Ok(());
            }
            Damage::Skip(damaged) => Some(damaged),
            Damage::Fail => None,
        };
        let whole = self.classify_extract(&st, password.is_some(), &ctx);
        let ExtractCtx { done, hardlinks, link_targets, item_errors, .. } = ctx;
        let done: HashSet<u32> = done.into_inner().expect("done lock").into_iter().collect();
        let errors = item_errors.into_inner().expect("item errors lock");
        let only_damage = !errors.is_empty()
            && errors.iter().all(|(_, op)| matches!(*op, OP_DATA_ERROR | OP_CRC_ERROR | OP_UNAVAILABLE | OP_UNEXPECTED_END));
        let mut absent = HashSet::new();
        match (whole, skip) {
            // Damage to single entries, told by the entries themselves. After
            // it 7-Zip may give up on the rest, which is then left out too.
            (Err(e), Some(damaged)) if !matches!(e, ArcError::NeedPassword | ArcError::WrongPassword) && only_damage => {
                // A hard link is as good as the entry holding its data.
                damaged.extend(asked.iter().filter(|i| !done.contains(i) || link_targets.get(i).is_some_and(|t| !done.contains(t))));
                let file = |i: &&u32| !self.metas[**i as usize].is_dir && !macmeta::is_junk(&self.metas[**i as usize].path);
                if asked.iter().filter(file).count() == damaged.iter().filter(file).count() {
                    // With no file extracted there is nothing to go on with.
                    return Err(e);
                }
                absent.extend(damaged.iter().copied());
            }
            (whole, _) => whole?,
        }
        if absent.is_empty() && done.len() != indices.len() {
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
        for (index, rel, target) in hardlinks.into_inner().expect("hardlink lock") {
            if absent.contains(&index) {
                continue;
            }
            std::fs::hard_link(dest.join(&target), dest.join(&rel))?;
        }
        Ok(())
    }

    /// Reads every entry, hidden ones too, and writes none of them.
    pub fn test(&self, password: Option<&str>, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<TestResult> {
        let progress = Progress::new(PROGRESS_SCALE, cb);
        // Nothing is written, so what an entry's path is does not matter.
        let items = (0..self.metas.len() as u32).filter(|i| !self.lost.contains(i)).map(|i| (i, PathBuf::from(i.to_string()))).collect();
        let files = self.entries.iter().filter(|e| !e.is_dir).count() as u64;
        let mut result = TestResult { files, damaged: Vec::new(), stopped: false };
        let nowhere = Path::new("");
        self.decode(items, nowhere, Sink::discard(), password.or(self.password.as_deref()), &progress,
                    SpaceWatch::new(nowhere, None, None), Damage::Report(&mut result), None)?;
        progress.finish()?;
        Ok(result)
    }

    /// Damage to single entries is the test's result; anything that says
    /// nothing about them (a wrong password, 7-Zip failing) is an error.
    fn classify_test(&self, st: &Status, had_password: bool, ctx: &ExtractCtx, asked: usize, result: &mut TestResult) -> Result<()> {
        let mut bad: Vec<u32> = ctx.item_errors.lock().expect("item errors lock").iter().map(|(i, _)| *i).collect();
        bad.sort_unstable();
        bad.dedup();
        let good = ctx.done.lock().expect("done lock").len();
        let whole = match self.classify_extract(st, had_password, ctx) {
            Err(e @ (ArcError::NeedPassword | ArcError::WrongPassword)) => return Err(e),
            Err(e) if bad.is_empty() => return Err(e),
            _ => good + bad.len() == asked,
        };
        if bad.is_empty() && !whole {
            return Err(ArcError::Other(format!("7-Zip read {good} of {asked} entries and reported no error")));
        }
        result.damaged = bad.iter().map(|i| self.metas[*i as usize].path.clone()).collect();
        result.stopped = !whole;
        Ok(())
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
        // One encrypted file read whole proves the password.
        let proven = had_password
            && ctx.done.lock().expect("done lock").iter().any(|i| {
                let m = &self.metas[*i as usize];
                m.encrypted && !m.is_dir && m.hardlink.is_none() && m.size.is_some_and(|s| s > 0)
            });
        for &(i, op) in errors.iter() {
            let m = &self.metas[i as usize];
            // 7z reports a wrong password as a data or CRC error on the
            // encrypted entry; RAR5 reports it directly.
            if op == OP_WRONG_PASSWORD || (m.encrypted && !proven && (op == OP_DATA_ERROR || op == OP_CRC_ERROR)) {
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
        // About the archive as a whole; of one salvaged that is known.
        if self.cut {
            return Ok(());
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

/// What `decode` does about entries whose data is damaged.
enum Damage<'a> {
    /// The first is the call's error.
    Fail,
    /// Nothing is written: they are what a test reports.
    Report(&'a mut TestResult),
    /// Nothing is written: they are listed here.
    Find(&'a mut HashSet<u32>),
    /// They are left out, listed here, unless they are all there is.
    Skip(&'a mut Vec<u32>),
}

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
    limit: Option<u64>,
    /// Bytes written, counted for `limit`.
    delivered: AtomicU64,
    space: SpaceWatch<'a>,
    current: Mutex<Current<'a>>,
    failure: Mutex<Option<ArcError>>,
    item_errors: Mutex<Vec<(u32, i32)>>,
    done: Mutex<Vec<u32>>,
    hardlinks: Mutex<Vec<(u32, PathBuf, PathBuf)>>,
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
                self.hardlinks.lock().expect("hardlink lock").push((index, rel.clone(), target.clone()));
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
            Current::File(f) => {
                f.write(data)?;
                if f.is_unbounded() {
                    self.space.wrote(data.len() as u64)?;
                }
                Ok(())
            }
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
            if let Current::File(f) = cur {
                f.discard()?;
            }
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
    with_ctx(ctx, |c| {
        if let Some(limit) = c.limit {
            let before = c.delivered.fetch_add(len as u64, Ordering::Relaxed);
            // After an error 7-Zip fills the rest of the file with zeros
            // before it reports it, so zeros do not show that all is well.
            if before > limit && slice.iter().any(|b| *b != 0) {
                return Err(ArcError::Cancelled);
            }
        }
        c.write(slice)
    })
}

extern "C" fn on_end(ctx: *mut c_void, index: u32, op: i32, ask_mode: i32) -> i32 {
    with_ctx(ctx, |c| c.end(index, op, ask_mode))
}

// ---------------------------------------------------------------------------
// Writing 7z

/// One entry of a new archive.
pub struct NewItem {
    /// Name in the archive, '/' separators.
    pub path: String,
    /// File whose data is stored; `None` for folders and links.
    pub source: Option<PathBuf>,
    /// A symlink's target, stored as its data.
    pub link_target: Option<String>,
    pub size: u64,
    pub mtime: std::time::SystemTime,
    /// st_mode: type bits and permissions.
    pub mode: u32,
    pub is_dir: bool,
}

pub struct Create7z<'a> {
    pub password: Option<&'a str>,
    /// 7-Zip's 0 (only packed) to 9.
    pub level: i32,
    pub encrypt_names: bool,
    pub volume_size: Option<u64>,
}

struct CreateCtx<'a> {
    out: Mutex<Option<Output>>,
    progress: Progress<'a>,
    failure: Mutex<Option<ArcError>>,
}

impl CreateCtx<'_> {
    fn with_out<T>(&self, f: impl FnOnce(&mut Output) -> std::io::Result<T>) -> Result<T> {
        let mut out = self.out.lock().expect("out lock");
        let out = out.as_mut().ok_or_else(|| ArcError::Other("7-Zip wrote after the archive was closed".into()))?;
        f(out).map_err(ArcError::from)
    }
}

fn with_create_ctx(ctx: *mut c_void, f: impl FnOnce(&CreateCtx) -> Result<()>) -> i32 {
    // SAFETY: ctx is the &CreateCtx passed to arc7_create_7z, alive for the call.
    let ctx = unsafe { &*(ctx as *const CreateCtx) };
    let outcome = match catch_unwind(AssertUnwindSafe(|| f(ctx))) {
        Ok(r) => r,
        Err(_) => Err(ArcError::Other("internal error in a 7z writer callback".into())),
    };
    match outcome {
        Ok(()) => 0,
        Err(e) => {
            let mut slot = ctx.failure.lock().expect("failure lock");
            if slot.is_none() {
                *slot = Some(e);
            }
            1
        }
    }
}

extern "C" fn on_create_progress(ctx: *mut c_void, done: u64, total: u64) -> i32 {
    with_create_ctx(ctx, |c| {
        if total == 0 {
            return c.progress.check();
        }
        let frac = (done as u128 * PROGRESS_SCALE as u128 / total as u128).min(PROGRESS_SCALE as u128);
        c.progress.set(frac as u64)
    })
}

extern "C" fn on_create_write(ctx: *mut c_void, data: *const u8, len: usize) -> i32 {
    // SAFETY: the shim passes a buffer of `len` bytes valid for this call.
    let slice = unsafe { std::slice::from_raw_parts(data, len) };
    with_create_ctx(ctx, |c| c.with_out(|o| o.write_all(slice)))
}

extern "C" fn on_create_seek(ctx: *mut c_void, offset: i64, origin: i32, new_position: *mut u64) -> i32 {
    with_create_ctx(ctx, |c| {
        let to = match origin {
            0 => std::io::SeekFrom::Start(u64::try_from(offset).map_err(|_| ArcError::Other(format!("7-Zip sought to {offset}")))?),
            1 => std::io::SeekFrom::Current(offset),
            2 => std::io::SeekFrom::End(offset),
            other => return Err(ArcError::Other(format!("7-Zip used seek origin {other}"))),
        };
        let pos = c.with_out(|o| o.seek(to))?;
        // SAFETY: the shim passes a valid out-pointer.
        unsafe { *new_position = pos };
        Ok(())
    })
}

extern "C" fn on_create_set_size(ctx: *mut c_void, size: u64) -> i32 {
    with_create_ctx(ctx, |c| c.with_out(|o| o.set_size(size)))
}

/// Writes `items` as a 7z archive at `output` (or its volumes). On any
/// failure, cancel included, nothing written is left behind.
pub fn create_7z(
    items: &[NewItem],
    output: &Path,
    opts: &Create7z,
    cb: &(dyn Fn(u64, u64) -> bool + Sync),
) -> Result<Vec<PathBuf>> {
    let lib = lib()?;
    // Owned C strings for every pointer in `citems`; moving a CString keeps
    // its buffer in place.
    let mut keep: Vec<CString> = Vec::new();
    let citems = items.iter().map(|it| c_item(&mut keep, it)).collect::<Result<Vec<_>>>()?;
    let out = Output::create(output, opts.volume_size)?;
    let options = CreateOptions { level: opts.level, encrypt_names: opts.encrypt_names as i32 };
    let cpw = opts.password.map(|p| CString::new(p).map_err(|_| ArcError::Other("a name contains a NUL byte".into()))).transpose()?;
    let out = write_out(out, cb, |callbacks, st| {
        // SAFETY: every pointer is valid for the call; see arc7.h.
        unsafe {
            (lib.create_7z)(
                citems.as_ptr(),
                citems.len() as u32,
                cpw.as_ref().map_or(std::ptr::null(), |c| c.as_ptr()),
                &options,
                callbacks,
                st,
            )
        }
    })?;
    out.finish(output)
}

fn c_ptr(keep: &mut Vec<CString>, s: Option<&[u8]>) -> Result<*const c_char> {
    match s {
        None => Ok(std::ptr::null()),
        Some(bytes) => {
            let c = CString::new(bytes).map_err(|_| ArcError::Other("a name contains a NUL byte".into()))?;
            let p = c.as_ptr();
            keep.push(c);
            Ok(p)
        }
    }
}

fn empty_item() -> NewItemC {
    NewItemC {
        path: std::ptr::null(),
        source: std::ptr::null(),
        link_target: std::ptr::null(),
        size: 0,
        mtime: 0,
        mtime_nsec: 0,
        posix_mode: 0,
        is_dir: 0,
    }
}

/// `it` for the shim; its strings are held in `keep`.
fn c_item(keep: &mut Vec<CString>, it: &NewItem) -> Result<NewItemC> {
    // Files dated before 1970 are stored at the epoch, as the ZIP path
    // clamps them too.
    let since = it.mtime.duration_since(std::time::UNIX_EPOCH).unwrap_or_default();
    Ok(NewItemC {
        path: c_ptr(keep, Some(it.path.as_bytes()))?,
        source: c_ptr(keep, it.source.as_ref().map(|p| p.as_os_str().as_bytes()))?,
        link_target: c_ptr(keep, it.link_target.as_ref().map(|t| t.as_bytes()))?,
        size: it.size,
        mtime: since.as_secs() as i64,
        mtime_nsec: since.subsec_nanos(),
        posix_mode: it.mode,
        is_dir: it.is_dir as u8,
    })
}

/// An item found by walking files on disk, as 7-Zip stores it.
pub(crate) fn walk_item(i: &WalkItem) -> NewItem {
    const S_IFREG: u32 = 0o100000;
    match i {
        WalkItem::Dir { name, mode, mtime } => NewItem {
            path: name.clone(),
            source: None,
            link_target: None,
            size: 0,
            mtime: *mtime,
            mode: S_IFDIR | mode,
            is_dir: true,
        },
        WalkItem::File { name, path, size, mode, mtime } => NewItem {
            path: name.clone(),
            source: Some(path.clone()),
            link_target: None,
            size: *size,
            mtime: *mtime,
            mode: S_IFREG | mode,
            is_dir: false,
        },
        WalkItem::Symlink { name, target, mode, mtime, .. } => NewItem {
            path: name.clone(),
            source: None,
            link_target: Some(target.clone()),
            size: target.len() as u64,
            mtime: *mtime,
            mode: S_IFLNK | mode,
            is_dir: false,
        },
    }
}

/// Runs one of the shim's writers into `out`. On any failure, cancel
/// included, what was written is removed.
fn write_out(
    out: Output,
    cb: &(dyn Fn(u64, u64) -> bool + Sync),
    call: impl FnOnce(&CreateCallbacks, &mut Status) -> i32,
) -> Result<Output> {
    let ctx = CreateCtx {
        out: Mutex::new(Some(out)),
        progress: Progress::new(PROGRESS_SCALE, cb),
        failure: Mutex::new(None),
    };
    let callbacks = CreateCallbacks {
        ctx: &ctx as *const CreateCtx as *mut c_void,
        progress: on_create_progress,
        write: on_create_write,
        seek: on_create_seek,
        set_size: on_create_set_size,
    };
    let mut st = new_status();
    let rc = call(&callbacks, &mut st);
    let out = ctx.out.into_inner().expect("out lock").expect("the archive stays open until here");
    // One owner per error: a failure raised in our callbacks (disk, cancel)
    // is what stopped 7-Zip, so it comes first.
    let failure = ctx.failure.into_inner().expect("failure lock");
    if rc != 0 || failure.is_some() {
        out.discard()?;
        if let Some(e) = failure {
            return Err(e);
        }
        let message = cstr(&st.message);
        return Err(ArcError::Other(if message.is_empty() { describe(&st) } else { message }));
    }
    ctx.progress.finish()?;
    Ok(out)
}

#[cfg(test)]
pub(crate) mod tests {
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

    pub(crate) fn load_test_library() {
        // Tests run side by side; the library is loaded once.
        static ONCE: std::sync::Once = std::sync::Once::new();
        ONCE.call_once(|| {
            let lib = std::env::var_os("ARC_7Z_LIB").expect("set ARC_7Z_LIB to lib7zarc.dylib");
            load_library(Path::new(&lib)).expect("load");
        });
    }

    /// Each compression a disk image comes in starts the file differently,
    /// two of them as another format does (.bz2, .xz).
    #[test]
    fn reads_disk_images_of_every_compression() {
        load_test_library();
        let dir = std::env::temp_dir().join(format!("arc-dmg-{}", std::process::id()));
        std::fs::create_dir_all(dir.join("src")).expect("mkdir");
        std::fs::write(dir.join("src/hello.txt"), "hello").expect("write");
        for format in ["UDZO", "UDBZ", "ULFO", "ULMO"] {
            let image = dir.join(format!("{format}.dmg"));
            let made = std::process::Command::new("/usr/bin/hdiutil")
                .args(["create", "-quiet", "-volname", "T", "-fs", "HFS+", "-format", format, "-srcfolder"])
                .arg(dir.join("src"))
                .arg(&image)
                .status()
                .expect("hdiutil");
            assert!(made.success(), "{format}: hdiutil failed");
            let info = crate::archive::Archive::open(&image, None).expect(format).info();
            let paths: Vec<_> = info.entries.iter().map(|e| e.path.as_str()).collect();
            assert_eq!(paths, ["hello.txt"], "{format}, read as {}", info.format);
        }
        std::fs::remove_dir_all(&dir).expect("clean up");
    }

    #[test]
    fn lists_and_extracts_files_of_the_same_name_in_a_zip() {
        load_test_library();
        let dir = tempfile::tempdir().expect("tempdir");
        // The writer refuses a repeated name: two of the same length are
        // written, and one is then renamed in place, in both its headers.
        let path = dir.path().join("twice.zip");
        let mut w = zip::ZipWriter::new(std::fs::File::create(&path).expect("create"));
        for (name, text) in [("d/a.txt", "first"), ("d/b.txt", "second")] {
            w.start_file(name, zip::write::SimpleFileOptions::default()).expect("start");
            std::io::Write::write_all(&mut w, text.as_bytes()).expect("write");
        }
        w.finish().expect("finish");
        let mut bytes = std::fs::read(&path).expect("read");
        for i in 0..bytes.len() - 7 {
            if &bytes[i..i + 7] == b"d/b.txt" {
                bytes[i + 2] = b'a';
            }
        }
        std::fs::write(&path, &bytes).expect("write");
        // The same with a name in GBK.
        let gbk = dir.path().join("gbk.zip");
        for i in 0..bytes.len() - 7 {
            if &bytes[i..i + 7] == b"d/a.txt" {
                bytes[i..i + 7].copy_from_slice(b"\xca\xfdb.txt");
            }
        }
        std::fs::write(&gbk, &bytes).expect("write");
        let mut g = crate::archive::Archive::open(&gbk, None).expect("open gbk");
        g.set_encoding("gbk").expect("gbk");
        let paths: Vec<_> = g.info().entries.into_iter().map(|e| e.path).collect();
        assert_eq!(paths, ["数b.txt", "数b 2.txt"]);

        let mut a = crate::archive::Archive::open(&path, None).expect("open");
        let info = a.info();
        let paths: Vec<_> = info.entries.iter().map(|e| e.path.as_str()).collect();
        assert_eq!(paths, ["d/a.txt", "d/a 2.txt"]);
        assert!(!info.editable);
        let out = dir.path().join("out");
        std::fs::create_dir(&out).expect("mkdir");
        let req = serde_json::from_value(serde_json::json!({ "dest": out, "rename_case_collisions": false })).expect("request");
        a.extract(&req, &|_, _| true, &|_| true).expect("extract");
        assert_eq!(std::fs::read_to_string(out.join("d/a.txt")).expect("first"), "first");
        assert_eq!(std::fs::read_to_string(out.join("d/a 2.txt")).expect("second"), "second");
    }

    #[test]
    fn names_unnamed_streams_after_the_archive() {
        assert_eq!(unnamed(Path::new("/a/plain.txt.xz")).expect("name"), "plain.txt");
    }

    /// A RAR 5 archive of files stored as they are, after its published
    /// format, and where the data of each ends.
    fn rar(files: &[(&str, &[u8])]) -> (Vec<u8>, Vec<usize>) {
        fn vint(mut n: u64) -> Vec<u8> {
            let mut out = Vec::new();
            loop {
                let low = (n & 0x7f) as u8;
                n >>= 7;
                out.push(if n > 0 { low | 0x80 } else { low });
                if n == 0 {
                    return out;
                }
            }
        }
        fn crc(data: &[u8]) -> [u8; 4] {
            let mut c = flate2::Crc::new();
            c.update(data);
            c.sum().to_le_bytes()
        }
        fn block(fields: &[&[u8]]) -> Vec<u8> {
            let body = fields.concat();
            let sized = [vint(body.len() as u64), body].concat();
            [crc(&sized).to_vec(), sized].concat()
        }
        let mut out = b"Rar!\x1a\x07\x01\x00".to_vec();
        let mut ends = Vec::new();
        out.extend(block(&[&[1, 0, 0]]));
        for (name, data) in files {
            let size = vint(data.len() as u64);
            // A file with data; its CRC is given; mode 0644, stored, Unix.
            let mode = vint(0o100644);
            out.extend(block(&[&[2, 2], &size, &[4], &size, &mode, &crc(data), &[0, 1], &vint(name.len() as u64), name.as_bytes()]));
            out.extend(*data);
            ends.push(out.len());
        }
        out.extend(block(&[&[5, 0, 0]]));
        (out, ends)
    }

    #[test]
    fn gives_back_the_whole_files_of_a_damaged_rar() {
        load_test_library();
        let data: Vec<Vec<u8>> = (1..=5u8).map(|n| (0..50_000u32).map(|i| (i.wrapping_mul(2654435761) >> 24) as u8 ^ n).collect()).collect();
        let names = ["文件/1.bin", "文件/2.bin", "文件/3.bin", "文件/4.bin", "文件/5.bin"];
        let files: Vec<(&str, &[u8])> = names.iter().copied().zip(data.iter().map(Vec::as_slice)).collect();
        let (good, ends) = rar(&files);
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("a.rar");
        std::fs::write(&path, &good).unwrap();
        assert_eq!(Archive::open(&path, None).unwrap().test(None, &|_, _| true).unwrap().damaged.len(), 0);
        let cut = good[..ends[3] - 20_000].to_vec();
        // Also a file damaged before the cut.
        let mut worse = cut.clone();
        worse[ends[1] - 100] ^= 0x55;
        // The header of the fourth file.
        let mut header = good.clone();
        header[ends[2] + 12] ^= 0x55;
        for (what, bytes, want, lost) in [
            ("cut", cut, vec![0, 1, 2], vec![names[3]]),
            ("cut between files", good[..ends[2]].to_vec(), vec![0, 1, 2], vec![]),
            ("cut and damaged", worse, vec![0, 2], vec![names[1], names[3]]),
            ("header", header, vec![0, 1, 2], vec![]),
        ] {
            std::fs::write(&path, bytes).unwrap();
            let opened = Archive::open(&path, None).map(|_| ()).map_err(kind);
            let s = crate::salvage::salvage(&path, &|_, _| true).unwrap();
            println!("{what}: open {opened:?}, stopped {}, lost {:?}", s.stopped, s.lost);
            let mut a = s.archive;
            let to = dir.path().join(what);
            std::fs::create_dir(&to).unwrap();
            let req = serde_json::from_value(serde_json::json!({ "dest": to, "rename_case_collisions": false })).unwrap();
            a.extract(&req, &|_, _| true, &|_| true).unwrap();
            assert_eq!(a.info().entries.len(), want.len(), "{what}");
            for i in want {
                assert!(std::fs::read(to.join(names[i])).unwrap() == data[i], "{what} {i}");
            }
            assert_eq!(a.test(None, &|_, _| true).unwrap().damaged.len(), 0, "{what}");
            assert_eq!(s.lost, lost, "{what}");
        }
    }
}
