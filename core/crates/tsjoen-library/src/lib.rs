//! The music library: an SQLite database.
//!
//! Audio files are only ever read. The schema is in `schema.sql`.
mod heal;
mod history;
mod mixable;
mod query;
mod scan;

pub use history::SetRow;
pub use query::Sort;
use rusqlite::{Connection, OptionalExtension, Row, params, params_from_iter};
pub use scan::{Progress, artwork};
use std::{
    path::{Path, PathBuf},
    sync::{Mutex, MutexGuard, PoisonError},
    time::{SystemTime, UNIX_EPOCH},
};
use tsjoen_analysis::Section;
use tsjoen_core::{Beatgrid, HOT_CUES};

const SCHEMA_VERSION: i64 = 6;

#[derive(Debug, thiserror::Error)]
pub enum LibraryError {
    #[error("the library could not be read or saved: {0}")]
    Database(#[from] rusqlite::Error),
    #[error("this library was made by a newer version of Tsjoen DJ; update the app to open it")]
    TooNew,
    #[error("this library was made by a test version of Tsjoen DJ from before 1.0.1, which can't be opened any more")]
    TooOld,
    #[error("the file could not be read: {0}")]
    Io(#[from] std::io::Error),
    #[error("none of the files in this playlist could be found")]
    EmptyPlaylist,
    #[error("this file is already in the library as another track")]
    AlreadyInLibrary,
    #[error("this backup can't be used: {0}")]
    BadBackup(String),
}

type Result<T> = std::result::Result<T, LibraryError>;

/// A track as shown in the library.
#[derive(Debug, Clone, PartialEq)]
pub struct TrackRow {
    pub id: i64,
    pub path: String,
    pub title: String,
    pub artist: String,
    pub album: String,
    pub genre: String,
    /// Seconds.
    pub duration: f64,
    pub bpm: Option<f64>,
    pub key_code: Option<String>,
    pub energy: Option<u8>,
    pub analyzed: bool,
    pub failed: bool,
    pub missing: bool,
    pub plays: u32,
    /// Unix seconds.
    pub last_played: Option<i64>,
    /// 0 to 5 stars.
    pub rating: u8,
    /// 0 for none, 1 to 8 for the colours of the app.
    pub color: u8,
    pub comment: String,
    pub tags: Vec<String>,
    /// The file changed after cues or a grid were set on it; they may be off now.
    pub check_cues: bool,
}

/// The colours a track can have, by number from 1.
pub const COLORS: [&str; 8] = ["red", "orange", "yellow", "green", "teal", "blue", "purple", "pink"];

/// A crate that fills itself: every track that matches its search.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SmartCrateRow {
    pub id: i64,
    pub name: String,
    pub query: String,
    pub count: u32,
}

/// What playing a track needs beyond its row.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct TrackDetails {
    pub grid: Option<Beatgrid>,
    pub lufs: Option<f64>,
    pub sections: Vec<Section>,
    /// When there are vocals, in seconds.
    pub vocals: Vec<(f64, f64)>,
    /// Source samples.
    pub hot_cues: [Option<f64>; HOT_CUES],
    /// Beats of the loop a hot cue starts; `None` for a hot cue that only jumps.
    pub hot_loops: [Option<f64>; HOT_CUES],
}

#[derive(Debug, Clone, PartialEq)]
pub struct AnalysisResult {
    pub grid: Option<Beatgrid>,
    pub bpm: Option<f64>,
    pub key_code: Option<String>,
    pub energy: u8,
    pub lufs: Option<f64>,
    pub sections: Vec<Section>,
    pub vocals: Vec<(f64, f64)>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CrateRow {
    pub id: i64,
    pub name: String,
    pub count: u32,
}

pub struct Library {
    db: Mutex<Connection>,
    /// Analysed tracks for the assistant, filled on first use and kept up to date.
    mixables: Mutex<Option<Vec<tsjoen_assistant::Mixable>>>,
}

pub(crate) fn now() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs() as i64)
}

const COLUMNS: &str = "t.id, t.path, t.title, t.artist, t.album, t.genre, t.duration, t.bpm, t.key_code, \
     t.energy, t.analysis_version, t.missing, t.plays, t.last_played, t.rating, t.color, t.comment, t.tags, t.check_cues";

/// Columns in `COLUMNS`, for queries that add their own after them.
pub(crate) const COLUMN_COUNT: usize = 19;

fn row(r: &Row) -> rusqlite::Result<TrackRow> {
    let version: i64 = r.get(10)?;
    Ok(TrackRow {
        id: r.get(0)?,
        path: r.get(1)?,
        title: r.get(2)?,
        artist: r.get(3)?,
        album: r.get(4)?,
        genre: r.get(5)?,
        duration: r.get(6)?,
        bpm: r.get(7)?,
        key_code: r.get(8)?,
        energy: r.get(9)?,
        analyzed: version > 0,
        failed: version < 0,
        missing: r.get(11)?,
        plays: r.get(12)?,
        last_played: r.get(13)?,
        rating: r.get(14)?,
        color: r.get(15)?,
        comment: r.get(16)?,
        tags: r.get::<_, String>(17)?.split(',').filter(|t| !t.is_empty()).map(String::from).collect(),
        check_cues: r.get(18)?,
    })
}

/// A tag as it is stored: lower case, no commas, dashes for spaces.
fn tag(name: &str) -> String {
    name.trim().to_lowercase().replace(',', "").split_whitespace().collect::<Vec<_>>().join("-")
}

fn json<T: serde::de::DeserializeOwned + Default>(text: Option<String>) -> T {
    text.and_then(|t| serde_json::from_str(&t).ok()).unwrap_or_default()
}

fn to_json<T: serde::Serialize>(value: &T) -> Option<String> {
    serde_json::to_string(value).ok()
}

/// Loops that hot cues start, next to the `cues` table.
const CUE_LOOPS: &str = "CREATE TABLE IF NOT EXISTS cue_loops (
  track_id INTEGER NOT NULL REFERENCES tracks(id) ON DELETE CASCADE,
  slot INTEGER NOT NULL,
  beats REAL NOT NULL,
  PRIMARY KEY (track_id, slot)
);";

impl Library {
    pub fn open(path: &Path) -> Result<Self> {
        Self::setup(Connection::open(path)?)
    }

    pub fn in_memory() -> Result<Self> {
        Self::setup(Connection::open_in_memory()?)
    }

    fn setup(mut db: Connection) -> Result<Self> {
        db.execute_batch(
            "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON; PRAGMA cache_size=-65536;",
        )?;
        let version: i64 = db.query_row("PRAGMA user_version", [], |r| r.get(0))?;
        if version > SCHEMA_VERSION {
            return Err(LibraryError::TooNew);
        }
        if version > 0 && version < SCHEMA_VERSION {
            return Err(LibraryError::TooOld);
        }
        let tx = db.transaction()?;
        if version == 0 {
            tx.execute_batch(include_str!("schema.sql"))?;
        }
        // Added later without a new version, so that an older Tsjoen DJ still opens the library:
        // it does not know this table and leaves it alone.
        tx.execute_batch(CUE_LOOPS)?;
        tx.pragma_update(None, "user_version", SCHEMA_VERSION)?;
        tx.commit()?;
        Ok(Self { db: Mutex::new(db), mixables: Mutex::new(None) })
    }

    pub(crate) fn db(&self) -> MutexGuard<'_, Connection> {
        self.db.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Writes everything into the main file and removes the `-wal` and `-shm` files next to it,
    /// so the library is one file that can be copied safely. Call it when the app quits. The
    /// library stays usable; later changes are written straight into the main file.
    pub fn close(&self) -> Result<()> {
        let db = self.db();
        db.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |_| Ok(()))?;
        let _: String = db.query_row("PRAGMA journal_mode=DELETE", [], |r| r.get(0))?;
        Ok(())
    }

    /// Makes every change fail, as on a full or read-only disk, while reading goes on. The app's
    /// self-tests use it to check that a change that did not go through is told.
    pub fn refuse_writes(&self, refuse: bool) -> Result<()> {
        self.db().pragma_update(None, "query_only", refuse)?;
        Ok(())
    }

    /// Tracks matching a search, see `query`. `crate_id` limits it to one crate.
    pub fn search(
        &self,
        text: &str,
        sort: Sort,
        descending: bool,
        crate_id: Option<i64>,
        limit: u32,
    ) -> Result<Vec<TrackRow>> {
        let q = query::build(text, sort, descending, crate_id, limit);
        let db = self.db();
        let mut stmt = db.prepare_cached(&q.sql)?;
        let rows = stmt.query_map(params_from_iter(q.params.iter()), row)?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub fn track(&self, id: i64) -> Result<Option<TrackRow>> {
        let sql = format!("SELECT {COLUMNS} FROM tracks t WHERE t.id = ?1");
        Ok(self.db().query_row(&sql, [id], row).optional()?)
    }

    pub fn count(&self) -> Result<u32> {
        Ok(self.db().query_row("SELECT count(*) FROM tracks", [], |r| r.get(0))?)
    }

    pub fn details(&self, id: i64) -> Result<TrackDetails> {
        let db = self.db();
        let found = db
            .query_row("SELECT grid, lufs, sections, vocals FROM tracks WHERE id = ?1", [id], |r| {
                Ok(TrackDetails {
                    grid: json(r.get(0)?),
                    lufs: r.get(1)?,
                    sections: json(r.get(2)?),
                    vocals: json(r.get(3)?),
                    ..TrackDetails::default()
                })
            })
            .optional()?;
        let mut d = found.unwrap_or_default();
        let mut stmt = db.prepare_cached(
            "SELECT c.slot, c.sample, l.beats FROM cues c
               LEFT JOIN cue_loops l ON l.track_id = c.track_id AND l.slot = c.slot WHERE c.track_id = ?1",
        )?;
        let rows = stmt.query_map([id], |r| {
            Ok((r.get::<_, u32>(0)? as usize, r.get::<_, f64>(1)?, r.get::<_, Option<f64>>(2)?))
        })?;
        for cue in rows {
            let (slot, sample, beats) = cue?;
            if let (Some(s), Some(l)) = (d.hot_cues.get_mut(slot), d.hot_loops.get_mut(slot)) {
                (*s, *l) = (Some(sample), beats.filter(|b| b.is_finite() && *b > 0.0));
            }
        }
        Ok(d)
    }

    /// Stores an analysis. A grid the user edited stays as it is.
    pub fn save_analysis(&self, id: i64, a: &AnalysisResult) -> Result<()> {
        self.db().execute(
            "UPDATE tracks SET analysis_version = ?2, key_code = ?3, energy = ?4, lufs = ?5, sections = ?6, vocals = ?7,
               grid = CASE grid_locked WHEN 1 THEN grid ELSE ?8 END,
               bpm = CASE grid_locked WHEN 1 THEN bpm ELSE ?9 END
             WHERE id = ?1",
            params![
                id,
                tsjoen_analysis::VERSION,
                a.key_code,
                a.energy,
                a.lufs,
                to_json(&a.sections),
                to_json(&a.vocals),
                to_json(&a.grid),
                a.bpm
            ],
        )?;
        self.refresh_mixable(id)
    }

    /// Remembers that a track could not be analysed. A newer version of the analysis tries again.
    pub fn mark_failed(&self, id: i64) -> Result<()> {
        self.db().execute(
            "UPDATE tracks SET analysis_version = ?2 WHERE id = ?1 AND analysis_version <= 0",
            params![id, -i64::from(tsjoen_analysis::VERSION)],
        )?;
        Ok(())
    }

    /// Takes away a grid the user made where there was none, for undo. The analysis may give the
    /// track one later, as it would have.
    pub fn clear_grid(&self, id: i64) -> Result<()> {
        self.db().execute(
            "UPDATE tracks SET grid = NULL, bpm = NULL, grid_locked = 0, analysis_version = 0 WHERE id = ?1",
            [id],
        )?;
        Ok(())
    }

    /// Hands tracks back to the analysis, first in line, also those whose grid the user edited.
    /// The old grid stays until the new one is there.
    pub fn analyze_again(&self, tracks: &[i64]) -> Result<()> {
        self.each(tracks, "UPDATE tracks SET analysis_version = ?2, grid_locked = 0 WHERE id = ?1", &0)
    }

    /// Stores a grid the user edited and protects it from re-analysis.
    pub fn set_grid(&self, id: i64, grid: &Beatgrid, bpm: f64) -> Result<()> {
        self.db().execute(
            "UPDATE tracks SET grid = ?2, bpm = ?3, grid_locked = 1, check_cues = 0 WHERE id = ?1",
            params![id, to_json(grid), bpm],
        )?;
        self.refresh_mixable(id)
    }

    /// Sets or clears a hot cue; `sample` is in source samples. Touching a cue counts as having
    /// checked the cues of a changed file.
    pub fn set_cue(&self, id: i64, slot: u8, sample: Option<f64>) -> Result<()> {
        self.set_cue_loop(id, slot, sample, None)
    }

    /// Sets a hot cue that starts a loop of `beats` beats (`None` for one that only jumps), or
    /// clears it with `sample` `None`.
    pub fn set_cue_loop(&self, id: i64, slot: u8, sample: Option<f64>, beats: Option<f64>) -> Result<()> {
        let mut db = self.db();
        let tx = db.transaction()?;
        match sample {
            Some(s) => tx.execute("INSERT OR REPLACE INTO cues VALUES (?1, ?2, ?3)", params![id, slot, s])?,
            None => tx.execute("DELETE FROM cues WHERE track_id = ?1 AND slot = ?2", params![id, slot])?,
        };
        match beats.filter(|b| sample.is_some() && b.is_finite() && *b > 0.0) {
            Some(b) => tx.execute("INSERT OR REPLACE INTO cue_loops VALUES (?1, ?2, ?3)", params![id, slot, b])?,
            None => tx.execute("DELETE FROM cue_loops WHERE track_id = ?1 AND slot = ?2", params![id, slot])?,
        };
        tx.commit()?;
        db.execute("UPDATE tracks SET check_cues = 0 WHERE id = ?1 AND check_cues = 1", [id])?;
        Ok(())
    }

    /// The DJ checked the cues of tracks whose file changed.
    pub fn cues_checked(&self, tracks: &[i64]) -> Result<()> {
        self.each(tracks, "UPDATE tracks SET check_cues = ?2 WHERE id = ?1", &false)
    }

    /// Tracks whose file changed: their waveform and decoded copy are out of date. Call
    /// `clear_stale` once they are gone.
    pub fn stale(&self) -> Result<Vec<i64>> {
        let db = self.db();
        let mut stmt = db.prepare_cached("SELECT id FROM tracks WHERE stale = 1")?;
        Ok(stmt.query_map([], |r| r.get(0))?.collect::<rusqlite::Result<_>>()?)
    }

    pub fn clear_stale(&self, tracks: &[i64]) -> Result<()> {
        self.each(tracks, "UPDATE tracks SET stale = ?2 WHERE id = ?1", &false)
    }

    /// Tracks to analyse: new ones first, then those done by an older version. `skip` are tracks in
    /// use, whose grid must not change under the DJ. A track whose file changed waits for
    /// `clear_stale`, or the analysis would go by what is kept of the old file.
    pub fn unanalyzed(&self, skip: &[i64], limit: u32) -> Result<Vec<TrackRow>> {
        let sql = format!(
            "SELECT {COLUMNS} FROM tracks t WHERE abs(t.analysis_version) < {} AND t.missing = 0
               AND t.stale = 0 AND t.id NOT IN ({}) ORDER BY abs(t.analysis_version), t.added DESC, t.id LIMIT ?1",
            tsjoen_analysis::VERSION,
            skip.iter().map(i64::to_string).collect::<Vec<_>>().join(",")
        );
        let db = self.db();
        let mut stmt = db.prepare(&sql)?;
        Ok(stmt.query_map([limit], row)?.collect::<rusqlite::Result<_>>()?)
    }

    /// How many tracks wait for the analysis, with those that wait for `clear_stale`.
    pub fn waiting(&self) -> Result<u32> {
        let sql = "SELECT count(*) FROM tracks WHERE abs(analysis_version) < ?1 AND missing = 0";
        Ok(self.db().query_row(sql, [tsjoen_analysis::VERSION], |r| r.get(0))?)
    }

    /// A file that turned out not to be there. A scan that finds it takes this back.
    pub fn mark_missing(&self, id: i64) -> Result<()> {
        self.db().execute("UPDATE tracks SET missing = 1 WHERE id = ?1", [id])?;
        Ok(())
    }

    /// Tracks whose file is not there.
    pub fn missing(&self) -> Result<std::collections::HashSet<i64>> {
        let db = self.db();
        let mut stmt = db.prepare_cached("SELECT id FROM tracks WHERE missing = 1")?;
        Ok(stmt.query_map([], |r| r.get(0))?.collect::<rusqlite::Result<_>>()?)
    }

    pub fn folders(&self) -> Result<Vec<PathBuf>> {
        let db = self.db();
        let mut stmt = db.prepare("SELECT path FROM folders ORDER BY path")?;
        let rows = stmt.query_map([], |r| Ok(PathBuf::from(r.get::<_, String>(0)?)))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    // ---- what the DJ knows about tracks ----------------------------------------------------

    pub fn set_rating(&self, tracks: &[i64], rating: u8) -> Result<()> {
        self.each(tracks, "UPDATE tracks SET rating = ?2 WHERE id = ?1", &(rating.min(5)))
    }

    /// 0 removes the colour.
    pub fn set_color(&self, tracks: &[i64], color: u8) -> Result<()> {
        self.each(
            tracks,
            "UPDATE tracks SET color = ?2 WHERE id = ?1",
            &(if color as usize > COLORS.len() { 0 } else { color }),
        )
    }

    pub fn set_comment(&self, track: i64, comment: &str) -> Result<()> {
        self.db().execute("UPDATE tracks SET comment = ?2 WHERE id = ?1", params![track, comment.trim()])?;
        Ok(())
    }

    /// Replaces the tags of a track. Tags are lower case; spaces become dashes.
    pub fn set_tags(&self, track: i64, tags: &[String]) -> Result<()> {
        let mut clean: Vec<String> = vec![];
        for t in tags.iter().map(|t| tag(t)) {
            // Tags are lower case already, so this is without regard to case.
            if !t.is_empty() && !clean.contains(&t) {
                clean.push(t);
            }
        }
        let stored = if clean.is_empty() { String::new() } else { format!(",{},", clean.join(",")) };
        self.db().execute("UPDATE tracks SET tags = ?2 WHERE id = ?1", params![track, stored])?;
        Ok(())
    }

    /// Adds a tag to tracks that do not have it yet.
    pub fn add_tag(&self, tracks: &[i64], name: &str) -> Result<()> {
        let t = tag(name);
        if t.is_empty() {
            return Ok(());
        }
        self.each(
            tracks,
            "UPDATE tracks SET tags = CASE WHEN tags = '' THEN ',' || ?2 || ',' ELSE tags || ?2 || ',' END
             WHERE id = ?1 AND instr(tags, ',' || ?2 || ',') = 0",
            &t,
        )
    }

    pub fn remove_tag(&self, tracks: &[i64], name: &str) -> Result<()> {
        self.each(
            tracks,
            "UPDATE tracks SET tags = CASE WHEN replace(tags, ',' || ?2 || ',', ',') = ',' THEN ''
             ELSE replace(tags, ',' || ?2 || ',', ',') END WHERE id = ?1",
            &tag(name),
        )
    }

    /// Every tag in the library with the number of tracks that have it, most used first.
    pub fn tags(&self) -> Result<Vec<(String, u32)>> {
        let db = self.db();
        let mut stmt = db.prepare("SELECT tags FROM tracks WHERE tags != ''")?;
        let mut counts: std::collections::HashMap<String, u32> = std::collections::HashMap::new();
        for tags in stmt.query_map([], |r| r.get::<_, String>(0))? {
            for t in tags?.split(',').filter(|t| !t.is_empty()) {
                *counts.entry(t.to_string()).or_default() += 1;
            }
        }
        let mut out: Vec<_> = counts.into_iter().collect();
        out.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
        Ok(out)
    }

    fn each(&self, tracks: &[i64], sql: &str, value: &dyn rusqlite::ToSql) -> Result<()> {
        let mut db = self.db();
        let tx = db.transaction()?;
        for t in tracks {
            tx.execute(sql, params![t, value])?;
        }
        tx.commit()?;
        Ok(())
    }

    // ---- smart crates ----------------------------------------------------------------------

    pub fn smart_crates(&self) -> Result<Vec<SmartCrateRow>> {
        let list: Vec<(i64, String, String)> = {
            let db = self.db();
            let mut stmt = db.prepare_cached("SELECT id, name, query FROM smart_crates ORDER BY position, id")?;
            stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?.collect::<rusqlite::Result<_>>()?
        };
        list.into_iter()
            .map(|(id, name, query)| Ok(SmartCrateRow { id, count: self.count_matching(&query)?, name, query }))
            .collect()
    }

    /// How many tracks a search finds.
    pub fn count_matching(&self, text: &str) -> Result<u32> {
        let q = query::count(text);
        Ok(self.db().prepare_cached(&q.sql)?.query_row(params_from_iter(q.params.iter()), |r| r.get(0))?)
    }

    pub fn create_smart_crate(&self, name: &str, query: &str) -> Result<i64> {
        let db = self.db();
        db.execute(
            "INSERT INTO smart_crates (name, query, position) VALUES (?1, ?2, (SELECT count(*) FROM smart_crates))",
            [name.trim(), query.trim()],
        )?;
        Ok(db.last_insert_rowid())
    }

    pub fn update_smart_crate(&self, id: i64, name: &str, query: &str) -> Result<()> {
        self.db().execute(
            "UPDATE smart_crates SET name = ?2, query = ?3 WHERE id = ?1",
            params![id, name.trim(), query.trim()],
        )?;
        Ok(())
    }

    pub fn delete_smart_crate(&self, id: i64) -> Result<()> {
        self.db().execute("DELETE FROM smart_crates WHERE id = ?1", [id])?;
        Ok(())
    }

    pub fn crates(&self) -> Result<Vec<CrateRow>> {
        let db = self.db();
        let mut stmt = db.prepare_cached(
            "SELECT c.id, c.name, (SELECT count(*) FROM crate_tracks WHERE crate_id = c.id) FROM crates c
             ORDER BY c.position, c.id",
        )?;
        let rows = stmt.query_map([], |r| Ok(CrateRow { id: r.get(0)?, name: r.get(1)?, count: r.get(2)? }))?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub fn create_crate(&self, name: &str) -> Result<i64> {
        let db = self.db();
        db.execute("INSERT INTO crates (name, position) VALUES (?1, (SELECT count(*) FROM crates))", [name.trim()])?;
        Ok(db.last_insert_rowid())
    }

    pub fn rename_crate(&self, id: i64, name: &str) -> Result<()> {
        self.db().execute("UPDATE crates SET name = ?2 WHERE id = ?1", params![id, name.trim()])?;
        Ok(())
    }

    /// Deletes a crate. The tracks stay in the library.
    pub fn delete_crate(&self, id: i64) -> Result<()> {
        self.db().execute("DELETE FROM crates WHERE id = ?1", [id])?;
        Ok(())
    }

    pub fn add_to_crate(&self, crate_id: i64, tracks: &[i64]) -> Result<()> {
        let mut db = self.db();
        let tx = db.transaction()?;
        for t in tracks {
            tx.execute(
                "INSERT OR IGNORE INTO crate_tracks VALUES (?1, ?2,
                   (SELECT coalesce(max(position), 0) + 1 FROM crate_tracks WHERE crate_id = ?1))",
                params![crate_id, t],
            )?;
        }
        tx.commit()?;
        Ok(())
    }

    /// Puts the tracks of a crate in the order of `order`; tracks in `order` that were not in the
    /// crate join it there. Tracks of the crate that `order` leaves out follow, as they were.
    pub fn set_crate_order(&self, crate_id: i64, order: &[i64]) -> Result<()> {
        let mut db = self.db();
        let tx = db.transaction()?;
        let before: Vec<i64> = {
            let mut stmt = tx.prepare("SELECT track_id FROM crate_tracks WHERE crate_id = ?1 ORDER BY position")?;
            stmt.query_map([crate_id], |r| r.get(0))?.collect::<rusqlite::Result<_>>()?
        };
        let mut seen = std::collections::HashSet::new();
        let all: Vec<i64> = order.iter().chain(&before).copied().filter(|t| seen.insert(*t)).collect();
        tx.execute("DELETE FROM crate_tracks WHERE crate_id = ?1", [crate_id])?;
        for (i, t) in all.iter().enumerate() {
            tx.execute("INSERT INTO crate_tracks VALUES (?1, ?2, ?3)", params![crate_id, t, i as i64 + 1])?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn remove_from_crate(&self, crate_id: i64, track: i64) -> Result<()> {
        self.db()
            .execute("DELETE FROM crate_tracks WHERE crate_id = ?1 AND track_id = ?2", params![crate_id, track])?;
        Ok(())
    }
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("tests.rs");
}
