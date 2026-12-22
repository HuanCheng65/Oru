//! Mac metadata in AppleDouble form: the `._name` files Apple's archivers
//! write beside the files they describe (in ZIP, under `__MACOSX/`). They
//! carry a file's extended attributes: Finder tags and colour labels
//! (FinderInfo), custom icons and resource forks, and any other xattr.
//! ZIP and 7z have no field for these, so Finder's own ZIPs and our 7z
//! backups hold them this way, and extraction applies them back.
//!
//! The layout is Apple's (copyfile(3), as `ditto` writes it): an AppleDouble
//! v2 header with a Finder Info entry, whose tail holds an "ATTR" block of
//! extended attributes, and a resource fork entry. Multi-byte fields are
//! big-endian.
use std::collections::HashSet;
use std::ffi::CString;
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::path::Path;

use crate::error::{ArcError, Result};

pub const FINDER_INFO: &str = "com.apple.FinderInfo";
pub const RESOURCE_FORK: &str = "com.apple.ResourceFork";

const MAGIC: u32 = 0x0005_1607;
const VERSION: u32 = 0x0002_0000;
const ENTRY_FINDER_INFO: u32 = 9;
const ENTRY_RESOURCE_FORK: u32 = 2;
/// Header (26 bytes) and two entry descriptors (12 each).
const FINDER_INFO_AT: usize = 50;
const FINDER_INFO_LEN: usize = 32;
/// Finder Info, two bytes of padding, then the ATTR header (36 bytes).
const ATTR_HEADER_AT: usize = FINDER_INFO_AT + FINDER_INFO_LEN + 2;
const ATTR_ENTRIES_AT: usize = ATTR_HEADER_AT + 36;

pub type Attrs = Vec<(String, Vec<u8>)>;

/// Folder inside the destination where extraction writes AppleDouble
/// entries before applying them; removed afterwards.
pub const STAGING: &str = ".oru-mac";

/// Attributes that are not carried: set by the system for the copy on this
/// Mac (provenance, sandbox access lists) or by extraction itself from the
/// archive (quarantine), so a stored value would be wrong or refused.
fn carried(name: &str) -> bool {
    !matches!(name, "com.apple.provenance" | "com.apple.macl" | "com.apple.quarantine")
        && !name.starts_with("com.apple.rootless")
}

/// Finder and AppleDouble files, never shown as entries of their own.
pub fn is_junk(path: &str) -> bool {
    let p = path.trim_matches('/');
    let base = p.rsplit('/').next().unwrap_or(p);
    p == "__MACOSX" || p.starts_with("__MACOSX/") || base == ".DS_Store" || base.starts_with("._")
}

/// The entry an AppleDouble file describes: `__MACOSX/a/._b` and `a/._b`
/// both describe `a/b`. None for anything else.
pub fn described(path: &str) -> Option<String> {
    let p = path.trim_matches('/');
    let p = p.strip_prefix("__MACOSX/").unwrap_or(p);
    let (dir, base) = match p.rsplit_once('/') {
        Some((d, b)) => (Some(d), b),
        None => (None, p),
    };
    let name = base.strip_prefix("._").filter(|n| !n.is_empty())?;
    Some(match dir {
        Some(d) => format!("{d}/{name}"),
        None => name.to_owned(),
    })
}

/// Where Apple's archivers put the AppleDouble file for `path`.
pub fn companion_path(path: &str) -> String {
    match path.rsplit_once('/') {
        Some((dir, name)) => format!("__MACOSX/{dir}/._{name}"),
        None => format!("__MACOSX/._{path}"),
    }
}

/// The attributes worth carrying, in AppleDouble form; None when there are none.
pub fn encode(attrs: &[(String, Vec<u8>)]) -> Result<Option<Vec<u8>>> {
    let attrs: Vec<&(String, Vec<u8>)> = attrs.iter().filter(|(n, _)| carried(n)).collect();
    if attrs.is_empty() {
        return Ok(None);
    }
    let mut finder = [0u8; FINDER_INFO_LEN];
    let mut fork: &[u8] = &[];
    let mut others = Vec::new();
    for (name, value) in attrs {
        match name.as_str() {
            FINDER_INFO => {
                if value.len() != FINDER_INFO_LEN {
                    return Err(ArcError::Other(format!("{FINDER_INFO} is {} bytes, not {FINDER_INFO_LEN}", value.len())));
                }
                finder.copy_from_slice(value);
            }
            RESOURCE_FORK => fork = value,
            _ => others.push((name, value)),
        }
    }
    // Entry descriptors: offset, length, flags, name length, NUL-terminated
    // name, each padded to 4 bytes.
    let mut descriptors = Vec::new();
    let entries_len: usize = others.iter().map(|(n, _)| (11 + n.len() + 1 + 3) & !3).sum();
    let data_start = ATTR_ENTRIES_AT + entries_len;
    let mut data = Vec::new();
    for (name, value) in &others {
        let name_len = name.len() + 1;
        let name_len_u8 = u8::try_from(name_len)
            .map_err(|_| ArcError::Other(format!("extended attribute name too long: {name}")))?;
        let start = descriptors.len();
        descriptors.extend_from_slice(&u32_be(data_start + data.len())?);
        descriptors.extend_from_slice(&u32_be(value.len())?);
        descriptors.extend_from_slice(&0u16.to_be_bytes());
        descriptors.push(name_len_u8);
        descriptors.extend_from_slice(name.as_bytes());
        descriptors.push(0);
        while (descriptors.len() - start) % 4 != 0 {
            descriptors.push(0);
        }
        data.extend_from_slice(value);
    }
    let total = data_start + data.len();
    let mut out = Vec::with_capacity(total + fork.len());
    out.extend_from_slice(&MAGIC.to_be_bytes());
    out.extend_from_slice(&VERSION.to_be_bytes());
    out.extend_from_slice(b"Mac OS X        ");
    out.extend_from_slice(&2u16.to_be_bytes());
    for (id, offset, len) in [
        (ENTRY_FINDER_INFO, FINDER_INFO_AT, total - FINDER_INFO_AT),
        (ENTRY_RESOURCE_FORK, total, fork.len()),
    ] {
        out.extend_from_slice(&id.to_be_bytes());
        out.extend_from_slice(&u32_be(offset)?);
        out.extend_from_slice(&u32_be(len)?);
    }
    out.extend_from_slice(&finder);
    out.extend_from_slice(&[0, 0]);
    out.extend_from_slice(b"ATTR");
    out.extend_from_slice(&0u32.to_be_bytes()); // debug tag
    out.extend_from_slice(&u32_be(total)?);
    out.extend_from_slice(&u32_be(data_start)?);
    out.extend_from_slice(&u32_be(data.len())?);
    out.extend_from_slice(&[0u8; 12]); // reserved
    out.extend_from_slice(&0u16.to_be_bytes()); // flags
    out.extend_from_slice(&u16::try_from(others.len()).map_err(ArcError::other)?.to_be_bytes());
    out.extend_from_slice(&descriptors);
    out.extend_from_slice(&data);
    out.extend_from_slice(fork);
    debug_assert_eq!(out.len(), total + fork.len());
    Ok(Some(out))
}

fn u32_be(n: usize) -> Result<[u8; 4]> {
    u32::try_from(n).map(u32::to_be_bytes).map_err(|_| ArcError::Other("Mac metadata over 4 GB".into()))
}

/// The attributes in an AppleDouble file (those worth carrying).
pub fn decode(bytes: &[u8]) -> Result<Attrs> {
    let bad = |why: &str| ArcError::Other(format!("damaged Mac metadata: {why}"));
    let be32 = |at: usize| -> Result<usize> {
        bytes.get(at..at + 4).map(|b| u32::from_be_bytes(b.try_into().unwrap()) as usize).ok_or_else(|| bad("cut short"))
    };
    let be16 = |at: usize| -> Result<usize> {
        bytes.get(at..at + 2).map(|b| u16::from_be_bytes(b.try_into().unwrap()) as usize).ok_or_else(|| bad("cut short"))
    };
    if be32(0)? as u32 != MAGIC || be32(4)? as u32 != VERSION {
        return Err(bad("not AppleDouble"));
    }
    let slice = |at: usize, len: usize| bytes.get(at..at.checked_add(len)?);
    let mut out = Attrs::new();
    for e in 0..be16(24)? {
        let d = 26 + e * 12;
        let (id, offset, len) = (be32(d)? as u32, be32(d + 4)?, be32(d + 8)?);
        let body = slice(offset, len).ok_or_else(|| bad("entry outside the file"))?;
        match id {
            ENTRY_FINDER_INFO => {
                let finder = body.get(..FINDER_INFO_LEN).ok_or_else(|| bad("short Finder info"))?;
                if finder.iter().any(|b| *b != 0) {
                    out.push((FINDER_INFO.to_owned(), finder.to_vec()));
                }
                let h = offset + FINDER_INFO_LEN + 2;
                if len > FINDER_INFO_LEN + 2 + 36 && slice(h, 4) == Some(b"ATTR") {
                    let mut at = h + 36;
                    for _ in 0..be16(h + 34)? {
                        let (data_at, data_len) = (be32(at)?, be32(at + 4)?);
                        let name_len = *bytes.get(at + 10).ok_or_else(|| bad("cut short"))? as usize;
                        let raw = slice(at + 11, name_len).ok_or_else(|| bad("name outside the file"))?;
                        let name = std::str::from_utf8(raw.strip_suffix(&[0]).unwrap_or(raw))
                            .map_err(|_| bad("attribute name is not UTF-8"))?;
                        let value = slice(data_at, data_len).ok_or_else(|| bad("attribute outside the file"))?;
                        if carried(name) {
                            out.push((name.to_owned(), value.to_vec()));
                        }
                        at = (at + 11 + name_len + 3) & !3;
                    }
                }
            }
            ENTRY_RESOURCE_FORK if len > 0 => out.push((RESOURCE_FORK.to_owned(), body.to_vec())),
            _ => {}
        }
    }
    Ok(out)
}

/// After extraction: applies each AppleDouble file written under STAGING to
/// the entry it describes, then removes STAGING. A `._` file that is not
/// AppleDouble at all is a plain file under that name, not metadata, and
/// stays left out as before; a damaged AppleDouble file is an error.
/// `absent`: paths not written, their data being damaged.
pub fn restore(root: &Path, meta: &[(std::path::PathBuf, std::path::PathBuf)], absent: &HashSet<std::path::PathBuf>) -> Result<()> {
    if meta.is_empty() {
        return Ok(());
    }
    for (at, target) in meta {
        if absent.contains(at) || absent.contains(target) {
            continue;
        }
        let bytes = std::fs::read(root.join(at))?;
        if !bytes.starts_with(&MAGIC.to_be_bytes()) {
            continue;
        }
        apply(&root.join(target), &decode(&bytes)?)?;
    }
    // Not made when every one of them is damaged.
    if meta.iter().any(|(at, _)| !absent.contains(at)) {
        std::fs::remove_dir_all(root.join(STAGING))?;
    }
    Ok(())
}

/// The hidden entries that go with others when those are extracted.
#[derive(Default)]
pub struct Hidden {
    /// Entry path → the AppleDouble entry holding its extended attributes.
    pub appledouble: std::collections::HashMap<String, u32>,
    /// Folder path → its .DS_Store (Finder's view settings for it).
    pub ds_store: std::collections::HashMap<String, u32>,
}

impl Hidden {
    /// From all of an archive's (path, index) pairs.
    pub fn find<'a>(paths: impl Iterator<Item = (&'a str, u32)>) -> Hidden {
        let mut h = Hidden::default();
        for (p, i) in paths {
            let p = p.trim_matches('/');
            if let Some(d) = described(p) {
                h.appledouble.insert(d, i);
            } else if let Some(dir) = p.strip_suffix("/.DS_Store").filter(|d| !d.starts_with("__MACOSX")) {
                h.ds_store.insert(dir.to_owned(), i);
            }
        }
        h
    }
}

fn cpath(p: &Path) -> Result<CString> {
    CString::new(p.as_os_str().as_bytes()).map_err(ArcError::other)
}

/// A file's extended attributes worth carrying; a symlink's own, not its target's.
pub fn read(p: &Path) -> Result<Attrs> {
    let cp = cpath(p)?;
    let opts = libc::XATTR_NOFOLLOW;
    // SAFETY: valid NUL-terminated path; null buffer asks for the size.
    let len = unsafe { libc::listxattr(cp.as_ptr(), std::ptr::null_mut(), 0, opts) };
    if len < 0 {
        return Err(io::Error::last_os_error().into());
    }
    let mut names = vec![0u8; len as usize];
    let got = unsafe { libc::listxattr(cp.as_ptr(), names.as_mut_ptr().cast(), names.len(), opts) };
    if got < 0 {
        return Err(io::Error::last_os_error().into());
    }
    names.truncate(got as usize);
    let mut out = Attrs::new();
    for raw in names.split(|b| *b == 0).filter(|n| !n.is_empty()) {
        let name = String::from_utf8(raw.to_vec())
            .map_err(|_| ArcError::Other(format!("{}: extended attribute name is not UTF-8", p.display())))?;
        if !carried(&name) {
            continue;
        }
        let cn = CString::new(raw).map_err(ArcError::other)?;
        let size = unsafe { libc::getxattr(cp.as_ptr(), cn.as_ptr(), std::ptr::null_mut(), 0, 0, opts) };
        if size < 0 {
            return Err(io::Error::last_os_error().into());
        }
        let mut value = vec![0u8; size as usize];
        let n = unsafe { libc::getxattr(cp.as_ptr(), cn.as_ptr(), value.as_mut_ptr().cast(), value.len(), 0, opts) };
        if n < 0 {
            return Err(io::Error::last_os_error().into());
        }
        value.truncate(n as usize);
        out.push((name, value));
    }
    Ok(out)
}

/// Sets each attribute on `p` itself (not a symlink's target). A file or
/// folder extracted read-only refuses attributes, so its owner is given
/// write permission for the moment and its mode put back afterwards.
pub fn apply(p: &Path, attrs: &[(String, Vec<u8>)]) -> Result<()> {
    use std::os::unix::fs::PermissionsExt;
    let md = std::fs::symlink_metadata(p)?;
    let mode = md.permissions().mode();
    let lend = !md.file_type().is_symlink() && mode & 0o200 == 0;
    if lend {
        std::fs::set_permissions(p, std::fs::Permissions::from_mode(mode | 0o200))?;
    }
    let set = set_all(p, attrs);
    if lend {
        std::fs::set_permissions(p, std::fs::Permissions::from_mode(mode))?;
    }
    set
}

fn set_all(p: &Path, attrs: &[(String, Vec<u8>)]) -> Result<()> {
    let cp = cpath(p)?;
    for (name, value) in attrs.iter().filter(|(n, _)| carried(n)) {
        let cn = CString::new(name.as_bytes()).map_err(ArcError::other)?;
        // SAFETY: valid NUL-terminated strings; the value pointer/length pair is valid.
        let r = unsafe {
            libc::setxattr(cp.as_ptr(), cn.as_ptr(), value.as_ptr().cast(), value.len(), 0, libc::XATTR_NOFOLLOW)
        };
        if r < 0 {
            let e = io::Error::last_os_error();
            return Err(ArcError::Other(format!("{}: cannot set {name}: {e}", p.display())));
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn paths() {
        assert_eq!(described("__MACOSX/a/b/._c.txt").as_deref(), Some("a/b/c.txt"));
        assert_eq!(described("a/._c").as_deref(), Some("a/c"));
        assert_eq!(described("__MACOSX/._top").as_deref(), Some("top"));
        assert_eq!(described("a/c"), None);
        assert_eq!(described("a/._"), None);
        assert_eq!(companion_path("a/b/c.txt"), "__MACOSX/a/b/._c.txt");
        assert_eq!(companion_path("top"), "__MACOSX/._top");
        assert!(is_junk("__MACOSX") && is_junk("__MACOSX/x") && is_junk("a/._b") && is_junk("a/.DS_Store"));
        assert!(!is_junk("a/b"));
    }

    #[test]
    fn round_trip() {
        let mut finder = vec![0u8; 32];
        finder[9] = 0x0c;
        let attrs: Attrs = vec![
            (FINDER_INFO.into(), finder),
            ("com.apple.metadata:_kMDItemUserTags".into(), b"tags".to_vec()),
            ("com.apple.provenance".into(), b"skip".to_vec()),
            ("com.example.x".into(), b"hello".to_vec()),
            (RESOURCE_FORK.into(), b"fork".to_vec()),
        ];
        let bytes = encode(&attrs).unwrap().unwrap();
        let back = decode(&bytes).unwrap();
        let expect: Attrs = attrs.into_iter().filter(|(n, _)| n != "com.apple.provenance").collect();
        let sorted = |mut v: Attrs| { v.sort(); v };
        assert_eq!(sorted(back), sorted(expect));
        assert_eq!(encode(&[("com.apple.quarantine".into(), b"q".to_vec())]).unwrap(), None);
    }

    #[test]
    fn reads_ditto_bytes() {
        // The bytes `ditto -c -k --sequesterRsrc` wrote for a file with
        // Finder info, a tag list, provenance and one custom attribute.
        let mut b = Vec::new();
        b.extend_from_slice(&MAGIC.to_be_bytes());
        b.extend_from_slice(&VERSION.to_be_bytes());
        b.extend_from_slice(b"Mac OS X        ");
        b.extend_from_slice(&2u16.to_be_bytes());
        for (id, off, len) in [(9u32, 0x32u32, 0xcfu32), (2, 0x101, 0)] {
            b.extend_from_slice(&id.to_be_bytes());
            b.extend_from_slice(&off.to_be_bytes());
            b.extend_from_slice(&len.to_be_bytes());
        }
        let mut finder = [0u8; 32];
        finder[9] = 0x0c;
        b.extend_from_slice(&finder);
        b.extend_from_slice(&[0, 0]);
        b.extend_from_slice(b"ATTR");
        for v in [0u32, 0x101, 0xe4, 0x1d, 0, 0, 0] {
            b.extend_from_slice(&v.to_be_bytes());
        }
        b.extend_from_slice(&0u16.to_be_bytes());
        b.extend_from_slice(&3u16.to_be_bytes());
        for (off, len, name) in [
            (0xe4u32, 0x0du32, "com.apple.metadata:_kMDItemUserTags"),
            (0xf1, 0x0b, "com.apple.provenance"),
            (0xfc, 0x05, "com.example.test"),
        ] {
            let start = b.len();
            b.extend_from_slice(&off.to_be_bytes());
            b.extend_from_slice(&len.to_be_bytes());
            b.extend_from_slice(&0u16.to_be_bytes());
            b.push((name.len() + 1) as u8);
            b.extend_from_slice(name.as_bytes());
            b.push(0);
            while (b.len() - start) % 4 != 0 {
                b.push(0);
            }
        }
        assert_eq!(b.len(), 0xe4);
        b.extend_from_slice("(\"红色\\n6\")".as_bytes());
        b.extend_from_slice(&[1, 2, 0, 0x7c, 0xc5, 0x3c, 0x82, 0xa7, 0xdd, 0x02, 0x34]);
        b.extend_from_slice(b"hello");
        assert_eq!(b.len(), 0x101);
        let got = decode(&b).unwrap();
        let names: Vec<&str> = got.iter().map(|(n, _)| n.as_str()).collect();
        assert_eq!(names, [FINDER_INFO, "com.apple.metadata:_kMDItemUserTags", "com.example.test"]);
        assert_eq!(got[2].1, b"hello");
        // What we write for the same attributes reads back the same.
        let again = decode(&encode(&got).unwrap().unwrap()).unwrap();
        assert_eq!(again, got);
    }

    #[test]
    fn refuses_garbage() {
        assert!(decode(b"not appledouble").is_err());
        let mut bytes = encode(&[("a.b".into(), b"v".to_vec())]).unwrap().unwrap();
        bytes.truncate(bytes.len() - 1);
        assert!(decode(&bytes).is_err());
    }
}
