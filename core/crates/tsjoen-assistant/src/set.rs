//! How the tracks of a planned set follow one another, pair by pair.
use crate::{Direction, MAX_STRETCH, Mixable, Parts, Weights, key_move, stretch};

/// How well one track follows another in a set.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Fit {
    /// Mixes without a second thought.
    Good,
    /// Can be done, with care.
    Fair,
    /// Does not mix as it stands.
    Clash,
}

/// One change in a set: how it fits, why, and how long the mix may take.
#[derive(Debug, Clone, PartialEq)]
pub struct Link {
    pub fit: Fit,
    /// 0 to 1, as in the suggestions.
    pub score: f32,
    /// What there is to say about the change, as in the suggestions.
    pub reasons: Vec<String>,
    /// What makes it doable rather than good, or a clash; empty when it fits.
    pub problems: Vec<String>,
    /// Seconds the two tracks may play together, at the tempo of `a`: the room the outro of
    /// `a` and the intro of `b` leave, 8 to 32 bars.
    pub mix_seconds: f64,
}

/// Largest tempo change that still counts as good; up to `MAX_STRETCH` is doable.
const EASY_STRETCH: f64 = 0.06;

/// How `b` follows `a` in a set.
pub fn link(a: &Mixable, b: &Mixable, weights: &Weights) -> Link {
    let bars = f64::from(a.outro_bars.max(8.0).min(b.intro_bars)).clamp(8.0, 32.0);
    let mix_seconds = if a.bpm > 0.0 { bars * 4.0 * 60.0 / a.bpm } else { 0.0 };
    let s = stretch(a.bpm, b.bpm);
    // As the DJ hears it: how much faster or slower the next track is.
    let percent = (1.0 / s - 1.0).abs() * 100.0;
    let mut problems = vec![];
    let mut fit = Fit::Good;
    let mut worse = |f: Fit, text: String| {
        if f == Fit::Clash || fit == Fit::Good {
            fit = f;
        }
        problems.push(text);
    };
    if !s.is_finite() || (s - 1.0).abs() > MAX_STRETCH {
        worse(Fit::Clash, format!("tempo jumps {percent:.1} %, more than a mix can bend"));
    } else if (s - 1.0).abs() > EASY_STRETCH {
        worse(Fit::Fair, format!("tempo changes {percent:.1} %"));
    }
    if let (Some(x), Some(y)) = (a.key, b.key) {
        let (k, name) = key_move(x, y);
        if k < 0.3 {
            worse(Fit::Clash, format!("{name}: {} → {}", x.code(), y.code()));
        } else if k < 0.7 {
            worse(
                Fit::Fair,
                format!("{} → {}: a {}", x.code(), y.code(), if name == "related key" { name } else { "bolder move" }),
            );
        }
    }
    if a.vocal_end && b.vocal_start {
        worse(Fit::Fair, "two voices at once".into());
    }
    if a.energy >= b.energy + 3 {
        worse(Fit::Fair, format!("energy drops from {} to {}", a.energy, b.energy));
    }
    let (score, reasons) =
        Parts::new(a, b, Direction::Hold).map_or((0.0, vec![]), |p| (p.score(weights), p.reasons(a, b)));
    Link { fit, score, reasons, problems, mix_seconds }
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("set/tests.rs");
}
