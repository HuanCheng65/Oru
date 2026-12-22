//! A seekable output split into fixed-size volumes: `<base>.001`, `.002`, …
//!
//! Formats that seek back to rewrite a header (7z writes its start header
//! last) need every volume writable until the end, so all stay open.
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};

use crate::error::{ArcError, Result};

pub struct Volumes {
    base: PathBuf,
    size: u64,
    /// One slot per volume created; `None` when closed. At most the first
    /// volume (where 7z rewrites its start header) and the one being
    /// written stay open, so hundreds of volumes need two descriptors.
    files: Vec<Option<File>>,
    /// Position in the joined stream, and its length.
    pos: u64,
    len: u64,
}

impl Volumes {
    pub fn new(base: &Path, size: u64) -> Result<Self> {
        if size == 0 {
            return Err(ArcError::Other("volume size must be more than 0 bytes".into()));
        }
        Ok(Volumes { base: base.to_owned(), size, files: Vec::new(), pos: 0, len: 0 })
    }

    fn path(&self, index: usize) -> PathBuf {
        let mut p = self.base.clone().into_os_string();
        p.push(format!(".{:03}", index + 1));
        PathBuf::from(p)
    }

    /// Volume `index`, created (never over an existing file) when first
    /// reached and reopened when it was closed.
    fn volume(&mut self, index: usize) -> io::Result<&mut File> {
        while self.files.len() <= index {
            let f = OpenOptions::new().read(true).write(true).create_new(true).open(self.path(self.files.len()))?;
            self.files.push(Some(f));
            self.close_others(self.files.len() - 1);
        }
        if self.files[index].is_none() {
            self.files[index] = Some(OpenOptions::new().read(true).write(true).open(self.path(index))?);
        }
        self.close_others(index);
        Ok(self.files[index].as_mut().expect("opened above"))
    }

    fn close_others(&mut self, keep: usize) {
        for (i, slot) in self.files.iter_mut().enumerate() {
            if i != 0 && i != keep {
                *slot = None;
            }
        }
    }

    /// Truncate or extend the joined stream to `size` bytes.
    pub fn set_size(&mut self, size: u64) -> io::Result<()> {
        let needed = if size == 0 { 0 } else { size.div_ceil(self.size) as usize };
        while self.files.len() > needed {
            self.files.pop();
            fs::remove_file(self.path(self.files.len()))?;
        }
        if needed > 0 {
            let last = needed - 1;
            let in_last = size - last as u64 * self.size;
            self.volume(last)?.set_len(in_last)?;
        }
        self.len = size;
        Ok(())
    }

    /// Flushes every volume to disk. A stream that fits in one volume is
    /// renamed to `base` itself; otherwise the volumes keep their numbers.
    pub fn finish(mut self) -> Result<Vec<PathBuf>> {
        for i in 0..self.files.len() {
            self.volume(i)?.sync_all()?;
        }
        let paths: Vec<PathBuf> = (0..self.files.len()).map(|i| self.path(i)).collect();
        self.files.clear();
        if paths.len() == 1 {
            fs::rename(&paths[0], &self.base)?;
            return Ok(vec![self.base]);
        }
        Ok(paths)
    }

    /// Deletes every volume written so far.
    pub fn discard(mut self) -> Result<()> {
        let paths: Vec<PathBuf> = (0..self.files.len()).map(|i| self.path(i)).collect();
        self.files.clear();
        for p in paths {
            fs::remove_file(p)?;
        }
        Ok(())
    }

    #[cfg(test)]
    fn open_count(&self) -> usize {
        self.files.iter().filter(|f| f.is_some()).count()
    }
}

impl Write for Volumes {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        if buf.is_empty() {
            return Ok(0);
        }
        let index = (self.pos / self.size) as usize;
        let offset = self.pos % self.size;
        let n = buf.len().min((self.size - offset) as usize);
        let f = self.volume(index)?;
        f.seek(SeekFrom::Start(offset))?;
        f.write_all(&buf[..n])?;
        self.pos += n as u64;
        self.len = self.len.max(self.pos);
        Ok(n)
    }

    fn flush(&mut self) -> io::Result<()> {
        for f in self.files.iter_mut().flatten() {
            f.flush()?;
        }
        Ok(())
    }
}

impl Seek for Volumes {
    fn seek(&mut self, to: SeekFrom) -> io::Result<u64> {
        let target = match to {
            SeekFrom::Start(p) => Some(p),
            SeekFrom::Current(d) => self.pos.checked_add_signed(d),
            SeekFrom::End(d) => self.len.checked_add_signed(d),
        };
        self.pos = target.ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "seek before the start"))?;
        Ok(self.pos)
    }
}

/// Reads a file, or from its first volume (`.001`) all of them as one stream.
pub struct Parts {
    paths: std::vec::IntoIter<PathBuf>,
    current: Option<File>,
}

impl Parts {
    /// The file, or the volumes up to the first one missing.
    pub fn list(path: &Path) -> Vec<PathBuf> {
        if path.extension().is_none_or(|e| e != "001") {
            return vec![path.to_owned()];
        }
        (1..).map(|n| Self::volume(path, n)).take_while(|p| p.exists()).collect()
    }

    /// Volume `n` of the set `path` belongs to.
    pub fn volume(path: &Path, n: usize) -> PathBuf {
        path.with_extension(format!("{n:03}"))
    }

    pub fn open(path: &Path) -> Parts {
        Parts { paths: Self::list(path).into_iter(), current: None }
    }

    /// Bytes in all of them.
    pub fn size(path: &Path) -> io::Result<u64> {
        Self::list(path).iter().map(|p| Ok(fs::metadata(p)?.len())).sum()
    }
}

impl Read for Parts {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        loop {
            if let Some(f) = &mut self.current {
                let n = f.read(buf)?;
                if n > 0 || buf.is_empty() {
                    return Ok(n);
                }
            }
            match self.paths.next() {
                Some(p) => self.current = Some(File::open(p)?),
                None => return Ok(0),
            }
        }
    }
}

/// Where an archive's bytes go: a temporary file renamed into place at the
/// end, or volumes written under their final names.
pub enum Output {
    File { file: File, tmp: PathBuf },
    Volumes(Volumes),
}

impl Output {
    pub fn create(output: &Path, volume_size: Option<u64>) -> Result<Output> {
        Ok(match volume_size {
            Some(size) => Output::Volumes(Volumes::new(output, size)?),
            None => {
                let tmp = crate::compress::tempfile_in(output)?;
                let file = OpenOptions::new().read(true).write(true).create_new(true).open(&tmp)?;
                Output::File { file, tmp }
            }
        })
    }

    pub fn set_size(&mut self, size: u64) -> io::Result<()> {
        match self {
            Output::File { file, .. } => file.set_len(size),
            Output::Volumes(v) => v.set_size(size),
        }
    }

    /// The files written.
    pub fn finish(self, output: &Path) -> Result<Vec<PathBuf>> {
        match self {
            Output::File { file, tmp } => {
                file.sync_all()?;
                drop(file);
                fs::rename(&tmp, output)?;
                Ok(vec![output.to_owned()])
            }
            Output::Volumes(v) => v.finish(),
        }
    }

    pub fn discard(self) -> Result<()> {
        match self {
            Output::File { file, tmp } => {
                drop(file);
                fs::remove_file(&tmp)?;
                Ok(())
            }
            Output::Volumes(v) => v.discard(),
        }
    }
}

impl Write for Output {
    fn write(&mut self, data: &[u8]) -> io::Result<usize> {
        match self {
            Output::File { file, .. } => file.write(data),
            Output::Volumes(v) => v.write(data),
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        match self {
            Output::File { file, .. } => file.flush(),
            Output::Volumes(v) => v.flush(),
        }
    }
}

impl Seek for Output {
    fn seek(&mut self, to: SeekFrom) -> io::Result<u64> {
        match self {
            Output::File { file, .. } => file.seek(to),
            Output::Volumes(v) => v.seek(to),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn joined(paths: &[PathBuf]) -> Vec<u8> {
        let mut all = Vec::new();
        for p in paths {
            File::open(p).expect("volume").read_to_end(&mut all).expect("read");
        }
        all
    }

    #[test]
    fn splits_and_rewrites_across_volumes() {
        let dir = tempfile::tempdir().expect("tempdir");
        let base = dir.path().join("a.7z");
        let mut v = Volumes::new(&base, 10).expect("volumes");
        let data: Vec<u8> = (0..35u8).collect();
        v.write_all(&data).expect("write");
        // Rewrite a header that straddles the first two volumes, as 7z does.
        v.seek(SeekFrom::Start(8)).expect("seek");
        v.write_all(&[200, 201, 202, 203]).expect("rewrite");
        let paths = v.finish().expect("finish");
        assert_eq!(paths.len(), 4);
        assert_eq!(paths[0], dir.path().join("a.7z.001"));
        let mut want = data.clone();
        want[8..12].copy_from_slice(&[200, 201, 202, 203]);
        assert_eq!(joined(&paths), want);
        assert_eq!(fs::metadata(&paths[3]).expect("last").len(), 5);
    }

    #[test]
    fn exact_multiple_makes_no_empty_volume() {
        let dir = tempfile::tempdir().expect("tempdir");
        let base = dir.path().join("a.7z");
        let mut v = Volumes::new(&base, 10).expect("volumes");
        v.write_all(&[1u8; 20]).expect("write");
        assert_eq!(v.finish().expect("finish").len(), 2);
    }

    #[test]
    fn one_volume_keeps_the_plain_name() {
        let dir = tempfile::tempdir().expect("tempdir");
        let base = dir.path().join("a.7z");
        let mut v = Volumes::new(&base, 100).expect("volumes");
        v.write_all(b"small").expect("write");
        assert_eq!(v.finish().expect("finish"), vec![base.clone()]);
        assert_eq!(fs::read(&base).expect("read"), b"small");
    }

    #[test]
    fn never_overwrites_an_existing_volume() {
        let dir = tempfile::tempdir().expect("tempdir");
        let base = dir.path().join("a.7z");
        fs::write(dir.path().join("a.7z.001"), b"keep").expect("seed");
        let mut v = Volumes::new(&base, 10).expect("volumes");
        assert!(v.write_all(b"x").is_err());
        assert_eq!(fs::read(dir.path().join("a.7z.001")).expect("read"), b"keep");
    }

    #[test]
    fn many_volumes_keep_two_files_open() {
        let dir = tempfile::tempdir().expect("tempdir");
        let base = dir.path().join("a.7z");
        let mut v = Volumes::new(&base, 10).expect("volumes");
        let data: Vec<u8> = (0..3000u32).map(|i| (i % 251) as u8).collect();
        v.write_all(&data).expect("write");
        assert!(v.open_count() <= 2);
        // Back to the first volume and then into a closed middle one.
        v.seek(SeekFrom::Start(3)).expect("seek");
        v.write_all(&[9, 9]).expect("rewrite first");
        v.seek(SeekFrom::Start(1505)).expect("seek");
        v.write_all(&[8, 8]).expect("rewrite middle");
        assert!(v.open_count() <= 2);
        let paths = v.finish().expect("finish");
        assert_eq!(paths.len(), 300);
        let mut want = data.clone();
        want[3..5].copy_from_slice(&[9, 9]);
        want[1505..1507].copy_from_slice(&[8, 8]);
        assert_eq!(joined(&paths), want);
    }

    #[test]
    fn set_size_drops_trailing_volumes() {
        let dir = tempfile::tempdir().expect("tempdir");
        let base = dir.path().join("a.7z");
        let mut v = Volumes::new(&base, 10).expect("volumes");
        v.write_all(&[7u8; 25]).expect("write");
        v.set_size(12).expect("truncate");
        let paths = v.finish().expect("finish");
        assert_eq!(paths.len(), 2);
        assert_eq!(joined(&paths).len(), 12);
    }
}
