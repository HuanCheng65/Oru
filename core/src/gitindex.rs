//! What a Git repository tracks, read from its index (gitformat-index(5)).
//! Git's own command is not used: on a Mac without the developer tools,
//! running it asks to install them.
use std::collections::HashSet;
use std::fs;
use std::io;
use std::path::Path;

use crate::error::{ArcError, Result};

/// Paths relative to the repository.
#[derive(Default)]
pub struct Tracked {
    pub files: HashSet<String>,
    /// Every folder that holds one.
    pub folders: HashSet<String>,
}

impl Tracked {
    /// `git`: the worktree's folder, with the index; `common`: the
    /// repository's, with its configuration.
    pub fn read(git: &Path, common: &Path) -> Result<Tracked> {
        let path = git.join("index");
        let data = match fs::read(&path) {
            Ok(d) => d,
            // Nothing was ever added.
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(Tracked::default()),
            Err(e) => return Err(ArcError::Other(format!("{}: {e}", path.display()))),
        };
        let config = common.join("config");
        let config = fs::read_to_string(&config).map_err(|e| ArcError::Other(format!("{}: {e}", config.display())))?;
        let sha256 = config.lines().any(|l| l.to_lowercase().split_whitespace().collect::<String>() == "objectformat=sha256");
        parse(&data, if sha256 { 32 } else { 20 }).map_err(|why| ArcError::Other(format!("{}: {why}", path.display())))
    }
}

fn parse(data: &[u8], hash: usize) -> std::result::Result<Tracked, String> {
    let short = || "the Git index is cut short".to_owned();
    let u32_at = |at: usize| -> std::result::Result<u32, String> {
        data.get(at..at + 4).map(|b| u32::from_be_bytes(b.try_into().expect("4 bytes"))).ok_or_else(short)
    };
    if data.get(..4) != Some(b"DIRC") {
        return Err("not a Git index".into());
    }
    let version = u32_at(4)?;
    if !(2..=4).contains(&version) {
        return Err(format!("Git index version {version} is not known"));
    }
    let mut out = Tracked::default();
    let mut at = 12;
    let mut name: Vec<u8> = Vec::new();
    for _ in 0..u32_at(8)? {
        let start = at;
        // Ten 32-bit fields about the file, the object's hash, the flags.
        at += 40 + hash;
        let flags = data.get(at..at + 2).ok_or_else(short)?;
        at += if flags[0] & 0x40 != 0 { 4 } else { 2 };
        if version == 4 {
            // The name without what it shares with the one before.
            let mut byte = *data.get(at).ok_or_else(short)?;
            at += 1;
            let mut drop = (byte & 0x7f) as usize;
            while byte & 0x80 != 0 {
                byte = *data.get(at).ok_or_else(short)?;
                at += 1;
                drop = ((drop + 1) << 7) + (byte & 0x7f) as usize;
            }
            name.truncate(name.len().checked_sub(drop).ok_or("the Git index is damaged")?);
        } else {
            name.clear();
        }
        let len = data.get(at..).and_then(|d| d.iter().position(|b| *b == 0)).ok_or_else(short)?;
        name.extend_from_slice(&data[at..at + len]);
        at += len + 1;
        if version < 4 {
            // Padded with one to eight NULs to a multiple of eight.
            at = start + (at - start).div_ceil(8) * 8;
        }
        let file = String::from_utf8_lossy(&name).into_owned();
        let mut folder = file.as_str();
        while let Some((parent, _)) = folder.rsplit_once('/') {
            if !out.folders.insert(parent.to_owned()) {
                break;
            }
            folder = parent;
        }
        out.files.insert(file);
    }
    // Extensions up to the hash of the whole.
    while at + hash < data.len() {
        // The rest of a split index is in another file.
        if data.get(at..at + 4) == Some(b"link") {
            return Err("a split Git index cannot be read".into());
        }
        at += 8 + u32_at(at + 4)? as usize;
    }
    Ok(out)
}
