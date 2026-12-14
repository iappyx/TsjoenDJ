//! Finds audio files and reads their tags.
use crate::{Library, LibraryError, Result, heal, now};
use lofty::{
    file::{AudioFile, TaggedFileExt},
    picture::PictureType,
    tag::Accessor,
};
use rusqlite::{OptionalExtension, params};
use std::{
    collections::{HashMap, HashSet},
    path::{Path, PathBuf},
    time::UNIX_EPOCH,
};

const EXTENSIONS: [&str; 12] =
    ["mp3", "m4a", "aac", "mp4", "flac", "wav", "wave", "aif", "aiff", "aifc", "ogg", "opus"];
/// Tracks written per transaction, so the list fills while scanning.
const BATCH: usize = 200;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Progress {
    pub done: u32,
    pub total: u32,
}

struct Tags {
    title: String,
    artist: String,
    album: String,
    genre: String,
    duration: f64,
}

/// Tags of a file. Missing tags fall back to the file name, read as `Artist - Title`.
fn read_tags(path: &Path) -> Tags {
    let stem = path.file_stem().unwrap_or_default().to_string_lossy().into_owned();
    let file = lofty::read_from_path(path).ok();
    let duration = file.as_ref().map_or(0.0, |f| f.properties().duration().as_secs_f64());
    let tag = file.as_ref().and_then(|f| f.primary_tag().or_else(|| f.first_tag()));
    let text = |v: Option<std::borrow::Cow<str>>| v.map(|s| s.trim().to_string()).filter(|s| !s.is_empty());
    let title = tag.and_then(|t| text(t.title()));
    let artist = tag.and_then(|t| text(t.artist()));
    let (title, artist) = match (title, artist) {
        (Some(t), a) => (t, a.unwrap_or_default()),
        (None, Some(a)) => (stem, a),
        (None, None) => match stem.split_once(" - ") {
            Some((a, t)) => (t.trim().into(), a.trim().into()),
            None => (stem, String::new()),
        },
    };
    Tags {
        title,
        artist,
        album: tag.and_then(|t| text(t.album())).unwrap_or_default(),
        genre: tag.and_then(|t| text(t.genre())).unwrap_or_default(),
        duration,
    }
}

/// Embedded cover image, as stored in the file.
pub fn artwork(path: &Path) -> Option<Vec<u8>> {
    let file = lofty::read_from_path(path).ok()?;
    let pictures = || file.tags().iter().flat_map(lofty::tag::Tag::pictures);
    pictures()
        .find(|p| p.pic_type() == PictureType::CoverFront)
        .or_else(|| pictures().next())
        .map(|p| p.data().to_vec())
}

fn collect(dir: &Path, out: &mut Vec<PathBuf>, depth: u32) {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for e in entries.flatten() {
        let path = e.path();
        if e.file_name().as_encoded_bytes().starts_with(b".") {
            continue;
        }
        let Ok(kind) = e.file_type() else { continue };
        if kind.is_dir() && depth < 32 {
            collect(&path, out, depth + 1);
        } else if kind.is_file() && is_audio(&path) {
            out.push(path);
        }
    }
}

/// Once each, also when one folder is inside another.
fn once(files: Vec<PathBuf>) -> Vec<PathBuf> {
    let mut seen = HashSet::new();
    files.into_iter().filter(|f| seen.insert(f.clone())).collect()
}

fn is_audio(path: &Path) -> bool {
    path.extension().is_some_and(|x| EXTENSIONS.iter().any(|e| x.eq_ignore_ascii_case(e)))
}

fn stat(path: &Path) -> Option<(i64, i64)> {
    let m = path.metadata().ok()?;
    let modified = m.modified().ok()?.duration_since(UNIX_EPOCH).ok()?.as_secs() as i64;
    Some((m.len() as i64, modified))
}

impl Library {
    /// Remembers a folder for rescans. Files are added by `scan`.
    pub fn add_folder(&self, folder: &Path) -> Result<()> {
        self.db().execute("INSERT OR IGNORE INTO folders VALUES (?1)", [folder.to_string_lossy()])?;
        Ok(())
    }

    /// Adds files and folders. Returns the ids of the files, also of those in the folders.
    pub fn import(&self, paths: &[PathBuf], progress: &dyn Fn(Progress)) -> Result<Vec<i64>> {
        let mut files = vec![];
        for p in paths {
            if p.is_dir() {
                self.add_folder(p)?;
                let first = files.len();
                collect(p, &mut files, 0);
                files[first..].sort();
            } else if is_audio(p) {
                files.push(p.clone());
            }
        }
        let files = once(files);
        self.add_files(&files, progress)?;
        self.join_duplicates(&files)?;
        let db = self.db();
        let mut find = db.prepare("SELECT id FROM tracks WHERE path = ?1")?;
        Ok(files.iter().filter_map(|p| find.query_row([p.to_string_lossy()], |r| r.get(0)).ok()).collect())
    }

    /// Looks for new, changed and missing files in all folders.
    pub fn rescan(&self, progress: &dyn Fn(Progress)) -> Result<()> {
        let mut files = vec![];
        for f in self.folders()? {
            collect(&f, &mut files, 0);
        }
        let files = once(files);
        self.add_files(&files, progress)?;
        let known: Vec<(i64, String)> = {
            let db = self.db();
            let mut stmt = db.prepare("SELECT id, path FROM tracks")?;
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?.collect::<rusqlite::Result<_>>()?
        };
        for (id, path) in known {
            let missing = !Path::new(&path).exists();
            self.db()
                .execute("UPDATE tracks SET missing = ?2 WHERE id = ?1 AND missing != ?2", params![id, missing])?;
        }
        self.join_duplicates(&files)
    }

    /// Looks again at the missing tracks under `folder`, such as a drive that was connected: those
    /// whose file is there now are no longer missing. Returns how many came back.
    pub fn found_under(&self, folder: &Path) -> Result<usize> {
        let back: Vec<i64> = self
            .under(folder, "missing = 1")?
            .into_iter()
            .filter(|(_, path)| Path::new(path).exists())
            .map(|(id, _)| id)
            .collect();
        self.each(&back, "UPDATE tracks SET missing = ?2 WHERE id = ?1", &false)?;
        Ok(back.len())
    }

    /// Marks the tracks under `folder` missing, for a drive that went away. Returns how many.
    pub fn lost_under(&self, folder: &Path) -> Result<usize> {
        let gone: Vec<i64> = self.under(folder, "missing = 0")?.into_iter().map(|(id, _)| id).collect();
        self.each(&gone, "UPDATE tracks SET missing = ?2 WHERE id = ?1", &true)?;
        Ok(gone.len())
    }

    /// Tracks whose file is inside `folder` and that match `filter`, with their paths.
    fn under(&self, folder: &Path, filter: &str) -> Result<Vec<(i64, String)>> {
        let prefix = format!("{}/", folder.to_string_lossy().trim_end_matches('/'));
        let db = self.db();
        let mut stmt =
            db.prepare(&format!("SELECT id, path FROM tracks WHERE {filter} AND substr(path, 1, length(?1)) = ?1"))?;
        Ok(stmt.query_map([prefix], |r| Ok((r.get(0)?, r.get(1)?)))?.collect::<rusqlite::Result<_>>()?)
    }

    /// Points a track at another file, for a file that was moved or renamed. Everything the DJ
    /// knows about the track stays. A file with other contents is treated as changed. When the
    /// file is in the library as a track the DJ never used, that one goes.
    pub fn relocate(&self, id: i64, to: &Path) -> Result<()> {
        let (size, modified) = stat(to).ok_or_else(|| std::io::Error::from(std::io::ErrorKind::NotFound))?;
        let path = to.to_string_lossy();
        let mut db = self.db();
        let tx = db.transaction()?;
        let other = {
            let mut stmt = tx.prepare("SELECT id, path FROM tracks WHERE id != ?1 AND (path = ?2 OR size = ?3)")?;
            let rows =
                stmt.query_map(params![id, path, size], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?)))?;
            let rows = rows.collect::<rusqlite::Result<Vec<_>>>()?;
            let me = heal::identity(to);
            // By its name, or the same file under another spelling of it.
            rows.iter()
                .find(|(_, p)| *p == path)
                .or_else(|| rows.iter().find(|(_, p)| me.is_some() && heal::identity(Path::new(p)) == me))
                .map(|(id, _)| *id)
        };
        if let Some(other) = other {
            if !heal::is_untouched(&tx, other)? {
                return Err(LibraryError::AlreadyInLibrary);
            }
            heal::take_over(&tx, id, other)?;
            tx.commit()?;
            drop(db);
            self.forget_mixables();
            return Ok(());
        }
        let same: Option<bool> = tx
            .query_row(
                "SELECT size = ?2 AND modified = ?3 FROM tracks WHERE id = ?1",
                params![id, size, modified],
                |r| r.get(0),
            )
            .optional()?;
        tx.execute(
            "UPDATE tracks SET path = ?2, size = ?3, modified = ?4, missing = 0 WHERE id = ?1",
            params![id, path, size, modified],
        )?;
        if same == Some(false) {
            tx.execute(&format!("UPDATE tracks SET {CHANGED} WHERE id = ?1"), [id])?;
        }
        tx.commit()?;
        Ok(())
    }

    fn add_files(&self, files: &[PathBuf], progress: &dyn Fn(Progress)) -> Result<()> {
        let known: HashMap<String, Known> = {
            let db = self.db();
            let mut stmt =
                db.prepare("SELECT path, id, size, modified, missing, duration, title, artist FROM tracks")?;
            stmt.query_map([], |r| {
                Ok((
                    r.get(0)?,
                    Known {
                        id: r.get(1)?,
                        stat: (r.get(2)?, r.get(3)?),
                        missing: r.get(4)?,
                        duration: r.get(5)?,
                        title: r.get(6)?,
                        artist: r.get(7)?,
                    },
                ))
            })?
            .collect::<rusqlite::Result<_>>()?
        };
        let mut found_again = vec![];
        let mut new = vec![];
        for p in files {
            let Some(s) = stat(p) else { continue };
            match known.get(&*p.to_string_lossy()) {
                Some(k) if k.stat == s => {
                    if k.missing {
                        found_again.push(k.id);
                    }
                }
                _ => new.push((p, s)),
            }
        }
        // Files that were gone and are back, such as on a drive that is connected again.
        self.each(&found_again, "UPDATE tracks SET missing = ?2 WHERE id = ?1", &false)?;
        // Tracks whose file is gone, by size, for files that were moved or renamed.
        let mut gone: HashMap<i64, Vec<(&str, &Known)>> = HashMap::new();
        if new.iter().any(|(p, _)| !known.contains_key(&*p.to_string_lossy())) {
            for (path, k) in &known {
                gone.entry(k.stat.0).or_default().push((path.as_str(), k));
            }
        }
        let total = new.len() as u32;
        let threads = std::thread::available_parallelism().map_or(4, usize::from);
        for (i, batch) in new.chunks(BATCH).enumerate() {
            // Reading tags is mostly waiting for the disk, so it runs in parallel.
            let tags: Vec<Tags> = std::thread::scope(|s| {
                let parts: Vec<_> = batch
                    .chunks(batch.len().div_ceil(threads))
                    .map(|c| s.spawn(move || c.iter().map(|(p, _)| read_tags(p)).collect::<Vec<_>>()))
                    .collect();
                parts.into_iter().flat_map(|h| h.join().unwrap_or_default()).collect()
            });
            if tags.len() == batch.len() {
                let moved: Vec<Option<i64>> = batch
                    .iter()
                    .zip(&tags)
                    .map(|((p, (size, _)), t)| {
                        if known.contains_key(&*p.to_string_lossy()) {
                            return None;
                        }
                        let candidates = gone.get_mut(size)?;
                        let i = moved_from(p, t, candidates)?;
                        Some(candidates.swap_remove(i).1.id)
                    })
                    .collect();
                // A file of the same length (within 50 ms) only had its tags edited, for example
                // in another app: its analysis, waveform and cues still fit. When a length is
                // unknown, the audio counts as changed.
                let tags_only: Vec<bool> = batch
                    .iter()
                    .zip(&tags)
                    .map(|((p, _), t)| {
                        known.get(&*p.to_string_lossy()).is_some_and(|k| {
                            k.duration > 0.0 && t.duration > 0.0 && (k.duration - t.duration).abs() <= 0.05
                        })
                    })
                    .collect();
                self.store(batch, &tags, &moved, &tags_only)?;
            }
            progress(Progress { done: ((i + 1) * BATCH).min(new.len()) as u32, total });
        }
        Ok(())
    }

    fn store(
        &self,
        batch: &[(&PathBuf, (i64, i64))],
        tags: &[Tags],
        moved: &[Option<i64>],
        tags_only: &[bool],
    ) -> Result<()> {
        let mut db = self.db();
        let tx = db.transaction()?;
        {
            // A file that changed is analysed again; cues and a grid the DJ made stay, flagged.
            let mut upsert = tx.prepare_cached(&format!(
                "INSERT INTO tracks (id, path, size, modified, title, artist, album, genre, duration, added)
                 VALUES (1 + max((SELECT coalesce(max(id), 0) FROM tracks), (SELECT max(floor) FROM track_ids)),
                   ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
                 ON CONFLICT(path) DO UPDATE SET size = ?2, modified = ?3, title = ?4, artist = ?5, album = ?6,
                   genre = ?7, duration = ?8, missing = 0, {CHANGED}"
            ))?;
            // Takes the same parameters as `upsert`; the date added (?9) stays as it was.
            let mut retag = tx.prepare_cached(
                "UPDATE tracks SET size = ?2, modified = ?3, title = ?4, artist = ?5, album = ?6, genre = ?7,
                   duration = ?8, missing = 0 WHERE path = ?1 AND ?9 = ?9",
            )?;
            let mut relocate = tx.prepare_cached(
                "UPDATE tracks SET path = ?1, size = ?2, modified = ?3, title = ?4, artist = ?5, album = ?6,
                   genre = ?7, duration = ?8, missing = 0 WHERE id = ?9",
            )?;
            for ((((path, (size, modified)), t), moved), only) in batch.iter().zip(tags).zip(moved).zip(tags_only) {
                let path = path.to_string_lossy();
                let (stmt, last) = match moved {
                    Some(id) => (&mut relocate, *id),
                    None if *only => (&mut retag, 0),
                    None => (&mut upsert, now()),
                };
                stmt.execute(params![path, size, modified, t.title, t.artist, t.album, t.genre, t.duration, last])?;
            }
        }
        tx.commit()?;
        Ok(())
    }
}

/// What `UPDATE tracks SET …` does to a track whose file changed.
pub(crate) const CHANGED: &str = "analysis_version = 0, stale = 1,
    check_cues = (check_cues OR grid_locked = 1 OR EXISTS (SELECT 1 FROM cues WHERE track_id = tracks.id))";

/// A track as the scan sees it.
struct Known {
    id: i64,
    /// Size in bytes and Unix seconds.
    stat: (i64, i64),
    missing: bool,
    /// Seconds.
    duration: f64,
    title: String,
    artist: String,
}

/// Which of the tracks with the same size as `path` is this file, moved or renamed: one whose
/// file is gone, as long (within 50 ms), with the same file name or the same title and artist.
/// `None` when there is none or no clear best.
fn moved_from(path: &Path, tags: &Tags, candidates: &[(&str, &Known)]) -> Option<usize> {
    let name = path.file_name();
    let score = |(old, k): &(&str, &Known)| -> u8 {
        if (k.duration - tags.duration).abs() > 0.05 || Path::new(old).exists() {
            return 0;
        }
        let same_name = Path::new(old).file_name() == name;
        let same_tags = !tags.title.is_empty() && k.title == tags.title && k.artist == tags.artist;
        u8::from(same_name) * 2 + u8::from(same_tags)
    };
    let scores: Vec<u8> = candidates.iter().map(score).collect();
    let best = *scores.iter().max()?;
    let first = scores.iter().position(|s| *s == best)?;
    let only = scores.iter().rposition(|s| *s == best) == Some(first);
    (best > 0 && only).then_some(first)
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("scan/tests.rs");
}
