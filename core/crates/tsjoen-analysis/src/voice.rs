//! Where someone sings, measured on the separated voice of a track.
//!
//! The separated voice is close to silent where nobody sings: what is left there is a little of
//! the drums and the music that the separation let through. Singing is far louder than that, so a
//! level well below the loud parts of the voice, held for a moment, marks a sung phrase.

/// Length of one measurement, in seconds.
const STEP: f64 = 0.25;
/// Singing is at most this far below the loud parts of the voice: 18 dB.
const BELOW_LOUD: f32 = 0.126;
/// Singing stands at least this far above the quiet floor of the voice part: 15.5 dB.
const ABOVE_FLOOR: f32 = 6.0;
/// Quieter than this is silence however the track is mixed: −54 dBFS.
const FLOOR: f32 = 0.002;
/// A breath between two lines is shorter than this, in seconds: the phrase goes on.
const BREATH: f64 = 1.0;
/// A sung phrase lasts at least this long, in seconds; shorter is a bit of leftover sound.
const SHORTEST: f64 = 0.75;

/// Where someone sings, in seconds of the track, from the separated voice as interleaved stereo
/// `f32` at `sample_rate` Hz. Empty when nobody sings.
#[must_use]
pub fn voice_activity(samples: &[f32], sample_rate: f64) -> Vec<(f64, f64)> {
    let per_step = ((sample_rate * STEP) as usize).max(1);
    let levels: Vec<f32> = samples
        .chunks(per_step * 2)
        .map(|c| {
            let sum: f64 =
                c.chunks(2).map(|f| f64::from(f[0].midpoint(f.get(1).copied().unwrap_or(f[0]))).powi(2)).sum();
            (sum / (c.len() / 2).max(1) as f64).sqrt() as f32
        })
        .collect();
    // The loud parts of the voice (the level the loudest 3 % reach) and its quiet floor (the level
    // of the quietest 10 %, where only leftovers sound). A track nearly always has some time
    // without singing, and briefly sung words still reach the top 3 %.
    let mut sorted: Vec<f32> = levels.iter().copied().filter(|l| l.is_finite()).collect();
    sorted.sort_by(f32::total_cmp);
    let Some(&loud) = sorted.get(sorted.len() * 97 / 100) else { return vec![] };
    let quiet = sorted[sorted.len() / 10];
    let threshold = (loud * BELOW_LOUD).max(quiet * ABOVE_FLOOR).max(FLOOR);
    if loud < FLOOR * 2.0 {
        return vec![];
    }
    let mut phrases: Vec<(f64, f64)> = vec![];
    for (i, level) in levels.iter().enumerate() {
        if *level < threshold {
            continue;
        }
        let (start, end) = (i as f64 * STEP, (i + 1) as f64 * STEP);
        match phrases.last_mut() {
            Some(last) if start - last.1 < BREATH => last.1 = end,
            _ => phrases.push((start, end)),
        }
    }
    phrases.retain(|(s, e)| e - s >= SHORTEST);
    phrases
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("voice/tests.rs");
}
