//! Finds a playable path from one track to another: a beam search over the library, layer by
//! layer, steered by how much tempo and energy is still to be covered.
use crate::{Direction, Mixable, Parts, Suggestion, Weights, stretch};
use tsjoen_core::Mode;

/// Paths kept per step. More gives hardly better routes.
const BEAM: usize = 60;

#[derive(Clone)]
struct Path {
    tracks: Vec<usize>,
    cost: f32,
}

/// Largest tempo change in one step of a route, as a factor: routes take small steps.
const STEP_STRETCH: f64 = 0.06;

/// Score of `b` after `a` on a route, 0 to 1; `None` when it is not a step worth taking. On a
/// journey energy has to move, but not in leaps.
fn step(a: &Mixable, b: &Mixable, weights: &Weights) -> Option<f32> {
    if (stretch(a.bpm, b.bpm) - 1.0).abs() > STEP_STRETCH {
        return None;
    }
    let mut p = Parts::new(a, b, Direction::Hold)?;
    // A route never asks for a clash of keys, however well the rest fits.
    if p.key.is_some_and(|(k, _)| k < 0.3) {
        return None;
    }
    p.energy = (1.0 - (f32::from(b.energy) - f32::from(a.energy)).abs() / 6.0).max(0.0);
    let s = p.score(weights);
    (s > 0.3).then_some(s)
}

/// How many tracks a comfortable route from `from` to `to` has in between, 0 to 8: the tempo in
/// steps of about 3 %, the key one place around the wheel per step, the energy two per step.
pub fn steps_between(from: &Mixable, to: &Mixable) -> usize {
    let tempo = (stretch(from.bpm, to.bpm).ln().abs() / 0.03).ceil();
    let key = wheel_steps(from, to);
    let energy = (f32::from(to.energy) - f32::from(from.energy)).abs() / 2.0;
    let steps = (tempo as usize).max(key).max(energy.ceil() as usize);
    steps.saturating_sub(1).min(8)
}

/// Moves around the wheel of keys from `a` to `b`, counting a change between major and minor as
/// one; 0 when a key is not known.
fn wheel_steps(a: &Mixable, b: &Mixable) -> usize {
    a.key.zip(b.key).map_or(0, |(x, y)| {
        let d = (i16::from(y.wheel_number()) - i16::from(x.wheel_number())).rem_euclid(12);
        usize::from(d.min(12 - d).unsigned_abs() as u8) + usize::from(x.mode != y.mode)
    })
}

/// Tracks that fit between `before` and `after`, best first: the weaker of their two steps
/// counts. For swapping one track of a route. `skip` are ids not to offer.
pub fn bridges(
    before: &Mixable,
    after: &Mixable,
    library: &[Mixable],
    weights: &Weights,
    skip: &[i64],
    count: usize,
) -> Vec<Suggestion> {
    let mut found: Vec<(f32, &Mixable)> = library
        .iter()
        .filter(|t| t.id != before.id && t.id != after.id && !skip.contains(&t.id))
        .filter_map(|t| Some((step(before, t, weights)?.min(step(t, after, weights)?), t)))
        .collect();
    found.sort_by(|a, b| b.0.total_cmp(&a.0).then(a.1.id.cmp(&b.1.id)));
    found
        .into_iter()
        .take(count)
        .filter_map(|(score, t)| Some(Suggestion { id: t.id, score, reasons: crate::judge(before, t, weights)?.1 }))
        .collect()
}

/// A route from `from` to `to` with `between` tracks in between, as ids without `from`. The last
/// id is `to`. `None` when there is no path with mixable steps.
pub fn plan(
    from: &Mixable,
    to: &Mixable,
    between: usize,
    library: &[Mixable],
    weights: &Weights,
    skip: &[i64],
) -> Option<Vec<i64>> {
    let pool: Vec<&Mixable> =
        library.iter().filter(|t| t.id != from.id && t.id != to.id && !skip.contains(&t.id)).collect();
    let at = |p: &Path| p.tracks.last().map_or(from, |i| pool[*i]);
    let step = |a: &Mixable, b: &Mixable| step(a, b, weights).map(|s| (1.0 - s).powi(2));
    let mut beam = vec![Path { tracks: vec![], cost: 0.0 }];
    for layer in 0..between {
        let left = (between - layer) as f64;
        let mut next: Vec<(f32, usize, usize, f32)> = vec![];
        for (b, path) in beam.iter().enumerate() {
            let a = at(path);
            for (i, t) in pool.iter().enumerate() {
                if path.tracks.contains(&i) {
                    continue;
                }
                let Some(c) = step(a, t) else { continue };
                // What remains must be doable in the steps that are left.
                let tempo = (stretch(t.bpm, to.bpm).ln().abs() / left / 0.03) as f32;
                let energy = (f32::from(to.energy) - f32::from(t.energy)).abs() / left as f32 / 3.0;
                let key = wheel_steps(t, to) as f32 / left as f32;
                let guess = 0.25 * tempo * tempo + 0.10 * energy * energy + 0.15 * key * key;
                next.push((path.cost + c + guess, b, i, path.cost + c));
            }
        }
        next.sort_by(|a, b| a.0.total_cmp(&b.0).then(a.2.cmp(&b.2)));
        // Not all through tracks that are alike, or the search runs into one corner: at most two
        // paths end in each kind of track (key, tempo to half a BPM, energy).
        let mut seen = std::collections::HashMap::new();
        let kept: Vec<Path> = next
            .into_iter()
            .filter(|(_, _, i, _)| {
                let t = pool[*i];
                let kind =
                    (t.key.map(|k| (k.wheel_number(), k.mode == Mode::Major)), (t.bpm * 2.0).round() as i64, t.energy);
                let n = seen.entry(kind).or_insert(0u8);
                *n = n.saturating_add(1);
                *n <= 2
            })
            .take(BEAM)
            .map(|(_, b, i, cost)| {
                let mut tracks = beam[b].tracks.clone();
                tracks.push(i);
                Path { tracks, cost }
            })
            .collect();
        beam = kept;
    }
    beam.iter()
        .filter_map(|p| Some((p.cost + step(at(p), to)?, p)))
        .min_by(|a, b| a.0.total_cmp(&b.0))
        .map(|(_, p)| p.tracks.iter().map(|i| pool[*i].id).chain([to.id]).collect())
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("route/tests.rs");
}
