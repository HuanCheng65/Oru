//! tar and compressed tar (gz, bz2, xz, zst), streamed with the `tar` crate.
//! Listing reads the whole stream once; extraction streams it again.
use std::fs::File;
use std::io::{self, BufReader, Read};
use std::path::{Path, PathBuf};

use crate::encoding;
use crate::error::{ArcError, Result};
use crate::model::{ArchiveInfo, EncodingInfo, Entry, ExtractRequest};
use crate::select::{plan, Planned};
use crate::sink::{ensure_space, safe_relative, whole_seconds, Progress, Sink};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Codec {
    None,
    Gzip,
    Bzip2,
    Xz,
    Zstd,
}

impl Codec {
    pub fn sniff(head: &[u8]) -> Codec {
        if head.starts_with(&[0x1f, 0x8b]) {
            Codec::Gzip
        } else if head.starts_with(b"BZh") {
            Codec::Bzip2
        } else if head.starts_with(&[0xfd, b'7', b'z', b'X', b'Z', 0]) {
            Codec::Xz
        } else if head.starts_with(&[0x28, 0xb5, 0x2f, 0xfd]) {
            Codec::Zstd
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
        }
    }
}

/// Counts compressed bytes consumed, for progress over the whole stream.
struct Counting<R> {
    inner: R,
    pos: std::sync::Arc<std::sync::atomic::AtomicU64>,
}

impl<R: Read> Read for Counting<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = self.inner.read(buf)?;
        self.pos.fetch_add(n as u64, std::sync::atomic::Ordering::Relaxed);
        Ok(n)
    }
}

fn decoder<R: Read + 'static>(codec: Codec, r: R) -> io::Result<Box<dyn Read>> {
    let r = BufReader::with_capacity(1 << 20, r);
    Ok(match codec {
        Codec::None => Box::new(r),
        Codec::Gzip => Box::new(flate2::read::MultiGzDecoder::new(r)),
        Codec::Bzip2 => Box::new(bzip2::read::MultiBzDecoder::new(r)),
        Codec::Xz => Box::new(xz2::read::XzDecoder::new_multi_decoder(r)),
        Codec::Zstd => Box::new(zstd::stream::read::Decoder::with_buffer(r)?),
    })
}

/// True when the (possibly compressed) stream starts with a tar header.
pub fn is_tar(path: &Path, codec: Codec) -> Result<bool> {
    let mut d = decoder(codec, File::open(path)?)?;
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

pub struct TarBackend {
    path: PathBuf,
    codec: Codec,
    metas: Vec<Meta>,
    encoding: Option<EncodingInfo>,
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
        let mut ar = tar::Archive::new(decoder(codec, File::open(path)?)?);
        let mut metas = Vec::new();
        for e in ar.entries().map_err(map_read)? {
            let e = e.map_err(map_read)?;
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
            metas.push(Meta {
                junk: base.starts_with(b"._") || base == b".DS_Store" || kind == Kind::Skip,
                raw,
                kind,
                size: e.size(),
                mtime: h.mtime().ok().map(|t| t as i64),
                mode: h.mode().ok(),
                link: e.link_name_bytes().map(|l| l.into_owned()),
            });
        }
        let names: Vec<&[u8]> = metas.iter().filter(|m| !m.junk).map(|m| m.raw.as_slice()).collect();
        let encoding = encoding::detect(&names);
        Ok(TarBackend { path: path.to_owned(), codec, metas, encoding })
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
            volumes: 1,
            zip_encryption: None,
            names_encrypted: false,
            comment: None,
        }
    }

    pub fn set_encoding(&mut self, id: &str) -> Result<()> {
        if !encoding::is_known(id) {
            return Err(ArcError::Other(format!("unknown encoding {id}")));
        }
        let enc = self.encoding.as_mut().ok_or_else(|| ArcError::Other("archive has no legacy file names".into()))?;
        enc.current = id.to_owned();
        enc.unsure = false;
        Ok(())
    }

    pub fn extract(&mut self, req: &ExtractRequest, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<()> {
        let info = self.info();
        // tar keeps extended attributes in its own headers, not AppleDouble
        // entries; those are not read yet.
        let Planned { items, total, meta: _ } = plan(&info.entries, &crate::macmeta::Hidden::default(), req)?;
        let root = Path::new(&req.dest);
        ensure_space(root, total)?;
        let wanted: std::collections::HashMap<u32, PathBuf> = items.into_iter().collect();
        // Progress follows the compressed stream: the whole stream is read even
        // when only a few entries are wanted.
        let stream_len = std::fs::metadata(&self.path)?.len();
        let progress = Progress::new(stream_len.max(1), cb);
        let sink = Sink::new(root, req.quarantine_from.as_deref())?;
        let pos = std::sync::Arc::new(std::sync::atomic::AtomicU64::new(0));
        let counting = Counting { inner: File::open(&self.path)?, pos: pos.clone() };
        let mut ar = tar::Archive::new(decoder(self.codec, counting)?);
        let mut hardlinks = Vec::new();
        let id = self.enc_id().to_owned();
        for (i, e) in ar.entries().map_err(map_read)?.enumerate() {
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
        sink.finish()?;
        // Hard links point at files written above; both ends are inside root.
        for (rel, target) in hardlinks {
            std::fs::hard_link(root.join(&target), root.join(&rel))?;
        }
        progress.finish()
    }
}
