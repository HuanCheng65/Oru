//! Resolving an extraction request into concrete entries and output paths.
use std::collections::HashSet;
use std::path::PathBuf;

use crate::error::{ArcError, Result};
use crate::model::{Entry, ExtractRequest};
use crate::sink::safe_relative;

pub struct Planned {
    /// (entry index, path relative to the destination)
    pub items: Vec<(u32, PathBuf)>,
    /// Bytes of file data to write, summed over entries that record their
    /// size. A backend whose entries can lack one (`Entry::size == None`)
    /// must bound those itself.
    pub total: u64,
}

pub fn plan(entries: &[Entry], req: &ExtractRequest) -> Result<Planned> {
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
    Ok(Planned { items, total })
}
