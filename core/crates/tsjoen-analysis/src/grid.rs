//! Fits a beatgrid to the audio, starting from roughly known beats.
use crate::{onset::Onsets, pulse};
use tsjoen_core::Beatgrid;

/// Systematic delay of `Onsets::near`, in ms, measured on synthetic kicks.
const BIAS_MS: f64 = 0.4;
/// A first downbeat up to this far before the start of the track is still the first one, in ms.
const BEFORE_START_MS: f64 = 5.0;
/// Beats between the anchors of a dynamic grid.
const ANCHOR_EVERY: usize = 8;

#[derive(Debug, Clone)]
pub struct GridFit {
    pub grid: Beatgrid,
    /// Average tempo in BPM.
    pub bpm: f64,
    /// Share of beats that have an onset close to the grid, 0 to 1.
    pub confidence: f64,
}

/// A straight line `time = start + period * beat`, in ms.
#[derive(Debug, Clone, Copy)]
struct Line {
    start: f64,
    period: f64,
}

impl Line {
    fn at(self, beat: f64) -> f64 {
        self.start + self.period * beat
    }
}

/// A constant tempo needs at least this share of the track in time with itself...
const STEADY: f64 = 0.7;
/// ...and with this share there is no doubt, even if the sounds change along the way.
const CERTAIN: f64 = 0.94;
/// ...and a beat that rises at least this far above the rest of the rhythm.
const CONTRAST: f64 = 1.22;

/// Fits a grid. `beats` and `bars` are times in seconds from another analysis and may be rough
/// or empty. Returns `None` when there is no usable pulse.
pub fn fit_grid(onsets: &Onsets, beats: &[f64], bars: &[f64], sample_rate: u32) -> Option<GridFit> {
    let length = onsets.all.len() as f64;
    let sr = f64::from(sample_rate);
    let rough: Vec<f64> = beats.iter().map(|b| b * 1000.0).collect();
    let hinted = from_beats(beats);

    // The other analysis usually knows the tempo; if that leads nowhere, our own search may.
    let hinted_pulse = hinted.and_then(|l| pulse::find(onsets, l.period, &rough));
    let clear = |p: &pulse::Pulse| p.steady >= STEADY && p.contrast >= CONTRAST;
    let straight = hinted_pulse
        .filter(clear)
        .or_else(|| from_audio(onsets).and_then(|l| pulse::find(onsets, l.period, &rough)).filter(clear))
        .or(hinted_pulse);
    let mut followed = None;
    if let Some(p) = straight {
        let mut line = Line { start: p.start, period: p.period };
        // Only a clear pulse says something about kicks between the beats.
        if clear(&p) {
            line = fix_octave(onsets, line, length);
        }
        let last = ((length - line.start) / line.period).max(16.0);
        if let Some(f) = pulse::follow(onsets, &[(-1.0, line.at(-1.0)), (last, line.at(last))], &rough) {
            let (quality, share) = f.quality();
            // Only a track that stays on the line from start to end has one tempo: an edit near
            // the end moves every beat after it.
            if clear(&p) && (p.steady >= CERTAIN || f.is_straight(9.0)) {
                return constant_grid(onsets, line, p.steady, bars, sr);
            }
            // A clear rhythm that wanders, as on vinyl, or jumps, as at an edit. With jumps all
            // over the place it is a band, not an edit.
            if quality >= 0.62
                && share >= 0.5
                && f.jumps * 24 <= f.shifts.len() + 24
                && f.strained() < 0.12
                && f.missed < 0.2
            {
                followed = Some(f.anchors);
            }
        }
        if clear(&p) && followed.is_none() {
            return constant_grid(onsets, line, p.steady, bars, sr);
        }
    }

    // The tempo moves. Follow the beats of the other analysis as well, and keep what fits best.
    let guide = hinted.or_else(|| from_audio(onsets))?;
    // Off-beat drums are common in live music, so a tempo from the other analysis is not doubled.
    let start = if hinted.is_some() { guide } else { fix_octave(onsets, guide, length) };
    let fitted = refine(onsets, start, length);
    let tracked = track(onsets, beats, fitted.line, length);
    // Without a guide, a straight line that clearly fits beats following every onset.
    if followed.is_none() && beats.len() < 64 && fitted.on_beat >= STEADY {
        return constant_grid(onsets, fitted.line, fitted.on_beat, bars, sr);
    }
    let base = anchors(&tracked);
    let mut candidates: Vec<Vec<(f64, f64)>> = followed.into_iter().collect();
    if base.len() >= 3 {
        if let Some(f) = pulse::follow(onsets, &base, &rough).filter(|f| f.quality().0 >= 0.45) {
            candidates.push(f.anchors);
        }
        let mut settled = base;
        pulse::settle(onsets, &mut settled);
        candidates.push(settled);
    }
    let best = candidates.into_iter().map(|c| (pulse::sharpness(onsets, &c), c)).max_by(|a, b| a.0.total_cmp(&b.0));
    match best {
        Some((sharp, points)) => dynamic_grid(onsets, points, (sharp - 1.0) / 0.6, bars, sr),
        None => constant_grid(onsets, fitted.line, fitted.on_beat, bars, sr),
    }
}

/// Turns followed beats `(beat, ms)` into a grid.
fn dynamic_grid(onsets: &Onsets, mut fit: Vec<(f64, f64)>, quality: f64, bars: &[f64], sr: f64) -> Option<GridFit> {
    fit.dedup_by(|b, a| b.1 <= a.1 + 100.0);
    if fit.len() < 3 {
        return None;
    }
    let to_sample = |ms: f64| (ms - BIAS_MS) * sr / 1000.0;
    let (first, before, last) = (fit[0], fit[fit.len() - 2], fit[fit.len() - 1]);
    let offset = downbeat(bars, onsets, |ms| nearest_beat(&fit, ms), |b| time_of(&fit, b));
    let last_bpm = 60_000.0 * (last.0 - before.0) / (last.1 - before.1);
    let bpm = 60_000.0 * (last.0 - first.0) / (last.1 - first.1);
    let points: Vec<_> = fit.iter().map(|(b, ms)| (to_sample(*ms), b - offset)).collect();
    let grid = Beatgrid::dynamic(sr, &points, last_bpm)?;
    Some(GridFit { grid, bpm, confidence: quality.clamp(0.0, 1.0) })
}

/// Turns a straight line into a grid, on a round tempo if the audio allows it.
fn constant_grid(onsets: &Onsets, mut line: Line, confidence: f64, bars: &[f64], sr: f64) -> Option<GridFit> {
    let length = onsets.all.len() as f64;
    let count = (length / line.period).max(1.0);
    let mut bpm = 60_000.0 / line.period;
    // Most music is made on whole BPM values. Take one when the beats stay where they are, and
    // when the audio is just as sharp with it.
    let round = (bpm * 2.0).round() / 2.0;
    let snapped = 60_000.0 / round;
    let moved = (snapped - line.period).abs() * count / 2.0;
    let sharp = |l: Line| {
        let beats: Vec<f64> = (0..count as usize).step_by(4).map(|b| l.at(b as f64)).collect();
        pulse::place(onsets, l.period, &beats)
    };
    let (start, was) = sharp(line);
    let (round_start, now) = sharp(Line { start: line.at(count / 2.0) - snapped * (count / 2.0), period: snapped });
    let first = if moved < 4.0 || (moved < 10.0 && now >= was * 0.95) {
        bpm = round;
        line = Line { start: round_start, period: snapped };
        round_start
    } else {
        line.start = start;
        start
    };
    let offset = downbeat(bars, onsets, |ms| (ms - first) / line.period, |b| line.at(b));
    // Beat 0 is the first downbeat in the track.
    let bar = line.period * 4.0;
    let first = line.at(offset).rem_euclid(bar);
    // A track cut on its first kick may measure as a hair before its start.
    let first = if bar - first < BEFORE_START_MS { first - bar } else { first };
    let grid = Beatgrid::constant(sr, (first - BIAS_MS) * sr / 1000.0, bpm)?;
    Some(GridFit { grid, bpm, confidence })
}

/// Numbers rough beats by their spacing and fits a line through them.
fn from_beats(beats: &[f64]) -> Option<Line> {
    let numbered = number(beats)?;
    regress(&numbered.iter().map(|(b, ms)| (*b, *ms, 1.0)).collect::<Vec<_>>())
}

/// Gives each beat time its beat number, allowing for missed beats. Returns `(beat, ms)`.
fn number(beats: &[f64]) -> Option<Vec<(f64, f64)>> {
    if beats.len() < 8 {
        return None;
    }
    let mut gaps: Vec<f64> = beats.windows(2).map(|w| w[1] - w[0]).filter(|g| *g > 0.2).collect();
    gaps.sort_by(f64::total_cmp);
    let typical = *gaps.get(gaps.len() / 2)?;
    let mut n = 0.0;
    let mut out = vec![(0.0, beats[0] * 1000.0)];
    for w in beats.windows(2) {
        let step = ((w[1] - w[0]) / typical).round();
        if step >= 1.0 {
            n += step;
            out.push((n, w[1] * 1000.0));
        }
    }
    Some(out)
}

/// Finds a tempo without help: autocorrelation of the onset strength, with a gentle preference
/// for 120 BPM (after Ellis, "Beat Tracking by Dynamic Programming", JNMR 2007), then the best
/// phase.
fn from_audio(onsets: &Onsets) -> Option<Line> {
    // 5 ms steps are enough here.
    let env: Vec<f32> = onsets.all.chunks(5).map(|c| c.iter().sum::<f32>()).collect();
    if env.len() < 2000 || env.iter().all(|v| *v < 0.5) {
        return None;
    }
    let mean = env.iter().sum::<f32>() / env.len() as f32;
    let score = |lag: usize| -> f64 {
        let r: f32 = env.iter().zip(&env[lag..]).map(|(a, b)| (a - mean) * (b - mean)).sum();
        let octaves = (lag as f64 * 5.0 / 500.0).log2();
        f64::from(r) / (env.len() - lag) as f64 * (-0.5 * (octaves / 0.9).powi(2)).exp()
    };
    let lag = (60..=200).max_by(|a, b| score(*a).total_cmp(&score(*b)))?;
    // Longer lags pin the period down more precisely.
    let mut period = lag as f64 * 5.0;
    for multiple in [4.0, 16.0, 64.0] {
        let centre = (period * multiple / 5.0).round() as usize;
        if centre + 4 >= env.len() / 2 {
            break;
        }
        let best = (centre - 3..=centre + 3).max_by(|a, b| {
            let s = |lag: usize| -> f32 { env.iter().zip(&env[lag..]).map(|(a, b)| a * b).sum() };
            s(*a).total_cmp(&s(*b))
        })?;
        period = best as f64 * 5.0 / multiple;
    }
    let comb = |start: usize| -> f32 {
        (0..)
            .map(|b| (start as f64 + f64::from(b) * period) as usize)
            .take_while(|i| *i < onsets.all.len())
            .map(|i| onsets.all[i] + onsets.low[i])
            .sum()
    };
    let start = (0..period as usize).max_by(|a, b| comb(*a).total_cmp(&comb(*b)))?;
    Some(Line { start: start as f64, period })
}

/// Doubles the tempo when there are equally strong kicks between the beats, and halves
/// impossible tempos.
fn fix_octave(onsets: &Onsets, mut line: Line, length: f64) -> Line {
    let kicks = |shift: f64| -> f64 {
        let n = (length / line.period) as usize;
        let sum: f32 = (0..n)
            .filter_map(|b| {
                let t = line.at(b as f64 + shift).max(0.0) as usize;
                onsets.low.get(t.saturating_sub(15)..t + 15)
            })
            .map(|w| w.iter().copied().fold(0.0, f32::max))
            .sum();
        f64::from(sum) / n.max(1) as f64
    };
    let bpm = 60_000.0 / line.period;
    if bpm < 100.0 && bpm * 2.0 <= 180.0 {
        let (on, between) = (kicks(0.0), kicks(0.5));
        if between > 0.6 * on && between > 0.5 {
            line.period /= 2.0;
        }
    } else if bpm > 205.0 {
        line.period *= 2.0;
    }
    line
}

/// Looks for an onset near every predicted beat. Returns `(beat, ms, weight)`.
fn collect(
    onsets: &Onsets,
    predict: impl Fn(f64) -> f64,
    line: Line,
    length: f64,
    radius: f64,
) -> Vec<(f64, f64, f64)> {
    let first = (-line.start / line.period).ceil() as i64;
    let last = ((length - line.start) / line.period) as i64;
    (first..=last)
        .filter_map(|b| {
            let (ms, strength) = onsets.near(predict(b as f64), radius)?;
            Some((b as f64, ms, f64::from(strength)))
        })
        .collect()
}

/// Weighted least squares with Huber weights, so off-beat onsets hardly count.
fn regress(points: &[(f64, f64, f64)]) -> Option<Line> {
    if points.len() < 8 {
        return None;
    }
    let mut line: Option<Line> = None;
    for _ in 0..12 {
        let (mut sw, mut sx, mut sy) = (0.0, 0.0, 0.0);
        let weight = |p: &(f64, f64, f64)| {
            let e = line.map_or(0.0, |l| (p.1 - l.at(p.0)).abs());
            p.2 * (3.0 / e.max(3.0))
        };
        for p in points {
            let w = weight(p);
            sw += w;
            sx += w * p.0;
            sy += w * p.1;
        }
        let (mx, my) = (sx / sw, sy / sw);
        let (mut num, mut den) = (0.0, 0.0);
        for p in points {
            let w = weight(p);
            num += w * (p.0 - mx) * (p.1 - my);
            den += w * (p.0 - mx).powi(2);
        }
        let period = num / den;
        if !(period > 100.0 && period < 2000.0) {
            return None;
        }
        line = Some(Line { start: my - period * mx, period });
    }
    line
}

struct Fitted {
    line: Line,
    /// Share of clear beats that sit on the line, 0 to 1.
    on_beat: f64,
}

/// Follows the onsets from a first guess, first generously and then strictly.
fn refine(onsets: &Onsets, guess: Line, length: f64) -> Fitted {
    let mut line = guess;
    for radius in [40.0, 25.0, 12.0] {
        let points = collect(onsets, |b| line.at(b), line, length, radius);
        line = regress(&points).unwrap_or(line);
    }
    Fitted { line, on_beat: on_beat(onsets, line, length) }
}

/// Soft attacks, like pads in a breakdown, start late without the tempo moving, so only beats
/// about as strong as the kicks count.
fn on_beat(onsets: &Onsets, line: Line, length: f64) -> f64 {
    let mut points = collect(onsets, |b| line.at(b), line, length, 45.0);
    points.sort_by(|a, b| b.2.total_cmp(&a.2));
    let Some(strong) = points.get(points.len() / 5).map(|p| p.2 * 0.6) else {
        return 0.0;
    };
    let clear: Vec<_> = points.iter().take_while(|p| p.2 >= strong).collect();
    let on = clear.iter().filter(|p| (p.1 - line.at(p.0)).abs() < 6.0).count();
    on as f64 / clear.len().max(1) as f64
}

/// Follows the beats one by one, for tracks whose tempo moves.
fn track(onsets: &Onsets, beats: &[f64], line: Line, length: f64) -> Vec<(f64, f64, f64)> {
    // Rough beats are the best guide, if their tempo agrees with the line.
    let guide: Vec<(f64, f64)> = number(beats)
        .filter(|n| {
            let (a, b) = (n[0], n[n.len() - 1]);
            let period = (b.1 - a.1) / (b.0 - a.0).max(1.0);
            (period / line.period - 1.0).abs() < 0.2
        })
        .unwrap_or_default();
    if guide.len() > 16 {
        return guide.iter().filter_map(|(b, ms)| onsets.near(*ms, 30.0).map(|(t, s)| (*b, t, f64::from(s)))).collect();
    }
    // Otherwise walk forward with a slowly adapting period.
    let mut out = vec![];
    let (mut t, mut period, mut b) = (line.start.max(0.0), line.period, 0.0);
    while t < length {
        if let Some((ms, s)) = onsets.near(t, 35.0) {
            out.push((b, ms, f64::from(s)));
            period += (ms - t) * 0.08;
            t += (ms - t) * 0.5;
        }
        period = period.clamp(line.period * 0.8, line.period * 1.25);
        t += period;
        b += 1.0;
    }
    out
}

/// Reduces tracked beats to anchors `(beat, ms)` by local straight-line fits.
fn anchors(points: &[(f64, f64, f64)]) -> Vec<(f64, f64)> {
    let last = points.last().map_or(0.0, |p| p.0);
    let mut out: Vec<(f64, f64)> = vec![];
    let mut b = 0.0;
    while b <= last {
        let half = ANCHOR_EVERY as f64;
        let local: Vec<_> = points.iter().filter(|p| (p.0 - b).abs() <= half).copied().collect();
        if let Some(l) = regress(&local) {
            let t = l.at(b);
            if out.last().is_none_or(|p| t > p.1 + 100.0) {
                out.push((b, t));
            }
        }
        b += ANCHOR_EVERY as f64;
    }
    out
}

/// Beat number at a time, along anchors.
fn nearest_beat(anchors: &[(f64, f64)], ms: f64) -> f64 {
    let i = anchors.partition_point(|a| a.1 <= ms).clamp(1, anchors.len() - 1);
    let (a, b) = (anchors[i - 1], anchors[i]);
    a.0 + (ms - a.1) * (b.0 - a.0) / (b.1 - a.1)
}

/// Time in ms of a beat number, along anchors.
fn time_of(anchors: &[(f64, f64)], beat: f64) -> f64 {
    let i = anchors.partition_point(|a| a.0 <= beat).clamp(1, anchors.len() - 1);
    let (a, b) = (anchors[i - 1], anchors[i]);
    a.1 + (beat - a.0) * (b.1 - a.1) / (b.0 - a.0)
}

/// Which beat (0 to 3) starts the bar. The other analysis votes; without it, the beat with the
/// strongest kicks wins.
fn downbeat(bars: &[f64], onsets: &Onsets, beat_at: impl Fn(f64) -> f64, time_at: impl Fn(f64) -> f64) -> f64 {
    let mut votes = [0.0f64; 4];
    for b in bars {
        let beat = beat_at(b * 1000.0);
        if (beat - beat.round()).abs() < 0.25 {
            votes[(beat.round() as i64).rem_euclid(4) as usize] += 1.0;
        }
    }
    if bars.len() < 4 {
        for b in 0..2000 {
            let t = time_at(f64::from(b));
            if t >= onsets.low.len() as f64 {
                break;
            }
            if t >= 0.0 {
                let w = &onsets.low[(t as usize).saturating_sub(10)..(t as usize + 10).min(onsets.low.len())];
                votes[b as usize % 4] += f64::from(w.iter().copied().fold(0.0, f32::max));
            }
        }
    }
    (0..4).max_by(|a, b| votes[*a].total_cmp(&votes[*b])).unwrap_or(0) as f64
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("grid/tests.rs");
}
