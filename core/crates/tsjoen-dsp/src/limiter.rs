//! Look-ahead true-peak limiter for the master output.
use crate::Frame;

/// Look-ahead in frames: 1.3 ms at 48 kHz.
const LOOK: usize = 64;
const ONE: i64 = 1 << 30;
/// Taps per phase of the interpolator that estimates peaks between samples.
const TP_TAPS: usize = 12;

/// Delays the signal by [`Limiter::LATENCY`] frames. Below the ceiling it changes nothing else.
pub struct Limiter {
    ceiling: f32,
    release: f64,
    delay: [Frame; LOOK + TP_TAPS / 2],
    write: usize,
    history: [Frame; TP_TAPS],
    phases: [[f32; TP_TAPS]; 3],
    /// Recent gain targets, for a sliding minimum.
    targets: [f32; LOOK],
    envelope: f64,
    /// Fixed-point gains for an exact moving average.
    average: [i64; LOOK],
    sum: i64,
    at: usize,
    lowest: f32,
}

impl Limiter {
    /// Delay of the whole limiter in frames.
    pub const LATENCY: usize = LOOK - 1 + TP_TAPS / 2;

    /// `ceiling` is the highest true peak, linear.
    pub fn new(ceiling: f32, sample_rate: f32) -> Self {
        let mut phases = [[0.0; TP_TAPS]; 3];
        for (p, row) in phases.iter_mut().enumerate() {
            let frac = (p + 1) as f64 / 4.0;
            let mut sum = 0.0;
            for (i, v) in row.iter_mut().enumerate() {
                let x = i as f64 - (TP_TAPS / 2 - 1) as f64 - frac;
                let a = std::f64::consts::PI * x;
                let w = (a / TP_TAPS as f64).cos().powi(2);
                *v = (a.sin() / a * w) as f32;
                sum += *v;
            }
            for v in row.iter_mut() {
                *v /= sum;
            }
        }
        Self {
            ceiling,
            release: 1.0 - (-1.0 / (0.08 * f64::from(sample_rate))).exp(),
            delay: [[0.0; 2]; LOOK + TP_TAPS / 2],
            write: 0,
            history: [[0.0; 2]; TP_TAPS],
            phases,
            targets: [1.0; LOOK],
            envelope: 1.0,
            average: [ONE; LOOK],
            sum: ONE * LOOK as i64,
            at: 0,
            lowest: 1.0,
        }
    }

    /// Lowest gain applied since the last call, linear (1.0 means no limiting).
    pub fn take_reduction(&mut self) -> f32 {
        std::mem::replace(&mut self.lowest, 1.0)
    }

    /// One stereo frame in, the frame from [`Limiter::LATENCY`] frames ago out, turned down where
    /// needed so no true peak passes the ceiling. Gain recovers over about 80 ms. A sample that
    /// is not a finite number counts as silence.
    #[inline]
    pub fn tick(&mut self, x: Frame) -> Frame {
        // A non-finite sample would poison the state for good, so it becomes silence.
        let x = x.map(|v| if v.is_finite() { v } else { 0.0 });
        self.history.copy_within(1.., 0);
        self.history[TP_TAPS - 1] = x;
        let centre = self.history[TP_TAPS / 2 - 1];
        let next = self.history[TP_TAPS / 2];
        let mut peak = centre[0].abs().max(centre[1].abs()).max(next[0].abs()).max(next[1].abs());
        // Peaks between samples can exceed them, but only matter near the ceiling.
        if peak > self.ceiling * 0.5 {
            for row in &self.phases {
                let mut y = [0.0f32; 2];
                for (h, c) in self.history.iter().zip(row) {
                    y[0] += h[0] * c;
                    y[1] += h[1] * c;
                }
                peak = peak.max(y[0].abs()).max(y[1].abs());
            }
        }
        self.targets[self.at] = if peak > self.ceiling { self.ceiling / peak } else { 1.0 };
        let min = f64::from(self.targets.iter().fold(1.0f32, |a, b| a.min(*b)));
        let released = self.envelope + (1.0 - self.envelope) * self.release;
        self.envelope = min.min(if released > 0.999_99 { 1.0 } else { released });
        let fixed = (self.envelope * ONE as f64) as i64;
        self.sum += fixed - self.average[self.at];
        self.average[self.at] = fixed;
        self.at = (self.at + 1) % LOOK;
        let gain = (self.sum as f64 / (ONE * LOOK as i64) as f64) as f32;
        self.lowest = self.lowest.min(gain);

        let len = self.delay.len();
        self.delay[self.write] = x;
        let out = self.delay[(self.write + len - Self::LATENCY) % len];
        self.write = (self.write + 1) % len;
        out.map(|v| (v * gain).clamp(-self.ceiling.max(1.0), self.ceiling.max(1.0)))
    }
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("limiter/tests.rs");
}
