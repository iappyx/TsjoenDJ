//! Prepares tracks for the assistant.
use crate::{Library, Result, json};
use rusqlite::Row;
use std::sync::PoisonError;
use tsjoen_analysis::{Section, SectionKind};
use tsjoen_assistant::Mixable;
use tsjoen_core::Key;

const SELECT: &str = "SELECT id, bpm, key_code, energy, sections, vocals, duration, artist, genre,
     json_extract(grid, '$.sample_rate') FROM tracks WHERE analysis_version > 0 AND bpm > 0";

fn mixable(r: &Row) -> rusqlite::Result<Mixable> {
    let bpm: f64 = r.get(1)?;
    let sections: Vec<Section> = json(r.get(4)?);
    let vocals: Vec<(f64, f64)> = json(r.get(5)?);
    let (duration, rate) = (r.get::<_, f64>(6)?, r.get::<_, Option<f64>>(9)?.unwrap_or(44_100.0));
    let bars = |samples: f64| (samples / rate * bpm / 240.0) as f32;
    let full = || sections.iter().filter(|s| s.kind == SectionKind::Drop);
    // Without sections, assume the usual 16 bars rather than none.
    let (intro, outro) = match (full().next(), full().next_back()) {
        (Some(a), Some(b)) => (bars(a.start), bars((duration * rate - b.end).max(0.0))),
        _ => (16.0, 16.0),
    };
    let edge = 16.0 * 240.0 / bpm;
    Ok(Mixable {
        id: r.get(0)?,
        bpm,
        key: r.get::<_, Option<String>>(2)?.and_then(|c| Key::from_code(&c)),
        energy: r.get::<_, Option<u8>>(3)?.unwrap_or(5),
        intro_bars: intro,
        outro_bars: outro,
        vocal_start: vocals.iter().any(|v| v.0 < edge),
        vocal_end: vocals.iter().any(|v| v.1 > duration - edge),
        artist: r.get(7)?,
        genre: r.get(8)?,
    })
}

impl Library {
    /// Runs `f` on all analysed tracks.
    pub fn with_mixables<T>(&self, f: impl FnOnce(&[Mixable]) -> T) -> Result<T> {
        let mut cache = self.mixables.lock().unwrap_or_else(PoisonError::into_inner);
        if cache.is_none() {
            let db = self.db();
            let mut stmt = db.prepare(SELECT)?;
            *cache = Some(stmt.query_map([], mixable)?.collect::<rusqlite::Result<_>>()?);
        }
        Ok(f(cache.as_deref().unwrap_or_default()))
    }

    /// Reads the analysed tracks again at the next use. Not while the database is locked.
    pub(crate) fn forget_mixables(&self) {
        *self.mixables.lock().unwrap_or_else(PoisonError::into_inner) = None;
    }

    /// Updates one track after its analysis changed.
    pub(crate) fn refresh_mixable(&self, id: i64) -> Result<()> {
        let mut cache = self.mixables.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(list) = cache.as_mut() {
            list.retain(|t| t.id != id);
            let db = self.db();
            let mut stmt = db.prepare_cached(&format!("{SELECT} AND id = ?1"))?;
            for t in stmt.query_map([id], mixable)? {
                list.push(t?);
            }
        }
        Ok(())
    }
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("mixable/tests.rs");
}
