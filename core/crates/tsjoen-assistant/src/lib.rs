//! Which track goes well after which, and why.
//!
//! Every judgement is a sum of plain musical criteria between 0 and 1, so each suggestion can
//! explain itself.
mod route;
mod set;

pub use route::{bridges, plan, steps_between};
pub use set::{Fit, Link, link};
use tsjoen_core::{Key, Mode};

/// What the assistant knows about a track.
#[derive(Debug, Clone, PartialEq)]
pub struct Mixable {
    pub id: i64,
    pub bpm: f64,
    pub key: Option<Key>,
    /// 1 to 10.
    pub energy: u8,
    /// Bars before the first full section, where another track can still play on top.
    pub intro_bars: f32,
    /// Bars after the last full section.
    pub outro_bars: f32,
    /// Vocals in the first and in the last 16 bars.
    pub vocal_start: bool,
    pub vocal_end: bool,
    pub artist: String,
    pub genre: String,
}

/// Where the set should go.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Direction {
    Down,
    #[default]
    Hold,
    Up,
}

/// How much each criterion counts.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Weights {
    pub key: f32,
    pub tempo: f32,
    pub energy: f32,
    pub phrase: f32,
    pub vocals: f32,
    pub style: f32,
}

impl Default for Weights {
    fn default() -> Self {
        Self { key: 3.0, tempo: 3.0, energy: 1.5, phrase: 1.0, vocals: 1.0, style: 1.0 }
    }
}

/// One suggestion: 0 to 1, and the reasons in the order a DJ would give them.
#[derive(Debug, Clone, PartialEq)]
pub struct Suggestion {
    pub id: i64,
    pub score: f32,
    pub reasons: Vec<String>,
}

/// Tempo change that makes `to` match `from`, as a factor. Half and double time count as equal.
fn stretch(from: f64, to: f64) -> f64 {
    let r = from / to;
    [r, r * 2.0, r / 2.0].into_iter().min_by(|a, b| a.ln().abs().total_cmp(&b.ln().abs())).unwrap_or(r)
}

/// How well two keys follow each other, 0 to 1, and what to call the move.
fn key_move(from: Key, to: Key) -> (f32, &'static str) {
    let d = (i16::from(to.wheel_number()) - i16::from(from.wheel_number())).rem_euclid(12);
    match (d, from.mode == to.mode) {
        (0, true) => (1.0, "same key"),
        (0, false) => (0.9, if to.mode == Mode::Major { "opens up to major" } else { "darkens to minor" }),
        (1, true) => (0.95, "one up the wheel"),
        (11, true) => (0.92, "one down the wheel"),
        (2, true) => (0.62, "energy boost"),
        (7, true) => (0.55, "lifts a semitone"),
        (1 | 11, false) => (0.55, "related key"),
        (10, true) => (0.4, "steps back"),
        _ => (0.08, "keys clash"),
    }
}

/// Largest tempo change that still sounds natural.
const MAX_STRETCH: f64 = 0.09;

/// The parts of a judgement, so that scoring thousands of tracks does not build any text.
struct Parts {
    stretch: f64,
    tempo: f32,
    key: Option<(f32, &'static str)>,
    energy: f32,
    phrase: f32,
    vocals: f32,
    style: f32,
}

impl Parts {
    /// `None` when the tempos are too far apart to mix.
    fn new(a: &Mixable, b: &Mixable, direction: Direction) -> Option<Self> {
        let stretch = stretch(a.bpm, b.bpm);
        if !stretch.is_finite() || (stretch - 1.0).abs() > MAX_STRETCH {
            return None;
        }
        let want = match direction {
            Direction::Down => -1.5,
            Direction::Hold => 0.0,
            Direction::Up => 1.5,
        };
        let change = f32::from(b.energy) - f32::from(a.energy);
        let room = a.outro_bars.max(8.0).min(b.intro_bars);
        let same = |x: &str, y: &str| !x.is_empty() && x.eq_ignore_ascii_case(y);
        Some(Self {
            stretch,
            tempo: (-((stretch - 1.0) / 0.035).powi(2)).exp() as f32,
            key: a.key.zip(b.key).map(|(x, y)| key_move(x, y)),
            energy: (1.0 - (change - want).abs() / 4.0).max(0.0),
            phrase: (room / 16.0).clamp(0.0, 1.0),
            vocals: if a.vocal_end && b.vocal_start { 0.0 } else { 1.0 },
            style: match (same(&a.artist, &b.artist), same(&a.genre, &b.genre)) {
                (true, _) => 0.2,
                (false, true) => 1.0,
                (false, false) => 0.55,
            },
        })
    }

    fn score(&self, w: &Weights) -> f32 {
        // Without a key, half marks: it may fit, nobody knows.
        let key = self.key.map_or(0.5, |k| k.0);
        let sum = key * w.key
            + self.tempo * w.tempo
            + self.energy * w.energy
            + self.phrase * w.phrase
            + self.vocals * w.vocals
            + self.style * w.style;
        let total = w.key + w.tempo + w.energy + w.phrase + w.vocals + w.style;
        // A clash of keys or a big tempo jump cannot be made up for by the rest.
        sum / total.max(1e-6) * (0.35 + 0.65 * key.min(self.tempo).powf(0.5))
    }

    fn reasons(&self, a: &Mixable, b: &Mixable) -> Vec<String> {
        let mut out = vec![];
        if let (Some(x), Some(y), Some((_, name))) = (a.key, b.key, self.key) {
            out.push(if x == y {
                format!("{} · {name}", x.code())
            } else {
                format!("{} → {} · {name}", x.code(), y.code())
            });
        }
        let percent = (self.stretch - 1.0) * 100.0;
        out.push(if percent.abs() < 0.05 { "same tempo".into() } else { format!("{percent:+.1} % tempo") });
        match i16::from(b.energy) - i16::from(a.energy) {
            0 => {}
            d => out.push(format!("energy {d:+}")),
        }
        if b.intro_bars >= 8.0 {
            out.push(format!("{:.0}-bar intro", b.intro_bars));
        }
        if self.vocals == 0.0 {
            out.push("vocals may overlap".into());
        }
        out
    }
}

/// Score of playing `b` after `a` as a step on a route, with its reasons; `None` when they
/// cannot be mixed.
pub fn judge(a: &Mixable, b: &Mixable, weights: &Weights) -> Option<(f32, Vec<String>)> {
    let p = Parts::new(a, b, Direction::Hold)?;
    Some((p.score(weights), p.reasons(a, b)))
}

/// Score of playing `b` after `a`, 0 when they cannot be mixed.
pub fn score(a: &Mixable, b: &Mixable, direction: Direction, weights: &Weights) -> f32 {
    Parts::new(a, b, direction).map_or(0.0, |p| p.score(weights))
}

/// The best `count` tracks to play after `from`, best first. `skip` are ids not to suggest, such
/// as tracks that were played already.
pub fn suggest(
    from: &Mixable,
    library: &[Mixable],
    direction: Direction,
    weights: &Weights,
    skip: &[i64],
    count: usize,
) -> Vec<Suggestion> {
    let mut best: Vec<(f32, &Mixable, Parts)> = library
        .iter()
        .filter(|t| t.id != from.id && !skip.contains(&t.id))
        .filter_map(|t| {
            let p = Parts::new(from, t, direction)?;
            Some((p.score(weights), t, p))
        })
        .collect();
    best.sort_by(|a, b| b.0.total_cmp(&a.0).then(a.1.id.cmp(&b.1.id)));
    best.into_iter()
        .take(count)
        .map(|(score, t, p)| Suggestion { id: t.id, score, reasons: p.reasons(from, t) })
        .collect()
}

#[cfg(all(test, tsjoen_tests))]
pub(crate) mod tests {
    include!("tests.rs");
}
