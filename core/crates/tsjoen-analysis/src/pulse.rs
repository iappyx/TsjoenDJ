//! Finds a constant tempo by looking at a whole track at once.
//!
//! Music made with a machine has one exact beat frequency, which stands out as a sharp line in
//! the spectrum of its onsets (a Fourier tempogram over the full length; Grosche and Müller,
//! "Extracting Predominant Local Pulse Information", IEEE TASLP 2011). Folding the onsets over
//! that period gives the average beat, and comparing parts of the track with it shows whether
//! the tempo really stands still. No single beat has to be found for this.
use crate::onset::Onsets;
use std::f64::consts::TAU;

/// Milliseconds per step of the coarse onset curve used for the spectrum.
const STEP: usize = 5;
/// Beats per part when checking for drift.
const PART: f64 = 32.0;

#[derive(Debug, Clone, Copy)]
pub struct Pulse {
    /// Time of a beat near the start, in ms.
    pub start: f64,
    /// Milliseconds per beat.
    pub period: f64,
    /// Share of the parts with a clear rhythm that are in time with the whole, 0 to 1.
    pub steady: f64,
    /// How far the beat rises above the rest of the folded rhythm; 1 is no pulse at all.
    pub contrast: f64,
}

/// Strength of a rhythm of `hz` beats per second and its subdivisions.
fn line_strength(env: &[f32], hz: f64) -> f64 {
    [(1.0, 1.0), (2.0, 0.7), (4.0, 0.5)]
        .iter()
        .map(|(harmonic, weight)| {
            let (sin, cos) = (TAU * hz * harmonic * STEP as f64 / 1000.0).sin_cos();
            let (mut c, mut s) = (1.0f64, 0.0f64);
            let (mut re, mut im) = (0.0, 0.0);
            for v in env {
                re += f64::from(*v) * c;
                im += f64::from(*v) * s;
                (c, s) = (c * cos - s * sin, s * cos + c * sin);
            }
            weight * re.hypot(im)
        })
        .sum()
}

/// Average onset strength per millisecond of the beat, over `from..to` ms.
fn fold(onsets: &[f32], from: f64, to: f64, period: f64) -> Vec<f64> {
    let bins = period.round() as usize;
    let mut sum = vec![0.0; bins];
    let mut count = vec![0.0; bins];
    for (i, v) in onsets.iter().enumerate().take(to as usize).skip(from as usize) {
        let k = ((i as f64 / period).fract() * bins as f64) as usize % bins;
        sum[k] += f64::from(*v);
        count[k] += 1.0;
    }
    sum.iter().zip(&count).map(|(s, c)| if *c > 0.0 { s / c } else { 0.0 }).collect()
}

/// Circular smoothing over `radius` bins to each side.
fn smooth(x: &[f64], radius: usize) -> Vec<f64> {
    let n = x.len();
    (0..n)
        .map(|i| (0..=2 * radius).map(|d| x[(i + n + d - radius) % n]).sum::<f64>() / (2 * radius + 1) as f64)
        .collect()
}

/// Shift in bins that brings `part` onto `whole`, and how well they then match (-1 to 1).
fn align(part: &[f64], whole: &[f64], reach: usize) -> (f64, f64) {
    let n = whole.len();
    let centred = |x: &[f64]| {
        let mean = x.iter().sum::<f64>() / n as f64;
        let c: Vec<f64> = x.iter().map(|v| v - mean).collect();
        let norm = c.iter().map(|v| v * v).sum::<f64>().sqrt();
        (c, norm)
    };
    let ((a, na), (b, nb)) = (centred(part), centred(whole));
    let reach = reach as i64;
    let score = |d: i64| -> f64 {
        let dot: f64 = (0..n).map(|i| a[(i as i64 + d).rem_euclid(n as i64) as usize] * b[i]).sum();
        dot / (na * nb).max(1e-12)
    };
    let Some((d, top)) = (-reach..=reach).map(|d| (d, score(d))).max_by(|x, y| x.1.total_cmp(&y.1)) else {
        return (0.0, 0.0);
    };
    // A parabola through the top finds the shift between two bins.
    let (left, right) = (score(d - 1), score(d + 1));
    let bend = left - 2.0 * top + right;
    let part = if bend < -1e-12 { (0.5 * (left - right) / bend).clamp(-0.5, 0.5) } else { 0.0 };
    (d as f64 + part, top)
}

/// Looks for a constant tempo near `near` (ms per beat). `beats` are rough beat times in ms that
/// tell beats from off-beats; they may be empty.
pub fn find(onsets: &Onsets, near: f64, beats: &[f64]) -> Option<Pulse> {
    let length = onsets.all.len() as f64;
    if !(200.0..2000.0).contains(&near) || length < near * 64.0 {
        return None;
    }
    let mut env: Vec<f32> = onsets.all.chunks(STEP).map(|c| c.iter().sum()).collect();
    let mean = env.iter().sum::<f32>() / env.len() as f32;
    for v in &mut env {
        *v -= mean;
    }
    // Some rhythms only show their tempo in the eighth notes, so those are searched as well.
    let candidates = [search(&env, near, length), search(&env, near / 2.0, length).map(|p| p * 2.0)];
    candidates
        .into_iter()
        .flatten()
        .filter_map(|period| check(onsets, period, beats))
        .max_by(|a, b| a.score().total_cmp(&b.score()))
}

impl Pulse {
    fn score(&self) -> f64 {
        self.steady * (self.contrast - 1.0)
    }
}

/// Strongest period within 4 % of `near`, in ms.
fn search(env: &[f32], near: f64, length: f64) -> Option<f64> {
    // A line is 1 / length wide; these steps cannot miss it.
    let centre = 1000.0 / near;
    let step = 250.0 / length;
    let steps = (centre * 0.04 / step).ceil() as i64;
    let mut best = (-steps..=steps)
        .map(|i| centre + i as f64 * step)
        .map(|hz| (hz, line_strength(env, hz)))
        .max_by(|a, b| a.1.total_cmp(&b.1))?;
    let mut width = step;
    for _ in 0..7 {
        width /= 2.0;
        for hz in [best.0 - width, best.0 + width] {
            let s = line_strength(env, hz);
            if s > best.1 {
                best = (hz, s);
            }
        }
    }
    Some(1000.0 / best.0)
}

/// Compares the parts of a track with the whole, at a given period. Their shifts show drift and
/// correct what is left of the period.
fn check(onsets: &Onsets, mut period: f64, beats: &[f64]) -> Option<Pulse> {
    let length = onsets.all.len() as f64;
    let mut steady = 0.0;
    for _ in 0..3 {
        let whole = smooth(&fold(&onsets.all, 0.0, length, period), 5);
        let parts = (length / (PART * period)) as usize;
        let mut shifts: Vec<(f64, f64, f64)> = (0..parts)
            .filter_map(|p| {
                let from = p as f64 * PART * period;
                let part = smooth(&fold(&onsets.all, from, from + PART * period, period), 5);
                let (shift, match_) = align(&part, &whole, (period / 4.0) as usize);
                (match_ > 0.35).then_some((p as f64, shift, match_))
            })
            .collect();
        if shifts.len() < 3 {
            return None;
        }
        let total: f64 = shifts.iter().map(|s| s.2).sum();
        let within: f64 = shifts.iter().filter(|s| s.1.abs() <= 9.0).map(|s| s.2).sum();
        steady = within / total * (shifts.len() as f64 / parts as f64 / 0.5).min(1.0);
        // Theil-Sen slope: the median is not moved by a few odd parts.
        shifts.retain(|s| s.1.abs() <= 25.0);
        let mut slopes: Vec<f64> = (0..shifts.len())
            .flat_map(|i| (i + 1..shifts.len()).map(move |j| (i, j)))
            .map(|(i, j)| (shifts[j].1 - shifts[i].1) / (shifts[j].0 - shifts[i].0))
            .collect();
        if slopes.is_empty() {
            break;
        }
        slopes.sort_by(f64::total_cmp);
        period += slopes[slopes.len() / 2] / PART;
    }
    let (start, contrast) = place(onsets, period, beats);
    Some(Pulse { start, period, steady, contrast })
}

/// Folds along a bending beat. `anchors` are `(beat, ms)`; the result has `bins` per beat.
fn fold_along(onsets: &[f32], anchors: &[(f64, f64)], from: f64, to: f64, bins: usize) -> Vec<f64> {
    let mut sum = vec![0.0; bins];
    let mut count = vec![0.0; bins];
    let mut i = 0;
    for (t, v) in onsets.iter().enumerate().take(to.max(0.0) as usize).skip(from.max(0.0) as usize) {
        let t = t as f64;
        while i + 2 < anchors.len() && t >= anchors[i + 1].1 {
            i += 1;
        }
        let (a, b) = (anchors[i], anchors[i + 1]);
        let beat = a.0 + (t - a.1) * (b.0 - a.0) / (b.1 - a.1);
        let k = (beat.rem_euclid(1.0) * bins as f64) as usize % bins;
        sum[k] += f64::from(*v);
        count[k] += 1.0;
    }
    sum.iter().zip(&count).map(|(s, c)| if *c > 0.0 { s / c } else { 0.0 }).collect()
}

/// Resolution of a folded bending beat, about 2 ms.
const BINS: usize = 240;

/// Beats between the points of a followed beat, and beats each point listens to.
const HOP: f64 = 8.0;
const WINDOW: f64 = 16.0;
/// What a sudden jump costs, in units of match. A jump must improve several parts to pay off, so
/// a break with only off-beat hats does not count as one.
const JUMP: f64 = 2.2;
/// Largest smooth change per point, in ms, and what each ms costs. A turntable moves by a few; an
/// edit of more than about 60 ms is cheaper as a jump.
const DRIFT: f64 = 26.0;
const SLIDE: f64 = 0.035;

/// A beat that was followed through the track.
#[derive(Debug, Clone)]
pub struct Followed {
    /// `(beat, ms)`, every eight beats.
    pub anchors: Vec<(f64, f64)>,
    /// How far each anchor had to move from where it was expected, in ms.
    pub shifts: Vec<f64>,
    /// How much the rhythm around each anchor looks like the rest of the track, 0 to 1.
    pub matches: Vec<f64>,
    /// Sudden jumps that stayed, as at an edit.
    pub jumps: usize,
    /// Share of the parts with a clear rhythm of their own that the path passes by.
    pub missed: f64,
}

impl Followed {
    /// Average match of the parts that have a rhythm, and their share of the track.
    pub fn quality(&self) -> (f64, f64) {
        let clear: Vec<f64> = self.matches.iter().copied().filter(|m| *m > 0.3).collect();
        let n = self.matches.len().max(1) as f64;
        (clear.iter().sum::<f64>() / clear.len().max(1) as f64, clear.len() as f64 / n)
    }

    /// True when the beat is where it was expected, at both ends and nearly everywhere between. A
    /// break without drums may look shifted, as long as the beat comes back to its place.
    pub fn is_straight(&self, ms: f64) -> bool {
        let clear: Vec<f64> =
            self.shifts.iter().zip(&self.matches).filter(|(_, m)| **m > 0.3).map(|(s, _)| *s).collect();
        let edge = (clear.len() / 7).max(3).min(clear.len());
        let most = |part: &[f64]| part.iter().filter(|s| s.abs() <= ms).count() * 5 >= part.len() * 3;
        !clear.is_empty() && self.within(ms) >= 0.8 && most(&clear[..edge]) && most(&clear[clear.len() - edge..])
    }

    /// Share of steps near the fastest change that can be followed. A turntable never gets there;
    /// a band whose tempo moves freely is there all the time, and is then not really followed.
    pub fn strained(&self) -> f64 {
        let fast = self.shifts.windows(2).filter(|w| (w[1] - w[0]).abs() > DRIFT * 0.75).count();
        fast as f64 / self.shifts.len().max(2) as f64
    }

    /// Share of the clear parts within `ms` of where they were expected.
    pub fn within(&self, ms: f64) -> f64 {
        let clear = || self.shifts.iter().zip(&self.matches).filter(|(_, m)| **m > 0.3);
        clear().filter(|(s, _)| s.abs() <= ms).count() as f64 / clear().count().max(1) as f64
    }
}

/// A folded rhythm without its average and with length 1, ready for comparing.
fn unit(x: &[f64]) -> Vec<f64> {
    let mean = x.iter().sum::<f64>() / x.len() as f64;
    let norm = x.iter().map(|v| (v - mean).powi(2)).sum::<f64>().sqrt().max(1e-9);
    x.iter().map(|v| (v - mean) / norm).collect()
}

/// Match of `part`, moved by every possible number of bins, with `whole`. Index `BINS / 2` is no
/// shift.
fn matches(part: &[f64], whole: &[f64]) -> Vec<f64> {
    (0..BINS).map(|d| (0..BINS).map(|i| part[(i + d + BINS / 2) % BINS] * whole[i]).sum::<f64>()).collect()
}

/// Follows the beat through a track by comparing its rhythm with itself.
///
/// `base` is roughly where the beats are, as `(beat, ms)`: a straight line or the beats of another
/// analysis. Every stretch of 16 beats is laid over the average rhythm of the track, and the
/// cheapest path through all possible shifts (Viterbi) gives a smooth curve that jumps only where
/// the music itself does, as at an edit. `hints` are rough beat times in ms that tell beats from
/// off-beats; they may be empty.
pub fn follow(onsets: &Onsets, base: &[(f64, f64)], hints: &[f64]) -> Option<Followed> {
    if base.len() < 2 {
        return None;
    }
    let length = onsets.all.len() as f64;
    let mix: Vec<f32> = onsets.all.iter().zip(&onsets.low).map(|(a, l)| a + l).collect();
    let time = |b: f64| {
        let i = base.partition_point(|a| a.0 <= b).clamp(1, base.len() - 1);
        let (x, y) = (base[i - 1], base[i]);
        x.1 + (b - x.0) * (y.1 - x.1) / (y.0 - x.0)
    };
    let mut beats = vec![];
    let mut b = (base[0].0 / HOP).floor() * HOP;
    while time(b) < length {
        if time(b) > -time(1.0).abs().max(1.0) {
            beats.push(b);
        }
        b += HOP;
    }
    if beats.len() < 6 {
        return None;
    }
    let per_beat: Vec<f64> = beats.iter().map(|b| (time(b + 4.0) - time(b - 4.0)) / 8.0).collect();
    let parts: Vec<Vec<f64>> = beats
        .iter()
        .map(|b| unit(&smooth(&fold_along(&mix, base, time(b - WINDOW / 2.0), time(b + WINDOW / 2.0), BINS), 3)))
        .collect();

    // The first pattern is the stretch that agrees best with its neighbours.
    let seed = (2..parts.len() - 2).max_by(|x, y| {
        let score = |i: usize| -> f64 {
            [i - 2, i + 2].iter().map(|j| matches(&parts[i], &parts[*j]).into_iter().fold(0.0, f64::max)).sum()
        };
        score(*x).total_cmp(&score(*y))
    })?;
    let mut path = vec![BINS / 2; parts.len()];
    let mut whole = parts[seed].clone();
    for round in 0..4 {
        if round == 1 {
            // From here on everything counts, at the places found so far.
            path = walk(&parts, &whole, &per_beat);
        }
        if round > 0 {
            let mut sum = vec![0.0; BINS];
            for (part, d) in parts.iter().zip(&path) {
                let weight = matches(part, &whole)[*d].max(0.0);
                for (i, s) in sum.iter_mut().enumerate() {
                    *s += weight * part[(i + d + BINS / 2) % BINS];
                }
            }
            whole = unit(&sum);
            path = walk(&parts, &whole, &per_beat);
        }
    }

    let mut shifts = vec![];
    let mut strength = vec![];
    let mut missed = 0usize;
    for ((part, d), ms) in parts.iter().zip(&path).zip(&per_beat) {
        let m = matches(part, &whole);
        let (l, t, r) = (m[(d + BINS - 1) % BINS], m[*d], m[(d + 1) % BINS]);
        let bend = l - 2.0 * t + r;
        let part = if bend < -1e-12 { (0.5 * (l - r) / bend).clamp(-0.5, 0.5) } else { 0.0 };
        shifts.push((*d as f64 - BINS as f64 / 2.0 + part) / BINS as f64 * ms);
        strength.push(t.max(0.0));
        let top = m.iter().copied().fold(0.0, f64::max);
        if top > 0.45 && t < top * 0.65 {
            missed += 1;
        }
    }
    // The path goes round and round within a beat; what adds up to more is still drift.
    for i in 1..shifts.len() {
        let turn = ((shifts[i - 1] - shifts[i]) / per_beat[i]).round();
        shifts[i] += turn * per_beat[i];
    }
    let missed = missed as f64 / shifts.len() as f64;
    let jumps = settle_breaks(&mut shifts, &mut strength);
    // Parts without a rhythm lie on a line between their neighbours.
    let clear: Vec<usize> = (0..shifts.len()).filter(|i| strength[*i] > 0.3).collect();
    let (first, last) = (*clear.first()?, *clear.last()?);
    for i in 0..shifts.len() {
        if strength[i] <= 0.3 {
            let next = clear.partition_point(|c| *c < i);
            shifts[i] = if i < first {
                shifts[first]
            } else if i > last {
                shifts[last]
            } else {
                let (x, y) = (clear[next - 1], clear[next]);
                shifts[x] + (shifts[y] - shifts[x]) * (i - x) as f64 / (y - x) as f64
            };
        }
    }
    // The pattern was taken from anywhere in the track, so only differences mean something.
    let mut sorted: Vec<f64> = clear.iter().map(|i| shifts[*i]).collect();
    sorted.sort_by(f64::total_cmp);
    let middle = sorted[sorted.len() / 2];
    for s in &mut shifts {
        *s -= middle;
    }
    // Put the beat where the attack of the average rhythm is.
    let anchors: Vec<(f64, f64)> = beats.iter().zip(&shifts).map(|(b, s)| (*b, time(*b) + s)).collect();
    let offset = attack(onsets, &anchors, hints);
    let typical = per_beat[per_beat.len() / 2];
    let move_by = offset * typical;
    Some(Followed {
        anchors: anchors.iter().map(|(b, t)| (*b, t + move_by)).collect(),
        shifts,
        matches: strength,
        jumps,
        missed,
    })
}

/// Undoes jumps that are taken back later: in a break the rhythm can look shifted, but nobody cuts
/// a track and then cuts it back to the millisecond. Returns the jumps that remain.
fn settle_breaks(shifts: &mut [f64], strength: &mut [f64]) -> usize {
    let mut i = 1;
    while i < shifts.len() {
        if (shifts[i] - shifts[i - 1]).abs() > DRIFT + 4.0 {
            // Back within 60 points (some four minutes), close to where a smooth course would be.
            let back = (i + 1..(i + 60).min(shifts.len()))
                .find(|j| (shifts[*j] - shifts[i - 1]).abs() < 8.0 + 0.4 * (*j - i) as f64 && strength[*j] > 0.3);
            if let Some(j) = back {
                strength[i..j].fill(0.0);
                let (from, to) = (shifts[i - 1], shifts[j]);
                for (k, s) in shifts[i..j].iter_mut().enumerate() {
                    *s = from + (to - from) * (k + 1) as f64 / (j + 1 - i) as f64;
                }
                i = j;
            }
        }
        i += 1;
    }
    shifts.windows(2).filter(|w| (w[1] - w[0]).abs() > DRIFT + 4.0).count()
}

/// The best sequence of shifts: good matches, smooth where possible, jumps where needed.
fn walk(parts: &[Vec<f64>], whole: &[f64], per_beat: &[f64]) -> Vec<usize> {
    let mut cost = vec![0.0f64; BINS];
    let mut back: Vec<Vec<usize>> = vec![];
    for (p, part) in parts.iter().enumerate() {
        let gain = matches(part, whole);
        // Without a rhythm every shift is as good as another.
        let top = gain.iter().copied().fold(0.0, f64::max);
        let use_it = if top > 0.3 { 1.0 } else { 0.0 };
        if p == 0 {
            // Start near the expected place unless the music says otherwise.
            cost = (0..BINS)
                .map(|d| {
                    let far = (d as f64 - BINS as f64 / 2.0).abs() / BINS as f64 * per_beat[0];
                    (far / 60.0).min(1.0) * 0.5 - gain[d] * use_it
                })
                .collect();
            back.push((0..BINS).collect());
            continue;
        }

        let ms = per_beat[p] / BINS as f64;
        let reach = (DRIFT / ms) as i64;
        // Cheapest way to jump to each place. Landing a quarter beat away is usually the rhythm
        // looking like itself, so that has to be worth much more.
        let mut by_cost: Vec<usize> = (0..BINS).collect();
        by_cost.sort_by(|a, b| cost[*a].total_cmp(&cost[*b]));
        let jump: Vec<(f64, usize)> = (0..BINS)
            .map(|d| {
                let mut best = (f64::INFINITY, d);
                for o in &by_cost {
                    if cost[*o] + JUMP >= best.0 {
                        break;
                    }
                    let quarter = (d as f64 - *o as f64) / BINS as f64 * 4.0;
                    let alike = (quarter - quarter.round()).abs() / 4.0 * per_beat[p] < 9.0;
                    let c = cost[*o] + if alike { JUMP * 4.0 } else { JUMP };
                    if c < best.0 {
                        best = (c, *o);
                    }
                }
                best
            })
            .collect();
        let mut next = vec![0.0; BINS];
        let mut from = vec![0; BINS];
        for d in 0..BINS {
            let mut choice = jump[d];
            for step in -reach..=reach {
                let o = (d as i64 + step).rem_euclid(BINS as i64) as usize;
                let c = cost[o] + SLIDE * (step as f64 * ms).abs();
                if c < choice.0 {
                    choice = (c, o);
                }
            }
            next[d] = choice.0 - gain[d] * use_it;
            from[d] = choice.1;
        }
        cost = next;
        back.push(from);
    }
    let mut d = (0..BINS).min_by(|a, b| cost[*a].total_cmp(&cost[*b])).unwrap_or(BINS / 2);
    let mut path = vec![d; parts.len()];
    for p in (1..parts.len()).rev() {
        d = back[p][d];
        path[p - 1] = d;
    }
    path
}

/// Where the average beat starts its attack, as a part of a beat from the anchors, -0.5 to 0.5.
fn attack(onsets: &Onsets, anchors: &[(f64, f64)], hints: &[f64]) -> f64 {
    let length = onsets.all.len() as f64;
    let n = anchors.len();
    let typical = (anchors[n - 1].1 - anchors[0].1) / (anchors[n - 1].0 - anchors[0].0);
    // Steps of 1 ms, because this decides where every single beat lands.
    let bins = typical.round().max(16.0) as usize;
    let all = smooth(&fold_along(&onsets.all, anchors, 0.0, length, bins), 2);
    let low = smooth(&fold_along(&onsets.low, anchors, 0.0, length, bins), 2);
    let profile: Vec<f64> = all.iter().zip(&low).map(|(a, l)| a + 1.5 * l).collect();
    let at = |i: i64| profile[i.rem_euclid(bins as i64) as usize];
    // Where the hints fall within the beat, and how much they agree with each other.
    let (mut re, mut im) = (0.0, 0.0);
    for h in hints {
        let i = anchors.partition_point(|a| a.1 <= *h).clamp(1, n - 1);
        let (x, y) = (anchors[i - 1], anchors[i]);
        let a = TAU * (x.0 + (h - x.1) * (y.0 - x.0) / (y.1 - x.1)).rem_euclid(1.0);
        re += a.cos();
        im += a.sin();
    }
    let agreed = re.hypot(im) / hints.len().max(1) as f64;
    let hinted = im.atan2(re) / TAU * bins as f64;
    let half_turn = bins as i64 / 2;
    let top = (-half_turn..half_turn)
        .max_by(|a, b| {
            let score = |i: i64| {
                let d = (i as f64 - hinted).rem_euclid(bins as f64);
                let ms = d.min(bins as f64 - d) / bins as f64 * typical;
                at(i) * (1.0 - 0.75 * agreed * (ms / 60.0).min(1.0))
            };
            score(*a).total_cmp(&score(*b))
        })
        .unwrap_or(0);
    let floor = profile.iter().sum::<f64>() / bins as f64;
    let half = floor + (at(top) - floor) * 0.5;
    let mut i = top;
    while top - i < 12 && at(i - 1) >= half {
        i -= 1;
    }
    let before = at(i - 1);
    let part = if at(i) > before { ((half - before) / (at(i) - before)).clamp(0.0, 1.0) } else { 0.0 };
    (i as f64 - 1.0 + part) / bins as f64
}

/// Moves the anchors `(beat, ms)` of a live recording to where its attacks are. Moves every
/// stretch a little towards the average beat, which suits a tempo that moves freely.
pub fn settle(onsets: &Onsets, anchors: &mut [(f64, f64)]) {
    if anchors.len() < 3 {
        return;
    }
    let length = onsets.all.len() as f64;
    let per_beat = |a: &[(f64, f64)], i: usize| {
        let (x, y) = if i + 1 < a.len() { (a[i], a[i + 1]) } else { (a[i - 1], a[i]) };
        (y.1 - x.1) / (y.0 - x.0)
    };
    for _ in 0..3 {
        // Every stretch moves towards the average beat of the whole track...
        let whole = smooth(&fold_along(&onsets.all, anchors, 0.0, length, BINS), 4);
        let shifts: Vec<f64> = (0..anchors.len())
            .map(|i| {
                let ms = per_beat(anchors, i);
                let part = smooth(
                    &fold_along(&onsets.all, anchors, anchors[i].1 - ms * 8.0, anchors[i].1 + ms * 8.0, BINS),
                    4,
                );
                let reach = (40.0 / ms * BINS as f64) as usize;
                let (shift, match_) = align(&part, &whole, reach);
                if match_ > 0.3 { shift / BINS as f64 * ms * match_.min(1.0) } else { 0.0 }
            })
            .collect();
        // ...but neighbours move together, because a band does not jump.
        for i in 0..anchors.len() {
            let near = &shifts[i.saturating_sub(1)..(i + 2).min(shifts.len())];
            anchors[i].1 += near.iter().sum::<f64>() / near.len() as f64;
        }
    }
    // The average beat itself starts where its attack is.
    let all = smooth(&fold_along(&onsets.all, anchors, 0.0, length, BINS), 2);
    let low = smooth(&fold_along(&onsets.low, anchors, 0.0, length, BINS), 2);
    let profile: Vec<f64> = all.iter().zip(&low).map(|(a, l)| a + 1.5 * l).collect();
    let typical = per_beat(anchors, anchors.len() / 2);
    let reach = (45.0 / typical * BINS as f64) as i64;
    let at = |i: i64| profile[i.rem_euclid(BINS as i64) as usize];
    let top = (-reach..=reach).max_by(|a, b| at(*a).total_cmp(&at(*b))).unwrap_or(0);
    let floor = profile.iter().sum::<f64>() / BINS as f64;
    let half = floor + (at(top) - floor) * 0.5;
    let mut i = top;
    while top - i < 8 && at(i - 1) >= half {
        i -= 1;
    }
    for a in anchors.iter_mut() {
        a.1 += i as f64 / BINS as f64 * typical;
    }
}

/// How sharp the beats are when all of them are laid on top of each other: the onsets within 6 ms
/// of the best moment of the beat, compared with an average moment. Does not depend on how the
/// anchors `(beat, ms)` were found, so it can judge between methods.
pub fn sharpness(onsets: &Onsets, anchors: &[(f64, f64)]) -> f64 {
    const FINE: usize = 400;
    if anchors.len() < 2 {
        return 0.0;
    }
    let length = onsets.all.len() as f64;
    let mix: Vec<f32> = onsets.all.iter().zip(&onsets.low).map(|(a, l)| a + l).collect();
    let sum = fold_along(&mix, anchors, 0.0, length, FINE);
    let (first, last) = (anchors[0], anchors[anchors.len() - 1]);
    let typical = (last.1 - first.1) / (last.0 - first.0);
    let reach = (6.0 / typical * FINE as f64).round() as usize;
    let near = |i: usize| (0..=2 * reach).map(|d| sum[(i + FINE + d - reach) % FINE]).sum::<f64>();
    let top = (0..FINE).map(near).fold(0.0, f64::max) / (2 * reach + 1) as f64;
    top / (sum.iter().sum::<f64>() / FINE as f64).max(1e-9)
}

/// Where the beat sits for a known period: time of the first beat in ms, and its contrast.
pub fn place(onsets: &Onsets, period: f64, beats: &[f64]) -> (f64, f64) {
    let length = onsets.all.len() as f64;
    let all = smooth(&fold(&onsets.all, 0.0, length, period), 2);
    let low = smooth(&fold(&onsets.low, 0.0, length, period), 2);
    let profile: Vec<f64> = all.iter().zip(&low).map(|(a, l)| a + 1.5 * l).collect();
    let n = profile.len();
    // Circular mean of where the rough beats fall.
    let (re, im) = beats.iter().fold((0.0, 0.0), |(re, im), b| {
        let a = TAU * (b / period).fract();
        (re + a.cos(), im + a.sin())
    });
    let agreed = re.hypot(im) / beats.len().max(1) as f64;
    let hinted = (im.atan2(re) / TAU).rem_euclid(1.0) * n as f64;
    let distance = |i: usize| {
        let d = (i as f64 - hinted).abs();
        d.min(n as f64 - d) / n as f64 * period
    };
    let top = (0..n)
        .max_by(|a, b| {
            // Trust the hints as far as they agree with each other.
            let score = |i: usize| profile[i] * (1.0 - 0.75 * agreed * (distance(i) / 60.0).min(1.0));
            score(*a).total_cmp(&score(*b))
        })
        .unwrap_or(0);
    // Step back to where the attack starts, as `Onsets::near` does.
    let floor = profile.iter().sum::<f64>() / n as f64;
    let half = floor + (profile[top] - floor) * 0.5;
    let mut i = top;
    for _ in 0..12 {
        let before = (i + n - 1) % n;
        if profile[before] < half {
            break;
        }
        i = before;
    }
    let before = profile[(i + n - 1) % n];
    let part = if profile[i] > before { ((half - before) / (profile[i] - before)).clamp(0.0, 1.0) } else { 0.0 };
    ((i as f64 - 1.0 + part).rem_euclid(n as f64) / n as f64 * period, profile[top] / floor.max(1e-9))
}
