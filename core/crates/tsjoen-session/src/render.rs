//! Plays a set again without a device, as fast as the computer can, exactly as it was heard.
//!
//! The engine applies commands only at the start of a quantum and depends on nothing but its
//! commands and its audio, so feeding the logged commands at their logged frames gives the same
//! output bit for bit.
use crate::{Entry, Log, WavWriter};
use std::{collections::HashMap, path::PathBuf, sync::Arc};
use tsjoen_core::{Command, DECKS, LoadTrack, Stem, snapshot::flags};
use tsjoen_engine::{Audio, Engine, OutputFrame, QUANTUM, Sample, Track};
use tsjoen_media::PcmReader;

/// Where the audio of the set is now. Working files from the night itself are usually gone, so
/// the caller prepares new ones and names them by library id.
#[derive(Debug, Clone, Default)]
pub struct Sources {
    pub tracks: HashMap<i64, PathBuf>,
    /// Separated voices, by library id.
    pub vocals: HashMap<i64, PathBuf>,
    /// Separated drums and bass, by library id.
    pub drums: HashMap<i64, PathBuf>,
    pub bass: HashMap<i64, PathBuf>,
}

impl Sources {
    /// Today's working file with a separated part of a track.
    pub fn stem(&self, stem: Stem, track_id: i64) -> Option<&PathBuf> {
        match stem {
            Stem::Drums => self.drums.get(&track_id),
            Stem::Bass => self.bass.get(&track_id),
        }
    }
}

/// State of the set about every tenth of a second.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Trace {
    /// Output frames between points, a whole number of quanta.
    pub step: u64,
    pub points: Vec<Point>,
}

#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct Point {
    /// Output frame at the end of this step.
    pub frame: u64,
    /// Highest sample of the master in this step, linear.
    pub peak: f32,
    /// Loudness of the master in this step, RMS, linear.
    pub rms: f32,
    /// Limiter gain reduction at the end of the step, dB, 0 or negative.
    pub limiter_db: f32,
    pub decks: [DeckPoint; DECKS],
}

#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct DeckPoint {
    /// 0 when the deck is empty.
    pub track_id: i64,
    /// Playhead in source samples.
    pub position: f64,
    pub cue_point: f64,
    /// Source samples, both 0 without a loop.
    pub loop_start: f64,
    pub loop_end: f64,
    /// Speed including sync, 1.0 is the original tempo.
    pub rate: f32,
    /// Peak after the channel fader, linear.
    pub peak: f32,
    /// `tsjoen_core::snapshot::flags`.
    pub flags: u64,
}

impl DeckPoint {
    pub fn playing(&self) -> bool {
        self.flags & flags::PLAYING != 0
    }
}

/// Renders a set. Create it, then call `run`.
pub struct Render {
    log: Log,
    sources: Sources,
    /// Missing tracks, by library id, so the caller can say which.
    pub missing: Vec<i64>,
    /// Output frames that go into the WAV file; all of them when `None`.
    pub window: Option<(u64, u64)>,
    /// Start from this trace point of an earlier render instead of from the beginning.
    resume: Option<(Trace, usize)>,
}

impl Render {
    pub fn new(log: Log, sources: Sources) -> Self {
        Self { log, sources, missing: vec![], window: None, resume: None }
    }

    /// Renders only from `frame` on and takes the trace before it from `earlier`, which must be a
    /// render of a set that is the same up to `frame`. For use after a small edit. The audio
    /// is not bit for bit the same as a full render, so this is for the story, not for recordings.
    pub fn resume(&mut self, earlier: &Trace, frame: u64) {
        let i = earlier.points.partition_point(|p| p.frame <= frame).saturating_sub(1);
        if i > 0 {
            self.resume = Some((earlier.clone(), i));
        }
    }

    /// Plays the whole set. `wav` receives the master, `progress` gets 0 to 1 now and then and
    /// can stop the render by returning false. Returns the trace.
    pub fn run(
        &mut self,
        mut wav: Option<&mut WavWriter>,
        progress: &mut dyn FnMut(f64) -> bool,
    ) -> std::io::Result<Trace> {
        let rate = self.log.sample_rate;
        let (mut engine, mut control) = Engine::new(rate);
        // About a tenth of a second, in whole quanta.
        let step = (u64::from(rate) / 10 / QUANTUM as u64).max(1) * QUANTUM as u64;
        let end = self.log.frames() + u64::from(rate) * 2;
        let mut trace = Trace { step, points: Vec::with_capacity((end / step) as usize + 1) };
        let mut out = vec![[0.0f32; 4]; step as usize];
        let mut tape = Vec::with_capacity(step as usize * 2);
        let entries = std::mem::take(&mut self.log.entries);
        let mut frame = 0u64;
        if let Some((earlier, i)) = self.resume.take().filter(|(t, _)| t.step == step) {
            let version = crate::Version::original(&Log { entries: entries.clone(), ..self.log.clone() });
            let cue = crate::replay::cue(&version, &earlier, earlier.points[i].frame, &self.sources);
            for c in &cue.setup {
                self.send(&mut control, c);
            }
            trace.points.extend_from_slice(&earlier.points[..=i]);
            frame = cue.frame;
        }
        let first = frame;
        let mut next = entries.iter().skip_while(move |e| e.frame < first).peekable();
        let mut point = Point::default();
        let mut energy = 0.0f64;
        let mut in_point = 0u64;
        while frame < end {
            // Commands for this quantum go in before it is rendered.
            while let Some(Entry { command, .. }) = next.next_if(|e| e.frame <= frame) {
                self.send(&mut control, command);
            }
            let until = next.peek().map_or(end, |e| e.frame).min(end).max(frame + QUANTUM as u64);
            let n = (until - frame).min(step - in_point) as usize;
            let block: &mut [OutputFrame] = &mut out[..n];
            engine.process(block);
            for f in block.iter() {
                point.peak = point.peak.max(f[0].abs()).max(f[1].abs());
                energy += f64::from(f[0] * f[0] + f[1] * f[1]) / 2.0;
            }
            if let Some(w) = wav.as_deref_mut() {
                let (from, to) = self.window.unwrap_or((0, u64::MAX));
                let skip = from.saturating_sub(frame).min(n as u64) as usize;
                let keep = to.saturating_sub(frame).min(n as u64) as usize;
                if keep > skip {
                    tape.clear();
                    tape.extend(block[skip..keep].iter().flat_map(|f| [f[0], f[1]]));
                    w.write(tape.iter().copied())?;
                }
            }
            frame += n as u64;
            in_point += n as u64;
            if in_point == step {
                let s = engine.snapshot();
                point.frame = frame;
                point.rms = (energy / step as f64).sqrt() as f32;
                point.limiter_db = s.limiter_db as f32;
                for (p, d) in point.decks.iter_mut().zip(&s.decks) {
                    *p = DeckPoint {
                        track_id: d.track_id,
                        position: d.position,
                        cue_point: d.cue_point,
                        loop_start: d.loop_start,
                        loop_end: d.loop_end,
                        rate: d.rate as f32,
                        peak: d.peak as f32,
                        flags: d.flags,
                    };
                }
                trace.points.push(point);
                (point, energy, in_point) = (Point::default(), 0.0, 0);
                control.collect();
                if trace.points.len().is_multiple_of(100) && !progress(frame as f64 / end as f64) {
                    break;
                }
                if self.window.is_some_and(|(_, to)| frame >= to) {
                    break;
                }
            }
        }
        self.log.entries = entries;
        Ok(trace)
    }

    /// Hands one logged command to the engine, with today's files instead of the night's.
    fn send(&mut self, control: &mut tsjoen_engine::Control, command: &Command) {
        let opened = |path: &PathBuf| {
            let file = PcmReader::open(path).ok()?;
            file.use_unlocked();
            Some(Audio::File(Arc::new(file)))
        };
        let _ = match command {
            Command::Load { deck, track } => {
                let Some(audio) = self.sources.tracks.get(&track.track_id).and_then(opened) else {
                    if !self.missing.contains(&track.track_id) {
                        self.missing.push(track.track_id);
                    }
                    // Whatever was on the deck is not there any more.
                    let _ = control.load(*deck, None);
                    return;
                };
                let load = LoadTrack { pcm: PathBuf::new(), ..(**track).clone() };
                control.load(*deck, Some(Track::new(&load, audio)))
            }
            Command::SetVocals { deck, track_id, .. } => match self.sources.vocals.get(track_id).and_then(opened) {
                Some(audio) => control.load_vocals(*deck, *track_id, audio),
                None => return,
            },
            Command::SetStem { deck, track_id, stem, .. } => match self.sources.stem(*stem, *track_id).and_then(opened)
            {
                Some(audio) => control.load_stem(*deck, *track_id, *stem, audio),
                None => return,
            },
            Command::SetSample { slot, sample: Some(s) } => match opened(&s.pcm) {
                Some(audio) => {
                    control.load_sample(*slot, Some(Sample { audio, gain_db: s.gain_db, mode: s.mode, bpm: s.bpm }))
                }
                None => return,
            },
            c => control.send(c.clone()),
        };
    }
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("render/tests.rs");
}

#[cfg(all(test, tsjoen_tests))]
mod resume_tests {
    include!("render/resume_tests.rs");
}
