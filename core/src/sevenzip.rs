//! 7z, RAR and other formats through the bundled official `7zz` binary.
//!
//! Interim backend: the plan is to link 7-Zip as a library for per-entry
//! callbacks. Until then progress comes from parsing `-bsp1` percentages.
use std::fs;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::OnceLock;

use crate::error::{ArcError, Result};
use crate::model::{ArchiveInfo, Entry, ExtractRequest};
use crate::select::{plan, Planned};
use crate::sink::{ensure_space, quarantine_tree, safe_relative, walk, Progress};

static SEVENZIP: OnceLock<PathBuf> = OnceLock::new();

pub fn set_binary(p: &Path) {
    // Set once at startup; a second call with another path is a programming error.
    let stored = SEVENZIP.get_or_init(|| p.to_owned());
    assert_eq!(stored, p, "7zz path set twice");
}

fn binary() -> Result<&'static Path> {
    SEVENZIP.get().map(|p| p.as_path()).ok_or_else(|| ArcError::Other("7zz path not set".into()))
}

pub struct SevenBackend {
    path: PathBuf,
    format: String,
    entries: Vec<Entry>,
    password: Option<String>,
}

fn base_cmd(args: &[&str], password: Option<&str>) -> Result<Command> {
    let mut c = Command::new(binary()?);
    c.args(args)
        // Always pass -p so 7zz never prompts; an empty password fails cleanly.
        .arg(format!("-p{}", password.unwrap_or("")))
        .args(["-sccUTF-8", "-scsUTF-8"])
        .stdin(Stdio::null());
    Ok(c)
}

/// Map 7zz's diagnostic text to an error the app can explain.
fn classify(stderr: &str, had_password: bool) -> ArcError {
    let s = stderr;
    if s.contains("Wrong password") || s.contains("Cannot open encrypted archive") {
        return if had_password { ArcError::WrongPassword } else { ArcError::NeedPassword };
    }
    if let Some(pos) = s.find("Missing volume") {
        let name = s[pos..].split(':').nth(1).map(|n| n.trim().lines().next().unwrap_or("").trim());
        return ArcError::MissingVolume(name.unwrap_or("").to_owned());
    }
    if s.contains("Unexpected end of archive") || s.contains("Unexpected end of data") {
        return ArcError::Truncated(s.trim().to_owned());
    }
    if s.contains("Cannot open the file as archive") || s.contains("Can not open the file as archive") {
        return ArcError::Unsupported(s.trim().to_owned());
    }
    if s.contains("There is not enough space on the disk") || s.contains("No space left") {
        return ArcError::DiskFull;
    }
    ArcError::Other(s.trim().to_owned())
}

fn parse_time(s: &str) -> Option<i64> {
    // "2026-12-20 03:39:11.1234567" (local time); fractional part ignored.
    let s = s.split('.').next()?;
    let (d, t) = s.split_once(' ')?;
    let dp: Vec<i32> = d.split('-').map(|x| x.parse().ok()).collect::<Option<_>>()?;
    let tp: Vec<i32> = t.split(':').map(|x| x.parse().ok()).collect::<Option<_>>()?;
    if dp.len() != 3 || tp.len() != 3 {
        return None;
    }
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    tm.tm_year = dp[0] - 1900;
    tm.tm_mon = dp[1] - 1;
    tm.tm_mday = dp[2];
    tm.tm_hour = tp[0];
    tm.tm_min = tp[1];
    tm.tm_sec = tp[2];
    tm.tm_isdst = -1;
    // SAFETY: tm fully initialized.
    let t = unsafe { libc::mktime(&mut tm) };
    (t != -1).then_some(t)
}

/// Parse `7zz l -slt`. The separator line is always printed (even for an
/// empty archive), so its absence means output this parser does not know.
fn parse_listing(out: &str) -> Result<(String, Vec<Entry>)> {
    let mut format = String::new();
    let (head, body) = out
        .split_once("\n----------\n")
        .or_else(|| out.strip_suffix("\n----------").map(|h| (h, "")))
        .ok_or_else(|| ArcError::Other(format!("unrecognized 7zz listing: {}", out.chars().take(300).collect::<String>())))?;
    for line in head.lines() {
        if let Some(t) = line.strip_prefix("Type = ") {
            format = t.trim().to_lowercase();
        }
    }
    let mut entries = Vec::new();
    for block in body.split("\n\n") {
        let mut e = Entry {
            index: entries.len() as u32,
            path: String::new(),
            is_dir: false,
            size: 0,
            packed_size: 0,
            mtime: None,
            encrypted: false,
        };
        let mut has_path = false;
        for line in block.lines() {
            let Some((k, v)) = line.split_once(" = ") else { continue };
            match k {
                "Path" => {
                    e.path = v.replace('\\', "/").trim_matches('/').to_owned();
                    has_path = true;
                }
                "Folder" => e.is_dir = v == "+",
                "Size" => e.size = parse_size(v)?,
                // Empty for all but the first entry of a solid block.
                "Packed Size" => e.packed_size = parse_size(v)?,
                "Modified" => e.mtime = parse_time(v),
                "Encrypted" => e.encrypted = v == "+",
                "Attributes" => {
                    if v.starts_with('D') {
                        e.is_dir = true;
                    }
                }
                _ => {}
            }
        }
        if has_path {
            entries.push(e);
        }
    }
    Ok((format, entries))
}

/// An empty value means "not recorded" (0); anything else must be a number.
fn parse_size(v: &str) -> Result<u64> {
    let v = v.trim();
    if v.is_empty() {
        return Ok(0);
    }
    v.parse().map_err(|_| ArcError::Other(format!("unexpected size in 7zz listing: {v}")))
}

impl SevenBackend {
    pub fn open(path: &Path, password: Option<&str>) -> Result<Self> {
        let out = base_cmd(&["l", "-slt"], password)?
            .arg(path)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .output()
            .map_err(ArcError::other)?;
        let stdout = String::from_utf8_lossy(&out.stdout);
        let stderr = String::from_utf8_lossy(&out.stderr);
        if !out.status.success() {
            return Err(classify(&format!("{stderr}\n{stdout}"), password.is_some()));
        }
        let (format, entries) = parse_listing(&stdout.replace("\r\n", "\n"))?;
        Ok(SevenBackend {
            path: path.to_owned(),
            format,
            entries,
            password: password.map(str::to_owned),
        })
    }

    pub fn info(&self) -> ArchiveInfo {
        ArchiveInfo {
            format: self.format.clone(),
            needs_password: self.entries.iter().any(|e| e.encrypted),
            total_size: self.entries.iter().filter(|e| !e.is_dir).map(|e| e.size).sum(),
            entries: self.entries.clone(),
            encoding: None,
        }
    }

    pub fn extract(&mut self, req: &ExtractRequest, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<()> {
        let Planned { items, total } = plan(&self.entries, req)?;
        let dest = Path::new(&req.dest);
        ensure_space(dest, total)?;
        let password = req.password.as_deref().or(self.password.as_deref());
        if password.is_none() && items.iter().any(|(i, _)| self.entries[*i as usize].encrypted) {
            return Err(ArcError::NeedPassword);
        }
        // 7zz cannot drop a leading folder, so it writes into a scratch folder
        // inside `dest` and the wanted subtree is moved up afterwards.
        let prefix = req.strip_prefix.trim_matches('/');
        let out_dir = if prefix.is_empty() { dest.to_owned() } else { dest.join(".strip") };

        let mut cmd = base_cmd(&["x", "-y", "-spd", "-bso0", "-bse2", "-bsp1"], password)?;
        cmd.arg(format!("-o{}", out_dir.display())).arg(&self.path);
        let list_path = dest.join(".list");
        if req.indices.is_some() {
            let mut lf = fs::File::create(&list_path)?;
            for (i, _) in &items {
                writeln!(lf, "{}", self.entries[*i as usize].path)?;
            }
            cmd.arg(format!("@{}", list_path.display()));
        }
        let mut child = cmd.stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().map_err(ArcError::other)?;
        let mut stderr_pipe = child.stderr.take().expect("piped");
        let err_thread = std::thread::spawn(move || -> std::io::Result<String> {
            let mut s = String::new();
            stderr_pipe.read_to_string(&mut s)?;
            Ok(s)
        });
        let progress = Progress::new(total.max(1), cb);
        let mut stdout = child.stdout.take().expect("piped");
        let mut buf = [0u8; 4096];
        let mut line = Vec::new();
        let mut outcome: Result<()> = Ok(());
        loop {
            let n = match stdout.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => n,
                Err(e) => {
                    outcome = Err(ArcError::other(e));
                    break;
                }
            };
            for &b in &buf[..n] {
                if b == 8 || b == b'\r' || b == b'\n' {
                    if let Some(pct) = parse_percent(&line) {
                        if let Err(e) = progress.set(total.max(1) * pct / 100) {
                            outcome = Err(e);
                        }
                    }
                    line.clear();
                } else {
                    line.push(b);
                }
            }
            if outcome.is_err() {
                break;
            }
        }
        if outcome.is_err() {
            // Cancelled: stop 7zz now; the caller deletes the partial output.
            // kill() only fails if 7zz already exited, which is the goal anyway.
            if let Err(e) = child.kill() {
                if e.kind() != std::io::ErrorKind::InvalidInput {
                    return Err(ArcError::other(e));
                }
            }
        }
        let status = child.wait().map_err(ArcError::other)?;
        let stderr = err_thread.join().expect("stderr reader thread panicked").map_err(ArcError::other)?;
        if list_path.exists() {
            fs::remove_file(&list_path)?;
        }
        outcome?;
        if !status.success() {
            return Err(classify(&stderr, password.is_some()));
        }
        if !prefix.is_empty() {
            let sub = out_dir.join(safe_relative(prefix)?);
            for e in fs::read_dir(&sub)? {
                let e = e?;
                fs::rename(e.path(), dest.join(e.file_name()))?;
            }
            fs::remove_dir_all(&out_dir)?;
        }
        check_symlinks(dest)?;
        if let Some(q) = &req.quarantine_from {
            quarantine_tree(dest, q)?;
        }
        progress.finish()
    }
}

fn parse_percent(line: &[u8]) -> Option<u64> {
    let s = std::str::from_utf8(line).ok()?.trim_start();
    let end = s.find('%')?;
    s[..end].trim().parse().ok()
}

/// 7zz refuses dangerous links by default; verify anyway, since the
/// invariant (nothing points outside the destination) is ours to keep.
fn check_symlinks(root: &Path) -> Result<()> {
    walk(root, &mut |p| {
        let md = fs::symlink_metadata(p)?;
        if md.file_type().is_symlink() {
            let target = fs::read_link(p)?;
            let resolved = p.parent().expect("has parent").join(&target);
            let normal = normalize(&resolved);
            if target.is_absolute() || !normal.starts_with(root) {
                fs::remove_file(p)?;
                return Err(ArcError::UnsafePath(format!("{} -> {}", p.display(), target.display())));
            }
        }
        Ok(())
    })
}

fn normalize(p: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for c in p.components() {
        match c {
            std::path::Component::ParentDir => {
                out.pop();
            }
            std::path::Component::CurDir => {}
            other => out.push(other),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_slt_listing() {
        let out = "Path = a.7z\nType = 7z\n\n----------\nPath = dir\nFolder = +\nSize = 0\n\n\
                   Path = dir/中文.txt\nFolder = -\nSize = 12\nPacked Size = 5\n\
                   Modified = 2026-12-20 03:39:11.1234567\nEncrypted = +\n\n";
        let (fmt, e) = parse_listing(out).expect("valid listing");
        assert_eq!(fmt, "7z");
        assert_eq!(e.len(), 2);
        assert!(e[0].is_dir);
        assert_eq!(e[1].path, "dir/中文.txt");
        assert!(e[1].encrypted && e[1].mtime.is_some());
    }

    #[test]
    fn rejects_unknown_listing() {
        assert!(parse_listing("no separator here").is_err());
        assert!(parse_listing("Type = 7z\n----------\nPath = a\nSize = x\n\n").is_err());
    }

    #[test]
    fn parses_progress() {
        assert_eq!(parse_percent(b"  45% 12 - file"), Some(45));
        assert_eq!(parse_percent(b"   "), None);
    }
}
