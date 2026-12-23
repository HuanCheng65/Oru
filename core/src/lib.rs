//! arccore: archive engine for the macOS app, exposed through a small C ABI.
//!
//! Every call that can fail returns a JSON string `{"ok": ...}` or
//! `{"err": {"kind": ..., "detail": ...}}`, freed with `arc_string_free`.
//! Progress callbacks run on worker threads and return `false` to cancel.
pub mod archive;
pub mod carve;
pub mod compress;
pub mod encoding;
pub mod error;
pub mod filter;
mod gitindex;
pub mod macmeta;
pub mod model;
pub mod salvage;
pub mod select;
pub mod sevenzip;
pub mod sink;
pub mod streamfmt;
pub mod tarfmt;
mod tarwrite;
pub mod update;
pub mod volumes;
pub mod zipfmt;

use std::ffi::{c_char, c_void, CStr, CString};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::Path;

use archive::Archive;
use error::{ArcError, Result};
use model::{CompressRequest, ExtractRequest, SalvageResult, UpdateRequest, ScanRequest};

pub struct ArcHandle(Archive);

pub type ArcProgressFn = extern "C" fn(ctx: *mut c_void, done: u64, total: u64) -> bool;
/// Asked, with the free bytes, whether to go on once free space falls below
/// the request's space_floor. It may block until the user answers.
pub type ArcLowSpaceFn = extern "C" fn(ctx: *mut c_void, free: u64) -> bool;

/// The callback context crosses threads; the Swift side guarantees it is thread-safe.
struct Ctx(*mut c_void);
unsafe impl Sync for Ctx {}
unsafe impl Send for Ctx {}

fn envelope<T: serde::Serialize>(r: Result<T>) -> *mut c_char {
    let v = match r {
        Ok(v) => serde_json::json!({ "ok": v }),
        Err(e) => serde_json::json!({ "err": e }),
    };
    CString::new(v.to_string()).expect("JSON has no NUL").into_raw()
}

/// Run `f`, turning a panic into an error result instead of aborting the app.
fn guarded<T: serde::Serialize>(f: impl FnOnce() -> Result<T>) -> *mut c_char {
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(r) => envelope(r),
        Err(p) => {
            let msg = p.downcast_ref::<String>().cloned()
                .or_else(|| p.downcast_ref::<&str>().map(|s| s.to_string()))
                .unwrap_or_else(|| "panic".into());
            envelope::<()>(Err(ArcError::Other(format!("internal error: {msg}"))))
        }
    }
}

unsafe fn str_arg<'a>(p: *const c_char) -> Result<&'a str> {
    if p.is_null() {
        return Err(ArcError::Other("null string argument".into()));
    }
    // SAFETY: caller passes a valid NUL-terminated UTF-8 string.
    unsafe { CStr::from_ptr(p) }.to_str().map_err(ArcError::other)
}

unsafe fn opt_str_arg<'a>(p: *const c_char) -> Result<Option<&'a str>> {
    if p.is_null() { Ok(None) } else { unsafe { str_arg(p) }.map(Some) }
}

/// Load the bundled 7-Zip library (`lib7zarc.dylib`). Call once before
/// opening archives.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn arc_load_sevenzip(path: *const c_char) -> *mut c_char {
    guarded(|| sevenzip::load_library(Path::new(unsafe { str_arg(path) }?)))
}

/// Open an archive. On success `*out_handle` is set and the result carries
/// `ArchiveInfo`; on failure `*out_handle` is null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn arc_open(
    path: *const c_char,
    password: *const c_char,
    out_handle: *mut *mut ArcHandle,
) -> *mut c_char {
    unsafe { *out_handle = std::ptr::null_mut() };
    guarded(|| {
        let path = unsafe { str_arg(path) }?;
        let pw = unsafe { opt_str_arg(password) }?;
        let a = Archive::open(Path::new(path), pw)?;
        let info = a.info();
        unsafe { *out_handle = Box::into_raw(Box::new(ArcHandle(a))) };
        Ok(info)
    })
}

/// Opens the files still whole in a damaged ZIP, tar, RAR or 7z. Result: SalvageResult.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn arc_salvage(
    path: *const c_char,
    cb: ArcProgressFn,
    ctx: *mut c_void,
    out_handle: *mut *mut ArcHandle,
) -> *mut c_char {
    unsafe { *out_handle = std::ptr::null_mut() };
    let ctx = Ctx(ctx);
    guarded(|| {
        let path = unsafe { str_arg(path) }?;
        let ctx = &ctx;
        let s = salvage::salvage(Path::new(path), &move |done, total| cb(ctx.0, done, total))?;
        let info = s.archive.info();
        unsafe { *out_handle = Box::into_raw(Box::new(ArcHandle(s.archive))) };
        Ok(SalvageResult { info, lost: s.lost, stopped: s.stopped, unsure: s.unsure, nameless: s.nameless })
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn arc_set_encoding(h: *mut ArcHandle, id: *const c_char) -> *mut c_char {
    guarded(|| {
        let a = unsafe { h.as_mut() }.ok_or_else(|| ArcError::Other("null handle".into()))?;
        a.0.set_encoding(unsafe { str_arg(id) }?)?;
        Ok(a.0.info())
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn arc_extract(
    h: *mut ArcHandle,
    request_json: *const c_char,
    cb: ArcProgressFn,
    low_space: ArcLowSpaceFn,
    ctx: *mut c_void,
) -> *mut c_char {
    let ctx = Ctx(ctx);
    guarded(|| {
        let a = unsafe { h.as_mut() }.ok_or_else(|| ArcError::Other("null handle".into()))?;
        let req: ExtractRequest = serde_json::from_str(unsafe { str_arg(request_json) }?).map_err(ArcError::other)?;
        let ctx = &ctx;
        a.0.extract(&req, &move |done, total| cb(ctx.0, done, total), &move |free| low_space(ctx.0, free))
    })
}

/// What compressing would leave out, and what there is to leave out.
/// Result: ScanResult.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn arc_scan(request_json: *const c_char, cb: ArcProgressFn, ctx: *mut c_void) -> *mut c_char {
    let ctx = Ctx(ctx);
    guarded(|| {
        let req: ScanRequest = serde_json::from_str(unsafe { str_arg(request_json) }?).map_err(ArcError::other)?;
        let ctx = &ctx;
        filter::scan(&req, &move |done, total| cb(ctx.0, done, total))
    })
}

/// What compressing would write. Request: ScanRequest. Result: [Listed].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn arc_list(request_json: *const c_char, cb: ArcProgressFn, ctx: *mut c_void) -> *mut c_char {
    let ctx = Ctx(ctx);
    guarded(|| {
        let req: ScanRequest = serde_json::from_str(unsafe { str_arg(request_json) }?).map_err(ArcError::other)?;
        let ctx = &ctx;
        compress::list(&req, &move |done, total| cb(ctx.0, done, total))
    })
}

/// Read the whole archive without writing anything. Result: TestResult.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn arc_test(
    h: *mut ArcHandle,
    password: *const c_char,
    cb: ArcProgressFn,
    ctx: *mut c_void,
) -> *mut c_char {
    let ctx = Ctx(ctx);
    guarded(|| {
        let a = unsafe { h.as_mut() }.ok_or_else(|| ArcError::Other("null handle".into()))?;
        let pw = unsafe { opt_str_arg(password) }?;
        let ctx = &ctx;
        a.0.test(pw, &move |done, total| cb(ctx.0, done, total))
    })
}

/// Which of a JSON array of passwords fits the archive (`Archive::fitting`).
/// Result: its index, or null when none does.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn arc_fitting(h: *mut ArcHandle, passwords_json: *const c_char) -> *mut c_char {
    guarded(|| {
        let a = unsafe { h.as_mut() }.ok_or_else(|| ArcError::Other("null handle".into()))?;
        let passwords: Vec<String> = serde_json::from_str(unsafe { str_arg(passwords_json) }?).map_err(ArcError::other)?;
        a.0.fitting(&passwords)
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn arc_compress(
    request_json: *const c_char,
    cb: ArcProgressFn,
    ctx: *mut c_void,
) -> *mut c_char {
    let ctx = Ctx(ctx);
    guarded(|| {
        let req: CompressRequest = serde_json::from_str(unsafe { str_arg(request_json) }?).map_err(ArcError::other)?;
        let ctx = &ctx;
        compress::compress(&req, &move |done, total| cb(ctx.0, done, total))
    })
}

/// Write an edited copy of the archive beside it. Result: UpdateResult.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn arc_update(
    h: *mut ArcHandle,
    request_json: *const c_char,
    cb: ArcProgressFn,
    ctx: *mut c_void,
) -> *mut c_char {
    let ctx = Ctx(ctx);
    guarded(|| {
        let a = unsafe { h.as_mut() }.ok_or_else(|| ArcError::Other("null handle".into()))?;
        let req: UpdateRequest = serde_json::from_str(unsafe { str_arg(request_json) }?).map_err(ArcError::other)?;
        let ctx = &ctx;
        a.0.update(&req, &move |done, total| cb(ctx.0, done, total))
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn arc_close(h: *mut ArcHandle) {
    if !h.is_null() {
        drop(unsafe { Box::from_raw(h) });
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn arc_string_free(s: *mut c_char) {
    if !s.is_null() {
        drop(unsafe { CString::from_raw(s) });
    }
}
