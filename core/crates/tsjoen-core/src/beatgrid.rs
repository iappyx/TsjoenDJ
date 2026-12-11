//! Beatgrids: the mapping between source samples and musical beats.
//!
//! Units: *samples* are frames in the source track at its native sample rate (`f64`, because
//! beats rarely land on whole frames). *Beats* count from the first downbeat, so beat 0, 4, 8…
//! start a bar.
use serde::{Deserialize, Serialize};

/// Beats in a bar. Tsjoen DJ assumes 4/4, like nearly all DJ music.
pub const BEATS_PER_BAR: f64 = 4.0;

/// A point where the tempo is known. The tempo holds until the next anchor.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct Anchor {
    /// Position in source samples.
    pub sample: f64,
    /// Beat number at that position.
    pub beat: f64,
    /// Tempo from here on, in beats per minute.
    pub bpm: f64,
}

/// A constant grid has one anchor; a dynamic grid has several.
///
/// A grid read from a file or a message is checked like a new one, so a damaged set log can
/// never hand the audio thread a grid without anchors or with a tempo that is not a number.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(try_from = "Stored")]
pub struct Beatgrid {
    sample_rate: f64,
    anchors: Vec<Anchor>,
}

/// A grid as it is stored, before it is checked. Same fields in the same order, so the stored
/// form does not change.
#[derive(Deserialize)]
struct Stored {
    sample_rate: f64,
    anchors: Vec<Anchor>,
}

/// Samples and beats both go up from each anchor to the next, as the lookups assume.
fn in_order(anchors: &[Anchor]) -> bool {
    anchors.windows(2).all(|w| w[1].sample > w[0].sample && w[1].beat > w[0].beat)
}

impl TryFrom<Stored> for Beatgrid {
    type Error = &'static str;

    /// Accepts exactly what [`Beatgrid::dynamic`] can make.
    fn try_from(g: Stored) -> Result<Self, Self::Error> {
        let ok = |x: f64| x.is_finite() && x > 0.0;
        let anchors_ok = g.anchors.iter().all(|a| ok(a.bpm) && a.sample.is_finite() && a.beat.is_finite());
        if g.anchors.is_empty() || !ok(g.sample_rate) || !anchors_ok || !in_order(&g.anchors) {
            return Err("this beatgrid is damaged");
        }
        Ok(Self { sample_rate: g.sample_rate, anchors: g.anchors })
    }
}

impl Beatgrid {
    /// A grid with one tempo. `first_downbeat` is in source samples.
    /// Returns `None` if the tempo or sample rate is not a positive finite number.
    pub fn constant(sample_rate: f64, first_downbeat: f64, bpm: f64) -> Option<Self> {
        Self::dynamic(sample_rate, &[(first_downbeat, 0.0)], bpm)
    }

    /// A grid through `(sample, beat)` points, both strictly increasing. `last_bpm` is the tempo
    /// after the final point; between points the tempo follows from their distance.
    pub fn dynamic(sample_rate: f64, points: &[(f64, f64)], last_bpm: f64) -> Option<Self> {
        let ok = |x: f64| x.is_finite() && x > 0.0;
        if points.is_empty() || !ok(sample_rate) || !ok(last_bpm) {
            return None;
        }
        let mut anchors = Vec::with_capacity(points.len());
        for (i, &(sample, beat)) in points.iter().enumerate() {
            let bpm = match points.get(i + 1) {
                Some(&(s2, b2)) => (b2 - beat) / (s2 - sample) * sample_rate * 60.0,
                None => last_bpm,
            };
            if !ok(bpm) || !sample.is_finite() || !beat.is_finite() {
                return None;
            }
            anchors.push(Anchor { sample, beat, bpm });
        }
        in_order(&anchors).then_some(Self { sample_rate, anchors })
    }

    pub fn sample_rate(&self) -> f64 {
        self.sample_rate
    }

    pub fn anchors(&self) -> &[Anchor] {
        &self.anchors
    }

    pub fn is_constant(&self) -> bool {
        self.anchors.len() == 1
    }

    /// The anchor that governs the last position for which `before` holds.
    fn anchor(&self, before: impl Fn(&Anchor) -> bool) -> Anchor {
        let i = self.anchors.partition_point(before).saturating_sub(1);
        self.anchors[i]
    }

    /// Source samples per beat at `sample`.
    pub fn samples_per_beat(&self, sample: f64) -> f64 {
        self.sample_rate * 60.0 / self.bpm_at(sample)
    }

    /// Tempo in BPM at a source sample position (before any pitch-fader change).
    pub fn bpm_at(&self, sample: f64) -> f64 {
        self.anchor(|a| a.sample <= sample).bpm
    }

    /// Beat number at a source sample position. Negative before the first downbeat.
    pub fn beat_at(&self, sample: f64) -> f64 {
        let a = self.anchor(|a| a.sample <= sample);
        a.beat + (sample - a.sample) * a.bpm / (self.sample_rate * 60.0)
    }

    /// Source sample position of a beat number.
    pub fn sample_at(&self, beat: f64) -> f64 {
        let a = self.anchor(|a| a.beat <= beat);
        a.sample + (beat - a.beat) * self.sample_rate * 60.0 / a.bpm
    }

    /// Position, in source samples, of the beat nearest to `sample`.
    pub fn nearest_beat(&self, sample: f64) -> f64 {
        self.sample_at(self.beat_at(sample).round())
    }

    /// Start of the next bar strictly after `sample`, in source samples.
    pub fn next_bar(&self, sample: f64) -> f64 {
        self.next_phrase(sample, 1)
    }

    /// Start of the next group of `bars` bars strictly after `sample`, in source samples.
    pub fn next_phrase(&self, sample: f64, bars: u32) -> f64 {
        let len = BEATS_PER_BAR * f64::from(bars.max(1));
        // The epsilon keeps a position that sits on a boundary from finding itself.
        self.sample_at(((self.beat_at(sample) + 1e-6) / len).floor().mul_add(len, len))
    }
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("beatgrid/tests.rs");
}
