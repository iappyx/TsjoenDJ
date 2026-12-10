//! Eight sounds at the touch of a pad, mixed next to the decks.
use crate::{Audio, engine::QUANTUM};
use tsjoen_core::{SAMPLES, SampleMode, db_to_gain};
use tsjoen_dsp::{Frame, finite, sinc::Sinc, smooth::Smooth};

/// Frames a sound takes to fade when it is stopped or started again (about 5 ms).
const FADE: usize = 256;

/// A sound, prepared off the audio thread.
pub struct Sample {
    pub audio: Audio,
    pub gain_db: f32,
    pub mode: SampleMode,
    /// Tempo of a loop; it then follows the music.
    pub bpm: Option<f64>,
}

#[derive(Default)]
struct Voice {
    sample: Option<Box<Sample>>,
    pos: f64,
    playing: bool,
    /// Frames left of a fade-out after stopping.
    fading: usize,
    /// Start over once the fade is done.
    again: bool,
}

pub struct Sampler {
    voices: [Voice; SAMPLES],
    /// The sound that was on a pad while it played, fading out after another took its place.
    leaving: [Voice; SAMPLES],
    /// Sounds that finished fading out, to be freed elsewhere.
    done: [Option<Box<Sample>>; SAMPLES],
    level: Smooth,
    out_rate: f64,
}

impl Sampler {
    /// Eight empty pads for output at `out_rate` Hz, at a level of 0.8.
    pub fn new(out_rate: f32) -> Self {
        Self {
            voices: Default::default(),
            leaving: Default::default(),
            done: Default::default(),
            level: Smooth::new(0.8, 0.01, out_rate),
            out_rate: f64::from(out_rate),
        }
    }

    /// Swaps a sound and returns what can be freed elsewhere now. A sound that was playing fades
    /// out first; `take_done` hands it over afterwards.
    pub fn load(&mut self, slot: u8, sample: Option<Box<Sample>>) -> Option<Box<Sample>> {
        let i = slot as usize;
        let Some(v) = self.voices.get_mut(i) else { return sample };
        let mut old = std::mem::replace(v, Voice { sample, ..Voice::default() });
        if !old.playing {
            return old.sample;
        }
        old.stop();
        // A sound that was already fading out from an earlier swap goes at once.
        std::mem::replace(&mut self.leaving[i], old).sample
    }

    /// A sound that finished fading out after a swap, to be freed elsewhere.
    pub fn take_done(&mut self) -> Option<Box<Sample>> {
        self.done.iter_mut().find_map(Option::take)
    }

    /// Level of all pads, a linear gain from 0.0 to 1.5, where 1.0 is unity.
    pub fn set_level(&mut self, level: f32) {
        self.level.set(level.clamp(0.0, 1.5));
    }

    /// Pad pressed or released.
    pub fn trigger(&mut self, slot: u8, pressed: bool) {
        let Some(v) = self.voices.get_mut(slot as usize) else { return };
        let Some(mode) = v.sample.as_ref().map(|s| s.mode) else { return };
        match (mode, pressed) {
            (SampleMode::Loop, true) if v.playing => v.stop(),
            (_, true) if v.playing => {
                v.stop();
                v.again = true;
            }
            (_, true) => v.start(),
            (SampleMode::Hold, false) => v.stop(),
            (_, false) => {}
        }
    }

    /// Stops every pad, each fading out over about 5 ms.
    pub fn stop_all(&mut self) {
        self.voices.iter_mut().for_each(Voice::stop);
    }

    /// Bit per slot that sounds.
    pub fn playing(&self) -> u64 {
        self.voices.iter().enumerate().filter(|(_, v)| v.playing && v.fading == 0).fold(0, |m, (i, _)| m | 1 << i)
    }

    /// Adds one quantum to `out`. `bpm` is the tempo of the music, if any plays.
    pub fn render(&mut self, out: &mut [Frame; QUANTUM], bpm: Option<f64>, sinc: &Sinc) {
        if self.voices.iter().chain(&self.leaving).all(|v| !v.playing) {
            return;
        }
        for o in out.iter_mut() {
            let level = self.level.tick();
            for v in self.voices.iter_mut().chain(&mut self.leaving) {
                if v.playing {
                    let x = v.tick(bpm, self.out_rate, sinc);
                    *o = [o[0] + x[0] * level, o[1] + x[1] * level];
                }
            }
        }
        for (v, done) in self.leaving.iter_mut().zip(&mut self.done) {
            if !v.playing && v.sample.is_some() && done.is_none() {
                *done = v.sample.take();
            }
        }
    }
}

impl Voice {
    fn start(&mut self) {
        self.pos = 0.0;
        self.playing = true;
        self.fading = 0;
        self.again = false;
    }

    fn stop(&mut self) {
        self.again = false;
        if self.playing && self.fading == 0 {
            self.fading = FADE;
        }
    }

    fn tick(&mut self, bpm: Option<f64>, out_rate: f64, sinc: &Sinc) -> Frame {
        let Some(s) = &self.sample else {
            self.playing = false;
            return [0.0; 2];
        };
        let length = s.audio.frames() as f64;
        // A loop within a third of the tempo follows it; others keep their own.
        let stretch = match (s.bpm, bpm) {
            (Some(own), Some(now)) if own > 0.0 && (0.67..1.5).contains(&(now / own)) => now / own,
            _ => 1.0,
        };
        let step = s.audio.sample_rate() / out_rate * stretch;
        let x = finite(sinc.read(s.audio.samples(), self.pos, step));
        let mut gain = if s.gain_db.is_nan() { 1.0 } else { db_to_gain(s.gain_db.clamp(-40.0, 12.0)) };
        self.pos += step;
        if self.pos >= length {
            if s.mode == SampleMode::Loop && length > 1.0 {
                self.pos %= length;
            } else {
                self.playing = false;
            }
        }
        if self.fading > 0 {
            gain *= self.fading as f32 / FADE as f32;
            self.fading -= 1;
            if self.fading == 0 {
                self.playing = false;
                if self.again {
                    self.start();
                }
            }
        }
        [x[0] * gain, x[1] * gain]
    }
}
