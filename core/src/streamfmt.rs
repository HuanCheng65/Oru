//! A single file compressed without a container, in the formats 7-Zip does
//! not read: .lz4, .lz and .br. None of them always says how large the file is.
use std::fs::File;
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;

use crate::error::{ArcError, Result};
use crate::model::{ArchiveInfo, Entry, ExtractRequest, TestResult};
use crate::select::plan;
use crate::sink::{read_error, Progress, Sink, SpaceWatch};
use crate::tarfmt::{self, Codec, Counting};

pub struct StreamBackend {
    path: PathBuf,
    codec: Codec,
    name: String,
    packed: u64,
}

impl StreamBackend {
    pub fn open(path: &Path, codec: Codec) -> Result<Self> {
        let name = path
            .file_stem()
            .map(|s| s.to_string_lossy().into_owned())
            .ok_or_else(|| ArcError::Other(format!("{} has no file name", path.display())))?;
        // Brotli is known by its name alone, so the first bytes decide
        // whether this is what its name says.
        let mut first = [0u8; 1];
        std::io::Read::read(&mut tarfmt::decoder(codec, File::open(path)?)?, &mut first)
            .map_err(|e| match e.kind() {
                std::io::ErrorKind::UnexpectedEof => ArcError::Truncated(e.to_string()),
                _ => ArcError::Unsupported(format!("not a {} stream: {e}", codec.extension())),
            })?;
        Ok(StreamBackend { path: path.to_owned(), codec, name, packed: std::fs::metadata(path)?.len() })
    }

    pub fn info(&self) -> ArchiveInfo {
        ArchiveInfo {
            format: self.codec.extension().into(),
            entries: vec![Entry {
                index: 0,
                path: self.name.clone(),
                is_dir: false,
                size: None,
                packed_size: self.packed,
                mtime: None,
                encrypted: false,
                link: false,
            }],
            encoding: None,
            needs_password: false,
            total_size: None,
            editable: false,
            volumes: 1,
            zip_encryption: None,
            names_encrypted: false,
            comment: None,
        }
    }

    pub fn extract(
        &self,
        req: &ExtractRequest,
        cb: &(dyn Fn(u64, u64) -> bool + Sync),
        low_space: &(dyn Fn(u64) -> bool + Sync),
    ) -> Result<()> {
        let items = plan(&self.info().entries, &crate::macmeta::Hidden::default(), req)?.items;
        let root = Path::new(&req.dest);
        let sink = Sink::new(root, req.quarantine_from.as_deref())?;
        let space = SpaceWatch::new(root, req.space_floor, req.ask_low_space.then_some(low_space));
        for (_, rel) in items {
            self.decode(&sink, &rel, Some(&space), cb)?;
        }
        sink.finish()
    }

    pub fn test(&self, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<TestResult> {
        match self.decode(&Sink::discard(), Path::new("0"), None, cb) {
            Ok(()) => Ok(TestResult { files: 1, damaged: Vec::new(), stopped: false }),
            Err(ArcError::Other(_) | ArcError::Damaged(_) | ArcError::Truncated(_)) => {
                Ok(TestResult { files: 1, damaged: vec![self.name.clone()], stopped: false })
            }
            Err(e) => Err(e),
        }
    }

    fn decode(&self, sink: &Sink, rel: &Path, space: Option<&SpaceWatch>, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<()> {
        let progress = Progress::new(self.packed.max(1), cb);
        let (counting, pos) = Counting::new(File::open(&self.path)?);
        let mut data = tarfmt::decoder(self.codec, counting)?;
        let mut out = sink.create(rel, None, None, None)?;
        let mut buf = vec![0u8; 256 * 1024];
        loop {
            let n = data.read(&mut buf).map_err(read_error)?;
            if n == 0 {
                break;
            }
            out.write(&buf[..n])?;
            if let Some(space) = space {
                space.wrote(n as u64)?;
            }
            progress.set(pos.load(Ordering::Relaxed))?;
        }
        out.finish()?;
        progress.finish()
    }
}

#[cfg(test)]
mod tests {
    use std::io::Write;

    use super::*;

    fn lz4(data: &[u8]) -> Vec<u8> {
        let info = lz4_flex::frame::FrameInfo::new().content_checksum(true);
        let mut e = lz4_flex::frame::FrameEncoder::with_frame_info(info, Vec::new());
        e.write_all(data).unwrap();
        e.finish().unwrap()
    }

    fn extracted(file: &[u8], name: &str) -> Vec<u8> {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(name);
        std::fs::write(&path, file).unwrap();
        let out = tempfile::tempdir().unwrap();
        let req: ExtractRequest = serde_json::from_value(serde_json::json!({
            "dest": out.path(), "rename_case_collisions": false,
        }))
        .unwrap();
        let mut a = crate::archive::Archive::open(&path, None).unwrap();
        a.extract(&req, &|_, _| true, &|_| false).unwrap();
        std::fs::read(out.path().join(Path::new(name).file_stem().unwrap())).unwrap()
    }

    #[test]
    fn every_lz4_frame_is_read() {
        let mut two = lz4(b"first ");
        two.extend(lz4(b"second"));
        assert_eq!(extracted(&two, "a.txt.lz4"), b"first second");
    }

    #[test]
    fn a_damaged_stream_is_reported_and_a_cut_one_is_incomplete() {
        let dir = tempfile::tempdir().unwrap();
        let whole = lz4(&(0..200_000u32).flat_map(|i| i.to_le_bytes()).collect::<Vec<_>>());
        let path = dir.path().join("a.bin.lz4");
        let mut bad = whole.clone();
        let at = bad.len() - 2000;
        bad[at] ^= 0x55;
        std::fs::write(&path, &bad).unwrap();
        let r = StreamBackend::open(&path, Codec::Lz4).unwrap().test(&|_, _| true).unwrap();
        assert_eq!(r.damaged, ["a.bin"]);
        std::fs::write(&path, &whole[..20]).unwrap();
        assert!(matches!(StreamBackend::open(&path, Codec::Lz4), Err(ArcError::Truncated(_))));
    }

    #[test]
    fn a_file_only_named_br_is_unsupported() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("notes.br");
        std::fs::write(&path, "not brotli, just text").unwrap();
        assert!(matches!(crate::archive::Archive::open(&path, None), Err(ArcError::Unsupported(_))));
    }
}
