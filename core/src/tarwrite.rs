//! Writing tar, plain or compressed. Permissions and links are kept; the
//! owner is not, as an account on this Mac means nothing elsewhere.
use std::collections::HashMap;
use std::fs::File;
use std::io::{self, BufWriter, Read, Write};
use std::path::Path;
use std::time::SystemTime;

use flate2::{Compress, Compression, Crc, FlushCompress, Status};
use rayon::prelude::*;
use tar::{Builder, EntryType, Header};

use crate::compress::{at, Item};
use crate::error::{ArcError, Result};
use crate::macmeta;
use crate::model::{ArchiveFormat, Level};
use crate::sink::Progress;

pub(crate) fn write<W: Write>(
    out: W,
    format: ArchiveFormat,
    level: Level,
    items: &[Item],
    meta: &[(String, macmeta::Attrs)],
    progress: &Progress,
) -> Result<()> {
    let out = BufWriter::with_capacity(1 << 20, out);
    let pick = |store: u32, fast: u32, normal: u32, small: u32| match level {
        Level::Store => store,
        Level::Fast => fast,
        Level::Normal => normal,
        Level::Small => small,
    };
    let threads = std::thread::available_parallelism()?.get() as u32;
    let mut out = match format {
        ArchiveFormat::Tar => entries(out, items, meta, progress)?,
        ArchiveFormat::TarGz => entries(Gzip::new(out, pick(0, 1, 6, 9))?, items, meta, progress)?.finish()?,
        ArchiveFormat::TarXz => {
            // Each thread needs up to 1.2 GB at the highest level: liblzma
            // starts fewer rather than go over a quarter of the memory.
            let stream = liblzma::stream::MtStreamBuilder::new()
                .preset(pick(0, 1, 6, 9))
                .check(liblzma::stream::Check::Crc64)
                .threads(threads)
                .memlimit_threading(memory()? / 4)
                .memlimit_stop(u64::MAX)
                .encoder()
                .map_err(ArcError::other)?;
            entries(liblzma::write::XzEncoder::new_stream(out, stream), items, meta, progress)?.finish()?
        }
        ArchiveFormat::TarZst => {
            let mut z = zstd::Encoder::new(out, pick(1, 1, 6, 19) as i32)?;
            z.include_checksum(true)?;
            z.multithread(threads)?;
            entries(z, items, meta, progress)?.finish()?
        }
        ArchiveFormat::Zip | ArchiveFormat::SevenZ => return Err(ArcError::Other("not a tar format".into())),
    };
    Ok(out.flush()?)
}

fn memory() -> Result<u64> {
    let mut bytes = 0u64;
    let mut len = size_of::<u64>();
    // SAFETY: a static NUL-terminated name and an out-buffer of `len` bytes.
    let rc = unsafe { libc::sysctlbyname(c"hw.memsize".as_ptr(), (&raw mut bytes).cast(), &mut len, std::ptr::null_mut(), 0) };
    if rc != 0 { Err(io::Error::last_os_error().into()) } else { Ok(bytes) }
}

fn entries<W: Write>(w: W, items: &[Item], meta: &[(String, macmeta::Attrs)], progress: &Progress) -> Result<W> {
    let meta: HashMap<&str, &macmeta::Attrs> = meta.iter().map(|(n, a)| (n.as_str(), a)).collect();
    let mut tar = Builder::new(w);
    for item in items {
        progress.check()?;
        let (name, mode, mtime) = match item {
            Item::Dir { name, mode, mtime } | Item::File { name, mode, mtime, .. } | Item::Symlink { name, mode, mtime, .. } => {
                (name.as_str(), *mode, *mtime)
            }
        };
        // Apple's tar puts a file's extended attributes just before it.
        if let Some(bytes) = meta.get(name).map(|a| macmeta::encode(a)).transpose()?.flatten() {
            let (dir, base) = name.rsplit_once('/').map_or(("", name), |(d, b)| (d, b));
            let beside = Path::new(dir).join(format!("._{base}"));
            tar.append_data(&mut header(EntryType::Regular, bytes.len() as u64, 0o644, mtime), beside, bytes.as_slice())?;
        }
        match item {
            Item::Dir { .. } => {
                tar.append_data(&mut header(EntryType::Directory, 0, mode, mtime), format!("{name}/"), io::empty())?;
            }
            Item::Symlink { target, .. } => {
                tar.append_link(&mut header(EntryType::Symlink, 0, mode, mtime), name, target)?;
            }
            Item::File { path, size, .. } => {
                let mut data = Source { file: File::open(path).map_err(at(path))?, read: 0, progress, stopped: None };
                let added = tar.append_data(&mut header(EntryType::Regular, *size, mode, mtime), name, (&mut data).take(*size));
                if let Some(e) = data.stopped {
                    return Err(e);
                }
                added?;
                // The size is already in the header.
                if data.read != *size {
                    return Err(ArcError::Other(format!("{} changed while compressing", path.display())));
                }
            }
        }
    }
    Ok(tar.into_inner()?)
}

fn header(kind: EntryType, size: u64, mode: u32, mtime: SystemTime) -> Header {
    let mut h = Header::new_gnu();
    h.set_entry_type(kind);
    h.set_size(size);
    h.set_mode(mode);
    h.set_uid(0);
    h.set_gid(0);
    // tar has no dates before 1970.
    h.set_mtime(mtime.duration_since(SystemTime::UNIX_EPOCH).map_or(0, |d| d.as_secs()));
    h
}

/// A file being added, reporting progress; a cancel ends the reading.
struct Source<'a, 'b> {
    file: File,
    read: u64,
    progress: &'a Progress<'b>,
    stopped: Option<ArcError>,
}

impl Read for Source<'_, '_> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = self.file.read(buf)?;
        self.read += n as u64;
        if let Err(e) = self.progress.add(n as u64) {
            self.stopped = Some(e);
            return Err(io::Error::other("stopped"));
        }
        Ok(n)
    }
}

/// One gzip member compressed on every core: each chunk is deflated by
/// itself up to a byte boundary, so the pieces join into one stream. Files
/// of several members, the simpler way, are cut short by some readers.
struct Gzip<W: Write> {
    out: W,
    level: Compression,
    pending: Vec<u8>,
    batch: usize,
    crc: Crc,
}

const CHUNK: usize = 1 << 20;

impl<W: Write> Gzip<W> {
    fn new(mut out: W, level: u32) -> io::Result<Self> {
        // No name, no date; written on Unix.
        out.write_all(&[0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3])?;
        let batch = CHUNK * rayon::current_num_threads() * 2;
        Ok(Gzip { out, level: Compression::new(level), pending: Vec::with_capacity(batch), batch, crc: Crc::new() })
    }

    fn compress(&mut self) -> io::Result<()> {
        let level = self.level;
        let done: Vec<(Vec<u8>, Crc)> = self
            .pending
            .par_chunks(CHUNK)
            .map(|chunk| -> io::Result<(Vec<u8>, Crc)> {
                let mut crc = Crc::new();
                crc.update(chunk);
                let mut z = Compress::new(level, false);
                let mut out = Vec::with_capacity(chunk.len() / 2 + 1024);
                loop {
                    let status = z.compress_vec(&chunk[z.total_in() as usize..], &mut out, FlushCompress::Sync)?;
                    // Room left over: the flush is complete.
                    if z.total_in() as usize == chunk.len() && out.len() < out.capacity() {
                        return Ok((out, crc));
                    }
                    debug_assert!(status != Status::StreamEnd);
                    out.reserve(chunk.len() / 2 + 1024);
                }
            })
            .collect::<io::Result<_>>()?;
        self.pending.clear();
        for (bytes, crc) in done {
            self.out.write_all(&bytes)?;
            self.crc.combine(&crc);
        }
        Ok(())
    }

    fn finish(mut self) -> io::Result<W> {
        self.compress()?;
        // An empty last block, then the checksum and the size modulo 4 GiB.
        self.out.write_all(&[3, 0])?;
        self.out.write_all(&self.crc.sum().to_le_bytes())?;
        self.out.write_all(&self.crc.amount().to_le_bytes())?;
        Ok(self.out)
    }
}

impl<W: Write> Write for Gzip<W> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let n = buf.len().min(self.batch - self.pending.len());
        self.pending.extend_from_slice(&buf[..n]);
        if self.pending.len() == self.batch {
            self.compress()?;
        }
        Ok(n)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.out.flush()
    }
}
