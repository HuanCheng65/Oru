//! Format routing. Each format has exactly one backend; the choice is made
//! from the file's leading bytes and never retried on another engine.
use std::fs::File;
use std::io::Read;
use std::path::Path;

use crate::error::{ArcError, Result};
use crate::model::{ArchiveInfo, ExtractRequest, UpdateRequest, UpdateResult, TestResult};
use crate::sevenzip::SevenBackend;
use crate::streamfmt::StreamBackend;
use crate::tarfmt::{self, Codec, TarBackend};
use crate::zipfmt::{self, ZipBackend};

pub enum Archive {
    Zip(ZipBackend),
    Seven(SevenBackend),
    Tar(TarBackend),
    Stream(StreamBackend),
}

/// How much is read to tell whether a password fits.
pub(crate) const FIT_BYTES: u64 = 16 << 20;

/// The file to try passwords on, of the encrypted ones given with their
/// sizes and what reading them takes: the least work, but one of a few bytes
/// proves little (the checksum of a single byte comes out right for one
/// wrong password in 256).
pub(crate) fn fit_sample<I>(encrypted: impl Iterator<Item = (I, u64, u64)>) -> Result<I> {
    encrypted
        .min_by_key(|(_, size, work)| if *size >= 16 { (0, *work) } else { (1, u64::MAX - size) })
        .map(|(i, ..)| i)
        .ok_or_else(|| ArcError::Other("nothing in the archive is encrypted".into()))
}

fn head(path: &Path) -> Result<Vec<u8>> {
    let mut f = File::open(path)?;
    let mut buf = vec![0u8; 1024];
    let mut got = 0;
    while got < buf.len() {
        let n = f.read(&mut buf[got..])?;
        if n == 0 {
            break;
        }
        got += n;
    }
    buf.truncate(got);
    Ok(buf)
}

impl Archive {
    pub fn open(path: &Path, password: Option<&str>) -> Result<Archive> {
        let h = head(path)?;
        let name = path.file_name().map(|n| n.to_string_lossy().to_lowercase()).unwrap_or_default();
        // Byte-split volumes: a tar in them is read here in one step, 7-Zip
        // joins the rest.
        if let Some(whole) = name.strip_suffix(".001") {
            let codec = Codec::sniff(&h, whole);
            if tarfmt::is_tar(path, codec)? {
                return Ok(Archive::Tar(TarBackend::open(path, codec)?));
            }
            return Ok(Archive::Seven(SevenBackend::open(path, password)?));
        }
        if h.starts_with(b"PK\x03\x04") || h.starts_with(b"PK\x05\x06") || h.starts_with(b"PK\x07\x08") {
            // Only 7-Zip joins these.
            if zipfmt::is_multi_disk(path) {
                return Ok(Archive::Seven(SevenBackend::open(path, password)?));
            }
            let zip = ZipBackend::open(path)?;
            if let Some(names) = zip.names_if_repeated()? {
                return Ok(Archive::Seven(SevenBackend::open_zip(path, password, names)?));
            }
            return Ok(Archive::Zip(zip));
        }
        if h.len() >= 262 && &h[257..262] == b"ustar" {
            return Ok(Archive::Tar(TarBackend::open(path, Codec::None)?));
        }
        let codec = Codec::sniff(&h, &name);
        if codec != Codec::None && tarfmt::is_tar(path, codec)? {
            return Ok(Archive::Tar(TarBackend::open(path, codec)?));
        }
        if codec.only_here() {
            return Ok(Archive::Stream(StreamBackend::open(path, codec)?));
        }
        if h.is_empty() {
            return Err(ArcError::Truncated("empty file".into()));
        }
        // 7z, RAR, single compressed files, ISO, CAB and anything else 7-Zip reads.
        Ok(Archive::Seven(SevenBackend::open(path, password)?))
    }

    pub fn info(&self) -> ArchiveInfo {
        match self {
            Archive::Zip(z) => z.info(),
            Archive::Seven(s) => s.info(),
            Archive::Tar(t) => t.info(),
            Archive::Stream(s) => s.info(),
        }
    }

    pub fn set_encoding(&mut self, id: &str) -> Result<()> {
        match self {
            Archive::Zip(z) => z.set_encoding(id),
            Archive::Tar(t) => t.set_encoding(id),
            Archive::Seven(s) => s.set_encoding(id),
            Archive::Stream(_) => Err(ArcError::Other("a single compressed file stores no names".into())),
        }
    }

    /// `low_space` is asked, with the free bytes, whether to go on once a
    /// file of unknown size brings free space below `req.space_floor`. Only
    /// 7-Zip's formats and single compressed files have such: ZIP and tar
    /// record every size.
    pub fn extract(
        &mut self,
        req: &ExtractRequest,
        cb: &(dyn Fn(u64, u64) -> bool + Sync),
        low_space: &(dyn Fn(u64) -> bool + Sync),
    ) -> Result<()> {
        match self {
            Archive::Zip(z) => z.extract(req, cb),
            Archive::Seven(s) => s.extract(req, cb, low_space),
            Archive::Tar(t) => t.extract(req, cb),
            Archive::Stream(s) => s.extract(req, cb, low_space),
        }
    }

    /// Reads everything the archive holds, checking it as an extraction
    /// would, and writes nothing.
    pub fn test(&self, password: Option<&str>, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<TestResult> {
        match self {
            Archive::Zip(z) => z.test(password, cb),
            Archive::Seven(s) => s.test(password, cb),
            Archive::Tar(t) => t.test(cb),
            Archive::Stream(s) => s.test(cb),
        }
    }

    /// The first of `passwords` that the archive's encrypted data does not
    /// rule out, for an archive opened without one. One small file is read
    /// with each, `FIT_BYTES` of it at most: past that, only a file stored
    /// uncompressed could still turn out not to fit, and reading it does so.
    pub fn fitting(&self, passwords: &[String]) -> Result<Option<usize>> {
        for (i, pw) in passwords.iter().enumerate() {
            let fits = match self {
                Archive::Zip(z) => z.fits(pw)?,
                Archive::Seven(s) => s.fits(pw)?,
                Archive::Tar(_) | Archive::Stream(_) => return Err(ArcError::Other("this format has no password".into())),
            };
            if fits {
                return Ok(Some(i));
            }
        }
        Ok(None)
    }

    /// Writes an edited copy beside the archive (see `UpdateRequest`); the
    /// archive itself is not touched.
    pub fn update(&mut self, req: &UpdateRequest, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<UpdateResult> {
        match self {
            Archive::Zip(z) => z.update(req, cb),
            Archive::Seven(s) => s.update(req, cb),
            Archive::Tar(_) | Archive::Stream(_) => Err(ArcError::Other("only ZIP and 7z archives can be edited".into())),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Every kind of encryption, with a file too long to be read whole, in
    /// each way a wrong password shows: compressed data that makes no sense,
    /// and stored data that only its checksum tells apart.
    #[test]
    fn finds_the_password_that_fits() {
        crate::sevenzip::tests::load_test_library();
        let dir = tempfile::tempdir().unwrap();
        let text = "a line of text that shrinks well\n".repeat(3000);
        std::fs::write(dir.path().join("text.txt"), &text).unwrap();
        std::fs::write(dir.path().join("tiny.txt"), "x").unwrap();
        std::fs::write(dir.path().join("long.txt"), text.repeat(400)).unwrap();
        // Enough wrong ones that some pass ZipCrypto's one-byte check.
        let mut passwords: Vec<String> = (0..600).map(|i| format!("wrong {i}")).collect();
        for (format, encryption) in [("zip", Some("standard")), ("zip", Some("aes256")), ("7z", None)] {
            for level in ["store", "normal"] {
                for files in [&["text.txt", "tiny.txt"][..], &["long.txt"][..]] {
                    let out = dir.path().join("out").with_extension(format);
                    let sources: Vec<_> = files.iter().map(|f| dir.path().join(f)).collect();
                    let req = serde_json::from_value(serde_json::json!({
                        "sources": sources, "output": out, "format": format, "password": "right", "encryption": encryption,
                        "encrypt_names": false, "level": level, "keep_mac_metadata": false, "windows_names": true,
                    }))
                    .unwrap();
                    crate::compress::compress(&req, &|_, _| true).unwrap();
                    let archive = Archive::open(&out, None).unwrap();
                    let what = format!("{format} {encryption:?} {level} {files:?}");
                    let few = if format == "7z" { 3 } else { passwords.len() };
                    // Longer than FIT_BYTES and stored: not ruled out is all that can be said.
                    if !(level == "store" && files == ["long.txt"]) {
                        assert_eq!(archive.fitting(&passwords[..few]).unwrap(), None, "{what}");
                    }
                    passwords.insert(1, "right".into());
                    let found = archive.fitting(&passwords[..few]).unwrap();
                    passwords.remove(1);
                    assert!(found == Some(1) || level == "store" && files == ["long.txt"] && found.is_some(), "{what}: {found:?}");
                    std::fs::remove_file(&out).unwrap();
                }
            }
        }
    }

    /// Two files of data that cannot shrink, packed as `format`, with one
    /// byte changed.
    fn damaged(dir: &Path, format: &str) -> std::path::PathBuf {
        let noise = |seed: u32| -> Vec<u8> {
            let mut x = seed;
            (0..100_000)
                .map(|_| {
                    x ^= x << 13;
                    x ^= x >> 17;
                    x ^= x << 5;
                    x as u8
                })
                .collect()
        };
        std::fs::write(dir.join("a.bin"), noise(1)).unwrap();
        std::fs::write(dir.join("b.bin"), noise(2)).unwrap();
        let out = dir.join("out").with_extension(format);
        if format == "gz" {
            let gz = flate2::write::GzEncoder::new(File::create(&out).unwrap(), flate2::Compression::fast());
            let mut tar = tar::Builder::new(gz);
            tar.append_path_with_name(dir.join("a.bin"), "a.bin").unwrap();
            tar.append_path_with_name(dir.join("b.bin"), "b.bin").unwrap();
            tar.into_inner().unwrap().finish().unwrap();
        } else {
            let req = serde_json::from_value(serde_json::json!({
                "sources": [dir.join("a.bin"), dir.join("b.bin")], "output": out, "format": format,
                "encrypt_names": false, "level": "fast", "keep_mac_metadata": false,
                "windows_names": true,
            }))
            .unwrap();
            crate::compress::compress(&req, &|_, _| true).unwrap();
        }
        let ok = Archive::open(&out, None).unwrap().test(None, &|_, _| true).unwrap();
        assert_eq!((ok.files, ok.damaged.len(), ok.stopped), (2, 0, false));
        let mut bytes = std::fs::read(&out).unwrap();
        // A gzip stream damaged halfway does not even open; its checksum,
        // eight bytes from the end, is read only after everything else.
        let at = if format == "gz" { bytes.len() - 8 } else { bytes.len() / 4 };
        bytes[at] ^= 0x55;
        std::fs::write(&out, bytes).unwrap();
        out
    }

    #[test]
    fn a_test_names_the_damaged_file_and_writes_nothing() {
        crate::sevenzip::tests::load_test_library();
        let dir = tempfile::tempdir().unwrap();
        let zip = damaged(dir.path(), "zip");
        let archive = Archive::open(&zip, None).unwrap();
        let first = archive.info().entries[0].path.clone();
        let r = archive.test(None, &|_, _| true).unwrap();
        assert_eq!((r.damaged, r.stopped), (vec![first], false));
        let gz = damaged(dir.path(), "gz");
        let r = Archive::open(&gz, None).unwrap().test(None, &|_, _| true).unwrap();
        assert!(r.stopped);
        let seven = damaged(dir.path(), "7z");
        let r = Archive::open(&seven, None).unwrap().test(None, &|_, _| true).unwrap();
        assert!(!r.damaged.is_empty());
        assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 5);
    }
}
