//! What compressing leaves out when asked to: files Git ignores, version
//! control folders, names the user gave and sensitive files. The window
//! shows a scan's result and compressing applies the same scan, so what is
//! left out is what was shown.
//!
//! An item chosen directly is never left out, and system files (.DS_Store
//! and the like) are left out of every archive without being listed here.
use std::collections::{BTreeSet, HashSet};
use std::fs;
use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::rc::Rc;

use ignore::gitignore::{gitconfig_excludes_path, Gitignore, GitignoreBuilder};
use unicode_normalization::UnicodeNormalization;

use crate::compress::{at, is_junk};
use crate::error::{ArcError, Result};
use crate::gitindex::Tracked;
use crate::model::{Excluded, ExcludedBy, Filter, ScanRequest, ScanResult, Sensitive, SensitiveKind};

/// Folders of downloaded or generated files, offered as names to leave out.
const GENERATED: &[&str] = &["node_modules", "__pycache__", ".venv"];

pub fn scan(req: &ScanRequest, cb: &(dyn Fn(u64, u64) -> bool + Sync)) -> Result<ScanResult> {
    let mut s = Scanner {
        filter: &req.filter,
        keep: req.filter.keep.iter().map(PathBuf::from).collect(),
        keep_mac: req.keep_mac_metadata,
        names: Gitignore::empty(),
        present: BTreeSet::new(),
        seen: 0,
        cb,
        out: ScanResult::default(),
    };
    for source in &req.sources {
        let source = Path::new(source);
        let md = fs::symlink_metadata(source).map_err(at(source))?;
        if md.is_dir() {
            s.names = names(source, &req.filter.names)?;
            let inside = Inside::above(source)?;
            s.dir(source, &inside)?;
        } else {
            s.include(&md);
        }
    }
    s.out.generated = s.present.into_iter().collect();
    Ok(s.out)
}

struct Scanner<'a> {
    filter: &'a Filter,
    keep: HashSet<PathBuf>,
    keep_mac: bool,
    names: Gitignore,
    present: BTreeSet<String>,
    seen: u64,
    cb: &'a (dyn Fn(u64, u64) -> bool + Sync),
    out: ScanResult,
}

/// The rules in force in a folder.
#[derive(Clone, Default)]
struct Inside {
    /// The repository, and what it tracks.
    repo: Option<(PathBuf, Rc<Tracked>)>,
    /// Ignore files, the nearest last: the last to say anything decides.
    ignores: Vec<Rc<Gitignore>>,
    /// In a folder Git ignores that holds tracked files: everything else
    /// in it is ignored, whatever its own .gitignore says.
    ignored: bool,
    /// Packages from elsewhere: their sample keys are not the user's.
    packages: bool,
}

impl Inside {
    /// The rules that reach `folder` from the repository it is in.
    fn above(folder: &Path) -> Result<Inside> {
        let Some(root) = folder.ancestors().skip(1).find(|a| a.join(".git").symlink_metadata().is_ok()) else {
            return Ok(Inside::default());
        };
        let mut inside = Inside::default();
        let mut chain: Vec<&Path> = folder.ancestors().skip(1).take_while(|a| a.starts_with(root)).collect();
        chain.reverse();
        for dir in chain {
            inside = inside.entering(dir)?;
        }
        Ok(inside)
    }

    fn entering(&self, dir: &Path) -> Result<Inside> {
        let mut next = self.clone();
        if dir.join(".git").symlink_metadata().is_ok() {
            // A repository in a repository follows its own rules alone.
            let (git, common) = git_folders(dir)?;
            next.repo = Some((dir.to_owned(), Rc::new(Tracked::read(&git, &common)?)));
            next.ignored = false;
            next.ignores.clear();
            for file in gitconfig_excludes_path().into_iter().chain([common.join("info/exclude")]) {
                next.ignores.extend(ignore_file(dir, &file)?);
            }
        }
        next.ignores.extend(ignore_file(dir, &dir.join(".gitignore"))?);
        Ok(next)
    }

    fn ignores(&self, path: &Path, is_dir: bool) -> bool {
        self.ignored
            || self
                .ignores
                .iter()
                .rev()
                .map(|g| g.matched(path, is_dir))
                .find(|m| !m.is_none())
                .is_some_and(|m| m.is_ignore())
    }

    /// Git goes on keeping a tracked file its rules would ignore.
    fn tracks(&self, path: &Path, is_dir: bool) -> bool {
        let Some((root, tracked)) = &self.repo else { return false };
        let rel: String = path.strip_prefix(root).expect("inside its repository").to_string_lossy().nfc().collect();
        if is_dir { tracked.folders.contains(&rel) } else { tracked.files.contains(&rel) }
    }
}

/// The repository's own folder and the one its worktrees share. `.git` is
/// a file naming them in a submodule or an extra worktree.
fn git_folders(repo: &Path) -> Result<(PathBuf, PathBuf)> {
    let dot = repo.join(".git");
    let git = if fs::metadata(&dot).map_err(at(&dot))?.is_dir() {
        dot
    } else {
        let text = fs::read_to_string(&dot).map_err(at(&dot))?;
        let to = text
            .strip_prefix("gitdir:")
            .ok_or_else(|| ArcError::Other(format!("{}: names no Git folder", dot.display())))?;
        repo.join(to.trim())
    };
    let shared = git.join("commondir");
    let common = match fs::read_to_string(&shared) {
        Ok(to) => git.join(to.trim()),
        Err(e) if e.kind() == io::ErrorKind::NotFound => git.clone(),
        Err(e) => return Err(at(&shared)(e)),
    };
    Ok((git, common))
}

/// The rules of an ignore file, for paths below `root`; None without one.
/// A line that is no valid pattern has no effect, as in Git.
fn ignore_file(root: &Path, file: &Path) -> Result<Option<Rc<Gitignore>>> {
    match fs::metadata(file) {
        Ok(_) => {}
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(at(file)(e)),
    }
    let mut b = GitignoreBuilder::new(root);
    // As Git is on a Mac's volumes.
    b.case_insensitive(true).map_err(ArcError::other)?;
    if let Some(e) = b.add(file).filter(|e| e.is_io()) {
        return Err(ArcError::Other(format!("{}: {e}", file.display())));
    }
    Ok(Some(Rc::new(b.build().map_err(ArcError::other)?)))
}

fn names(root: &Path, patterns: &[String]) -> Result<Gitignore> {
    let mut b = GitignoreBuilder::new(root);
    b.case_insensitive(true).map_err(ArcError::other)?;
    for p in patterns {
        b.add_line(None, p).map_err(|e| ArcError::Other(format!("{p}: {e}")))?;
    }
    b.build().map_err(ArcError::other)
}

impl Scanner<'_> {
    fn dir(&mut self, dir: &Path, above: &Inside) -> Result<()> {
        let inside = above.entering(dir)?;
        for path in children(dir)? {
            let name = path.file_name().expect("a folder's child has a name").to_string_lossy().into_owned();
            if is_junk(&name, self.keep_mac) {
                continue;
            }
            self.tick()?;
            let md = fs::symlink_metadata(&path).map_err(at(&path))?;
            let is_dir = md.is_dir();
            if is_dir && GENERATED.contains(&name.as_str()) {
                self.present.insert(name.clone());
            }
            if self.keep.contains(&path) {
                // Put back by hand: all of it.
                let (files, size) = self.measure(&path)?;
                self.out.files += files;
                self.out.size += size;
                self.out.total_size += size;
                continue;
            }
            let mut within = inside.clone();
            within.packages |= name == "node_modules";
            if is_version_control(&path, &name, is_dir) {
                self.out.has_version_control = true;
                if self.filter.version_control {
                    self.exclude(path, is_dir, ExcludedBy::VersionControl)?;
                    continue;
                }
            } else if inside.ignores(&path, is_dir) {
                if inside.tracks(&path, is_dir) {
                    within.ignored |= is_dir;
                } else {
                    self.out.has_git_ignored = true;
                    if self.filter.git_ignored {
                        self.exclude(path, is_dir, ExcludedBy::Git)?;
                        continue;
                    }
                    within.ignored = true;
                }
            }
            if self.names.matched(&path, is_dir).is_ignore() {
                self.exclude(path, is_dir, ExcludedBy::Name)?;
                continue;
            }
            if is_dir {
                self.dir(&path, &within)?;
                continue;
            }
            if md.is_file() && !inside.packages {
                if let Some(kind) = sensitive(&path, &name)? {
                    if self.filter.sensitive {
                        self.exclude(path, false, ExcludedBy::Sensitive)?;
                        continue;
                    }
                    self.out.sensitive.push(Sensitive { path: path.to_string_lossy().into_owned(), size: md.len(), kind });
                }
            }
            self.include(&md);
        }
        Ok(())
    }

    fn include(&mut self, md: &fs::Metadata) {
        if md.is_file() {
            self.out.files += 1;
            self.out.size += md.len();
            self.out.total_size += md.len();
        }
    }

    fn exclude(&mut self, path: PathBuf, is_dir: bool, by: ExcludedBy) -> Result<()> {
        let (_, size) = self.measure(&path)?;
        self.out.total_size += size;
        self.out.excluded.push(Excluded { path: path.to_string_lossy().into_owned(), is_dir, size, by });
        Ok(())
    }

    /// Files in `path`, itself included, and their size.
    fn measure(&mut self, path: &Path) -> Result<(u64, u64)> {
        self.tick()?;
        let md = fs::symlink_metadata(path).map_err(at(path))?;
        if !md.is_dir() {
            return Ok(if md.is_file() { (1, md.len()) } else { (0, 0) });
        }
        let mut sum = (0, 0);
        for c in children(path)? {
            let name = c.file_name().expect("a folder's child has a name").to_string_lossy().into_owned();
            if !is_junk(&name, self.keep_mac) {
                let (files, size) = self.measure(&c)?;
                sum = (sum.0 + files, sum.1 + size);
            }
        }
        Ok(sum)
    }

    fn tick(&mut self) -> Result<()> {
        self.seen += 1;
        if self.seen % 256 == 0 && !(self.cb)(self.seen, 0) {
            return Err(ArcError::Cancelled);
        }
        Ok(())
    }
}

fn children(dir: &Path) -> Result<Vec<PathBuf>> {
    let mut c = fs::read_dir(dir)
        .map_err(at(dir))?
        .map(|e| e.map(|e| e.path()))
        .collect::<io::Result<Vec<_>>>()
        .map_err(at(dir))?;
    c.sort();
    Ok(c)
}

fn is_version_control(path: &Path, name: &str, is_dir: bool) -> bool {
    match name {
        // A file in a submodule or an extra worktree.
        ".git" => true,
        ".svn" => is_dir,
        "CVS" => is_dir && path.join("Entries").exists(),
        _ => false,
    }
}

/// Files that hold a secret, told by names used for little else: a warning
/// shown for ordinary files would soon be ignored.
fn sensitive(path: &Path, name: &str) -> Result<Option<SensitiveKind>> {
    let lower = name.to_lowercase();
    let folder = path.parent().and_then(|p| p.file_name()).map(|n| n.to_string_lossy().to_lowercase());
    let ext = lower.rsplit_once('.').map_or("", |(_, e)| e);
    let contains = |what: &[&str]| -> Result<bool> {
        // Both kinds of file are small, and say so near the start.
        let mut head = Vec::new();
        fs::File::open(path).map_err(at(path))?.take(64 * 1024).read_to_end(&mut head).map_err(at(path))?;
        let head = String::from_utf8_lossy(&head);
        Ok(what.iter().any(|w| head.contains(w)))
    };
    Ok(match (folder.as_deref(), lower.as_str()) {
        (_, ".env") => Some(SensitiveKind::Environment),
        (_, n) if n.starts_with(".env.") => {
            (!matches!(ext, "example" | "sample" | "template" | "dist")).then_some(SensitiveKind::Environment)
        }
        (_, "id_rsa" | "id_dsa" | "id_ecdsa" | "id_ed25519") => Some(SensitiveKind::SshKey),
        (_, ".netrc" | ".git-credentials" | ".pypirc") | (Some(".aws"), "credentials") | (Some(".kube"), "config") => {
            Some(SensitiveKind::Credentials)
        }
        (_, ".npmrc") => contains(&["_authToken", "_password", "_auth="])?.then_some(SensitiveKind::Credentials),
        (_, "terraform.tfstate") => Some(SensitiveKind::Terraform),
        _ => match ext {
            "tfvars" => Some(SensitiveKind::Terraform),
            "p12" | "pfx" | "jks" | "keystore" => Some(SensitiveKind::Certificate),
            "kdbx" => Some(SensitiveKind::Passwords),
            "pem" => contains(&["PRIVATE KEY-----"])?.then_some(SensitiveKind::Certificate),
            _ => None,
        },
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn write(root: &Path, path: &str, text: &str) {
        let p = root.join(path);
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        fs::write(p, text).unwrap();
    }

    fn run(source: &Path, filter: Filter) -> ScanResult {
        let sources = vec![source.to_string_lossy().into_owned()];
        scan(&ScanRequest { sources, filter, keep_mac_metadata: false }, &|_, _| true).unwrap()
    }

    fn left_out(root: &Path, r: &ScanResult) -> Vec<String> {
        r.excluded.iter().map(|e| e.path.strip_prefix(&format!("{}/", root.display())).unwrap().to_owned()).collect()
    }

    /// `git` itself makes the repositories, so its index is the real one.
    fn git(dir: &Path, args: &[&str]) -> String {
        let out = std::process::Command::new("git").arg("-C").arg(dir).args(args).output().expect("git");
        assert!(out.status.success(), "git {args:?}: {}", String::from_utf8_lossy(&out.stderr));
        String::from_utf8(out.stdout).unwrap()
    }

    fn repository(version: &str) -> tempfile::TempDir {
        let t = tempfile::tempdir().unwrap();
        let d = t.path();
        git(d, &["init", "-q"]);
        write(d, ".gitignore", "*.log\n/dist/\n!keep.log\nkept/\n");
        write(d, "src/main.rs", "fn main() {}");
        write(d, "src/.gitignore", "gen.rs\n");
        write(d, "src/gen.rs", "x");
        write(d, "a.log", "12345");
        write(d, "keep.log", "x");
        write(d, "dist/out.js", "x");
        write(d, "src/dist/out.js", "x");
        write(d, "kept/tracked.txt", "x");
        write(d, "kept/other.txt", "x");
        git(d, &["add", "-f", ".gitignore", "src/main.rs", "kept/tracked.txt"]);
        git(d, &["update-index", "--index-version", version]);
        t
    }

    #[test]
    fn leaves_out_what_git_ignores_and_nothing_else() {
        for version in ["2", "4"] {
            let t = repository(version);
            let d = t.path();
            let r = run(d, Filter { git_ignored: true, ..Filter::default() });
            assert_eq!(left_out(d, &r), ["a.log", "dist", "kept/other.txt", "src/gen.rs"]);
            assert!(r.has_version_control);
            // The same answer as Git's own.
            let mut own: Vec<String> = git(d, &["ls-files", "-oi", "--exclude-standard", "--directory"])
                .lines()
                .map(|l| l.trim_end_matches('/').to_owned())
                .collect();
            own.sort();
            assert_eq!(left_out(d, &r), own);
        }
    }

    #[test]
    fn a_folder_in_a_repository_follows_the_rules_above_it() {
        let t = repository("2");
        write(t.path(), "src/b.log", "x");
        let src = t.path().join("src");
        let r = run(&src, Filter { git_ignored: true, ..Filter::default() });
        assert_eq!(left_out(&src, &r), ["b.log", "gen.rs"]);
        // Chosen directly, an ignored folder is compressed.
        let r = run(&t.path().join("dist"), Filter { git_ignored: true, ..Filter::default() });
        assert_eq!((r.files, r.excluded.len()), (1, 0));
    }

    #[test]
    fn says_what_there_is_when_nothing_is_left_out() {
        let t = repository("2");
        write(t.path(), "node_modules/x/.env", "x");
        let r = run(t.path(), Filter::default());
        assert!(r.has_git_ignored && r.has_version_control && r.excluded.is_empty() && r.sensitive.is_empty());
        assert_eq!(r.generated, ["node_modules"]);
        assert_eq!(r.size, r.total_size);
    }

    #[test]
    fn names_and_one_put_back() {
        let t = tempfile::tempdir().unwrap();
        let d = t.path();
        write(d, "a/node_modules/x.js", "12345");
        write(d, "node_modules/y.js", "123");
        write(d, "b.tmp", "1");
        write(d, "c.txt", "1");
        let mut filter = Filter { names: vec!["node_modules".into(), "*.tmp".into()], ..Filter::default() };
        let r = run(d, filter.clone());
        assert_eq!(left_out(d, &r), ["a/node_modules", "b.tmp", "node_modules"]);
        assert_eq!((r.size, r.total_size, r.files), (1, 10, 1));
        filter.keep = vec![d.join("node_modules").to_string_lossy().into_owned()];
        let r = run(d, filter);
        assert_eq!(left_out(d, &r), ["a/node_modules", "b.tmp"]);
        assert_eq!((r.size, r.total_size, r.files), (4, 10, 2));
    }

    #[test]
    fn tells_sensitive_files() {
        let t = tempfile::tempdir().unwrap();
        let d = t.path();
        for f in [".env", ".env.local", ".env.example", "id_ed25519", "id_ed25519.pub", ".aws/credentials", "credentials", "p.kdbx"] {
            write(d, f, "x");
        }
        write(d, "cert.pem", "-----BEGIN CERTIFICATE-----");
        write(d, "key.pem", "-----BEGIN PRIVATE KEY-----");
        write(d, ".npmrc", "registry=https://example.com");
        let r = run(d, Filter::default());
        let found: Vec<&str> = r.sensitive.iter().map(|s| s.path.strip_prefix(&format!("{}/", d.display())).unwrap()).collect();
        assert_eq!(found, [".aws/credentials", ".env", ".env.local", "id_ed25519", "key.pem", "p.kdbx"]);
        let r = run(d, Filter { sensitive: true, ..Filter::default() });
        assert_eq!((r.sensitive.len(), r.excluded.len()), (0, 6));
    }
}
