//! The music library for Swift.
use crate::{Analysis, CoreError, Grid, TimeRange, TrackSection};
use std::{
    path::{Path, PathBuf},
    sync::Arc,
};
use tsjoen_assistant as assistant;
use tsjoen_library::{self as lib, Library as Store};

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct Track {
    pub id: i64,
    pub path: String,
    pub title: String,
    pub artist: String,
    pub album: String,
    pub genre: String,
    pub duration: f64,
    pub bpm: Option<f64>,
    pub key_code: Option<String>,
    pub energy: Option<u8>,
    pub analyzed: bool,
    pub failed: bool,
    pub missing: bool,
    pub plays: u32,
    pub last_played: Option<i64>,
    /// 0 to 5 stars.
    pub rating: u8,
    /// 0 for none, 1 to 8.
    pub color: u8,
    pub comment: String,
    pub tags: Vec<String>,
    /// The file changed after cues or a grid were set on it; they may be off now.
    pub check_cues: bool,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct SmartCrate {
    pub id: i64,
    pub name: String,
    /// A search, as typed in the library.
    pub query: String,
    pub count: u32,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct TagCount {
    pub tag: String,
    pub count: u32,
}

impl From<lib::TrackRow> for Track {
    fn from(t: lib::TrackRow) -> Self {
        Self {
            id: t.id,
            path: t.path,
            title: t.title,
            artist: t.artist,
            album: t.album,
            genre: t.genre,
            duration: t.duration,
            bpm: t.bpm,
            key_code: t.key_code,
            energy: t.energy,
            analyzed: t.analyzed,
            failed: t.failed,
            missing: t.missing,
            plays: t.plays,
            last_played: t.last_played,
            rating: t.rating,
            color: t.color,
            comment: t.comment,
            tags: t.tags,
            check_cues: t.check_cues,
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct TrackDetails {
    pub grid: Option<Grid>,
    pub auto_gain_db: f32,
    pub sections: Vec<TrackSection>,
    pub vocals: Vec<TimeRange>,
    /// Eight slots, in source samples.
    pub hot_cues: Vec<Option<f64>>,
    /// For each slot, the beats of the loop it starts, if it starts one.
    pub hot_loops: Vec<Option<f64>>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct Crate {
    pub id: i64,
    pub name: String,
    pub count: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum SortKey {
    Title,
    Artist,
    Bpm,
    Key,
    Energy,
    Duration,
    Genre,
    Added,
    Manual,
    Rating,
}

#[uniffi::export(with_foreign)]
pub trait ScanListener: Send + Sync {
    fn progress(&self, done: u32, total: u32);
}

#[derive(uniffi::Object)]
pub struct Library {
    store: Store,
}

type Result<T> = std::result::Result<T, CoreError>;

#[uniffi::export]
impl Library {
    #[uniffi::constructor]
    pub fn open(path: &str) -> Result<Arc<Self>> {
        Ok(Arc::new(Self { store: Store::open(path.as_ref()).map_err(CoreError::new)? }))
    }

    /// Writes everything into `library.db` itself and removes its `-wal` and `-shm` files. Call
    /// it when the app quits; the library stays usable.
    pub fn close(&self) -> Result<()> {
        self.store.close().map_err(CoreError::new)
    }

    /// Makes every change fail, as on a full or read-only disk; reading goes on. For the app's
    /// self-tests, which check that a change that did not go through is told.
    pub fn refuse_writes(&self, refuse: bool) -> Result<()> {
        self.store.refuse_writes(refuse).map_err(CoreError::new)
    }

    /// Points a track at another file, for a file that was moved or renamed. Ratings, cues,
    /// crates and history stay.
    pub fn relocate(&self, id: i64, path: &str) -> Result<()> {
        self.store.relocate(id, path.as_ref()).map_err(CoreError::new)
    }

    /// The DJ checked the cues of tracks whose file changed.
    pub fn cues_checked(&self, tracks: Vec<i64>) -> Result<()> {
        self.store.cues_checked(&tracks).map_err(CoreError::new)
    }

    /// Tracks whose file changed: their waveform and decoded copy are out of date. Call
    /// `clear_stale` once those are gone.
    pub fn stale(&self) -> Result<Vec<i64>> {
        self.store.stale().map_err(CoreError::new)
    }

    pub fn clear_stale(&self, tracks: Vec<i64>) -> Result<()> {
        self.store.clear_stale(&tracks).map_err(CoreError::new)
    }

    pub fn search(
        &self,
        text: &str,
        sort: SortKey,
        descending: bool,
        crate_id: Option<i64>,
        limit: u32,
    ) -> Result<Vec<Track>> {
        let sort = match sort {
            SortKey::Title => lib::Sort::Title,
            SortKey::Artist => lib::Sort::Artist,
            SortKey::Bpm => lib::Sort::Bpm,
            SortKey::Key => lib::Sort::Key,
            SortKey::Energy => lib::Sort::Energy,
            SortKey::Duration => lib::Sort::Duration,
            SortKey::Genre => lib::Sort::Genre,
            SortKey::Added => lib::Sort::Added,
            SortKey::Manual => lib::Sort::Manual,
            SortKey::Rating => lib::Sort::Rating,
        };
        let rows = self.store.search(text, sort, descending, crate_id, limit).map_err(CoreError::new)?;
        Ok(rows.into_iter().map(Track::from).collect())
    }

    pub fn set_rating(&self, tracks: Vec<i64>, rating: u8) -> Result<()> {
        self.store.set_rating(&tracks, rating).map_err(CoreError::new)
    }

    /// Takes away a grid made by hand where there was none, for undo.
    pub fn clear_grid(&self, id: i64) -> Result<()> {
        self.store.clear_grid(id).map_err(CoreError::new)
    }

    /// Analyses the tracks again, first in line, also those whose grid was edited by hand.
    pub fn analyze_again(&self, tracks: Vec<i64>) -> Result<()> {
        self.store.analyze_again(&tracks).map_err(CoreError::new)
    }

    pub fn set_color(&self, tracks: Vec<i64>, color: u8) -> Result<()> {
        self.store.set_color(&tracks, color).map_err(CoreError::new)
    }

    pub fn set_comment(&self, track: i64, comment: &str) -> Result<()> {
        self.store.set_comment(track, comment).map_err(CoreError::new)
    }

    pub fn set_tags(&self, track: i64, tags: Vec<String>) -> Result<()> {
        self.store.set_tags(track, &tags).map_err(CoreError::new)
    }

    pub fn add_tag(&self, tracks: Vec<i64>, tag: &str) -> Result<()> {
        self.store.add_tag(&tracks, tag).map_err(CoreError::new)
    }

    pub fn remove_tag(&self, tracks: Vec<i64>, tag: &str) -> Result<()> {
        self.store.remove_tag(&tracks, tag).map_err(CoreError::new)
    }

    /// Every tag with the number of tracks that have it, most used first.
    pub fn tags(&self) -> Result<Vec<TagCount>> {
        Ok(self.store.tags().map_err(CoreError::new)?.into_iter().map(|(tag, count)| TagCount { tag, count }).collect())
    }

    pub fn smart_crates(&self) -> Result<Vec<SmartCrate>> {
        Ok(self
            .store
            .smart_crates()
            .map_err(CoreError::new)?
            .into_iter()
            .map(|s| SmartCrate { id: s.id, name: s.name, query: s.query, count: s.count })
            .collect())
    }

    pub fn count_matching(&self, query: &str) -> Result<u32> {
        self.store.count_matching(query).map_err(CoreError::new)
    }

    pub fn create_smart_crate(&self, name: &str, query: &str) -> Result<i64> {
        self.store.create_smart_crate(name, query).map_err(CoreError::new)
    }

    pub fn update_smart_crate(&self, id: i64, name: &str, query: &str) -> Result<()> {
        self.store.update_smart_crate(id, name, query).map_err(CoreError::new)
    }

    pub fn delete_smart_crate(&self, id: i64) -> Result<()> {
        self.store.delete_smart_crate(id).map_err(CoreError::new)
    }

    pub fn track(&self, id: i64) -> Result<Option<Track>> {
        Ok(self.store.track(id).map_err(CoreError::new)?.map(Track::from))
    }

    pub fn count(&self) -> Result<u32> {
        self.store.count().map_err(CoreError::new)
    }

    pub fn details(&self, id: i64) -> Result<TrackDetails> {
        let d = self.store.details(id).map_err(CoreError::new)?;
        Ok(TrackDetails {
            grid: d.grid.as_ref().map(Grid::from_core),
            auto_gain_db: tsjoen_analysis::auto_gain_db(d.lufs),
            sections: d
                .sections
                .iter()
                .map(|s| TrackSection { start: s.start, end: s.end, kind: s.kind.into() })
                .collect(),
            vocals: d.vocals.iter().map(|v| TimeRange { start: v.0, end: v.1 }).collect(),
            hot_cues: d.hot_cues.to_vec(),
            hot_loops: d.hot_loops.to_vec(),
        })
    }

    pub fn save_analysis(&self, id: i64, analysis: &Analysis) -> Result<()> {
        let a = lib::AnalysisResult {
            grid: analysis.grid.as_ref().and_then(Grid::to_core),
            bpm: analysis.bpm,
            key_code: analysis.key_code.clone(),
            energy: analysis.energy,
            lufs: analysis.lufs,
            sections: analysis
                .sections
                .iter()
                .map(|s| tsjoen_analysis::Section { start: s.start, end: s.end, kind: s.kind.into() })
                .collect(),
            vocals: analysis.vocals.iter().map(|v| (v.start, v.end)).collect(),
        };
        self.store.save_analysis(id, &a).map_err(CoreError::new)
    }

    /// A file that turned out not to be readable: `suggest` skips it at once. The next scan that
    /// finds the file takes this back.
    pub fn mark_missing(&self, id: i64) -> Result<()> {
        self.store.mark_missing(id).map_err(CoreError::new)
    }

    pub fn mark_failed(&self, id: i64) -> Result<()> {
        self.store.mark_failed(id).map_err(CoreError::new)
    }

    pub fn set_grid(&self, id: i64, grid: &Grid, bpm: f64) -> Result<()> {
        let g = grid.to_core().ok_or_else(|| CoreError::new("This beatgrid is not valid."))?;
        self.store.set_grid(id, &g, bpm).map_err(CoreError::new)
    }

    /// Sets or clears a hot cue; with `loop_beats` it starts a loop of that many beats.
    pub fn set_cue(&self, id: i64, slot: u8, sample: Option<f64>, loop_beats: Option<f64>) -> Result<()> {
        self.store.set_cue_loop(id, slot, sample, loop_beats).map_err(CoreError::new)
    }

    pub fn mark_played(&self, id: i64) -> Result<()> {
        self.store.mark_played(id).map_err(CoreError::new)
    }

    pub fn waiting(&self) -> Result<u32> {
        self.store.waiting().map_err(CoreError::new)
    }

    pub fn unanalyzed(&self, skip: Vec<i64>, limit: u32) -> Result<Vec<Track>> {
        Ok(self.store.unanalyzed(&skip, limit).map_err(CoreError::new)?.into_iter().map(Track::from).collect())
    }

    /// Adds files and folders; blocks until done. Returns ids of files that were named directly.
    pub fn import_paths(&self, paths: Vec<String>, listener: Arc<dyn ScanListener>) -> Result<Vec<i64>> {
        let paths: Vec<PathBuf> = paths.into_iter().map(PathBuf::from).collect();
        self.store.import(&paths, &|p| listener.progress(p.done, p.total)).map_err(CoreError::new)
    }

    pub fn rescan(&self, listener: Arc<dyn ScanListener>) -> Result<()> {
        self.store.rescan(&|p| listener.progress(p.done, p.total)).map_err(CoreError::new)
    }

    /// A drive was connected at `folder`: its missing tracks whose files are there are back.
    /// Returns how many.
    pub fn found_under(&self, folder: String) -> Result<u32> {
        let n = self.store.found_under(Path::new(&folder)).map_err(CoreError::new)?;
        Ok(u32::try_from(n).unwrap_or(u32::MAX))
    }

    /// The drive at `folder` went away: its tracks are missing. Returns how many.
    pub fn lost_under(&self, folder: String) -> Result<u32> {
        let n = self.store.lost_under(Path::new(&folder)).map_err(CoreError::new)?;
        Ok(u32::try_from(n).unwrap_or(u32::MAX))
    }

    /// How many tracks have no file where the library expects it.
    pub fn missing_count(&self) -> Result<u32> {
        let n = self.store.missing().map_err(CoreError::new)?.len();
        Ok(u32::try_from(n).unwrap_or(u32::MAX))
    }

    /// Folders that `rescan` looks in.
    pub fn folders(&self) -> Result<Vec<String>> {
        let folders = self.store.folders().map_err(CoreError::new)?;
        Ok(folders.into_iter().map(|p| p.to_string_lossy().into_owned()).collect())
    }

    pub fn crates(&self) -> Result<Vec<Crate>> {
        let rows = self.store.crates().map_err(CoreError::new)?;
        Ok(rows.into_iter().map(|c| Crate { id: c.id, name: c.name, count: c.count }).collect())
    }

    pub fn create_crate(&self, name: &str) -> Result<i64> {
        self.store.create_crate(name).map_err(CoreError::new)
    }

    pub fn rename_crate(&self, id: i64, name: &str) -> Result<()> {
        self.store.rename_crate(id, name).map_err(CoreError::new)
    }

    pub fn delete_crate(&self, id: i64) -> Result<()> {
        self.store.delete_crate(id).map_err(CoreError::new)
    }

    pub fn add_to_crate(&self, id: i64, tracks: Vec<i64>) -> Result<()> {
        self.store.add_to_crate(id, &tracks).map_err(CoreError::new)
    }

    /// Puts the tracks of a crate in this order; tracks not in it yet join it in their place.
    pub fn set_crate_order(&self, id: i64, tracks: Vec<i64>) -> Result<()> {
        self.store.set_crate_order(id, &tracks).map_err(CoreError::new)
    }

    pub fn remove_from_crate(&self, id: i64, track: i64) -> Result<()> {
        self.store.remove_from_crate(id, track).map_err(CoreError::new)
    }
}

/// A set that was played.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PlayedSet {
    pub id: i64,
    /// Unix seconds.
    pub started: i64,
    pub count: u32,
}

#[uniffi::export]
impl Library {
    pub fn sets(&self) -> Result<Vec<PlayedSet>> {
        let rows = self.store.sets().map_err(CoreError::new)?;
        Ok(rows.into_iter().map(|s| PlayedSet { id: s.id, started: s.started, count: s.count }).collect())
    }

    pub fn set_tracks(&self, id: i64) -> Result<Vec<Track>> {
        Ok(self.store.set_tracks(id).map_err(CoreError::new)?.into_iter().map(|t| t.0.into()).collect())
    }

    pub fn delete_set(&self, id: i64) -> Result<()> {
        self.store.delete_set(id).map_err(CoreError::new)
    }

    /// The set as text, one line per track with the time since the start.
    pub fn tracklist(&self, id: i64) -> Result<String> {
        self.store.tracklist(id).map_err(CoreError::new)
    }

    pub fn export_playlist(&self, tracks: Vec<i64>, to: &str) -> Result<()> {
        self.store.export_playlist(&tracks, to.as_ref()).map_err(CoreError::new)
    }

    /// Reads a playlist into a new crate.
    pub fn import_playlist(&self, from: &str, listener: Arc<dyn ScanListener>) -> Result<Crate> {
        let c = self
            .store
            .import_playlist(from.as_ref(), &|p| listener.progress(p.done, p.total))
            .map_err(CoreError::new)?;
        Ok(Crate { id: c.id, name: c.name, count: c.count })
    }

    /// Makes today's backup unless there is one. Returns whether it made one.
    pub fn back_up(&self, folder: &str) -> Result<bool> {
        Ok(self.store.back_up(folder.as_ref()).map_err(CoreError::new)?.is_some())
    }
}

/// Where the set should go.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum SetDirection {
    Down,
    Hold,
    Up,
}

/// A track that goes well after another, and why.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct NextTrack {
    pub track: Track,
    /// 0 to 1.
    pub score: f32,
    pub reasons: Vec<String>,
}

/// How well one track of a planned set follows the one before.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum SetFit {
    Good,
    Fair,
    Clash,
    /// One of the two is not analysed yet.
    Unknown,
}

/// One change in a planned set.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct SetLink {
    pub fit: SetFit,
    /// What there is to say about the change.
    pub reasons: Vec<String>,
    /// What makes it doable rather than good, or a clash.
    pub problems: Vec<String>,
    /// Seconds the two tracks may play together.
    pub mix_seconds: f64,
}

/// A way from one track to another.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct Route {
    /// The tracks in between and the target, each judged against the one before.
    pub steps: Vec<NextTrack>,
    /// How many tracks are in between.
    pub between: u32,
}

#[uniffi::export]
impl Library {
    /// The best tracks to play after `from`. `skip` are ids not to suggest.
    pub fn suggest(&self, from: i64, direction: SetDirection, skip: Vec<i64>, count: u32) -> Result<Vec<NextTrack>> {
        let direction = match direction {
            SetDirection::Down => assistant::Direction::Down,
            SetDirection::Hold => assistant::Direction::Hold,
            SetDirection::Up => assistant::Direction::Up,
        };
        // Files on a drive that is not connected cannot be played.
        let missing = self.store.missing().map_err(CoreError::new)?;
        let found = self
            .store
            .with_mixables(|all| {
                let from = all.iter().find(|t| t.id == from)?;
                let there: Vec<_>;
                let all = if missing.is_empty() {
                    all
                } else {
                    there = all.iter().filter(|t| !missing.contains(&t.id)).cloned().collect();
                    &there
                };
                Some(assistant::suggest(from, all, direction, &assistant::Weights::default(), &skip, count as usize))
            })
            .map_err(CoreError::new)?
            .unwrap_or_default();
        let mut out = vec![];
        for s in found {
            if let Some(track) = self.track(s.id)?.filter(|t| !t.missing) {
                out.push(NextTrack { track, score: s.score, reasons: s.reasons });
            }
        }
        Ok(out)
    }

    /// A playable route from one track to another: the tracks in between and `to` at the end,
    /// each with its score and reasons from the one before. `between` tracks in between, or as
    /// many as it takes (up to 8) when `None`. `skip` are ids not to use. `None` when there is
    /// no route.
    pub fn plan_route(&self, from: i64, to: i64, between: Option<u32>, skip: Vec<i64>) -> Result<Option<Route>> {
        let missing = self.store.missing().map_err(CoreError::new)?;
        let skip: Vec<i64> = skip.into_iter().chain(missing).collect();
        let weights = assistant::Weights::default();
        let found = self
            .store
            .with_mixables(|all| {
                let find = |id| all.iter().find(|t| t.id == id);
                let (a, b) = (find(from)?, find(to)?);
                let tries = match between {
                    Some(n) => n as usize..=n as usize,
                    None => assistant::steps_between(a, b)..=8,
                };
                tries.into_iter().find_map(|n| {
                    let ids = assistant::plan(a, b, n, all, &weights, &skip)?;
                    let mut before = a;
                    let mut steps = vec![];
                    for id in ids {
                        let t = find(id)?;
                        let (score, reasons) = assistant::judge(before, t, &weights)?;
                        steps.push((id, score, reasons));
                        before = t;
                    }
                    Some((n, steps))
                })
            })
            .map_err(CoreError::new)?;
        let Some((between, found)) = found else { return Ok(None) };
        let mut steps = vec![];
        for (id, score, reasons) in found {
            let Some(track) = self.track(id)? else { return Ok(None) };
            steps.push(NextTrack { track, score, reasons });
        }
        Ok(Some(Route { steps, between: between as u32 }))
    }

    /// How each track of `tracks` follows the one before: one link fewer than tracks.
    pub fn judge_set(&self, tracks: Vec<i64>) -> Result<Vec<SetLink>> {
        let weights = assistant::Weights::default();
        self.store
            .with_mixables(|all| {
                let find = |id| all.iter().find(|t| t.id == id);
                tracks
                    .windows(2)
                    .map(|pair| match (find(pair[0]), find(pair[1])) {
                        (Some(a), Some(b)) => {
                            let l = assistant::link(a, b, &weights);
                            let fit = match l.fit {
                                assistant::Fit::Good => SetFit::Good,
                                assistant::Fit::Fair => SetFit::Fair,
                                assistant::Fit::Clash => SetFit::Clash,
                            };
                            SetLink { fit, reasons: l.reasons, problems: l.problems, mix_seconds: l.mix_seconds }
                        }
                        _ => SetLink {
                            fit: SetFit::Unknown,
                            reasons: vec![],
                            problems: vec!["not analysed yet".into()],
                            mix_seconds: 0.0,
                        },
                    })
                    .collect()
            })
            .map_err(CoreError::new)
    }

    /// One step of a route, `to` after `from`, with its score and reasons; `None` when they
    /// cannot be mixed.
    pub fn route_step(&self, from: i64, to: i64) -> Result<Option<NextTrack>> {
        let judged = self
            .store
            .with_mixables(|all| {
                let find = |id| all.iter().find(|t| t.id == id);
                assistant::judge(find(from)?, find(to)?, &assistant::Weights::default())
            })
            .map_err(CoreError::new)?;
        let Some((score, reasons)) = judged else { return Ok(None) };
        Ok(self.track(to)?.map(|track| NextTrack { track, score, reasons }))
    }

    /// Tracks that fit between two tracks of a route, best first, for swapping the one there.
    pub fn route_bridges(&self, before: i64, after: i64, skip: Vec<i64>, count: u32) -> Result<Vec<NextTrack>> {
        let missing = self.store.missing().map_err(CoreError::new)?;
        let skip: Vec<i64> = skip.into_iter().chain(missing).collect();
        let found = self
            .store
            .with_mixables(|all| {
                let find = |id| all.iter().find(|t| t.id == id);
                Some(assistant::bridges(
                    find(before)?,
                    find(after)?,
                    all,
                    &assistant::Weights::default(),
                    &skip,
                    count as usize,
                ))
            })
            .map_err(CoreError::new)?
            .unwrap_or_default();
        let mut out = vec![];
        for s in found {
            if let Some(track) = self.track(s.id)? {
                out.push(NextTrack { track, score: s.score, reasons: s.reasons });
            }
        }
        Ok(out)
    }
}

/// Checks a backup and keeps a copy of it next to the library at `library`, to be swapped in
/// at the next start by `finish_restore`. The backup itself is not changed.
#[uniffi::export]
pub fn stage_restore(backup: &str, library: &str) -> Result<()> {
    Store::stage_restore(backup.as_ref(), library.as_ref()).map_err(CoreError::new)
}

/// Whether a backup waits to be restored at the next start.
#[uniffi::export]
pub fn restore_pending(library: &str) -> bool {
    Store::restore_pending(library.as_ref())
}

/// Forgets a backup that was going to be restored.
#[uniffi::export]
pub fn cancel_restore(library: &str) -> Result<()> {
    Store::cancel_restore(library.as_ref()).map_err(CoreError::new)
}

/// Swaps in a waiting backup; call it before `Library.open`. Returns where the library that
/// was replaced is kept, or `None` when nothing was waiting.
#[uniffi::export]
pub fn finish_restore(library: &str, backups: &str) -> Result<Option<String>> {
    let kept = Store::finish_restore(library.as_ref(), backups.as_ref()).map_err(CoreError::new)?;
    Ok(kept.map(|p| p.to_string_lossy().into_owned()))
}

/// Embedded cover image of an audio file.
#[uniffi::export]
pub fn artwork(path: &str) -> Option<Vec<u8>> {
    lib::artwork(path.as_ref())
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("library/tests.rs");
}
