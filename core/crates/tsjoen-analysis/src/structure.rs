//! Names for the sections of a track: intro, build, drop, break, outro.
use serde::{Deserialize, Serialize};
use tsjoen_core::Beatgrid;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum SectionKind {
    Intro,
    Verse,
    Build,
    Drop,
    Break,
    Outro,
}

/// A section, in source samples.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Section {
    pub start: f64,
    pub end: f64,
    pub kind: SectionKind,
}

/// When an instrument plays, as `(start, end)` in seconds.
#[derive(Debug, Clone, Default)]
pub struct Activity {
    pub drums: Vec<(f64, f64)>,
    pub bass: Vec<(f64, f64)>,
    pub vocals: Vec<(f64, f64)>,
}

/// Share of `from..to` covered by the ranges.
fn share(ranges: &[(f64, f64)], from: f64, to: f64) -> f64 {
    let covered: f64 = ranges.iter().map(|(a, b)| (b.min(to) - a.max(from)).max(0.0)).sum();
    covered / (to - from).max(1e-6)
}

/// Snaps section starts (seconds) to bars, labels them and merges equal neighbours.
/// `bins` is the waveform; its RMS drives the energy comparison.
pub fn label_sections(
    starts: &[f64],
    length: f64,
    grid: &Beatgrid,
    activity: &Activity,
    bins: &[[u8; 4]],
) -> Vec<Section> {
    let sr = grid.sample_rate();
    let mut edges: Vec<f64> = starts
        .iter()
        .map(|s| grid.sample_at((grid.beat_at(s * sr) / 4.0).round() * 4.0).max(0.0))
        .filter(|s| *s < length * sr)
        .collect();
    edges.sort_by(f64::total_cmp);
    edges.dedup_by(|a, b| (*a - *b).abs() < sr);
    if edges.is_empty() {
        return vec![];
    }
    // A few seconds of silence at the end are not a section of their own.
    let two_bars = grid.samples_per_beat(0.0) * 8.0;
    if edges.len() > 1 && length * sr - edges[edges.len() - 1] < two_bars {
        edges.pop();
    }
    edges.push(length * sr);

    let per_second = f64::from(crate::BINS_PER_SECOND);
    let level = |a: f64, b: f64| {
        let part = bins.get((a / sr * per_second) as usize..((b / sr * per_second) as usize).min(bins.len()));
        let part = part.unwrap_or_default();
        // Bins are square-rooted, so squaring gives the amplitude back.
        part.iter().map(|b| (f64::from(b[3]) / 255.0).powi(4)).sum::<f64>() / part.len().max(1) as f64
    };
    let raw: Vec<(f64, f64, f64, bool, bool)> = edges
        .windows(2)
        .map(|w| {
            let (a, b) = (w[0] / sr, w[1] / sr);
            let drums = share(&activity.drums, a, b) > 0.5;
            let bass = share(&activity.bass, a, b) > 0.5;
            (w[0], w[1], level(w[0], w[1]), drums, bass)
        })
        .collect();
    let loudest = raw.iter().map(|r| r.2).fold(1e-9, f64::max);
    let full = |r: &(f64, f64, f64, bool, bool)| r.3 && r.4 && r.2 > loudest * 0.72;

    let mut out: Vec<Section> = vec![];
    for (i, r) in raw.iter().enumerate() {
        let bars = (grid.beat_at(r.1) - grid.beat_at(r.0)) / 4.0;
        // Long quiet parts before a drop are breaks; a build is short and leads straight in.
        let next_full = raw.get(i + 1).is_some_and(full) && bars < 10.0;
        let seen_full = raw[..i].iter().any(full);
        let more_full = raw[i + 1..].iter().any(full);
        let kind = if full(r) {
            SectionKind::Drop
        } else if !seen_full && i == 0 {
            SectionKind::Intro
        } else if !more_full && i + 1 == raw.len() {
            SectionKind::Outro
        } else if next_full {
            SectionKind::Build
        } else if !r.3 || (!r.4 && seen_full && r.2 < loudest * 0.3) {
            // No drums, or only hats over pads after the first drop.
            SectionKind::Break
        } else {
            SectionKind::Verse
        };
        match out.last_mut() {
            Some(last) if last.kind == kind => last.end = r.1,
            _ => out.push(Section { start: r.0, end: r.1, kind }),
        }
    }
    out
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("structure/tests.rs");
}
