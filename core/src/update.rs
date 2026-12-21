//! Editing an archive: what the edited copy holds, worked out from an
//! `UpdateRequest`. Kept entries are copied as they are stored, never
//! recompressed; the backends write the plan (zipfmt, sevenzip).
use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::time::SystemTime;

use unicode_normalization::UnicodeNormalization;

use crate::compress::{Item, Walk};
use crate::error::{ArcError, Result};
use crate::macmeta;
use crate::model::{UpdateItem, UpdateRequest};

/// One entry of the archive the plan starts from.
pub(crate) struct Existing {
    pub index: u32,
    pub path: String,
    pub is_dir: bool,
    /// A Finder or AppleDouble entry, not shown (macmeta::is_junk).
    pub hidden: bool,
}

pub(crate) enum Step {
    /// Entry `index` copied as stored, at `path`; `renamed` when that is
    /// not its own path.
    Keep { index: u32, path: String, is_dir: bool, renamed: bool },
    /// File entry `index` written again at `path`.
    Copy { index: u32, path: String },
    New(Item),
}

pub(crate) struct Plan {
    pub steps: Vec<Step>,
    /// Added names changed so Windows can use them.
    pub renamed: Vec<(String, String)>,
}

impl Plan {
    /// Some added item has data, which an encrypted archive encrypts.
    pub fn adds_data(&self) -> bool {
        self.steps.iter().any(|s| matches!(s, Step::New(Item::File { .. } | Item::Symlink { .. })))
    }

    /// Entries written a second time.
    pub fn copies(&self) -> Vec<u32> {
        self.steps.iter().filter_map(|s| if let Step::Copy { index, .. } = s { Some(*index) } else { None }).collect()
    }
}

fn parent(p: &str) -> &str {
    p.rsplit_once('/').map_or("", |(d, _)| d)
}

fn base(p: &str) -> &str {
    p.rsplit_once('/').map_or(p, |(_, b)| b)
}

/// A path the app asked for: relative, no empty, "." or ".." parts, and
/// not one of the hidden Finder names (which the app never shows).
fn checked(path: &str) -> Result<String> {
    let p: String = path.nfc().collect();
    let bad = p.is_empty()
        || p.contains('\0')
        || p.split('/').any(|c| c.is_empty() || c == "." || c == "..")
        || macmeta::is_junk(&p);
    if bad {
        return Err(ArcError::Other(format!("invalid path in update request: {path:?}")));
    }
    Ok(p)
}

/// Where the folders of the archive went, worked out from the kept
/// entries: hidden entries (a .DS_Store, an AppleDouble file) belong to
/// folders that may have no entry of their own.
struct Folders {
    /// Kept entries, files and folders: old path → new.
    exact: HashMap<String, String>,
    /// Old folder → the new folders its kept entries went into.
    proposed: HashMap<String, HashSet<String>>,
    /// Every folder the edited archive holds, implied or not, lower-cased.
    present: HashSet<String>,
}

impl Folders {
    fn new() -> Self {
        Folders { exact: HashMap::new(), proposed: HashMap::new(), present: HashSet::new() }
    }

    /// Entry `old` is kept at `new`. Each folder above it is proposed to have
    /// gone where the entry's new folder is, level by level.
    fn kept(&mut self, old: &str, new: &str) {
        self.exact.insert(old.to_owned(), new.to_owned());
        let (mut o, mut n) = (parent(old), parent(new));
        while !o.is_empty() && !n.is_empty() {
            self.proposed.entry(o.to_owned()).or_default().insert(n.to_owned());
            (o, n) = (parent(o), parent(n));
        }
    }

    fn holds(&mut self, path: &str, is_dir: bool) {
        let mut p = if is_dir { path } else { parent(path) };
        while !p.is_empty() {
            self.present.insert(p.to_lowercase());
            p = parent(p);
        }
    }

    /// Where folder or entry `old` is now: itself if kept; a folder still
    /// there stays; one gone went where all of its entries did; else gone.
    fn place(&self, old: &str) -> Option<String> {
        if old.is_empty() {
            return Some(String::new());
        }
        if let Some(n) = self.exact.get(old) {
            return Some(n.clone());
        }
        if self.present.contains(&old.to_lowercase()) {
            return Some(old.to_owned());
        }
        match self.proposed.get(old) {
            Some(to) if to.len() == 1 => to.iter().next().cloned(),
            _ => None,
        }
    }
}

/// Where a hidden entry goes: with the entry it describes, or the folder
/// it belongs to. None when that is gone; the hidden folders of
/// `__MACOSX` themselves are not kept (no reader needs them).
fn hidden_destination(path: &str, folders: &Folders) -> Option<String> {
    if let Some(d) = macmeta::described(path) {
        let nd = folders.place(&d).filter(|nd| !nd.is_empty())?;
        return Some(if path.starts_with("__MACOSX/") {
            macmeta::companion_path(&nd)
        } else {
            let dir = parent(&nd);
            if dir.is_empty() { format!("._{}", base(&nd)) } else { format!("{dir}/._{}", base(&nd)) }
        });
    }
    if path == ".DS_Store" {
        return Some(path.to_owned());
    }
    let dir = path.strip_suffix("/.DS_Store").filter(|d| !d.starts_with("__MACOSX"))?;
    folders.place(dir).filter(|nd| !nd.is_empty()).map(|nd| format!("{nd}/.DS_Store"))
}

pub(crate) fn plan(req: &UpdateRequest, existing: &[Existing]) -> Result<Plan> {
    let by_index: HashMap<u32, &Existing> = existing.iter().map(|e| (e.index, e)).collect();
    let mut steps = Vec::with_capacity(req.items.len());
    let mut walk = Walk::plain();
    let mut kept = HashSet::new();
    let mut folders = Folders::new();
    let now = SystemTime::now();
    for item in &req.items {
        match item {
            UpdateItem::Keep { index, path } => {
                let e = by_index
                    .get(index)
                    .filter(|e| !e.hidden)
                    .ok_or_else(|| ArcError::Other(format!("update request keeps entry {index}, which is not shown")))?;
                if !kept.insert(*index) {
                    return Err(ArcError::Other(format!("update request keeps entry {index} twice")));
                }
                let path = checked(path)?;
                folders.kept(&e.path, &path);
                folders.holds(&path, e.is_dir);
                steps.push(Step::Keep { index: *index, renamed: path != e.path, path, is_dir: e.is_dir });
            }
            UpdateItem::Copy { index, path } => {
                by_index
                    .get(index)
                    .filter(|e| !e.hidden && !e.is_dir)
                    .ok_or_else(|| ArcError::Other(format!("update request copies entry {index}, which is not a shown file")))?;
                let path = checked(path)?;
                folders.holds(&path, false);
                steps.push(Step::Copy { index: *index, path });
            }
            UpdateItem::Add { source, path } => {
                let path = checked(path)?;
                let before = walk.items.len();
                walk.add_as(Path::new(source), parent(&path), base(&path))?;
                for i in &walk.items[before..] {
                    match i {
                        Item::Dir { name, .. } => folders.holds(name, true),
                        Item::File { name, .. } | Item::Symlink { name, .. } => folders.holds(name, false),
                    }
                }
                steps.extend(walk.items.drain(before..).map(Step::New));
            }
            UpdateItem::Folder { path } => {
                let name = checked(path)?;
                folders.holds(&name, true);
                steps.push(Step::New(Item::Dir { name, mode: 0o755, mtime: now }));
            }
        }
    }
    // Hidden entries that stay where they are come first: one moved in
    // from elsewhere does not displace a folder's own (two .DS_Store files
    // after a folder's contents moved into another), it is left out.
    let mut taken: HashSet<String> = steps.iter().map(|s| step_path(s).0.to_lowercase()).collect();
    let mut placed: Vec<(&Existing, String)> = existing
        .iter()
        .filter(|e| e.hidden)
        .filter_map(|e| hidden_destination(&e.path, &folders).map(|p| (e, p)))
        .collect();
    placed.sort_by_key(|(e, p)| *p != e.path);
    for (e, path) in placed {
        if taken.insert(path.to_lowercase()) {
            steps.push(Step::Keep { index: e.index, renamed: path != e.path, path, is_dir: e.is_dir });
        }
    }
    check_names(&steps)?;
    Ok(Plan { steps, renamed: walk.renamed })
}

fn step_path(s: &Step) -> (&str, bool) {
    match s {
        Step::Keep { path, is_dir, .. } => (path.as_str(), *is_dir),
        Step::Copy { path, .. } => (path.as_str(), false),
        Step::New(Item::Dir { name, .. }) => (name.as_str(), true),
        Step::New(Item::File { name, .. } | Item::Symlink { name, .. }) => (name.as_str(), false),
    }
}

/// No two items share a name, ignoring case as APFS and Windows do, and
/// nothing sits inside a file.
fn check_names(steps: &[Step]) -> Result<()> {
    let mut seen = HashSet::new();
    let mut files = HashSet::new();
    let mut all = Vec::with_capacity(steps.len());
    for s in steps {
        let (path, is_dir) = step_path(s);
        let key = path.to_lowercase();
        if !seen.insert(key.clone()) {
            return Err(ArcError::NameCollision(path.to_owned()));
        }
        if !is_dir {
            files.insert(key.clone());
        }
        all.push((key, path));
    }
    for (key, path) in &all {
        let mut p = parent(key);
        while !p.is_empty() {
            if files.contains(p) {
                return Err(ArcError::NameCollision(path.to_string()));
            }
            p = parent(p);
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn e(index: u32, path: &str, is_dir: bool) -> Existing {
        Existing { index, path: path.into(), is_dir, hidden: macmeta::is_junk(path) }
    }

    fn keep(index: u32, path: &str) -> UpdateItem {
        UpdateItem::Keep { index, path: path.into() }
    }

    fn paths(p: &Plan) -> Vec<(u32, String)> {
        p.steps
            .iter()
            .filter_map(|s| match s {
                Step::Keep { index, path, .. } => Some((*index, path.clone())),
                Step::Copy { .. } | Step::New(_) => None,
            })
            .collect()
    }

    #[test]
    fn hidden_entries_follow_what_they_describe() {
        let existing = [
            e(0, "a", true),
            e(1, "a/x.txt", false),
            e(2, "__MACOSX/a/._x.txt", false),
            e(3, "a/.DS_Store", false),
            e(4, ".DS_Store", false),
            e(5, "__MACOSX", true),
            e(6, "gone.txt", false),
            e(7, "__MACOSX/._gone.txt", false),
            e(8, "b/._y.txt", false),
            e(9, "b/y.txt", false),
        ];
        // Folder a renamed to c; gone.txt deleted; b/y.txt renamed.
        let req = UpdateRequest {
            items: vec![keep(0, "c"), keep(1, "c/x.txt"), keep(9, "b/z.txt")],
            password: None,
            protection: None,
        };
        let p = plan(&req, &existing).expect("plan");
        assert_eq!(
            paths(&p),
            vec![
                (0, "c".into()),
                (1, "c/x.txt".into()),
                (9, "b/z.txt".into()),
                // Hidden entries staying where they were come first.
                (4, ".DS_Store".into()),
                (2, "__MACOSX/c/._x.txt".into()),
                (3, "c/.DS_Store".into()),
                (8, "b/._z.txt".into()),
            ]
        );
    }

    #[test]
    fn implicit_folders_carry_their_hidden_entries() {
        // "a" has no entry of its own; renaming it renames its children.
        let existing = [e(0, "a/x.txt", false), e(1, "a/.DS_Store", false)];
        let req = UpdateRequest { items: vec![keep(0, "b/x.txt")], password: None, protection: None };
        let p = plan(&req, &existing).expect("plan");
        assert_eq!(paths(&p), vec![(0, "b/x.txt".into()), (1, "b/.DS_Store".into())]);
    }

    #[test]
    fn hidden_entries_follow_moves() {
        // a/x.txt moves into b; a keeps y.txt, so a and its .DS_Store stay.
        let existing = [
            e(0, "a/x.txt", false),
            e(1, "a/y.txt", false),
            e(2, "a/.DS_Store", false),
            e(3, "b/z.txt", false),
            e(4, "b/.DS_Store", false),
            e(5, "__MACOSX/a/._x.txt", false),
        ];
        let req = UpdateRequest { items: vec![keep(0, "b/x.txt"), keep(1, "a/y.txt"), keep(3, "b/z.txt")], password: None, protection: None };
        let p = plan(&req, &existing).expect("plan");
        assert_eq!(
            paths(&p),
            vec![
                (0, "b/x.txt".into()),
                (1, "a/y.txt".into()),
                (3, "b/z.txt".into()),
                (2, "a/.DS_Store".into()),
                (4, "b/.DS_Store".into()),
                (5, "__MACOSX/b/._x.txt".into()),
            ]
        );
        // Everything in a moves into b: a's .DS_Store would land on b's own.
        let all = UpdateRequest { items: vec![keep(0, "b/x.txt"), keep(1, "b/y.txt"), keep(3, "b/z.txt")], password: None, protection: None };
        let p = plan(&all, &existing).expect("plan");
        assert!(paths(&p).contains(&(4, "b/.DS_Store".into())));
        assert!(!paths(&p).iter().any(|(i, _)| *i == 2));
        // A folder moved whole into another, a level deeper.
        let deeper = UpdateRequest { items: vec![keep(0, "b/a/x.txt"), keep(1, "b/a/y.txt"), keep(3, "b/z.txt")], password: None, protection: None };
        let p = plan(&deeper, &existing).expect("plan");
        assert!(paths(&p).contains(&(2, "b/a/.DS_Store".into())));
    }

    #[test]
    fn copies_files_only() {
        let existing = [e(0, "a", true), e(1, "a/x.txt", false)];
        let ok = UpdateRequest {
            items: vec![keep(1, "a/x.txt"), UpdateItem::Copy { index: 1, path: "a/x 副本.txt".into() }],
            password: None,
            protection: None,
        };
        assert_eq!(plan(&ok, &existing).expect("plan").copies(), vec![1]);
        let dir = UpdateRequest { items: vec![UpdateItem::Copy { index: 0, path: "b".into() }], password: None, protection: None };
        assert!(plan(&dir, &existing).is_err());
    }

    #[test]
    fn refuses_clashes_and_bad_paths() {
        let existing = [e(0, "a.txt", false), e(1, "b.txt", false), e(2, "__MACOSX/._a.txt", false)];
        let clash = UpdateRequest { items: vec![keep(0, "A.TXT"), keep(1, "a.txt")], password: None, protection: None };
        assert!(matches!(plan(&clash, &existing), Err(ArcError::NameCollision(_))));
        let inside = UpdateRequest { items: vec![keep(0, "a.txt"), keep(1, "a.txt/b.txt")], password: None, protection: None };
        assert!(matches!(plan(&inside, &existing), Err(ArcError::NameCollision(_))));
        for bad in ["", "/a", "a/", "a/../b", "._a", ".DS_Store"] {
            let r = UpdateRequest { items: vec![keep(0, bad)], password: None, protection: None };
            assert!(matches!(plan(&r, &existing), Err(ArcError::Other(_))), "{bad:?} accepted");
        }
        let hidden = UpdateRequest { items: vec![keep(2, "x")], password: None, protection: None };
        assert!(plan(&hidden, &existing).is_err());
        let twice = UpdateRequest { items: vec![keep(0, "a.txt"), keep(0, "c.txt")], password: None, protection: None };
        assert!(plan(&twice, &existing).is_err());
    }
}
