//! Band-limited reading of a source at any speed, forwards or backwards.
use crate::Frame;

const TAPS: usize = 32;
const HALF: i64 = TAPS as i64 / 2;
const PHASES: usize = 512;
/// Highest speed each table is meant for. Faster playback needs a lower cutoff to avoid aliasing.
const SPEEDS: [f64; 6] = [1.12, 1.5, 2.0, 3.0, 5.0, 10.0];

/// Windowed-sinc interpolator with precomputed tables.
///
/// At speed 1.0 on whole-sample positions it returns the source samples bit for bit.
pub struct Sinc {
    tables: Vec<f32>,
}

impl Default for Sinc {
    fn default() -> Self {
        Self::new()
    }
}

fn bessel_i0(x: f64) -> f64 {
    let (mut sum, mut term) = (1.0, 1.0);
    for k in 1..40 {
        term *= (x / 2.0 / k as f64).powi(2);
        sum += term;
    }
    sum
}

impl Sinc {
    /// Builds the tables for every speed. Allocates about 400 kB, so call it once, off the audio
    /// thread, and share it.
    pub fn new() -> Self {
        let mut tables = Vec::with_capacity(SPEEDS.len() * (PHASES + 1) * TAPS);
        for (t, speed) in SPEEDS.iter().enumerate() {
            let cutoff = if t == 0 { 1.0 } else { 0.95 / speed };
            for p in 0..=PHASES {
                let frac = p as f64 / PHASES as f64;
                let row: Vec<f64> = (0..TAPS as i64)
                    .map(|i| {
                        let x = (i - HALF + 1) as f64 - frac;
                        let w = (1.0 - (x / HALF as f64).powi(2)).max(0.0).sqrt();
                        let window = bessel_i0(8.0 * w) / bessel_i0(8.0);
                        let a = std::f64::consts::PI * x * cutoff;
                        let s = if a.abs() < 1e-9 { 1.0 } else { a.sin() / a };
                        s * cutoff * window
                    })
                    .collect();
                // Unity gain at DC for every phase.
                let sum: f64 = row.iter().sum();
                let exact = t == 0 && (p == 0 || p == PHASES);
                tables.extend(
                    row.iter().map(|v| if exact { if v.abs() > 0.5 { 1.0 } else { 0.0 } } else { (v / sum) as f32 }),
                );
            }
        }
        Self { tables }
    }

    /// Reads one frame at `pos` (source samples) from interleaved stereo. `speed` is source
    /// samples per output frame and only selects the cutoff. Outside the source is silence.
    #[inline]
    pub fn read(&self, source: &[f32], pos: f64, speed: f64) -> Frame {
        let base = pos.floor();
        let frac = pos - base;
        let base = base as i64;
        let speed = speed.abs();
        let table = SPEEDS.iter().position(|s| speed <= *s).unwrap_or(SPEEDS.len() - 1);
        let frames = (source.len() / 2) as i64;
        if table == 0 && frac == 0.0 {
            return frame(source, base, frames);
        }
        let phase = frac * PHASES as f64;
        let p = (phase as usize).min(PHASES - 1);
        let blend = (phase - p as f64) as f32;
        let at = (table * (PHASES + 1) + p) * TAPS;
        let a = &self.tables[at..at + TAPS];
        let b = &self.tables[at + TAPS..at + 2 * TAPS];
        let start = base - HALF + 1;
        let mut out = [0.0f32; 2];
        if start >= 0 && start + TAPS as i64 <= frames {
            let s = &source[start as usize * 2..(start as usize + TAPS) * 2];
            for ((x, a), b) in s.as_chunks::<2>().0.iter().zip(a).zip(b) {
                let w = a + (b - a) * blend;
                out[0] += x[0] * w;
                out[1] += x[1] * w;
            }
        } else {
            for (i, (a, b)) in a.iter().zip(b).enumerate() {
                let x = frame(source, start + i as i64, frames);
                let w = a + (b - a) * blend;
                out[0] += x[0] * w;
                out[1] += x[1] * w;
            }
        }
        out
    }
}

#[inline]
fn frame(source: &[f32], i: i64, frames: i64) -> Frame {
    if (0..frames).contains(&i) {
        let i = i as usize * 2;
        [source[i], source[i + 1]]
    } else {
        [0.0; 2]
    }
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("sinc/tests.rs");
}
