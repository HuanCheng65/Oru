//! Resolving an extraction request into concrete entries and output paths.
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

use crate::error::{ArcError, Result};
use crate::model::{Entry, ExtractRequest};
use crate::sink::safe_relative;

pub struct Planned {
    /// (entry index, path relative to the destination)
    pub items: Vec<(u32, PathBuf)>,
    /// Mac metadata to apply afterwards: (where an AppleDouble entry was
    /// written, the planned path it describes). Those entries are among
    /// `items`, written under `macmeta::STAGING`.
    pub meta: Vec<(PathBuf, PathBuf)>,
    /// Bytes of file data to write, summed over entries that record their
    /// size. A backend whose entries can lack one (`Entry::size == None`)
    /// must bound those itself.
    pub total: u64,
}

/// `hidden`: entries not listed that go with listed ones. A planned entry
/// with an AppleDouble entry brings it along, so its extended attributes
/// can be applied after extraction; a planned folder brings its .DS_Store.
pub fn plan(entries: &[Entry], hidden: &crate::macmeta::Hidden, req: &ExtractRequest) -> Result<Planned> {
    let wanted: Option<HashSet<u32>> = req.indices.as_ref().map(|v| v.iter().copied().collect());
    let prefix = req.strip_prefix.trim_matches('/');
    let mut items = Vec::new();
    let mut total = 0;
    for e in entries {
        if wanted.as_ref().is_some_and(|w| !w.contains(&e.index)) {
            continue;
        }
        let rel = if prefix.is_empty() {
            e.path.as_str()
        } else {
            e.path
                .strip_prefix(prefix)
                .and_then(|r| r.strip_prefix('/'))
                .ok_or_else(|| ArcError::Other(format!("{} is not inside {prefix}", e.path)))?
        };
        items.push((e.index, safe_relative(rel)?));
        if let (false, Some(size)) = (e.is_dir, e.size) {
            total += size;
        }
    }
    if let Some(w) = &wanted {
        if items.len() != w.len() {
            return Err(ArcError::Other("requested entries not found in archive".into()));
        }
    }
    let is_dir: HashSet<u32> = entries.iter().filter(|e| e.is_dir).map(|e| e.index).collect();
    resolve_case_collisions(&mut items, &is_dir, req.rename_case_collisions)?;
    // After renaming: the metadata goes to the path the entry is written at.
    let path_of: HashMap<u32, &str> = entries.iter().map(|e| (e.index, e.path.as_str())).collect();
    let mut meta = Vec::new();
    let mut extra = Vec::new();
    for (index, rel) in &items {
        let path = path_of[index];
        if let Some(&companion) = hidden.appledouble.get(path) {
            let at = Path::new(crate::macmeta::STAGING).join(meta.len().to_string());
            extra.push((companion, at.clone()));
            meta.push((at, rel.clone()));
        }
        if is_dir.contains(index) {
            if let Some(&store) = hidden.ds_store.get(path) {
                extra.push((store, rel.join(".DS_Store")));
            }
        }
    }
    items.extend(extra);
    Ok(Planned { items, total, meta })
}

/// The key two names share on a case-insensitive volume. It matches the
/// one `Sink` checks, so a plan that passes here never collides there.
fn fold(p: &Path) -> String {
    p.to_string_lossy().to_lowercase()
}

/// Finds files whose paths differ from another item's only in case, before
/// anything is written. Folders that differ only in case merge, as they do
/// on disk; a file meeting a file or a folder is refused, or with `rename`
/// gets the first free " N" suffix. Archive order decides which is renamed,
/// so the result never depends on extraction order.
fn resolve_case_collisions(items: &mut [(u32, PathBuf)], is_dir: &HashSet<u32>, rename: bool) -> Result<()> {
    // Every folder, explicit or implied by a deeper path, claims its name.
    let mut taken: HashMap<String, PathBuf> = HashMap::new();
    for (i, rel) in items.iter() {
        let mut dirs: Vec<&Path> = rel.ancestors().skip(1).filter(|a| !a.as_os_str().is_empty()).collect();
        if is_dir.contains(i) {
            dirs.push(rel);
        }
        for d in dirs {
            taken.entry(fold(d)).or_insert_with(|| d.to_owned());
        }
    }
    for (i, rel) in items.iter_mut() {
        if is_dir.contains(i) {
            continue;
        }
        if let Some(other) = taken.get(&fold(rel)) {
            if !rename {
                return Err(ArcError::NameCollision(format!("{} / {}", other.display(), rel.display())));
            }
            *rel = free_name(rel, &taken);
        }
        taken.insert(fold(rel), rel.clone());
    }
    Ok(())
}

/// Gives each file whose path an earlier one already has, exactly, the
/// first free " N" suffix, so that both can be seen and chosen.
pub fn number_repeats(entries: &mut [Entry]) {
    let mut taken: HashMap<String, PathBuf> =
        entries.iter().map(|e| (fold(Path::new(&e.path)), PathBuf::from(&e.path))).collect();
    let mut seen = HashSet::new();
    for e in entries.iter_mut().filter(|e| !e.is_dir) {
        if !seen.insert(e.path.clone()) {
            let free = free_name(Path::new(&e.path), &taken);
            e.path = free.to_string_lossy().into_owned();
            taken.insert(fold(&free), free);
        }
    }
}

/// "README.txt" → "README 2.txt" (then 3, …): the first one not taken.
fn free_name(rel: &Path, taken: &HashMap<String, PathBuf>) -> PathBuf {
    let name = rel.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    // A leading dot is part of the name (".env"), not an extension.
    let (stem, ext) = match name.rfind('.') {
        Some(dot) if dot > 0 => (&name[..dot], &name[dot..]),
        _ => (name.as_str(), ""),
    };
    (2..)
        .map(|n| rel.with_file_name(format!("{stem} {n}{ext}")))
        .find(|candidate| !taken.contains_key(&fold(candidate)))
        .expect("an unbounded counter finds a free name")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(index: u32, path: &str, is_dir: bool) -> Entry {
        Entry { index, path: path.into(), is_dir, size: Some(1), packed_size: 1, mtime: None, encrypted: false, link: false }
    }

    fn request(rename: bool) -> ExtractRequest {
        ExtractRequest {
            indices: None,
            dest: String::new(),
            strip_prefix: String::new(),
            password: None,
            quarantine_from: None,
            rename_case_collisions: rename,
            space_floor: None,
            ask_low_space: false,
            skip_damaged: false,
        }
    }

    fn paths(p: &Planned) -> Vec<String> {
        p.items.iter().map(|(_, r)| r.to_string_lossy().into_owned()).collect()
    }

    #[test]
    fn refuses_files_differing_only_in_case() {
        let e = [entry(0, "Readme.txt", false), entry(1, "README.txt", false)];
        assert!(matches!(plan(&e, &crate::macmeta::Hidden::default(), &request(false)), Err(ArcError::NameCollision(_))));
    }

    #[test]
    fn renames_the_later_file() {
        let e = [entry(0, "Readme.txt", false), entry(1, "README.txt", false), entry(2, "readme.TXT", false)];
        assert_eq!(paths(&plan(&e, &crate::macmeta::Hidden::default(), &request(true)).expect("plan")), ["Readme.txt", "README 2.txt", "readme 3.TXT"]);
    }

    #[test]
    fn a_rename_skips_names_already_in_the_archive() {
        let e = [entry(0, "a.txt", false), entry(1, "a 2.txt", false), entry(2, "A.txt", false)];
        assert_eq!(paths(&plan(&e, &crate::macmeta::Hidden::default(), &request(true)).expect("plan")), ["a.txt", "a 2.txt", "A 3.txt"]);
    }

    #[test]
    fn folders_differing_in_case_merge() {
        let e = [entry(0, "Docs", true), entry(1, "docs", true), entry(2, "Docs/a.txt", false), entry(3, "docs/b.txt", false)];
        assert_eq!(paths(&plan(&e, &crate::macmeta::Hidden::default(), &request(false)).expect("plan")), ["Docs", "docs", "Docs/a.txt", "docs/b.txt"]);
    }

    #[test]
    fn a_file_named_like_an_implied_folder_is_renamed() {
        let e = [entry(0, "notes/a.txt", false), entry(1, "NOTES", false)];
        assert!(matches!(plan(&e, &crate::macmeta::Hidden::default(), &request(false)), Err(ArcError::NameCollision(_))));
        assert_eq!(paths(&plan(&e, &crate::macmeta::Hidden::default(), &request(true)).expect("plan")), ["notes/a.txt", "NOTES 2"]);
    }

    #[test]
    fn dotfiles_keep_their_name_whole() {
        let e = [entry(0, ".env", false), entry(1, ".ENV", false)];
        assert_eq!(paths(&plan(&e, &crate::macmeta::Hidden::default(), &request(true)).expect("plan")), [".env", ".ENV 2"]);
    }
}
