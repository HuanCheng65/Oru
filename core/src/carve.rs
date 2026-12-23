//! 找回文件 for a 7z. Its list, with every name and size, comes at the very
//! end, so in one that was cut short nothing says which files there are. The
//! data comes from the start, though, one file after another: it is
//! decompressed as far as it goes, and pictures and PDFs, whose own formats
//! tell where they begin and end, are found in it.
use std::cell::RefCell;
use std::fs::File;
use std::io::{self, BufRead, BufReader, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;

use liblzma::bufread::XzDecoder;
use liblzma::stream::{Filters, LzmaOptions, Stream};

use crate::archive::{head, Archive};
use crate::error::{ArcError, Result};
use crate::macmeta::Hidden;
use crate::model::{ArchiveInfo, Entry, ExtractRequest, ExtractResult, TestResult};
use crate::salvage::Salvaged;
use crate::select::{plan, Planned};
use crate::sink::{ensure_space, read_error, Progress, Sink};
use crate::tarfmt::Counting;

pub const SIGNATURE: &[u8] = b"7z\xbc\xaf\x27\x1c";
/// The data follows the signature, the version and where the list is.
const DATA: u64 = 32;
/// How far back the data can refer is told in the list too. This is as much
/// as 7-Zip's highest level takes; memory is used only as data fills it.
const DICTIONARY: u32 = 256 << 20;

/// The LZMA2 streams of a 7z one after another, up to the first thing that
/// is none: its list, data packed in another way, or damage.
struct Packed<R: BufRead> {
    decoder: Option<XzDecoder<R>>,
    /// The current stream has given data.
    begun: bool,
    /// What ended the last stream early.
    damage: Rc<RefCell<Option<ArcError>>>,
}

impl<R: BufRead> Packed<R> {
    fn new(r: R, damage: Rc<RefCell<Option<ArcError>>>) -> io::Result<Self> {
        Ok(Packed { decoder: Some(Self::stream(r)?), begun: false, damage })
    }

    fn stream(r: R) -> io::Result<XzDecoder<R>> {
        let mut options = LzmaOptions::new_preset(6)?;
        options.dict_size(DICTIONARY);
        let mut filters = Filters::new();
        filters.lzma2(&options);
        Ok(XzDecoder::new_stream(r, Stream::new_raw_decoder(&filters)?))
    }
}

impl<R: BufRead> Read for Packed<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        while let Some(d) = &mut self.decoder {
            match d.read(buf) {
                Ok(0) if self.begun => {
                    let r = self.decoder.take().expect("just read").into_inner();
                    self.decoder = Some(Self::stream(r)?);
                    self.begun = false;
                }
                Ok(0) => self.decoder = None,
                Ok(n) => {
                    self.begun = true;
                    return Ok(n);
                }
                // The disk failing is no damage to the archive.
                Err(e) if e.raw_os_error().is_some() => return Err(e),
                Err(e) => {
                    if self.begun {
                        *self.damage.borrow_mut() = Some(read_error(e));
                    }
                    self.decoder = None;
                }
            }
        }
        Ok(0)
    }
}

/// Goes through the data, looking ahead as far as needed.
struct Scan<'a, R> {
    data: R,
    buf: Vec<u8>,
    /// The place in `buf`, and that of its start in the data.
    pos: usize,
    start: u64,
    tick: &'a dyn Fn() -> Result<()>,
}

impl<R: Read> Scan<'_, R> {
    const BLOCK: usize = 256 * 1024;

    fn at(&self) -> u64 {
        self.start + self.pos as u64
    }

    /// At least `n` bytes from the current place, or all that are left.
    fn ahead(&mut self, n: usize) -> Result<&[u8]> {
        while self.buf.len() - self.pos < n {
            (self.tick)()?;
            self.buf.drain(..self.pos);
            self.start += self.pos as u64;
            self.pos = 0;
            let len = self.buf.len();
            self.buf.resize(len + Self::BLOCK, 0);
            let got = self.data.read(&mut self.buf[len..]).map_err(read_error)?;
            self.buf.truncate(len + got);
            if got == 0 {
                break;
            }
        }
        Ok(&self.buf[self.pos..])
    }

    /// The next `N` bytes, passing them.
    fn take<const N: usize>(&mut self) -> Result<Option<[u8; N]>> {
        let Some(b) = self.ahead(N)?.first_chunk::<N>().copied() else { return Ok(None) };
        self.pos += N;
        Ok(Some(b))
    }

    /// Passes `n` bytes, showing them to `each`; false if the data ends.
    fn pass(&mut self, mut n: u64, mut each: impl FnMut(&[u8])) -> Result<bool> {
        while n > 0 {
            let b = self.ahead(1)?;
            let k = (b.len() as u64).min(n) as usize;
            if k == 0 {
                return Ok(false);
            }
            each(&b[..k]);
            self.pos += k;
            n -= k as u64;
        }
        Ok(true)
    }

    /// Goes to just after the next `mark`; false if there is none.
    fn find(&mut self, mark: &[u8]) -> Result<bool> {
        loop {
            let b = self.ahead(mark.len())?;
            if b.len() < mark.len() {
                return Ok(false);
            }
            match b.windows(mark.len()).position(|w| w == mark) {
                Some(i) => {
                    self.pos += i + mark.len();
                    return Ok(true);
                }
                None => self.pos = self.buf.len() - (mark.len() - 1),
            }
        }
    }

    /// The next file that is whole: where it starts, its length and what it is.
    fn next(&mut self) -> Result<Option<Found>> {
        loop {
            let b = self.ahead(HEAD)?;
            if b.len() < HEAD {
                return Ok(None);
            }
            let hit = b.windows(HEAD).enumerate().find_map(|(i, w)| Some((i, kind(w)?)));
            let Some((i, extension)) = hit else {
                self.pos = self.buf.len() - (HEAD - 1);
                continue;
            };
            self.pos += i;
            let at = self.at();
            let whole = match extension {
                "jpg" => self.jpeg()?,
                "png" => self.png()?,
                "pdf" => self.pdf()?,
                _ => self.heic()?,
            };
            // What only began like one is passed over as far as it was read.
            if whole {
                return Ok(Some(Found { at, size: self.at() - at, extension }));
            }
        }
    }

    /// Segments that tell their length, and after some of them picture data
    /// up to the next marker. A thumbnail is inside a segment.
    fn jpeg(&mut self) -> Result<bool> {
        self.pos += 2;
        let mut scanned = false;
        loop {
            let Some([0xff, marker]) = self.take()? else { return Ok(false) };
            match marker {
                0xd9 => return Ok(scanned),
                // Any number of these may come before a marker.
                0xff => {
                    self.pos -= 1;
                    continue;
                }
                0xc0..=0xcf | 0xda..=0xfe => {}
                _ => return Ok(false),
            }
            let Some(size) = self.take()?.map(u16::from_be_bytes) else { return Ok(false) };
            if size < 2 || !self.pass(size as u64 - 2, |_| {})? {
                return Ok(false);
            }
            if marker == 0xda {
                scanned = true;
                loop {
                    if !self.find(&[0xff])? {
                        return Ok(false);
                    }
                    // A byte that only looks like a marker, or a restart.
                    match self.ahead(1)?.first() {
                        None => return Ok(false),
                        Some(0 | 0xd0..=0xd7) => {}
                        Some(_) => break,
                    }
                }
                self.pos -= 1;
            }
        }
    }

    /// Chunks, each with its length and a checksum.
    fn png(&mut self) -> Result<bool> {
        self.pos += 8;
        loop {
            let Some(size) = self.take()?.map(u32::from_be_bytes) else { return Ok(false) };
            let Some(name) = self.take::<4>()? else { return Ok(false) };
            let mut crc = flate2::Crc::new();
            crc.update(&name);
            if !name.iter().all(u8::is_ascii_alphabetic) || !self.pass(size as u64, |b| crc.update(b))? {
                return Ok(false);
            }
            if self.take()?.map(u32::from_be_bytes) != Some(crc.sum()) {
                return Ok(false);
            }
            if &name == b"IEND" {
                return Ok(true);
            }
        }
    }

    /// Up to the last end mark: one prepared for the web has a mark near its
    /// start, one that was edited has the changes after its first end, and
    /// one attached inside another ends within it.
    fn pdf(&mut self) -> Result<bool> {
        loop {
            if !self.find(b"%%EOF")? {
                return Ok(false);
            }
            let b = self.ahead(64)?;
            let line = if b.starts_with(b"\r\n") { 2 } else { b.first().is_some_and(|c| b"\r\n".contains(c)) as usize };
            let next = b[..b.len().min(64)].trim_ascii_start();
            let digits = |b: &[u8]| b.iter().take_while(|c| c.is_ascii_digit()).count();
            let object = || {
                let n = digits(next);
                let rest = next[n..].strip_prefix(b" ")?;
                let m = digits(rest);
                (n > 0 && m > 0 && rest[m..].starts_with(b" obj")).then_some(())
            };
            if object().is_none() && !next.starts_with(b"xref") && !next.starts_with(b"endstream") {
                self.pos += line;
                return Ok(true);
            }
        }
    }

    /// Boxes, each with its length and name; the last is followed by
    /// something else, or by the first of another file.
    fn heic(&mut self) -> Result<bool> {
        let start = self.at();
        let mut data = false;
        loop {
            let first = self.at() == start;
            let b = self.ahead(16)?;
            let name: Option<&[u8; 4]> = b.get(4..).and_then(|b| b.first_chunk());
            if !name.is_some_and(|n| (first && n == b"ftyp") || [b"meta", b"mdat", b"free", b"skip", b"moov", b"uuid"].contains(&n)) {
                return Ok(data);
            }
            data |= name == Some(b"mdat");
            let size = match u32::from_be_bytes(*b.first_chunk().expect("a name follows")) {
                1 if b.len() >= 16 => u64::from_be_bytes(*b[8..].first_chunk().expect("16 bytes")),
                n => n as u64,
            };
            // 0: to the end of the file, wherever that is.
            if size < 8 || !self.pass(size, |_| {})? {
                return Ok(false);
            }
        }
    }
}

/// What `kind` looks at.
const HEAD: usize = 12;

/// The extension of the file that these bytes begin, if they do. A JPEG
/// begins with only three fixed bytes, which turn up in any data, so what
/// its first segment holds is looked at as well.
fn kind(b: &[u8]) -> Option<&'static str> {
    match b[0] {
        0xff if b.starts_with(b"\xff\xd8\xff") => {
            let first = &b[6..10];
            let known = match b[3] {
                0xe0 => first == b"JFIF",
                0xe1 => first == b"Exif" || first == b"http",
                0xe2 => first == b"ICC_",
                0xed => first == b"Phot",
                0xee => first == b"Adob",
                // Tables of one, two or three times 65 bytes.
                0xdb => b[4] == 0 && [67, 132, 197].contains(&b[5]),
                _ => false,
            };
            known.then_some("jpg")
        }
        0x89 if b.starts_with(b"\x89PNG\r\n\x1a\n") => Some("png"),
        b'%' if b.starts_with(b"%PDF-") && b[5].is_ascii_digit() && b[6] == b'.' => Some("pdf"),
        0 if &b[4..8] == b"ftyp" && [b"heic", b"heix", b"heim", b"heis", b"mif1"].iter().any(|k| &b[8..12] == *k) => Some("heic"),
        _ => None,
    }
}

struct Found {
    at: u64,
    size: u64,
    extension: &'static str,
}

pub struct CarvedBackend {
    path: PathBuf,
    files: Vec<Found>,
}

type Data = Packed<BufReader<Counting<File>>>;

/// The decompressed data, how far the file has been read, and the damage.
fn data(path: &Path) -> Result<(Data, Arc<AtomicU64>, Rc<RefCell<Option<ArcError>>>)> {
    let mut f = File::open(path)?;
    f.seek(SeekFrom::Start(DATA))?;
    let (counting, pos) = Counting::new(f);
    let damage = Rc::new(RefCell::new(None));
    Ok((Packed::new(BufReader::with_capacity(1 << 20, counting), damage.clone())?, pos, damage))
}

impl CarvedBackend {
    pub fn salvage(path: &Path, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<Salvaged> {
        let len = std::fs::metadata(path)?.len();
        // The start tells where the list is, counted from the data, and its size.
        let h = head(path)?;
        let number = |at: usize| h.get(at..at + 8).map(|b| u64::from_le_bytes(b.try_into().expect("8 bytes")));
        let cut = match (number(12), number(20)) {
            (Some(at), Some(size)) => DATA.saturating_add(at).saturating_add(size) > len,
            _ => true,
        };
        let progress = Progress::new(len, cb);
        let (data, pos, damage) = data(path)?;
        let tick = || progress.set(pos.load(Ordering::Relaxed));
        let mut scan = Scan { data, buf: Vec::new(), pos: 0, start: 0, tick: &tick };
        let mut files = Vec::new();
        while let Some(f) = scan.next()? {
            files.push(f);
        }
        progress.finish()?;
        let damage = damage.borrow_mut().take();
        Ok(Salvaged {
            archive: Archive::Carved(CarvedBackend { path: path.to_owned(), files }),
            lost: Vec::new(),
            stopped: true,
            // Up to where data is missing, it is as it was packed. One that
            // is all there and does not open is damaged, maybe not only once.
            unsure: !cut || damage.is_some_and(|d| !matches!(d, ArcError::Truncated(_))),
            nameless: true,
        })
    }

    pub fn info(&self) -> ArchiveInfo {
        let entries: Vec<Entry> = (0u32..)
            .zip(&self.files)
            .map(|(index, f)| Entry {
                index,
                path: format!("{}.{}", index + 1, f.extension),
                is_dir: false,
                size: Some(f.size),
                packed_size: 0,
                mtime: None,
                encrypted: false,
                link: false,
            })
            .collect();
        ArchiveInfo {
            format: "7z".into(),
            needs_password: false,
            total_size: Some(self.files.iter().map(|f| f.size).sum()),
            entries,
            encoding: None,
            editable: false,
            volumes: 1,
            zip_encryption: None,
            names_encrypted: false,
            comment: None,
        }
    }

    pub fn extract(&self, req: &ExtractRequest, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<ExtractResult> {
        let Planned { mut items, total, .. } = plan(&self.info().entries, &Hidden::default(), req)?;
        let dest = Path::new(&req.dest);
        ensure_space(dest, total)?;
        // In the order they come in the data, which is read once.
        items.sort_unstable();
        let sink = Sink::new(dest, req.quarantine_from.as_deref())?;
        self.read(&items, cb, |rel, r, size| sink.file(rel, r, size, None, None, &Progress::new(u64::MAX, &|_, _| true)))?;
        sink.finish()?;
        Ok(ExtractResult::default())
    }

    pub fn test(&self, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<TestResult> {
        let items: Vec<(u32, PathBuf)> = (0..self.files.len() as u32).map(|i| (i, PathBuf::new())).collect();
        self.read(&items, cb, |_, r, size| exactly(io::copy(r, &mut io::sink()), size))?;
        Ok(TestResult { files: items.len() as u64, damaged: Vec::new(), stopped: false })
    }

    /// Gives `each` the data of every file of `items`.
    fn read(
        &self,
        items: &[(u32, PathBuf)],
        cb: &(dyn Fn(u64, u64) -> bool + Sync),
        each: impl Fn(&Path, &mut dyn Read, u64) -> Result<()>,
    ) -> Result<()> {
        let progress = Progress::new(std::fs::metadata(&self.path)?.len(), cb);
        let (mut data, pos, _) = data(&self.path)?;
        let mut at = 0;
        for (i, rel) in items {
            let f = &self.files[*i as usize];
            while at < f.at {
                let n = (f.at - at).min(4 << 20);
                exactly(io::copy(&mut (&mut data).take(n), &mut io::sink()), n)?;
                at += n;
                progress.set(pos.load(Ordering::Relaxed))?;
            }
            each(rel, &mut (&mut data).take(f.size), f.size)?;
            at += f.size;
            progress.set(pos.load(Ordering::Relaxed))?;
        }
        progress.finish()
    }
}

/// The data was there when the files were found.
fn exactly(read: io::Result<u64>, size: u64) -> Result<()> {
    let n = read.map_err(read_error)?;
    if n != size {
        return Err(ArcError::Truncated(format!("{n} of {size} bytes")));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn noise(seed: u32, n: usize) -> Vec<u8> {
        let mut x = seed;
        std::iter::repeat_with(|| {
            x ^= x << 13;
            x ^= x >> 17;
            x ^= x << 5;
            x as u8
        })
        .take(n)
        .collect()
    }

    fn jpeg(seed: u32) -> Vec<u8> {
        let thumbnail = b"Exif\0\0\xff\xd8\xff\xdb\0\x43\xff\xd9";
        let mut out = b"\xff\xd8\xff\xe1".to_vec();
        out.extend((thumbnail.len() as u16 + 2).to_be_bytes());
        out.extend(thumbnail);
        // Two passes, as a progressive one has.
        for pass in 0..2 {
            out.extend(b"\xff\xda\0\x03\x01");
            for b in noise(seed + pass, 60_000) {
                out.push(b);
                if b == 0xff {
                    out.push(0);
                }
            }
            out.extend(b"\xff\xd3restarted");
        }
        out.extend(b"\xff\xd9");
        out
    }

    fn png(seed: u32) -> Vec<u8> {
        let mut out = b"\x89PNG\r\n\x1a\n".to_vec();
        for (name, data) in [(b"IHDR", noise(1, 13)), (b"IDAT", noise(seed, 90_000)), (b"IEND", vec![])] {
            out.extend((data.len() as u32).to_be_bytes());
            let mut crc = flate2::Crc::new();
            crc.update(name);
            crc.update(&data);
            out.extend(name);
            out.extend(data);
            out.extend(crc.sum().to_be_bytes());
        }
        out
    }

    /// Prepared for the web, with another attached, and edited later.
    fn pdf(seed: u32) -> Vec<u8> {
        let mut out = b"%PDF-1.7\n1 0 obj\nstartxref\n0\n%%EOF\n12 0 obj\nstream\n%PDF-1.4\n%%EOF\nendstream\n".to_vec();
        out.extend(noise(seed, 70_000));
        out.extend(b"\nxref\ntrailer\nstartxref\n9\n%%EOF\n\n3 0 obj\nstartxref\n99\n%%EOF\r\n");
        out
    }

    fn heic(seed: u32) -> Vec<u8> {
        let mut out = b"\0\0\0\x18ftypheic\0\0\0\0mif1heic".to_vec();
        out.extend(b"\0\0\0\x0cmeta1234\0\0\0\x01mdat");
        out.extend(80_016u64.to_be_bytes());
        out.extend(noise(seed, 80_000));
        out
    }

    /// Files of a kind mostly come one right after another.
    #[test]
    fn tells_files_apart_that_follow_one_another() {
        let files = [heic(1), heic(2), jpeg(3), jpeg(5), pdf(7), pdf(8), png(9), png(10), heic(11)];
        let data = files.concat();
        let mut scan = Scan { data: data.as_slice(), buf: Vec::new(), pos: 0, start: 0, tick: &|| Ok(()) };
        for file in &files {
            let f = scan.next().unwrap().unwrap();
            assert!(data[f.at as usize..][..f.size as usize] == file[..], "{}", f.extension);
        }
        assert!(scan.next().unwrap().is_none());
    }

    #[test]
    fn finds_pictures_and_pdfs_in_a_7z_cut_short() {
        crate::sevenzip::tests::load_test_library();
        let dir = tempfile::tempdir().unwrap();
        let src = dir.path().join("src");
        std::fs::create_dir(&src).unwrap();
        // 7-Zip packs them by extension, then name.
        let files = [
            ("a.heic", heic(1)), ("b.heic", heic(2)), ("a.jpg", jpeg(3)), ("b.jpg", jpeg(5)),
            ("a.pdf", pdf(7)), ("b.pdf", pdf(8)), ("a.png", png(9)), ("b.png", png(10)), ("a.txt", noise(11, 50_000)),
        ];
        for (name, data) in &files {
            std::fs::write(src.join(name), data).unwrap();
        }
        let path = dir.path().join("a.7z");
        let req = serde_json::from_value(serde_json::json!({
            "sources": [src], "output": path, "format": "7z", "encrypt_names": false, "level": "normal",
            "keep_mac_metadata": false, "windows_names": true,
        }))
        .unwrap();
        crate::compress::compress(&req, &|_, _| true).unwrap();
        let good = std::fs::read(&path).unwrap();
        let mut most = 0;
        for tenths in 1..=10 {
            std::fs::write(&path, &good[..(good.len() - 1) * tenths / 10]).unwrap();
            assert!(Archive::open(&path, None).is_err());
            let s = crate::salvage::salvage(&path, &|_, _| true).unwrap();
            assert!(s.stopped && s.nameless && !s.unsure);
            let mut a = s.archive;
            let to = dir.path().join(tenths.to_string());
            std::fs::create_dir(&to).unwrap();
            let req = serde_json::from_value(serde_json::json!({ "dest": to, "rename_case_collisions": false })).unwrap();
            a.extract(&req, &|_, _| true, &|_| true).unwrap();
            let entries = a.info().entries;
            assert_eq!(a.test(None, &|_, _| true).unwrap().files, entries.len() as u64);
            let mut found = std::collections::HashSet::new();
            for e in &entries {
                let data = std::fs::read(to.join(&e.path)).unwrap();
                let (name, _) = files.iter().find(|(_, d)| *d == data).unwrap_or_else(|| panic!("{tenths}: {} is no file", e.path));
                assert_eq!(name.rsplit('.').next(), e.path.rsplit('.').next());
                assert!(found.insert(name));
            }
            assert!(entries.len() >= most);
            most = entries.len();
            assert!(most >= (tenths * 8 / 10).saturating_sub(1));
        }
        assert_eq!(most, 8);
        // All there, with the list damaged.
        let mut bad = good.clone();
        *bad.last_mut().unwrap() ^= 0x55;
        std::fs::write(&path, bad).unwrap();
        assert!(Archive::open(&path, None).is_err());
        let s = crate::salvage::salvage(&path, &|_, _| true).unwrap();
        assert!(s.unsure);
        assert_eq!(s.archive.info().entries.len(), 8);
    }
}
