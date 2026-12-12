//! Joins two tracks that are the same file, so that what the DJ knows about it stays together:
//! a file that got other capitals, another Unicode spelling or a new name. Only when one of the
//! two was never used; when in doubt both stay. Files are only looked at.
use crate::{Library, Result, scan::CHANGED};
use rusqlite::{Connection, params};
use std::{
    collections::{HashMap, HashSet},
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
};

#[cfg(all(test, tsjoen_tests))]
thread_local! {
    /// Files that `identity` looked at.
    pub(crate) static LOOKED_AT: std::cell::Cell<u32> = const { std::cell::Cell::new(0) };
}

/// Device, number on it, size and change time of a file. `None` for a file with several hard
/// links: those are files of their own that share these.
pub(crate) fn identity(path: &Path) -> Option<(u64, u64, u64, i64)> {
    #[cfg(all(test, tsjoen_tests))]
    LOOKED_AT.with(|n| n.set(n.get() + 1));
    let m = path.metadata().ok().filter(|m| m.nlink() == 1)?;
    Some((m.dev(), m.ino(), m.len(), m.mtime()))
}

/// Whether the DJ never did anything with a track. An error when there is no such track.
pub(crate) fn is_untouched(db: &Connection, id: i64) -> rusqlite::Result<bool> {
    db.query_row(
        "SELECT rating = 0 AND color = 0 AND comment = '' AND tags = '' AND grid_locked = 0 AND plays = 0
           AND last_played IS NULL
           AND NOT EXISTS (SELECT 1 FROM cues WHERE track_id = t.id)
           AND NOT EXISTS (SELECT 1 FROM crate_tracks WHERE track_id = t.id)
           AND NOT EXISTS (SELECT 1 FROM set_tracks WHERE track_id = t.id)
         FROM tracks t WHERE id = ?1",
        [id],
        |r| r.get(0),
    )
}

/// Removes the track `other` and points `keep` at its file.
pub(crate) fn take_over(db: &Connection, keep: i64, other: i64) -> rusqlite::Result<()> {
    type File = (String, i64, i64, String, String, String, String, f64);
    let (path, size, modified, title, artist, album, genre, duration): File = db.query_row(
        "SELECT path, size, modified, title, artist, album, genre, duration FROM tracks WHERE id = ?1",
        [other],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?, r.get(6)?, r.get(7)?)),
    )?;
    let same_audio: bool = db.query_row(
        "SELECT (size = ?2 AND modified = ?3) OR (duration > 0 AND ?4 > 0 AND abs(duration - ?4) <= 0.05)
         FROM tracks WHERE id = ?1",
        params![keep, size, modified, duration],
        |r| r.get(0),
    )?;
    db.execute("DELETE FROM tracks WHERE id = ?1", [other])?;
    db.execute(
        "UPDATE tracks SET path = ?2, size = ?3, modified = ?4, title = ?5, artist = ?6, album = ?7, genre = ?8,
           duration = ?9, missing = 0 WHERE id = ?1",
        params![keep, path, size, modified, title, artist, album, genre, duration],
    )?;
    if !same_audio {
        db.execute(&format!("UPDATE tracks SET {CHANGED} WHERE id = ?1"), [keep])?;
    }
    Ok(())
}

struct File {
    id: i64,
    path: String,
    size: i64,
    modified: i64,
    /// Seconds.
    duration: f64,
}

impl Library {
    /// Joins tracks that are the same file. `listed` are files as a folder lists them, all of
    /// them in the library by now.
    pub(crate) fn join_duplicates(&self, listed: &[PathBuf]) -> Result<()> {
        let files: Vec<File> = {
            let db = self.db();
            let mut stmt = db.prepare("SELECT id, path, size, modified, duration FROM tracks")?;
            stmt.query_map([], |r| {
                Ok(File { id: r.get(0)?, path: r.get(1)?, size: r.get(2)?, modified: r.get(3)?, duration: r.get(4)? })
            })?
            .collect::<rusqlite::Result<_>>()?
        };
        let names: HashSet<String> = listed.iter().map(|p| p.to_string_lossy().into_owned()).collect();
        let is_listed = |f: &File| names.contains(&f.path);
        let mut by_size: HashMap<i64, Vec<&File>> = HashMap::new();
        let mut by_name: HashMap<String, Vec<&File>> = HashMap::new();
        for f in files.iter().filter(|f| is_listed(f)) {
            by_size.entry(f.size).or_default().push(f);
            by_name.entry(f.path.to_lowercase()).or_default().push(f);
        }
        let mut twins: HashMap<(i64, i64), Vec<&File>> = HashMap::new();
        for f in &files {
            twins.entry((f.size, f.modified)).or_default().push(f);
        }
        let folders = self.folders()?;
        let live: Vec<_> = folders.iter().filter(|d| listed.iter().any(|p| p.starts_with(d))).collect();
        // Whether a file can be missed: its folder is there. On a drive that is not connected it
        // is not.
        let can_be_missed = |p: &Path| {
            live.iter().any(|d| p.starts_with(d))
                || p.parent().and_then(|d| d.read_dir().ok()).is_some_and(|mut d| d.next().is_some())
        };
        let mut same: HashMap<i64, Vec<i64>> = HashMap::new();
        for f in files.iter().filter(|f| !is_listed(f)) {
            let path = Path::new(&f.path);
            let mut candidates =
                by_size.get(&f.size).into_iter().chain(by_name.get(&f.path.to_lowercase())).flatten().peekable();
            // Most files are like no other. Looking at each on a network drive takes minutes.
            if candidates.peek().is_none() {
                continue;
            }
            let twin = match twins.get(&(f.size, f.modified)).map(Vec::as_slice) {
                // As long and from the same second, and no third file like them.
                Some([a, b]) => {
                    let other = if a.id == f.id { b } else { a };
                    (is_listed(other) && f.duration > 0.0 && (f.duration - other.duration).abs() <= 0.05)
                        .then_some(other.id)
                }
                _ => None,
            };
            let found = if let Some(me) = identity(path) {
                // The same file under another spelling: the disk finds it, no folder lists it.
                candidates.find(|o| identity(Path::new(&o.path)) == Some(me)).map(|o| o.id)
            } else if twin.is_some() && !path.exists() && can_be_missed(path) {
                twin
            } else {
                None
            };
            if let Some(id) = found {
                same.entry(id).or_default().push(f.id);
            }
        }
        if same.is_empty() {
            return Ok(());
        }
        {
            let mut db = self.db();
            let tx = db.transaction()?;
            for (real, others) in same {
                let ids: Vec<i64> = others.iter().copied().chain([real]).collect();
                let untouched = ids.iter().map(|id| is_untouched(&tx, *id)).collect::<rusqlite::Result<Vec<_>>>();
                // Gone since: another scan was first.
                let Ok(untouched) = untouched else { continue };
                let used: Vec<i64> = ids.iter().zip(untouched).filter(|(_, u)| !u).map(|(id, _)| *id).collect();
                let keep = match used[..] {
                    [] => others.iter().copied().fold(real, i64::min),
                    [one] => one,
                    _ => continue,
                };
                for id in others.into_iter().filter(|id| *id != keep) {
                    tx.execute("DELETE FROM tracks WHERE id = ?1", [id])?;
                }
                if keep != real {
                    take_over(&tx, keep, real)?;
                }
            }
            tx.commit()?;
        }
        self.forget_mixables();
        Ok(())
    }
}
