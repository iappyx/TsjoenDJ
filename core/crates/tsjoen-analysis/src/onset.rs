//! Onset strength with 1 ms resolution, fine enough to place beats.
//!
//! The energy of three bands is followed per millisecond and compressed logarithmically. Rises
//! in energy are onsets (spectral flux, after Dixon, "Onset Detection Revisited", `DAFx` 2006,
//! but on a few time-domain bands instead of an STFT, because those blur time).
use tsjoen_dsp::eq::Splitter;

pub struct Onsets {
    /// Onset strength per millisecond, all bands.
    pub all: Vec<f32>,
    /// Onset strength per millisecond, bass only. Follows the kick.
    pub low: Vec<f32>,
    /// Share of energy above 2.5 kHz, 0 to 1.
    pub brightness: f64,
}

/// Milliseconds over which a rise is measured.
const RISE: usize = 4;

impl Onsets {
    /// Measures onset strength per millisecond. `samples` is interleaved stereo, which is mixed to
    /// mono; `sample_rate` is in Hz.
    pub fn new(samples: &[f32], sample_rate: u32) -> Self {
        let frames = samples.len() / 2;
        let per_ms = f64::from(sample_rate) / 1000.0;
        let count = (frames as f64 / per_ms) as usize;
        let mut split = Splitter::new(sample_rate as f32);
        let mut bands: [Vec<f32>; 3] = std::array::from_fn(|_| Vec::with_capacity(count));
        let mut totals = [0.0f64; 3];
        let mut at = 0;
        for ms in 0..count {
            let end = ((ms + 1) as f64 * per_ms) as usize;
            let mut energy = [0.0f64; 3];
            for f in samples[at * 2..end * 2].as_chunks::<2>().0 {
                for (e, v) in energy.iter_mut().zip(split.tick(0, f32::midpoint(f[0], f[1]))) {
                    *e += v * v;
                }
            }
            for ((b, e), t) in bands.iter_mut().zip(energy).zip(&mut totals) {
                *t += e;
                b.push((1.0 + 1000.0 * e / (end - at).max(1) as f64).ln() as f32);
            }
            at = end;
        }
        let rise = |b: &[f32]| -> Vec<f32> {
            (0..b.len()).map(|i| if i < RISE { 0.0 } else { (b[i] - b[i - RISE]).max(0.0) }).collect()
        };
        let low = rise(&bands[0]);
        let (mid, high) = (rise(&bands[1]), rise(&bands[2]));
        let all = low.iter().zip(&mid).zip(&high).map(|((l, m), h)| l * 1.5 + m + h * 0.7).collect();
        let total: f64 = totals.iter().sum();
        Self { all, low, brightness: if total > 0.0 { totals[2] / total } else { 0.0 } }
    }

    /// Time in ms of the strongest onset within `radius` ms of `at`, with its strength. The time
    /// is where the rise starts, so it matches the attack and not the loudest point.
    pub fn near(&self, at: f64, radius: f64) -> Option<(f64, f32)> {
        let from = (at - radius).max(0.0) as usize;
        let to = ((at + radius) as usize + 1 + RISE).min(self.all.len());
        let window = self.all.get(from..to)?;
        let (top, peak) =
            window.iter().copied().enumerate().max_by(|a, b| a.1.total_cmp(&b.1)).filter(|p| p.1 >= 0.3)?;
        // The flux climbs for RISE ms after the attack. Step back from the top to half its
        // height, which belongs to the same attack and not to an earlier, weaker one.
        let mut i = top;
        while i > 0 && top - i < RISE * 2 && window[i - 1] >= peak * 0.5 {
            i -= 1;
        }
        let before = if i == 0 { 0.0 } else { window[i - 1] };
        let part = if window[i] > before { (peak * 0.5 - before) / (window[i] - before) } else { 0.0 };
        Some(((from + i) as f64 + f64::from(part.clamp(0.0, 1.0)), peak))
    }

    /// Distinct onsets per second, for the energy rating.
    pub fn rate(&self) -> f64 {
        let mut count = 0;
        let mut quiet_since = 0;
        for (i, v) in self.all.iter().enumerate() {
            if *v > 1.5 {
                if i - quiet_since > 50 {
                    count += 1;
                }
                quiet_since = i;
            }
        }
        f64::from(count) / (self.all.len().max(1) as f64 / 1000.0)
    }
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("onset/tests.rs");
}
