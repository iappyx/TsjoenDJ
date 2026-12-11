//! Offline track analysis: waveform, loudness, beatgrid and structure.
//!
//! Beats, key and sections start from Apple's `MusicUnderstanding` (run by the worker); this
//! crate makes the beats precise enough to mix with. Audio is interleaved stereo `f32`.
mod grid;
mod onset;
pub mod pulse;
mod structure;
mod voice;
mod waveform;

pub use grid::{GridFit, fit_grid};
pub use onset::Onsets;
pub use structure::{Activity, Section, SectionKind, label_sections};
pub use voice::voice_activity;
pub use waveform::{BINS_PER_SECOND, stem_waveform, waveform};

/// Raise when results change, so stored analyses can be offered a refresh.
pub const VERSION: u32 = 3;

/// Loudness used for auto-gain, in LUFS.
pub const TARGET_LUFS: f64 = -14.0;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Loudness {
    /// Integrated loudness in LUFS (EBU R128). `None` for silence.
    pub lufs: Option<f64>,
    /// Highest true peak, linear.
    pub true_peak: f64,
}

/// Measures loudness over the whole track.
pub fn loudness(samples: &[f32], sample_rate: u32) -> Option<Loudness> {
    use ebur128::{EbuR128, Mode};
    let mut meter = EbuR128::new(2, sample_rate, Mode::I | Mode::TRUE_PEAK).ok()?;
    meter.add_frames_f32(samples).ok()?;
    let lufs = meter.loudness_global().ok().filter(|l| l.is_finite());
    let true_peak = (0..2).filter_map(|c| meter.true_peak(c).ok()).fold(0.0, f64::max);
    Some(Loudness { lufs, true_peak })
}

/// Gain in dB that brings a track to the target. Quiet tracks are raised by at most 6 dB.
pub fn auto_gain_db(lufs: Option<f64>) -> f32 {
    lufs.map_or(0.0, |l| (TARGET_LUFS - l).clamp(-18.0, 6.0) as f32)
}

/// Energy from 1 to 10: loud, dense and bright tracks score high. `onset_rate` is onsets per
/// second.
pub fn energy(lufs: Option<f64>, onset_rate: f64, brightness: f64) -> u8 {
    let Some(lufs) = lufs else { return 1 };
    let loud = ((lufs + 22.0) / 15.0).clamp(0.0, 1.0);
    let dense = (onset_rate / 6.0).clamp(0.0, 1.0);
    let bright = (brightness * 8.0).clamp(0.0, 1.0);
    (1.0 + 9.0 * (0.5 * loud + 0.3 * dense + 0.2 * bright)).round() as u8
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("tests.rs");
}
