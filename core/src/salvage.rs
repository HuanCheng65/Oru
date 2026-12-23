//! 找回文件: finds the files that are still whole in an archive too damaged
//! to open. In a tar, those are the files before the damage (see
//! `TarBackend::salvage`), and in a RAR what 7-Zip still reads (see
//! `SevenBackend::salvage`), and in a 7z pictures and PDFs (see `carve`); the
//! rest here is for ZIP. Each file in one comes after a header of its own, so
//! they can be found without the list at the end. Every one is read and checked, and
//! those that prove whole get a new list, which is kept in memory: read
//! together with it, the damaged file opens like any other archive.
use std::collections::{HashMap, HashSet};
use std::io::{self, BufReader, Read, Seek, SeekFrom};
use std::path::Path;

use rayon::prelude::*;
use zip::ZipArchive;

use crate::archive::{head, Archive};
use crate::carve::{self, CarvedBackend};
use crate::encoding;
use crate::error::{ArcError, Result};
use crate::sevenzip::SevenBackend;
use crate::sink::{read_error, Progress};
use crate::tarfmt::{self, Codec, TarBackend};
use crate::zipfmt::{is_junk_name, SharedFile, ZipBackend};

const LOCAL: [u8; 2] = [3, 4];
const CENTRAL: [u8; 2] = [1, 2];
const DESCRIPTOR: [u8; 2] = [7, 8];
/// Every two bytes that follow "PK" where one part of a ZIP ends and
/// another begins.
const MARKS: [[u8; 2]; 6] = [LOCAL, CENTRAL, DESCRIPTOR, [5, 6], [6, 6], [6, 7]];

const SIZED_AFTER: u16 = 1 << 3;
const ENCRYPTED: u16 = 1;
/// Patches, strong encryption and masked headers.
const UNREADABLE: u16 = 1 << 5 | 1 << 6 | 1 << 13;
const DEFLATED: u16 = 8;
const ZIP64: u16 = 0x0001;
const AES: u16 = 0x9901;

/// A file as its own header has it.
struct Found {
    at: u64,
    data: u64,
    name: Vec<u8>,
    version: u16,
    flags: u16,
    method: u16,
    time: u32,
    crc: u32,
    packed: u64,
    size: u64,
    /// `crc`, `packed` and `size` are known.
    sized: bool,
    /// The AES field, which reading it takes.
    extra: Vec<u8>,
    made_by: u16,
    attributes: u32,
}

/// What the list at the end says of a file, where it can still be read.
struct Listed {
    crc: u32,
    packed: u64,
    size: u64,
    made_by: u16,
    attributes: u32,
}

pub struct Salvaged {
    pub archive: Archive,
    /// Files known of that are damaged or missing.
    pub lost: Vec<String>,
    /// Nothing after the damage could be read, so there may be more.
    pub stopped: bool,
    /// The archive has no checksums for its files, so some of those found
    /// may be damaged.
    pub unsure: bool,
    /// Only pictures and PDFs could be found, and not what they were called.
    pub nameless: bool,
}

pub fn salvage(path: &Path, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<Salvaged> {
    let name = path.file_name().map(|n| n.to_string_lossy().to_lowercase()).unwrap_or_default();
    let h = head(path)?;
    if h.starts_with(b"Rar!\x1a\x07") {
        return SevenBackend::salvage(path, cb);
    }
    if h.starts_with(carve::SIGNATURE) {
        return CarvedBackend::salvage(path, cb);
    }
    let codec = Codec::sniff(&h, &name);
    if tarfmt::is_tar(path, codec)? {
        return TarBackend::salvage(path, codec, cb);
    }
    let (zip, lost) = salvage_zip(path, cb)?;
    Ok(Salvaged { archive: Archive::Zip(zip), lost, stopped: false, unsure: false, nameless: false })
}

fn u16_at(b: &[u8], i: usize) -> u16 {
    u16::from_le_bytes([b[i], b[i + 1]])
}
fn u32_at(b: &[u8], i: usize) -> u32 {
    u32::from_le_bytes(b[i..i + 4].try_into().expect("4 bytes"))
}
fn u64_at(b: &[u8], i: usize) -> u64 {
    u64::from_le_bytes(b[i..i + 8].try_into().expect("8 bytes"))
}

/// `n` bytes at `at`, or fewer where the file ends.
fn bytes(file: &SharedFile, at: u64, n: usize) -> io::Result<Vec<u8>> {
    let mut f = file.clone();
    f.seek(SeekFrom::Start(at))?;
    let mut out = Vec::with_capacity(n);
    f.take(n as u64).read_to_end(&mut out)?;
    Ok(out)
}

/// Finds marks, reading the file a block at a time.
struct Search<'a> {
    file: &'a SharedFile,
    start: u64,
    block: Vec<u8>,
}

impl Search<'_> {
    const BLOCK: usize = 4 << 20;

    /// The first mark at or after `from`.
    fn next(&mut self, mut from: u64, progress: &Progress) -> Result<Option<(u64, [u8; 2])>> {
        loop {
            if from < self.start || from + 4 > self.start + self.block.len() as u64 {
                progress.set(from.min(self.file.len()))?;
                self.start = from;
                self.block = bytes(self.file, from, Self::BLOCK)?;
                if self.block.len() < 4 {
                    return Ok(None);
                }
            }
            let b = &self.block[(from - self.start) as usize..];
            let hit = b.windows(4).position(|w| w[0] == b'P' && w[1] == b'K' && MARKS.contains(&[w[2], w[3]]));
            match hit {
                Some(i) => return Ok(Some((from + i as u64, [b[i + 2], b[i + 3]]))),
                // A mark may lie across the end of the block.
                None => from += b.len() as u64 - 3,
            }
        }
    }
}

/// The value of field `id` of an extra block; one cut short or damaged has
/// what comes before the damage.
fn field(mut extra: &[u8], id: u16) -> Option<&[u8]> {
    while extra.len() >= 4 {
        let data = extra.get(4..4 + u16_at(extra, 2) as usize)?;
        if u16_at(extra, 0) == id {
            return Some(data);
        }
        extra = &extra[4 + data.len()..];
    }
    None
}

/// Sizes that do not fit the header are in the ZIP64 field, in this order.
fn wide(extra: &[u8], size: u32, packed: u32) -> Option<(u64, u64)> {
    let mut rest = field(extra, ZIP64).unwrap_or_default();
    let mut take = |v: u32| {
        if v != u32::MAX {
            return Some(v as u64);
        }
        let (now, after) = rest.split_at_checked(8)?;
        rest = after;
        Some(u64_at(now, 0))
    };
    Some((take(size)?, take(packed)?))
}

/// The header at `at`, unless it only looks like one.
fn header(file: &SharedFile, at: u64) -> Result<Option<Found>> {
    let h = bytes(file, at, 30)?;
    if h.len() < 30 {
        return Ok(None);
    }
    let (version, flags, method) = (u16_at(&h, 4), u16_at(&h, 6), u16_at(&h, 8));
    let (n, m) = (u16_at(&h, 26) as usize, u16_at(&h, 28) as usize);
    let rest = bytes(file, at + 30, n + m)?;
    if version & 0xff > 63 || flags & UNREADABLE != 0 || !matches!(method, 0 | 8 | 9 | 12 | 14 | 93 | 95 | 99)
        || n == 0 || rest.len() < n + m || rest[..n].contains(&0)
    {
        return Ok(None);
    }
    let extra = &rest[n..];
    let sized = flags & SIZED_AFTER == 0;
    let (size, packed) = if sized {
        match wide(extra, u32_at(&h, 22), u32_at(&h, 18)) {
            Some(sizes) => sizes,
            None => return Ok(None),
        }
    } else {
        (0, 0)
    };
    let mut kept = Vec::new();
    if let Some(aes) = field(extra, AES) {
        kept.extend(AES.to_le_bytes());
        kept.extend((aes.len() as u16).to_le_bytes());
        kept.extend(aes);
    }
    Ok(Some(Found {
        at,
        data: at + 30 + (n + m) as u64,
        name: rest[..n].to_vec(),
        version,
        flags,
        method,
        time: u32_at(&h, 10),
        crc: u32_at(&h, 14),
        packed,
        size,
        sized,
        extra: kept,
        made_by: 0,
        attributes: 0,
    }))
}

/// The entry at `at` of the list at the end, and where the next begins.
fn listed(file: &SharedFile, at: u64) -> Result<Option<(Vec<u8>, Listed, u64)>> {
    let h = bytes(file, at, 46)?;
    if h.len() < 46 {
        return Ok(None);
    }
    let (n, m, k) = (u16_at(&h, 28) as usize, u16_at(&h, 30) as usize, u16_at(&h, 32) as usize);
    let rest = bytes(file, at + 46, n + m)?;
    if n == 0 || rest.len() < n + m || rest[..n].contains(&0) {
        return Ok(None);
    }
    let Some((size, packed)) = wide(&rest[n..], u32_at(&h, 24), u32_at(&h, 20)) else { return Ok(None) };
    let entry = Listed { crc: u32_at(&h, 16), packed, size, made_by: u16_at(&h, 4), attributes: u32_at(&h, 38) };
    Ok(Some((rest[..n].to_vec(), entry, at + 46 + (n + m + k) as u64)))
}

impl Found {
    fn is_dir(&self) -> bool {
        self.name.ends_with(b"/")
    }

    fn end(&self) -> u64 {
        self.data.saturating_add(self.packed)
    }

    /// The sizes written after the data, when they are at `at` and say
    /// that the data ends there; with or without a mark, in 4 or 8 bytes.
    fn close(&mut self, file: &SharedFile, at: u64) -> Result<bool> {
        let b = bytes(file, at, 24)?;
        let packed = at - self.data;
        for skip in [4, 0] {
            if skip == 4 && !b.starts_with(b"PK\x07\x08") {
                continue;
            }
            let b = &b[skip.min(b.len())..];
            let sizes = if b.len() >= 20 && u64_at(b, 4) == packed {
                Some(u64_at(b, 12))
            } else if b.len() >= 12 && u32_at(b, 4) as u64 == packed {
                Some(u32_at(b, 8) as u64)
            } else {
                None
            };
            if let Some(size) = sizes {
                (self.crc, self.packed, self.size, self.sized) = (u32_at(b, 0), packed, size, true);
                return Ok(true);
            }
        }
        Ok(false)
    }

    /// Another part of the ZIP begins where the data ends.
    fn is_followed(&self, file: &SharedFile) -> Result<bool> {
        if self.end() == file.len() {
            return Ok(true);
        }
        let b = bytes(file, self.end(), 4)?;
        Ok(b.len() == 4 && b.starts_with(b"PK") && MARKS.contains(&[b[2], b[3]]))
    }
}

/// Where deflated data that begins at `data` ends, if it can be read.
fn deflated_end(file: &SharedFile, data: u64, progress: &Progress) -> Result<Option<u64>> {
    let mut f = file.clone();
    f.seek(SeekFrom::Start(data))?;
    let mut d = flate2::bufread::DeflateDecoder::new(BufReader::with_capacity(1 << 18, f));
    let mut buf = vec![0u8; 1 << 18];
    loop {
        progress.check()?;
        match d.read(&mut buf).map_err(read_error) {
            Ok(0) => return Ok(Some(data + d.total_in())),
            Ok(_) => {}
            Err(e) if e.is_damage() => return Ok(None),
            Err(e) => return Err(e),
        }
    }
}

/// The list and its end for `files` of a file of `len` bytes, as they
/// would follow it, naming each with `name`.
fn list<'a>(files: impl Iterator<Item = (&'a Found, Vec<u8>)>, len: u64) -> Vec<u8> {
    let mut out: Vec<u8> = Vec::new();
    let mut count = 0u64;
    for (f, name) in files {
        count += 1;
        let mut extra = f.extra.clone();
        let mut far = Vec::new();
        let mut narrow = |v: u64| {
            if v < u32::MAX as u64 {
                return v as u32;
            }
            far.extend(v.to_le_bytes());
            u32::MAX
        };
        let (size, packed, at) = (narrow(f.size), narrow(f.packed), narrow(f.at));
        if !far.is_empty() {
            extra.extend(ZIP64.to_le_bytes());
            extra.extend((far.len() as u16).to_le_bytes());
            extra.extend(&far);
        }
        out.extend(b"PK\x01\x02");
        out.extend(f.made_by.to_le_bytes());
        out.extend(f.version.to_le_bytes());
        out.extend(f.flags.to_le_bytes());
        out.extend(f.method.to_le_bytes());
        out.extend(f.time.to_le_bytes());
        out.extend(f.crc.to_le_bytes());
        out.extend(packed.to_le_bytes());
        out.extend(size.to_le_bytes());
        out.extend((name.len() as u16).to_le_bytes());
        out.extend((extra.len() as u16).to_le_bytes());
        // Comment length, disk number, internal attributes.
        out.extend([0; 6]);
        out.extend(f.attributes.to_le_bytes());
        out.extend(at.to_le_bytes());
        out.extend(name);
        out.extend(extra);
    }
    let size = out.len() as u64;
    if count >= u16::MAX as u64 || size >= u32::MAX as u64 || len >= u32::MAX as u64 {
        out.extend(b"PK\x06\x06");
        out.extend(44u64.to_le_bytes());
        out.extend([45, 0, 45, 0]);
        out.extend([0; 8]);
        for v in [count, count, size, len] {
            out.extend(v.to_le_bytes());
        }
        out.extend(b"PK\x06\x07");
        out.extend([0; 4]);
        out.extend((len + size).to_le_bytes());
        out.extend(1u32.to_le_bytes());
    }
    let count = count.min(u16::MAX as u64) as u16;
    out.extend(b"PK\x05\x06");
    out.extend([0; 4]);
    out.extend(count.to_le_bytes());
    out.extend(count.to_le_bytes());
    out.extend((size.min(u32::MAX as u64) as u32).to_le_bytes());
    out.extend((len.min(u32::MAX as u64) as u32).to_le_bytes());
    out.extend([0; 2]);
    out
}

/// `name` with a number, kept apart from another file of the same name.
fn numbered(name: &[u8], n: usize) -> Vec<u8> {
    let base = name.iter().rposition(|b| *b == b'/').map_or(0, |i| i + 1);
    let dot = name[base..].iter().rposition(|b| *b == b'.').filter(|i| *i > 0).map_or(name.len(), |i| base + i);
    [&name[..dot], format!(" {n}").as_bytes(), &name[dot..]].concat()
}

/// Reads the whole file up to twice: to find the files, and to check them.
fn salvage_zip(path: &Path, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<(ZipBackend, Vec<String>)> {
    let file = SharedFile::open(path)?;
    let progress = Progress::new(file.len().max(1) * 2, cb);
    let mut found: Vec<Found> = Vec::new();
    let mut end_list: Vec<(Vec<u8>, Listed)> = Vec::new();
    let mut search = Search { file: &file, start: 0, block: Vec::new() };
    let mut pos = 0;
    while let Some((at, mark)) = search.next(pos, &progress)? {
        pos = at + 4;
        match mark {
            LOCAL => {
                if let Some(f) = header(&file, at)? {
                    // Past the data only when it ends where another part
                    // begins: with bytes missing the size leads astray.
                    pos = if f.sized && f.is_followed(&file)? { f.end() } else { f.data };
                    found.push(f);
                }
            }
            CENTRAL => {
                if let Some((name, entry, next)) = listed(&file, at)? {
                    end_list.push((name, entry));
                    pos = next;
                }
            }
            DESCRIPTOR => {
                // Of the last file begun; chance finds of a header inside
                // its data may have come since.
                for f in found.iter_mut().rev().take(8).filter(|f| !f.sized) {
                    if f.close(&file, at)? {
                        break;
                    }
                }
            }
            _ => {}
        }
    }

    let in_list: HashMap<&[u8], &Listed> = end_list.iter().map(|(n, e)| (n.as_slice(), e)).collect();
    for f in &mut found {
        let entry = in_list.get(f.name.as_slice());
        if !f.sized && f.method == DEFLATED && f.flags & ENCRYPTED == 0
            && let Some(end) = deflated_end(&file, f.data, &progress)?
        {
            f.close(&file, end)?;
        }
        if let Some(e) = entry {
            if !f.sized {
                (f.crc, f.packed, f.size, f.sized) = (e.crc, e.packed, e.size, true);
            }
            // Permissions, and what is a link, are only in the list.
            if e.crc == f.crc && e.size == f.size {
                (f.made_by, f.attributes) = (e.made_by, e.attributes);
            }
        }
    }

    // Each is read under its number, as names may repeat.
    let sized: Vec<&Found> = found.iter().filter(|f| f.sized && f.end() <= file.len()).collect();
    let numbers = sized.iter().enumerate().map(|(i, f)| (*f, i.to_string().into_bytes()));
    let trial = ZipArchive::new(file.with_tail(list(numbers, file.len())))?;
    progress.set(file.len())?;
    let whole = sized
        .par_iter()
        .enumerate()
        .map_init(
            || trial.clone(),
            |z, (i, f)| -> Result<bool> {
                if f.is_dir() {
                    return Ok(true);
                }
                if f.flags & ENCRYPTED != 0 {
                    // Not to be read without the password: extracting
                    // checks it.
                    return f.is_followed(&file);
                }
                let mut e = match z.by_index(i).map_err(ArcError::from) {
                    Err(e) if e.is_damage() => return Ok(false),
                    e => e?,
                };
                let mut buf = vec![0u8; 256 * 1024];
                let mut size = 0;
                loop {
                    progress.check()?;
                    match e.read(&mut buf).map_err(read_error) {
                        Ok(0) => break,
                        Ok(n) => size += n as u64,
                        Err(e) if e.is_damage() => return Ok(false),
                        Err(e) => return Err(e),
                    }
                    // Data that says it is longer than it is ends here.
                    if size > f.size {
                        return Ok(false);
                    }
                }
                progress.add(f.packed)?;
                Ok(size == f.size)
            },
        )
        .collect::<Result<Vec<bool>>>()?;

    let mut good: Vec<(&Found, Vec<u8>)> = Vec::new();
    let mut names: HashSet<Vec<u8>> = HashSet::new();
    let mut past = 0;
    for (f, _) in sized.iter().zip(&whole).filter(|(_, whole)| **whole) {
        // Inside another file: that is an archive stored in this one.
        if f.at < past {
            continue;
        }
        past = f.end();
        if f.is_dir() && names.contains(&f.name) {
            continue;
        }
        let mut name = f.name.clone();
        let mut n = 2;
        while !names.insert(name.clone()) {
            name = numbered(&f.name, n);
            n += 1;
        }
        good.push((f, name));
    }

    let mut seen = HashSet::new();
    let inside = |f: &Found| {
        let before = good.partition_point(|(g, _)| g.at < f.at);
        before > 0 && f.at < good[before - 1].0.end()
    };
    let lost: Vec<&[u8]> = found
        .iter()
        .filter(|f| !names.contains(&f.name) && !inside(f))
        .map(|f| f.name.as_slice())
        .chain(end_list.iter().map(|(n, _)| n.as_slice()).filter(|n| !names.contains(*n)))
        .filter(|n| !n.ends_with(b"/") && !is_junk_name(n) && seen.insert(*n))
        .collect();
    let all: Vec<&[u8]> = names.iter().map(Vec::as_slice).chain(lost.iter().copied()).collect();
    let id = encoding::detect(&all).map_or("utf-8".to_owned(), |e| e.current);
    let lost = lost.into_iter().map(|n| encoding::decode_name(n, &id)).collect();

    let zip = ZipBackend::salvaged(path, file.with_tail(list(good.into_iter(), file.len())))?;
    progress.finish()?;
    Ok((zip, lost))
}

#[cfg(test)]
mod tests {
    use std::io::Write;

    use super::*;
    use zip::write::SimpleFileOptions;
    use zip::{AesMode, CompressionMethod, ZipWriter};

    fn data(seed: u32) -> Vec<u8> {
        let mut n = seed;
        (0..100_000).map(|_| {
            n = n.wrapping_mul(1664525).wrapping_add(1013904223);
            (n >> 24) as u8
        }).collect()
    }

    fn archive(password: Option<&str>, streamed: bool) -> Vec<u8> {
        fn fill<W: Write + Seek>(mut z: ZipWriter<W>, password: Option<&str>) -> W {
            for (i, method) in [CompressionMethod::Stored, CompressionMethod::Deflated, CompressionMethod::Deflated].into_iter().enumerate() {
                let o = SimpleFileOptions::default().compression_method(method).unix_permissions(0o755);
                let name = format!("dir/{i}.bin");
                match password {
                    Some(pw) => z.start_file(name, o.with_aes_encryption(AesMode::Aes256, pw)),
                    None => z.start_file(name, o),
                }.unwrap();
                z.write_all(&data(i as u32 + 1)).unwrap();
            }
            z.finish().unwrap()
        }
        if streamed {
            let mut z = ZipWriter::new_stream(Vec::new());
            for i in 0..3u32 {
                z.start_file(format!("dir/{i}.bin"), SimpleFileOptions::default().unix_permissions(0o755)).unwrap();
                z.write_all(&data(i + 1)).unwrap();
            }
            return z.finish().unwrap().into_inner();
        }
        fill(ZipWriter::new(io::Cursor::new(Vec::new())), password).into_inner()
    }

    /// The files found in `bytes` and extracted, with what is lost.
    fn found(bytes: &[u8], password: Option<&str>) -> (Vec<String>, Vec<String>) {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("damaged.zip");
        std::fs::write(&path, bytes).unwrap();
        let s = salvage(&path, &|_, _| true).unwrap();
        let mut a = s.archive;
        assert!(!a.info().editable);
        let names: Vec<String> = a.info().entries.into_iter().map(|e| e.path).collect();
        if !names.is_empty() {
            let to = dir.path().join("to");
            std::fs::create_dir(&to).unwrap();
            let req = serde_json::from_value(serde_json::json!({
                "dest": to, "password": password, "rename_case_collisions": false,
            })).unwrap();
            a.extract(&req, &|_, _| true, &|_| true).unwrap();
            for n in &names {
                let i: u32 = n.trim_start_matches("dir/").trim_end_matches(".bin").parse().unwrap();
                assert!(std::fs::read(to.join(n)).unwrap() == data(i + 1), "{n}");
            }
        }
        assert_eq!(std::fs::read(&path).unwrap(), bytes, "the damaged file is not touched");
        (names, s.lost)
    }

    #[test]
    fn whole_files_are_found_without_the_list_at_the_end() {
        for (password, streamed) in [(None, false), (None, true), (Some("right"), false)] {
            let b = archive(password, streamed);
            let list = b.windows(4).position(|w| w == b"PK\x01\x02").unwrap();
            let (names, lost) = found(&b[..list], password);
            assert_eq!((names.len(), lost.len()), (3, 0), "{password:?} {streamed}");
            // Cut within the last file.
            let (names, lost) = found(&b[..list - 5000], password);
            assert_eq!((names.len(), lost), (2, vec!["dir/2.bin".to_owned()]), "{password:?} {streamed}");
        }
    }

    #[test]
    fn missing_bytes_cost_only_the_file_they_were_in() {
        for streamed in [false, true] {
            let mut b = archive(None, streamed);
            b.drain(150_000..157_000);
            b.truncate(b.len() - 22);
            let (names, lost) = found(&b, None);
            assert_eq!((names, lost), (vec!["dir/0.bin".into(), "dir/2.bin".into()], vec!["dir/1.bin".to_owned()]), "{streamed}");
        }
    }

    #[test]
    fn a_file_lost_with_its_header_is_known_from_the_list() {
        let b = archive(None, false);
        let (names, lost) = found(&b[50_000..b.len() - 22], None);
        assert_eq!((names.len(), lost), (2, vec!["dir/0.bin".to_owned()]));
        assert_eq!(found(b"no archive at all", None), (vec![], vec![]));
    }

    #[test]
    fn a_new_list_may_hold_more_than_the_old_format_can_count() {
        let mut b = Vec::new();
        for i in 0..70_000u32 {
            let name = format!("{i:05}/");
            b.extend(b"PK\x03\x04\x14\0\0\0\0\0\0\0\x21\x5c");
            b.extend([0; 12]);
            b.extend((name.len() as u32).to_le_bytes());
            b.extend(name.as_bytes());
        }
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("many.zip");
        std::fs::write(&path, b).unwrap();
        assert_eq!(salvage(&path, &|_, _| true).unwrap().archive.info().entries.len(), 70_000);
    }
}
