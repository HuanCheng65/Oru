//! tar and compressed tar (gz, bz2, xz, lzma, lz, zst, lz4, br), streamed with the `tar` crate.
//! Listing reads the whole stream once; extraction streams it again.
use std::cell::Cell;
use std::io::{self, BufRead, BufReader, Read};
use std::path::{Path, PathBuf};
use std::rc::Rc;

use liblzma::stream::{Stream, CONCATENATED};

use crate::archive::Archive;
use crate::encoding;
use crate::error::{ArcError, Result};
use crate::model::{ArchiveInfo, EncodingInfo, Entry, ExtractRequest, ExtractResult, TestResult};
use crate::salvage::Salvaged;
use crate::select::{plan, Planned};
use crate::sink::{ensure_space, read_error, safe_relative, whole_seconds, Progress, Sink};
use crate::volumes::Parts;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Codec {
    None,
    Gzip,
    Bzip2,
    Xz,
    Zstd,
    Lzma,
    Lzip,
    Lz4,
    Brotli,
}

impl Codec {
    /// `name` (lower-case) tells the formats that have no signature.
    pub fn sniff(head: &[u8], name: &str) -> Codec {
        if head.starts_with(&[0x1f, 0x8b]) {
            Codec::Gzip
        } else if head.starts_with(b"BZh") {
            Codec::Bzip2
        } else if head.starts_with(&[0xfd, b'7', b'z', b'X', b'Z', 0]) {
            Codec::Xz
        } else if head.starts_with(&[0x28, 0xb5, 0x2f, 0xfd]) {
            Codec::Zstd
        } else if head.starts_with(b"LZIP") {
            Codec::Lzip
        } else if head.starts_with(&[0x04, 0x22, 0x4d, 0x18]) {
            Codec::Lz4
        } else if name.ends_with(".lzma") || name.ends_with(".tlz") {
            Codec::Lzma
        } else if name.ends_with(".br") || name.ends_with(".tbr") {
            Codec::Brotli
        } else {
            Codec::None
        }
    }

    fn name(self) -> &'static str {
        match self {
            Codec::None => "tar",
            Codec::Gzip => "tar.gz",
            Codec::Bzip2 => "tar.bz2",
            Codec::Xz => "tar.xz",
            Codec::Zstd => "tar.zst",
            Codec::Lzma => "tar.lzma",
            Codec::Lzip => "tar.lz",
            Codec::Lz4 => "tar.lz4",
            Codec::Brotli => "tar.br",
        }
    }

    /// The format of a stream that is not a tar.
    pub fn extension(self) -> &'static str {
        self.name().trim_start_matches("tar.")
    }

    /// 7-Zip does not read a single file in this format either.
    pub fn only_here(self) -> bool {
        matches!(self, Codec::Lzip | Codec::Lz4 | Codec::Brotli)
    }
}

/// Counts compressed bytes consumed, for progress over the whole stream.
pub(crate) struct Counting<R> {
    inner: R,
    pos: std::sync::Arc<std::sync::atomic::AtomicU64>,
}

impl<R> Counting<R> {
    pub(crate) fn new(inner: R) -> (Self, std::sync::Arc<std::sync::atomic::AtomicU64>) {
        let pos = std::sync::Arc::new(std::sync::atomic::AtomicU64::new(0));
        (Counting { inner, pos: pos.clone() }, pos)
    }
}

impl<R: Read> Read for Counting<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = self.inner.read(buf)?;
        self.pos.fetch_add(n as u64, std::sync::atomic::Ordering::Relaxed);
        Ok(n)
    }
}

/// Notes when the data has run out, which the errors of the `tar` crate do
/// not tell from other damage.
struct Ending<R> {
    inner: R,
    ended: Rc<Cell<bool>>,
}

impl<R: Read> Read for Ending<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = self.inner.read(buf)?;
        if n == 0 && !buf.is_empty() {
            self.ended.set(true);
        }
        Ok(n)
    }
}

/// The decoder ends with a frame; a file can hold several, one after another.
struct Lz4Frames<R: BufRead>(lz4_flex::frame::FrameDecoder<R>);

impl<R: BufRead> Read for Lz4Frames<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        loop {
            let n = self.0.read(buf)?;
            if n > 0 || buf.is_empty() || self.0.get_mut().fill_buf()?.is_empty() {
                return Ok(n);
            }
        }
    }
}

pub(crate) fn decoder<R: Read + 'static>(codec: Codec, r: R) -> io::Result<Box<dyn Read>> {
    let r = BufReader::with_capacity(1 << 20, r);
    Ok(match codec {
        Codec::None => Box::new(r),
        Codec::Gzip => Box::new(flate2::read::MultiGzDecoder::new(r)),
        Codec::Bzip2 => Box::new(bzip2::read::MultiBzDecoder::new(r)),
        Codec::Xz => Box::new(liblzma::read::XzDecoder::new_multi_decoder(r)),
        Codec::Lzma => Box::new(liblzma::read::XzDecoder::new_stream(r, Stream::new_lzma_decoder(u64::MAX)?)),
        Codec::Lzip => Box::new(liblzma::read::XzDecoder::new_stream(r, Stream::new_lzip_decoder(u64::MAX, CONCATENATED)?)),
        Codec::Lz4 => Box::new(Lz4Frames(lz4_flex::frame::FrameDecoder::new(r))),
        Codec::Brotli => Box::new(brotli_decompressor::Decompressor::new(r, 1 << 20)),
        Codec::Zstd => Box::new(zstd::stream::read::Decoder::with_buffer(r)?),
    })
}

/// True when the (possibly compressed) stream starts with a tar header.
pub fn is_tar(path: &Path, codec: Codec) -> Result<bool> {
    let mut d = decoder(codec, Parts::open(path))?;
    let mut head = vec![0u8; 512];
    let mut got = 0;
    while got < 512 {
        match d.read(&mut head[got..]) {
            Ok(0) => break,
            Ok(n) => got += n,
            // A corrupt compressed stream is not a tar we can open; let the
            // caller route it elsewhere (and fail there with a clear reason).
            Err(_) => return Ok(false),
        }
    }
    Ok(got == 512 && &head[257..262] == b"ustar")
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Kind {
    File,
    Dir,
    Symlink,
    Hardlink,
    /// Device nodes, FIFOs, pax/GNU metadata already folded into neighbours.
    Skip,
}

struct Meta {
    raw: Vec<u8>,
    kind: Kind,
    size: u64,
    mtime: Option<i64>,
    mode: Option<u32>,
    link: Option<Vec<u8>>,
    junk: bool,
}

impl Meta {
    fn of<R: Read>(e: &tar::Entry<R>) -> Meta {
        let h = e.header();
        use tar::EntryType as T;
        let kind = match h.entry_type() {
            T::Regular | T::Continuous => Kind::File,
            T::Directory => Kind::Dir,
            T::Symlink => Kind::Symlink,
            T::Link => Kind::Hardlink,
            _ => Kind::Skip,
        };
        let raw = e.path_bytes().into_owned();
        let base = raw.rsplit(|b| *b == b'/').find(|s| !s.is_empty()).unwrap_or(&[]);
        Meta {
            junk: base.starts_with(b"._") || base == b".DS_Store" || kind == Kind::Skip,
            raw,
            kind,
            size: e.size(),
            mtime: h.mtime().ok().map(|t| t as i64),
            mode: h.mode().ok(),
            link: e.link_name_bytes().map(|l| l.into_owned()),
        }
    }
}

pub struct TarBackend {
    path: PathBuf,
    codec: Codec,
    metas: Vec<Meta>,
    encoding: Option<EncodingInfo>,
    /// `metas` are the entries before the damage (see `salvage`).
    salvaged: bool,
}

/// Reads `r` to its end; `pos` is the place in the compressed data. The
/// outer error is a cancel, the inner one damage.
fn drain(r: &mut dyn Read, buf: &mut [u8], progress: &Progress, pos: &std::sync::atomic::AtomicU64) -> Result<io::Result<()>> {
    loop {
        match r.read(buf) {
            Ok(0) => return Ok(Ok(())),
            Ok(_) => progress.set(pos.load(std::sync::atomic::Ordering::Relaxed))?,
            Err(e) => return Ok(Err(e)),
        }
    }
}

fn map_read(e: io::Error) -> ArcError {
    if e.kind() == io::ErrorKind::UnexpectedEof {
        ArcError::Truncated(e.to_string())
    } else {
        ArcError::Other(e.to_string())
    }
}

impl TarBackend {
    pub fn open(path: &Path, codec: Codec) -> Result<Self> {
        let volumes = Parts::list(path).len();
        Self::read(path, codec).map_err(|e| match e {
            // Volumes that end too soon lack the next one.
            ArcError::Truncated(_) if volumes > 1 || path.extension().is_some_and(|e| e == "001") => {
                let next = Parts::volume(path, volumes + 1);
                ArcError::MissingVolume(next.file_name().expect("has an extension").to_string_lossy().into_owned())
            }
            e => e,
        })
    }

    fn read(path: &Path, codec: Codec) -> Result<Self> {
        let ended = Rc::new(Cell::new(false));
        let data = Ending { inner: decoder(codec, Parts::open(path))?, ended: ended.clone() };
        let failed = |e: io::Error| if ended.get() { ArcError::Truncated(e.to_string()) } else { map_read(e) };
        let mut ar = tar::Archive::new(data);
        let mut metas = Vec::new();
        for e in ar.entries().map_err(failed)? {
            metas.push(Meta::of(&e.map_err(failed)?));
        }
        let names: Vec<&[u8]> = metas.iter().filter(|m| !m.junk).map(|m| m.raw.as_slice()).collect();
        let encoding = encoding::detect(&names);
        Ok(TarBackend { path: path.to_owned(), codec, metas, encoding, salvaged: false })
    }

    /// Opens what comes before the damage in a tar that does not open.
    pub fn salvage(path: &Path, codec: Codec, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<Salvaged> {
        let progress = Progress::new(Parts::size(path)?.max(1), cb);
        let (counting, pos) = Counting::new(Parts::open(path));
        let ended = Rc::new(Cell::new(false));
        let mut ar = tar::Archive::new(Ending { inner: decoder(codec, counting)?, ended: ended.clone() });
        let mut metas = Vec::new();
        let mut lost = None;
        let mut damage = None;
        let mut buf = vec![0u8; 256 * 1024];
        for e in ar.entries().map_err(map_read)? {
            let mut e = match e.map_err(read_error) {
                Err(e) if e.is_damage() => {
                    damage = Some(e);
                    break;
                }
                e => e?,
            };
            let m = Meta::of(&e);
            let mut size = 0;
            loop {
                match e.read(&mut buf).map_err(read_error) {
                    Ok(0) if size < m.size => damage = Some(ArcError::Truncated("the file ends too soon".into())),
                    Ok(0) => {}
                    Ok(n) => {
                        size += n as u64;
                        progress.set(pos.load(std::sync::atomic::Ordering::Relaxed))?;
                        continue;
                    }
                    Err(e) if e.is_damage() => damage = Some(e),
                    Err(e) => return Err(e),
                }
                break;
            }
            if damage.is_some() {
                lost = Some(m);
                break;
            }
            metas.push(m);
        }
        progress.finish()?;
        let names: Vec<&[u8]> = metas.iter().chain(&lost).filter(|m| !m.junk).map(|m| m.raw.as_slice()).collect();
        let encoding = encoding::detect(&names);
        let tar = TarBackend { path: path.to_owned(), codec, metas, encoding, salvaged: damage.is_some() };
        let lost = lost.filter(|m| !m.junk).map(|m| encoding::decode_name(&m.raw, tar.enc_id()));
        Ok(Salvaged {
            archive: Archive::Tar(tar),
            lost: lost.into_iter().collect(),
            stopped: damage.is_some(),
            // Up to where data is missing, it is as it was packed.
            unsure: damage.is_some_and(|d| !ended.get() && !matches!(d, ArcError::Truncated(_))),
            nameless: false,
        })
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
                path: encoding::decode_name(&m.raw, id).trim_start_matches("./").trim_matches('/').to_owned(),
                is_dir: m.kind == Kind::Dir,
                size: Some(if m.kind == Kind::File { m.size } else { 0 }),
                packed_size: 0,
                mtime: m.mtime,
                encrypted: false,
                link: m.kind == Kind::Symlink,
            })
            .filter(|e| !e.path.is_empty() && e.path != ".")
            .collect();
        ArchiveInfo {
            format: self.codec.name().into(),
            needs_password: false,
            total_size: Some(entries.iter().filter_map(|e| e.size).sum()),
            entries,
            encoding: self.encoding.clone(),
            editable: false,
            volumes: Parts::list(&self.path).len() as u32,
            zip_encryption: None,
            names_encrypted: false,
            comment: None,
        }
    }

    pub fn set_encoding(&mut self, id: &str) -> Result<()> {
        encoding::choose(&mut self.encoding, id)
    }

    pub fn extract(&mut self, req: &ExtractRequest, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<ExtractResult> {
        let info = self.info();
        let names: Vec<(String, u32)> = self.metas.iter().enumerate()
            .filter(|(_, m)| m.junk)
            .map(|(i, m)| (encoding::decode_name(&m.raw, self.enc_id()).trim_start_matches("./").to_owned(), i as u32))
            .collect();
        let hidden = crate::macmeta::Hidden::find(names.iter().map(|(n, i)| (n.as_str(), *i)));
        let Planned { items, total, meta } = plan(&info.entries, &hidden, req)?;
        let root = Path::new(&req.dest);
        ensure_space(root, total)?;
        let wanted: std::collections::HashMap<u32, PathBuf> = items.into_iter().collect();
        // Progress follows the compressed stream: the whole stream is read even
        // when only a few entries are wanted.
        let stream_len = Parts::size(&self.path)?;
        let progress = Progress::new(stream_len.max(1), cb);
        let sink = Sink::new(root, req.quarantine_from.as_deref())?;
        let (counting, pos) = Counting::new(Parts::open(&self.path));
        let mut ar = tar::Archive::new(decoder(self.codec, counting)?);
        let mut hardlinks = Vec::new();
        let id = self.enc_id().to_owned();
        for (i, e) in ar.entries().map_err(map_read)?.take(self.metas.len()).enumerate() {
            let mut e = e.map_err(map_read)?;
            progress.set(pos.load(std::sync::atomic::Ordering::Relaxed))?;
            let Some(rel) = wanted.get(&(i as u32)) else { continue };
            let m = &self.metas[i];
            match m.kind {
                Kind::Dir => sink.dir(rel, m.mtime.map(whole_seconds))?,
                Kind::File => {
                    // Progress is driven by the stream position, not file bytes.
                    let quiet = Progress::new(u64::MAX, &|_, _| true);
                    sink.file(rel, &mut e, m.size, m.mode, m.mtime.map(whole_seconds), &quiet)?;
                    progress.check()?;
                }
                Kind::Symlink => {
                    let target = m.link.as_ref().ok_or_else(|| ArcError::Other("symlink without target".into()))?;
                    sink.symlink(rel, encoding::decode_name(target, &id))?;
                }
                Kind::Hardlink => {
                    let target = m.link.as_ref().ok_or_else(|| ArcError::Other("hard link without target".into()))?;
                    let t = encoding::decode_name(target, &id);
                    hardlinks.push((rel.clone(), safe_relative(t.trim_start_matches("./"))?));
                }
                Kind::Skip => {}
            }
        }
        // The checksum of a compressed tar comes at its end, past the last
        // entry. In one that `salvage` opened the damage is known already.
        let unsure = if self.salvaged {
            false
        } else {
            match drain(&mut ar.into_inner(), &mut vec![0u8; 256 * 1024], &progress, &pos)?.map_err(read_error) {
                Ok(()) => false,
                Err(e) if e.is_damage() => true,
                Err(e) => return Err(e),
            }
        };
        sink.finish()?;
        // Hard links point at files written above; both ends are inside root.
        for (rel, target) in hardlinks {
            std::fs::hard_link(root.join(&target), root.join(&rel))?;
        }
        crate::macmeta::restore(root, &meta, &Default::default())?;
        progress.finish()?;
        Ok(ExtractResult { damaged: Vec::new(), unsure })
    }

    /// Reads the whole stream, past the last entry too: the checksum of a
    /// compressed one comes at its end. After damage nothing further can be
    /// read, so only the first damaged file is known.
    pub fn test(&self, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<TestResult> {
        let files = self.metas.iter().filter(|m| m.kind == Kind::File && !m.junk).count() as u64;
        let progress = Progress::new(Parts::size(&self.path)?.max(1), cb);
        let (counting, pos) = Counting::new(Parts::open(&self.path));
        let mut ar = tar::Archive::new(decoder(self.codec, counting)?);
        let mut buf = vec![0u8; 256 * 1024];
        let mut read = 0;
        let mut damaged = false;
        for e in ar.entries().map_err(map_read)?.take(self.metas.len()) {
            let Ok(mut e) = e else {
                damaged = true;
                break;
            };
            if drain(&mut e, &mut buf, &progress, &pos)?.is_err() {
                damaged = true;
                break;
            }
            read += 1;
        }
        if !damaged && !self.salvaged {
            damaged = drain(&mut ar.into_inner(), &mut buf, &progress, &pos)?.is_err();
        }
        progress.finish()?;
        let at = self.metas.get(read).map(|m| encoding::decode_name(&m.raw, self.enc_id()));
        Ok(TestResult { files, damaged: at.filter(|_| damaged).into_iter().collect(), stopped: damaged })
    }
}

#[cfg(test)]
mod tests {
    use std::io::Write;

    use super::*;
    use crate::archive::Archive;
    use crate::salvage::salvage;

    /// Text that compresses, different for each file.
    fn text(i: u32) -> Vec<u8> {
        let mut n = i + 1;
        (0..60_000).map(|_| {
            n = n.wrapping_mul(1664525).wrapping_add(1013904223);
            b'a' + (n >> 28) as u8
        }).collect()
    }

    fn tar() -> Vec<u8> {
        let mut b = tar::Builder::new(Vec::new());
        for i in 0..8 {
            let mut h = tar::Header::new_gnu();
            h.set_size(60_000);
            h.set_mode(0o644);
            b.append_data(&mut h, format!("文件/{i}.txt"), &text(i)[..]).unwrap();
        }
        b.into_inner().unwrap()
    }

    fn packed(name: &str) -> Vec<u8> {
        fn write<W: Write>(mut w: W) -> W {
            w.write_all(&tar()).unwrap();
            w
        }
        match name {
            "a.tar" => tar(),
            "a.tgz" => write(flate2::write::GzEncoder::new(Vec::new(), Default::default())).finish().unwrap(),
            "a.tar.bz2" => write(bzip2::write::BzEncoder::new(Vec::new(), bzip2::Compression::fast())).finish().unwrap(),
            "a.tar.xz" => write(liblzma::write::XzEncoder::new(Vec::new(), 3)).finish().unwrap(),
            "a.tar.zst" => write(zstd::Encoder::new(Vec::new(), 3).unwrap()).finish().unwrap(),
            _ => unreachable!(),
        }
    }

    #[test]
    fn a_cut_tar_is_incomplete_and_gives_back_the_files_before_the_cut() {
        for name in ["a.tar", "a.tgz", "a.tar.bz2", "a.tar.xz", "a.tar.zst"] {
            let dir = tempfile::tempdir().unwrap();
            let path = dir.path().join(name);
            let whole = packed(name);
            std::fs::write(&path, &whole[..whole.len() * 7 / 10]).unwrap();
            assert!(matches!(Archive::open(&path, None), Err(ArcError::Truncated(_))), "{name}");
            let s = salvage(&path, &|_, _| true).unwrap();
            assert!(s.stopped && !s.unsure, "{name}");
            let mut a = s.archive;
            let names: Vec<String> = a.info().entries.into_iter().map(|e| e.path).collect();
            assert!((2..8).contains(&names.len()), "{name}: {names:?}");
            assert!(s.lost == [format!("文件/{}.txt", names.len())], "{name}: {:?}", s.lost);
            let t = a.test(None, &|_, _| true).unwrap();
            assert_eq!((t.files, t.stopped), (names.len() as u64, false), "{name}");
            let to = dir.path().join("to");
            std::fs::create_dir(&to).unwrap();
            let req = serde_json::from_value(serde_json::json!({ "dest": to, "rename_case_collisions": false })).unwrap();
            a.extract(&req, &|_, _| true, &|_| true).unwrap();
            for (i, n) in names.iter().enumerate() {
                assert!(std::fs::read(to.join(n)).unwrap() == text(i as u32), "{name}: {n}");
            }
        }
    }

    #[test]
    fn files_before_other_damage_are_not_vouched_for() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("a.tar");
        let mut bytes = tar();
        // The header of the fourth file.
        let at = 3 * (512 + 60_416);
        bytes[at..at + 512].fill(b'x');
        std::fs::write(&path, bytes).unwrap();
        assert!(matches!(Archive::open(&path, None), Err(ArcError::Other(_))));
        let s = salvage(&path, &|_, _| true).unwrap();
        assert_eq!((s.archive.info().entries.len(), s.lost.len(), s.stopped, s.unsure), (3, 0, true, true));
    }

    #[test]
    fn an_extraction_tells_that_the_checksum_at_the_end_does_not_match() {
        for (name, back) in [("a.tgz", 8), ("a.tar.zst", 2)] {
            let dir = tempfile::tempdir().unwrap();
            let path = dir.path().join(name);
            let mut bytes = if name == "a.tgz" {
                packed(name)
            } else {
                let mut e = zstd::Encoder::new(Vec::new(), 3).unwrap();
                e.include_checksum(true).unwrap();
                e.write_all(&tar()).unwrap();
                e.finish().unwrap()
            };
            for bad in [false, true] {
                if bad {
                    let at = bytes.len() - back;
                    bytes[at] ^= 0x55;
                }
                std::fs::write(&path, &bytes).unwrap();
                let to = dir.path().join(bad.to_string());
                std::fs::create_dir(&to).unwrap();
                let req = serde_json::from_value(serde_json::json!({ "dest": to, "rename_case_collisions": false })).unwrap();
                let r = Archive::open(&path, None).unwrap().extract(&req, &|_, _| true, &|_| true).unwrap();
                assert_eq!((r.damaged.len(), r.unsure), (0, bad), "{name}");
                assert_eq!(std::fs::read_dir(to.join("文件")).unwrap().count(), 8);
            }
        }
    }

    #[test]
    fn a_split_tar_that_ends_too_soon_lacks_its_next_volume() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("a.tar.001");
        std::fs::write(&path, &tar()[..200_000]).unwrap();
        assert!(matches!(Archive::open(&path, None), Err(ArcError::MissingVolume(n)) if n == "a.tar.002"));
    }
}
