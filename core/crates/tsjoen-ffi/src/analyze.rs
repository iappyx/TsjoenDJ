//! Analysis entry points for the worker.
use crate::CoreError;
use std::path::Path;
use tsjoen_analysis::{self as analysis, Activity, Onsets, SectionKind};
use tsjoen_core::{Beatgrid, Key, Mode};
use tsjoen_media::PcmReader;

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct TimeRange {
    pub start: f64,
    pub end: f64,
}

/// A point of a beatgrid.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct GridPoint {
    /// Source samples.
    pub sample: f64,
    /// Beats from the first downbeat.
    pub beat: f64,
}

/// A beatgrid in a form Swift can draw and store.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct Grid {
    pub sample_rate: f64,
    pub points: Vec<GridPoint>,
    /// Tempo after the last point.
    pub last_bpm: f64,
}

impl Grid {
    pub(crate) fn from_core(g: &Beatgrid) -> Self {
        let a = g.anchors();
        Self {
            sample_rate: g.sample_rate(),
            points: a.iter().map(|a| GridPoint { sample: a.sample, beat: a.beat }).collect(),
            last_bpm: a.last().map_or(120.0, |a| a.bpm),
        }
    }

    pub(crate) fn to_core(&self) -> Option<Beatgrid> {
        let points: Vec<_> = self.points.iter().map(|p| (p.sample, p.beat)).collect();
        Beatgrid::dynamic(self.sample_rate, &points, self.last_bpm)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum SectionType {
    Intro,
    Verse,
    Build,
    Drop,
    Break,
    Outro,
}

impl From<SectionKind> for SectionType {
    fn from(k: SectionKind) -> Self {
        match k {
            SectionKind::Intro => Self::Intro,
            SectionKind::Verse => Self::Verse,
            SectionKind::Build => Self::Build,
            SectionKind::Drop => Self::Drop,
            SectionKind::Break => Self::Break,
            SectionKind::Outro => Self::Outro,
        }
    }
}

impl From<SectionType> for SectionKind {
    fn from(k: SectionType) -> Self {
        match k {
            SectionType::Intro => Self::Intro,
            SectionType::Verse => Self::Verse,
            SectionType::Build => Self::Build,
            SectionType::Drop => Self::Drop,
            SectionType::Break => Self::Break,
            SectionType::Outro => Self::Outro,
        }
    }
}

/// A labelled section in source samples.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct TrackSection {
    pub start: f64,
    pub end: f64,
    pub kind: SectionType,
}

/// What Apple's analysis found. Times in seconds; everything may be empty.
#[derive(Debug, Clone, Default, uniffi::Record)]
pub struct Hints {
    pub beats: Vec<f64>,
    pub bars: Vec<f64>,
    pub sections: Vec<f64>,
    pub drums: Vec<TimeRange>,
    pub bass: Vec<TimeRange>,
    pub vocals: Vec<TimeRange>,
    /// Pitch class of the tonic, 0 = C.
    pub tonic: Option<u8>,
    pub minor: bool,
}

/// A finished analysis, ready for the library.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct Analysis {
    pub grid: Option<Grid>,
    pub bpm: Option<f64>,
    pub key_code: Option<String>,
    pub energy: u8,
    pub lufs: Option<f64>,
    pub sections: Vec<TrackSection>,
    pub vocals: Vec<TimeRange>,
}

fn open(pcm: &str) -> Result<PcmReader, CoreError> {
    let file = PcmReader::open(Path::new(pcm)).map_err(CoreError::new)?;
    file.lock_ready();
    Ok(file)
}

/// Computes the waveform of a decoded track and writes it: 4 bytes per bin, 150 bins a second.
#[uniffi::export]
pub fn write_waveform(pcm: &str, to: &str) -> Result<(), CoreError> {
    let file = open(pcm)?;
    let bins = analysis::waveform(file.samples(), file.sample_rate());
    // Written in full before it gets its name, so a reader never sees half a file.
    let temporary = format!("{to}.part");
    std::fs::write(&temporary, bins.as_flattened()).map_err(CoreError::new)?;
    std::fs::rename(temporary, to).map_err(CoreError::new)
}

/// Computes the waveform of the separated parts of a decoded track and writes it like
/// `write_waveform`: bass, rest of the music, drums and voice. `voice` may still be missing.
#[uniffi::export]
pub fn write_stem_waveform(
    pcm: &str,
    voice: Option<String>,
    drums: &str,
    bass: &str,
    to: &str,
) -> Result<(), CoreError> {
    let (mix, d, b) = (open(pcm)?, open(drums)?, open(bass)?);
    let v = voice.as_deref().map(open).transpose()?;
    let bins = analysis::stem_waveform(
        mix.samples(),
        v.as_ref().map(PcmReader::samples),
        d.samples(),
        b.samples(),
        mix.sample_rate(),
    );
    let temporary = format!("{to}.part");
    std::fs::write(&temporary, bins.as_flattened()).map_err(CoreError::new)?;
    std::fs::rename(temporary, to).map_err(CoreError::new)
}

/// Where someone sings, in seconds, measured on the separated voice of a track (`pcm` is the
/// voice's working file). More reliable than the guess made while analysing the whole track.
#[uniffi::export]
pub fn voice_activity(pcm: &str) -> Result<Vec<TimeRange>, CoreError> {
    let file = open(pcm)?;
    Ok(analysis::voice_activity(file.samples(), f64::from(file.sample_rate()))
        .into_iter()
        .map(|(start, end)| TimeRange { start, end })
        .collect())
}

/// Analyses a decoded track. `waveform` is the file made by `write_waveform`.
#[uniffi::export]
pub fn analyze(pcm: &str, waveform: &str, hints: Hints) -> Result<Analysis, CoreError> {
    let file = open(pcm)?;
    let (samples, sr) = (file.samples(), file.sample_rate());
    let onsets = Onsets::new(samples, sr);
    let fit = analysis::fit_grid(&onsets, &hints.beats, &hints.bars, sr);
    let loudness = analysis::loudness(samples, sr);
    let lufs = loudness.and_then(|l| l.lufs);
    let pairs = |r: &[TimeRange]| r.iter().map(|r| (r.start, r.end)).collect::<Vec<_>>();
    let sections = fit.as_ref().map_or(vec![], |f| {
        let bins = std::fs::read(waveform).unwrap_or_default();
        let activity = Activity { drums: pairs(&hints.drums), bass: pairs(&hints.bass), vocals: pairs(&hints.vocals) };
        let length = file.frames() as f64 / f64::from(sr);
        analysis::label_sections(&hints.sections, length, &f.grid, &activity, bins.as_chunks::<4>().0)
    });
    let mode = if hints.minor { Mode::Minor } else { Mode::Major };
    Ok(Analysis {
        grid: fit.as_ref().map(|f| Grid::from_core(&f.grid)),
        bpm: fit.as_ref().map(|f| f.bpm),
        key_code: hints.tonic.map(|t| Key::new(t, mode).code()),
        energy: analysis::energy(lufs, onsets.rate(), onsets.brightness),
        lufs,
        sections: sections.iter().map(|s| TrackSection { start: s.start, end: s.end, kind: s.kind.into() }).collect(),
        vocals: hints.vocals,
    })
}

/// True when two key codes mix well.
#[uniffi::export]
pub fn keys_match(a: &str, b: &str) -> bool {
    matches!((Key::from_code(a), Key::from_code(b)), (Some(a), Some(b)) if a.is_compatible(b))
}

/// Tempo in BPM at which the engine counts the beats of a track without a beat grid, so the app
/// counts loops the same way.
#[uniffi::export]
pub fn bpm_without_grid() -> f64 {
    tsjoen_core::BPM_WITHOUT_GRID
}
