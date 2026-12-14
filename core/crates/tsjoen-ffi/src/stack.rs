//! Stack: cutting one part of a track into a loop of its own.
use crate::CoreError;
use std::path::Path;
use tsjoen_dsp::stretch::Stretch;
use tsjoen_media::{PcmReader, PcmWriter};

/// Which part of a track a loop is made of.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum StackPart {
    /// Everything, as the track is.
    Whole,
    Voice,
    /// What remains without the voice, the drums and the bass.
    Music,
    Drums,
    Bass,
}

impl StackPart {
    fn name(self) -> &'static str {
        match self {
            Self::Whole => "track",
            Self::Voice => "voice",
            Self::Music => "music",
            Self::Drums => "drums",
            Self::Bass => "bass",
        }
    }
}

/// Opens a working file and makes what is written so far readable here, in the app.
fn open(path: &str) -> Option<PcmReader> {
    let file = PcmReader::open(Path::new(path)).ok()?;
    file.use_unlocked();
    Some(file)
}

/// Frames `start..end` of a working file, interleaved stereo, if they are written.
fn range(file: &PcmReader, start: usize, end: usize) -> Option<&[f32]> {
    file.samples().get(start * 2..end * 2)
}

/// Frames `start..end` of what is written of a working file, silence where nothing is.
fn padded(file: &PcmReader, start: isize, end: isize) -> Vec<f32> {
    let have = file.samples();
    (start..end)
        .flat_map(|i| {
            let at = usize::try_from(i).ok().filter(|i| i * 2 + 1 < have.len());
            at.map_or([0.0; 2], |i| [have[i * 2], have[i * 2 + 1]])
        })
        .collect()
}

/// The tempo and key a loop is cut to.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct StackFit {
    /// Beats the loop lasts.
    pub beats: f64,
    /// Tempo of the stack, in BPM.
    pub bpm: f64,
    /// Semitones the deck played the track away from its own key.
    pub semitones: f32,
}

/// Writes frames `start` to `start + frames` (source samples) of one part of a track to the
/// working file `to`. `full` is the decoded track; `voice`, `drums` and `bass` are its separated
/// parts where they exist, in step with it. Music is the track without all three. With `fit`,
/// the loop is stretched to the stack's tempo in the key the deck played it in, so it sounds the
/// same in the stack as it did on the deck.
#[uniffi::export]
#[allow(clippy::too_many_arguments)]
pub fn stack_cut(
    full: String,
    voice: Option<String>,
    drums: Option<String>,
    bass: Option<String>,
    part: StackPart,
    start: u64,
    frames: u64,
    to: String,
    fit: Option<StackFit>,
) -> Result<(), CoreError> {
    let (start, end) = (start as usize, (start + frames) as usize);
    let not_yet = || {
        CoreError::Message(format!(
            "The {} of this track is not separated that far yet. Try again in a moment.",
            part.name()
        ))
    };
    let track = open(&full).ok_or_else(|| CoreError::Message("The track could not be read.".into()))?;
    if range(&track, start, end).is_none() {
        return Err(CoreError::Message("That part of the track is not decoded yet. Try again in a moment.".into()));
    }
    let parts: Vec<(StackPart, PcmReader)> =
        [(StackPart::Voice, voice), (StackPart::Drums, drums), (StackPart::Bass, bass)]
            .into_iter()
            .filter_map(|(p, path)| Some((p, open(&path?)?)))
            .collect();
    let file = |p: StackPart| parts.iter().find(|(q, _)| *q == p).map(|(_, f)| f);
    let ready = |p: StackPart| file(p).is_some_and(|f| range(f, start, end).is_some());
    let sources: Vec<(&PcmReader, f32)> = match part {
        StackPart::Whole => vec![(&track, 1.0)],
        StackPart::Voice | StackPart::Drums | StackPart::Bass => {
            vec![(file(part).filter(|_| ready(part)).ok_or_else(not_yet)?, 1.0)]
        }
        StackPart::Music => {
            let others = [StackPart::Voice, StackPart::Drums, StackPart::Bass];
            if !others.iter().all(|p| ready(*p)) {
                return Err(not_yet());
            }
            std::iter::once((&track, 1.0)).chain(others.iter().filter_map(|p| file(*p)).map(|f| (f, -1.0))).collect()
        }
    };
    // The part, frames `a..b` of the track.
    let take = |a: isize, b: isize| -> Vec<f32> {
        let mut sum = vec![0.0; usize::try_from(b - a).unwrap_or(0) * 2];
        for (f, sign) in &sources {
            for (s, x) in sum.iter_mut().zip(padded(f, a, b)) {
                *s += sign * x;
            }
        }
        sum
    };
    let rate = track.sample_rate();
    let samples = match fit.and_then(|f| stretch(&take, start, frames as usize, f, rate)) {
        Some(s) => s,
        None => take(start as isize, end as isize),
    };
    let mut w = PcmWriter::create(Path::new(&to), rate, samples.len() / 2).map_err(CoreError::new)?;
    if !w.write(&samples) || !w.finish() {
        return Err(CoreError::Message("The loop could not be saved: the disk is full.".into()));
    }
    Ok(())
}

/// The part from frame `start` on, `frames` long, stretched to `fit.beats` beats at `fit.bpm`
/// and shifted by `fit.semitones`; `None` when it already fits. `take` gives any frames of the
/// part, with silence outside the track. `rate` is the track's sample rate in Hz.
fn stretch(
    take: &dyn Fn(isize, isize) -> Vec<f32>,
    start: usize,
    frames: usize,
    fit: StackFit,
    rate: u32,
) -> Option<Vec<f32>> {
    if !(fit.bpm > 0.0 && fit.beats > 0.0 && fit.semitones.is_finite()) {
        return None;
    }
    let out = (fit.beats * 60.0 / fit.bpm * f64::from(rate)).round() as usize;
    if out == 0 || out > frames * 4 + 1 {
        return None;
    }
    let speed = frames as f64 / out as f64;
    // As on a deck: below this change of speed and without a key shift, nothing is heard.
    if (speed - 1.0).abs() < 0.0005 && fit.semitones.abs() < 0.01 {
        return None;
    }
    let mut s = Stretch::new(rate as f32);
    s.set_semitones(fit.semitones);
    let (history, ahead, late) = (s.preroll(), s.input_latency(), s.output_latency());
    // Primed with what comes before, and fed its latency ahead; its first output frames belong
    // to the time before `start`, so they go.
    let at = (start + ahead) as isize;
    s.seek(&take(at - history as isize, at), speed);
    let feed = ((late + out) as f64 * speed).ceil() as isize;
    let mut result = vec![0.0; (late + out) * 2];
    s.process(&take(at, at + feed), &mut result);
    result.drain(..late * 2);
    Some(result)
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("stack/tests.rs");
}
