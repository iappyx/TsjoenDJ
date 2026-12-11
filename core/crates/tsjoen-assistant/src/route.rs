//! Finds a playable path from one track to another: a beam search over the library, layer by
//! layer, steered by how much tempo and energy is still to be covered.
use crate::{Direction, Mixable, Parts, Weights, stretch};

/// Paths kept per step. More gives hardly better routes.
const BEAM: usize = 60;

#[derive(Clone)]
struct Path {
    tracks: Vec<usize>,
    cost: f32,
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
    let step = |a: &Mixable, b: &Mixable| -> Option<f32> {
        let mut p = Parts::new(a, b, Direction::Hold)?;
        // On a journey energy has to move, but not in leaps.
        p.energy = (1.0 - (f32::from(b.energy) - f32::from(a.energy)).abs() / 6.0).max(0.0);
        let s = p.score(weights);
        (s > 0.3).then_some((1.0 - s).powi(2))
    };
    let mut beam = vec![Path { tracks: vec![], cost: 0.0 }];
    for layer in 0..between {
        let left = (between - layer) as f64;
        let mut next: Vec<(f32, usize, usize, f32)> = vec![];
        for (b, path) in beam.iter().enumerate() {
            let a = at(path);
            for (i, t) in pool.iter().enumerate() {
                if (stretch(a.bpm, t.bpm) - 1.0).abs() > 0.06 || path.tracks.contains(&i) {
                    continue;
                }
                let Some(c) = step(a, t) else { continue };
                // What remains must be doable in the steps that are left.
                let tempo = (stretch(t.bpm, to.bpm).ln().abs() / left / 0.03) as f32;
                let energy = (f32::from(to.energy) - f32::from(t.energy)).abs() / left as f32 / 3.0;
                let guess = 0.25 * tempo * tempo + 0.10 * energy * energy;
                next.push((path.cost + c + guess, b, i, path.cost + c));
            }
        }
        next.sort_by(|a, b| a.0.total_cmp(&b.0).then(a.2.cmp(&b.2)));
        // Not all from the same track, or the search runs into one corner.
        let mut seen = vec![0u8; pool.len()];
        let kept: Vec<Path> = next
            .into_iter()
            .filter(|(_, _, i, _)| {
                seen[*i] += 1;
                seen[*i] <= 2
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
