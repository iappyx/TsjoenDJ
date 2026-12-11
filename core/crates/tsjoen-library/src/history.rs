//! Sets that were played, playlists in and out, and backups.
use crate::{COLUMNS, CrateRow, Library, LibraryError, Progress, Result, TrackRow, now, row};
use rusqlite::{Connection, OptionalExtension, params};
use std::{
    fmt::Write,
    path::{Path, PathBuf},
};

/// A break of this many seconds starts a new set.
const PAUSE: i64 = 3 * 3600;
/// Daily backups kept.
const BACKUPS: usize = 14;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SetRow {
    pub id: i64,
    /// Unix seconds.
    pub started: i64,
    pub count: u32,
}

impl Library {
    /// Counts a play and adds it to the current set. `at` is in Unix seconds.
    pub fn mark_played_at(&self, id: i64, at: i64) -> Result<()> {
        let mut db = self.db();
        let tx = db.transaction()?;
        tx.execute("UPDATE tracks SET plays = plays + 1, last_played = ?2 WHERE id = ?1", params![id, at])?;
        let last: Option<(i64, i64, i64)> = tx
            .query_row(
                "SELECT set_id, started, position FROM set_tracks ORDER BY started DESC, position DESC LIMIT 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()?;
        let (set, position) = match last {
            Some((set, time, position)) if at - time < PAUSE => (set, position + 1),
            _ => {
                tx.execute("INSERT INTO sets (started) VALUES (?1)", [at])?;
                (tx.last_insert_rowid(), 0)
            }
        };
        tx.execute("INSERT INTO set_tracks VALUES (?1, ?2, ?3, ?4)", params![set, position, id, at])?;
        tx.commit()?;
        Ok(())
    }

    pub fn mark_played(&self, id: i64) -> Result<()> {
        self.mark_played_at(id, now())
    }

    /// Sets that were played, latest first.
    pub fn sets(&self) -> Result<Vec<SetRow>> {
        let db = self.db();
        let mut stmt = db.prepare_cached(
            "SELECT s.id, s.started, (SELECT count(*) FROM set_tracks WHERE set_id = s.id) FROM sets s ORDER BY s.started DESC",
        )?;
        let rows = stmt.query_map([], |r| Ok(SetRow { id: r.get(0)?, started: r.get(1)?, count: r.get(2)? }))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// Tracks of a set in the order they were played, with the time each one started.
    pub fn set_tracks(&self, set: i64) -> Result<Vec<(TrackRow, i64)>> {
        let sql = format!(
            "SELECT {COLUMNS}, s.started FROM set_tracks s JOIN tracks t ON t.id = s.track_id WHERE s.set_id = ?1 ORDER BY s.position"
        );
        let db = self.db();
        let mut stmt = db.prepare(&sql)?;
        Ok(stmt.query_map([set], |r| Ok((row(r)?, r.get(crate::COLUMN_COUNT)?)))?.collect::<rusqlite::Result<_>>()?)
    }

    pub fn delete_set(&self, set: i64) -> Result<()> {
        self.db().execute("DELETE FROM sets WHERE id = ?1", [set])?;
        Ok(())
    }

    /// The set as text to share: time since the start, artist and title.
    pub fn tracklist(&self, set: i64) -> Result<String> {
        let tracks = self.set_tracks(set)?;
        let start = tracks.first().map_or(0, |t| t.1);
        let mut out = String::new();
        for (t, at) in &tracks {
            let s = (at - start).max(0);
            let time = if s >= 3600 {
                format!("{}:{:02}:{:02}", s / 3600, s / 60 % 60, s % 60)
            } else {
                format!("{:02}:{:02}", s / 60, s % 60)
            };
            let name = if t.artist.is_empty() { t.title.clone() } else { format!("{} - {}", t.artist, t.title) };
            let _ = writeln!(out, "{time}  {name}");
        }
        Ok(out)
    }

    /// Writes tracks as an M3U8 playlist.
    pub fn export_playlist(&self, tracks: &[i64], to: &Path) -> Result<()> {
        let mut out = String::from("#EXTM3U\n");
        for id in tracks {
            if let Some(t) = self.track(*id)? {
                // A line break in a tag would end the line and turn the rest into a file name.
                let clean = |s: &str| s.chars().filter(|c| !c.is_control()).collect::<String>();
                let _ = writeln!(
                    out,
                    "#EXTINF:{},{} - {}\n{}",
                    t.duration.round(),
                    clean(&t.artist),
                    clean(&t.title),
                    t.path
                );
            }
        }
        std::fs::write(to, out)?;
        Ok(())
    }

    /// Reads an M3U or M3U8 playlist into a new crate. Files that do not exist are left out.
    pub fn import_playlist(&self, from: &Path, progress: &dyn Fn(Progress)) -> Result<CrateRow> {
        let bytes = std::fs::read(from)?;
        // Old M3U files are Latin-1; every byte of that is the character with the same number.
        let text = String::from_utf8(bytes).unwrap_or_else(|e| e.into_bytes().iter().map(|b| *b as char).collect());
        let folder = from.parent().unwrap_or(Path::new("/"));
        let files: Vec<PathBuf> = text
            .trim_start_matches('\u{feff}')
            .lines()
            .map(str::trim)
            .filter(|l| !l.is_empty() && !l.starts_with('#'))
            .map(|l| folder.join(l.strip_prefix("file://").map_or_else(|| l.to_string(), percent_decode)))
            .filter(|p| p.is_file())
            .map(|p| self.known_path(&p))
            .collect::<Result<_>>()?;
        if files.is_empty() {
            return Err(LibraryError::EmptyPlaylist);
        }
        // A crate holds a track once.
        let mut seen = std::collections::HashSet::new();
        let ids: Vec<i64> = self.import(&files, progress)?.into_iter().filter(|id| seen.insert(*id)).collect();
        let name = from.file_stem().unwrap_or_default().to_string_lossy().into_owned();
        let id = self.create_crate(&name)?;
        self.add_to_crate(id, &ids)?;
        Ok(CrateRow { id, name, count: ids.len() as u32 })
    }

    /// The path under which the library knows a file from a playlist: without `.`, `..` and
    /// double slashes, and with links resolved if only that form is in the library.
    fn known_path(&self, path: &Path) -> Result<PathBuf> {
        let plain = normalize(path);
        let db = self.db();
        let mut known = db.prepare_cached("SELECT 1 FROM tracks WHERE path = ?1")?;
        if known.exists([plain.to_string_lossy()])? {
            return Ok(plain);
        }
        match std::fs::canonicalize(&plain) {
            Ok(real) if known.exists([real.to_string_lossy()])? => Ok(real),
            _ => Ok(plain),
        }
    }

    /// Copies the library into `folder` once a day and removes old daily copies. Only files
    /// named exactly `library YYYY-MM-DD.db` are ever removed; other files there are the
    /// DJ's own. Returns the new file.
    pub fn back_up(&self, folder: &Path) -> Result<Option<PathBuf>> {
        std::fs::create_dir_all(folder)?;
        let mut old: Vec<PathBuf> = std::fs::read_dir(folder)?
            .filter_map(|e| Some(e.ok()?.path()))
            .filter(|p| p.file_name().and_then(|n| n.to_str()).is_some_and(is_daily_backup))
            .collect();
        old.sort();
        let day: String = self.db().query_row("SELECT date('now', 'localtime')", [], |r| r.get(0))?;
        let to = folder.join(format!("library {day}.db"));
        if to.exists() {
            return Ok(None);
        }
        // Written under another name first, so a half-finished copy never counts as a backup.
        let part = folder.join("backup.part");
        let _ = std::fs::remove_file(&part);
        self.db().execute("VACUUM INTO ?1", [part.to_string_lossy()])?;
        // On disk before it gets its name, so a crash never leaves a backup that is half empty.
        std::fs::File::open(&part)?.sync_all()?;
        std::fs::rename(&part, &to)?;
        if let Ok(dir) = std::fs::File::open(folder) {
            let _ = dir.sync_all();
        }
        for p in old.iter().rev().skip(BACKUPS - 1) {
            let _ = std::fs::remove_file(p);
        }
        Ok(Some(to))
    }
}

/// `library.db` becomes `library.db<suffix>`.
fn beside(library: &Path, suffix: &str) -> PathBuf {
    let mut name = library.as_os_str().to_owned();
    name.push(suffix);
    PathBuf::from(name)
}

/// Restoring a backup. The library cannot be replaced while it is open, so a backup is first
/// checked and copied next to it (`stage_restore`), and swapped in at the next start, before the
/// library is opened (`finish_restore`).
impl Library {
    /// Checks a backup and puts a copy of it next to `library`, to be used at the next start.
    /// The backup itself is not changed.
    pub fn stage_restore(backup: &Path, library: &Path) -> Result<()> {
        let part = beside(library, ".restore.part");
        let result = (|| {
            std::fs::copy(backup, &part)?;
            {
                let db = Connection::open(&part)?;
                let check = |e: rusqlite::Error| LibraryError::BadBackup(e.to_string());
                // One file, without a journal next to it.
                let _: String = db.query_row("PRAGMA journal_mode=DELETE", [], |r| r.get(0)).map_err(check)?;
                let ok: String = db.query_row("PRAGMA integrity_check(1)", [], |r| r.get(0)).map_err(check)?;
                let version: i64 = db.query_row("PRAGMA user_version", [], |r| r.get(0)).map_err(check)?;
                let tracks: i64 = db
                    .query_row("SELECT count(*) FROM sqlite_master WHERE name = 'tracks'", [], |r| r.get(0))
                    .map_err(check)?;
                if ok != "ok" {
                    return Err(LibraryError::BadBackup("it is damaged".into()));
                }
                if version > crate::SCHEMA_VERSION {
                    return Err(LibraryError::TooNew);
                }
                if tracks == 0 {
                    return Err(LibraryError::BadBackup("it is not a Tsjoen DJ library".into()));
                }
            }
            std::fs::File::open(&part)?.sync_all()?;
            std::fs::rename(&part, beside(library, ".restore"))?;
            Ok(())
        })();
        if result.is_err() {
            for x in ["", "-journal", "-wal", "-shm"] {
                let _ = std::fs::remove_file(beside(&part, x));
            }
        }
        result
    }

    /// Whether a backup waits to be restored at the next start.
    pub fn restore_pending(library: &Path) -> bool {
        beside(library, ".restore").exists()
    }

    /// Forgets a backup that was going to be restored.
    pub fn cancel_restore(library: &Path) -> Result<()> {
        match std::fs::remove_file(beside(library, ".restore")) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(e.into()),
            _ => Ok(()),
        }
    }

    /// Swaps in a backup from `stage_restore`; call it before the library is opened. The current
    /// library is kept in `backups` as `library <date> before restore.db`, a name that is never
    /// removed. Returns that file, or `None` when nothing was waiting.
    ///
    /// Safe to interrupt at any point: until the last step the current library is untouched and
    /// the next start tries again.
    pub fn finish_restore(library: &Path, backups: &Path) -> Result<Option<PathBuf>> {
        let staged = beside(library, ".restore");
        if !staged.exists() {
            return Ok(None);
        }
        std::fs::create_dir_all(backups)?;
        let day: String =
            Connection::open_in_memory()?.query_row("SELECT date('now', 'localtime')", [], |r| r.get(0))?;
        let kept = (1..)
            .map(|n| {
                let more = if n == 1 { String::new() } else { format!(" {n}") };
                backups.join(format!("library {day} before restore{more}.db"))
            })
            .find(|p| !p.exists())
            .unwrap_or_else(|| backups.join("library before restore.db"));
        let had = library.exists();
        if had {
            // Opening the library brings in what its own `-wal` file holds; the copy has it all.
            let copied = Connection::open(library).and_then(|db| {
                let part = beside(&kept, ".part");
                let _ = std::fs::remove_file(&part);
                db.execute("VACUUM INTO ?1", [part.to_string_lossy()])?;
                db.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |_| Ok(()))?;
                Ok(part)
            });
            match copied {
                Ok(part) => {
                    std::fs::File::open(&part)?.sync_all()?;
                    std::fs::rename(&part, &kept)?;
                }
                // A library SQLite can't read is kept as it is, with its journal.
                Err(_) => {
                    for x in ["", "-wal"] {
                        if beside(library, x).exists() {
                            std::fs::copy(beside(library, x), beside(&kept, x))?;
                        }
                    }
                }
            }
        }
        for x in ["-wal", "-shm", "-journal"] {
            match std::fs::remove_file(beside(library, x)) {
                Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e.into()),
                _ => {}
            }
        }
        std::fs::rename(&staged, library)?;
        if let Some(dir) = library.parent().and_then(|d| std::fs::File::open(d).ok()) {
            let _ = dir.sync_all();
        }
        Ok(had.then_some(kept))
    }
}

/// `library YYYY-MM-DD.db`, the name of a daily backup.
fn is_daily_backup(name: &str) -> bool {
    let Some(day) = name.strip_prefix("library ").and_then(|n| n.strip_suffix(".db")) else {
        return false;
    };
    day.len() == 10 && day.char_indices().all(|(i, c)| if i == 4 || i == 7 { c == '-' } else { c.is_ascii_digit() })
}

/// A path without `.`, `..` and empty parts, without looking at the disk.
fn normalize(path: &Path) -> PathBuf {
    use std::path::Component;
    let mut out = PathBuf::new();
    for part in path.components() {
        match part {
            Component::CurDir => {}
            Component::ParentDir => {
                if out.parent().is_some() {
                    out.pop();
                } else if !out.has_root() {
                    out.push("..");
                }
            }
            other => out.push(other),
        }
    }
    out
}

fn percent_decode(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = vec![];
    let mut i = 0;
    while i < b.len() {
        let hex = (b[i] == b'%').then(|| b.get(i + 1..i + 3)).flatten().and_then(|h| std::str::from_utf8(h).ok());
        if let Some(v) = hex.and_then(|h| u8::from_str_radix(h, 16).ok()) {
            out.push(v);
            i += 3;
        } else {
            out.push(b[i]);
            i += 1;
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("history/tests.rs");
}
