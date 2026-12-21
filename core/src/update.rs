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

/// Records that `old` is now at `new`, and so is each folder above it, as
/// far up as both paths go: a renamed folder may have no entry of its own,
/// and its hidden entries (a .DS_Store, an AppleDouble file) follow it too.
fn moved(map: &mut HashMap<String, String>, old: &str, new: &str) {
    let (mut o, mut n) = (old, new);
    loop {
        map.entry(o.to_owned()).or_insert_with(|| n.to_owned());
        if o.is_empty() || n.is_empty() {
            break;
        }
        (o, n) = (parent(o), parent(n));
    }
}

/// Where a hidden entry goes: with the entry it describes, or the folder
/// it belongs to. None when that is gone; the hidden folders of
/// `__MACOSX` themselves are not kept (no reader needs them).
fn hidden_destination(path: &str, map: &HashMap<String, String>) -> Option<String> {
    if let Some(d) = macmeta::described(path) {
        let nd = map.get(&d)?;
        return Some(if path.starts_with("__MACOSX/") {
            macmeta::companion_path(nd)
        } else {
            let dir = parent(nd);
            if dir.is_empty() { format!("._{}", base(nd)) } else { format!("{dir}/._{}", base(nd)) }
        });
    }
    if path == ".DS_Store" {
        return Some(path.to_owned());
    }
    let dir = path.strip_suffix("/.DS_Store").filter(|d| !d.starts_with("__MACOSX"))?;
    map.get(dir).map(|nd| format!("{nd}/.DS_Store"))
}

pub(crate) fn plan(req: &UpdateRequest, existing: &[Existing]) -> Result<Plan> {
    let by_index: HashMap<u32, &Existing> = existing.iter().map(|e| (e.index, e)).collect();
    let mut steps = Vec::with_capacity(req.items.len());
    let mut walk = Walk::plain();
    let mut kept = HashSet::new();
    let mut map: HashMap<String, String> = HashMap::new();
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
                moved(&mut map, &e.path, &path);
                steps.push(Step::Keep { index: *index, renamed: path != e.path, path, is_dir: e.is_dir });
            }
            UpdateItem::Add { source, path } => {
                let path = checked(path)?;
                let before = walk.items.len();
                walk.add_as(Path::new(source), parent(&path), base(&path))?;
                steps.extend(walk.items.drain(before..).map(Step::New));
            }
            UpdateItem::Folder { path } => {
                let name = checked(path)?;
                steps.push(Step::New(Item::Dir { name, mode: 0o755, mtime: now }));
            }
        }
    }
    for e in existing.iter().filter(|e| e.hidden) {
        if let Some(path) = hidden_destination(&e.path, &map) {
            steps.push(Step::Keep { index: e.index, renamed: path != e.path, path, is_dir: e.is_dir });
        }
    }
    check_names(&steps)?;
    Ok(Plan { steps, renamed: walk.renamed })
}

/// No two items share a name, ignoring case as APFS and Windows do, and
/// nothing sits inside a file.
fn check_names(steps: &[Step]) -> Result<()> {
    let mut seen = HashSet::new();
    let mut files = HashSet::new();
    let mut all = Vec::with_capacity(steps.len());
    for s in steps {
        let (path, is_dir) = match s {
            Step::Keep { path, is_dir, .. } => (path.as_str(), *is_dir),
            Step::New(Item::Dir { name, .. }) => (name.as_str(), true),
            Step::New(Item::File { name, .. } | Item::Symlink { name, .. }) => (name.as_str(), false),
        };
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
                Step::New(_) => None,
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
        };
        let p = plan(&req, &existing).expect("plan");
        assert_eq!(
            paths(&p),
            vec![
                (0, "c".into()),
                (1, "c/x.txt".into()),
                (9, "b/z.txt".into()),
                (2, "__MACOSX/c/._x.txt".into()),
                (3, "c/.DS_Store".into()),
                (4, ".DS_Store".into()),
                (8, "b/._z.txt".into()),
            ]
        );
    }

    #[test]
    fn implicit_folders_carry_their_hidden_entries() {
        // "a" has no entry of its own; renaming it renames its children.
        let existing = [e(0, "a/x.txt", false), e(1, "a/.DS_Store", false)];
        let req = UpdateRequest { items: vec![keep(0, "b/x.txt")], password: None };
        let p = plan(&req, &existing).expect("plan");
        assert_eq!(paths(&p), vec![(0, "b/x.txt".into()), (1, "b/.DS_Store".into())]);
    }

    #[test]
    fn refuses_clashes_and_bad_paths() {
        let existing = [e(0, "a.txt", false), e(1, "b.txt", false), e(2, "__MACOSX/._a.txt", false)];
        let clash = UpdateRequest { items: vec![keep(0, "A.TXT"), keep(1, "a.txt")], password: None };
        assert!(matches!(plan(&clash, &existing), Err(ArcError::NameCollision(_))));
        let inside = UpdateRequest { items: vec![keep(0, "a.txt"), keep(1, "a.txt/b.txt")], password: None };
        assert!(matches!(plan(&inside, &existing), Err(ArcError::NameCollision(_))));
        for bad in ["", "/a", "a/", "a/../b", "._a", ".DS_Store"] {
            let r = UpdateRequest { items: vec![keep(0, bad)], password: None };
            assert!(matches!(plan(&r, &existing), Err(ArcError::Other(_))), "{bad:?} accepted");
        }
        let hidden = UpdateRequest { items: vec![keep(2, "x")], password: None };
        assert!(plan(&hidden, &existing).is_err());
        let twice = UpdateRequest { items: vec![keep(0, "a.txt"), keep(0, "c.txt")], password: None };
        assert!(plan(&twice, &existing).is_err());
    }
}
