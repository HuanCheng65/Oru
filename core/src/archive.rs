//! Format routing. Each format has exactly one backend; the choice is made
//! from the file's leading bytes and never retried on another engine.
use std::fs::File;
use std::io::Read;
use std::path::Path;

use crate::error::{ArcError, Result};
use crate::model::{ArchiveInfo, ExtractRequest, UpdateRequest, UpdateResult};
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
        // Byte-split volumes (.001) and multi-disk ZIPs: only 7-Zip joins them.
        if name.ends_with(".001") {
            return Ok(Archive::Seven(SevenBackend::open(path, password)?));
        }
        if h.starts_with(b"PK\x03\x04") || h.starts_with(b"PK\x05\x06") || h.starts_with(b"PK\x07\x08") {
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
