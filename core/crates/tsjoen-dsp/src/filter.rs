//! State-variable filter for the one-knob filter (Andrew Simper, "Linear trapezoidal integrated
//! SVF", Cytomic 2013). Stable under fast modulation.
use crate::{Frame, finite, smooth::Smooth};
use std::f64::consts::PI;

#[derive(Debug, Clone, Copy, Default)]
struct Svf {
    ic1: f64,
    ic2: f64,
}

impl Svf {
    /// Returns (low, band) outputs. `g` is the warped cutoff and `k` the damping.
    #[inline]
    fn tick(&mut self, x: f64, g: f64, k: f64) -> (f64, f64) {
        let a1 = 1.0 / (1.0 + g * (g + k));
        let v3 = x - self.ic2;
        let v1 = a1 * (self.ic1 + g * v3);
        let v2 = self.ic2 + g * v1;
        self.ic1 = 2.0 * v1 - self.ic1;
        self.ic2 = 2.0 * v2 - self.ic2;
        if !(self.ic1 + self.ic2).is_finite() {
            // Overflowed: start over instead of staying silent for good.
            *self = Self::default();
            return (0.0, 0.0);
        }
        (v2, v1)
    }
}

/// Low-pass to the left, high-pass to the right, untouched signal in the centre.
pub struct KnobFilter {
    amount: Smooth,
    low: [Svf; 2],
    high: [Svf; 2],
    sample_rate: f64,
}

/// Damping: a gentle resonance peak of about 3 dB.
const DAMPING: f64 = 0.7;
/// The knob fades the filter in over this much travel, so the centre is bit-exact.
const BLEND: f32 = 0.04;

impl KnobFilter {
    /// A filter in the centre, so it changes nothing, for a signal at `sample_rate` Hz.
    pub fn new(sample_rate: f32) -> Self {
        Self {
            amount: Smooth::new(0.0, 0.012, sample_rate),
            low: Default::default(),
            high: Default::default(),
            sample_rate: f64::from(sample_rate),
        }
    }

    /// Forgets the signal that went through, keeping the setting.
    pub fn reset(&mut self) {
        self.low = Default::default();
        self.high = Default::default();
    }

    /// -1.0 is full low-pass, 0.0 off, 1.0 full high-pass.
    pub fn set(&mut self, amount: f32) {
        self.amount.set(amount.clamp(-1.0, 1.0));
    }

    fn warp(&self, hz: f64) -> f64 {
        (PI * (hz / self.sample_rate).min(0.49)).tan()
    }

    /// One stereo frame through the filter. The low-pass sweeps from 20 kHz down to 80 Hz and the
    /// high-pass from 20 Hz up to 8 kHz as the knob turns. In the centre the frame comes back
    /// unchanged.
    #[inline]
    pub fn tick(&mut self, x: Frame) -> Frame {
        let a = self.amount.tick();
        if a == 0.0 {
            return x;
        }
        let depth = f64::from(a.abs());
        let mix = (a.abs() / BLEND).min(1.0);
        let mut out = finite(x);
        if a < 0.0 {
            let g = self.warp(20_000.0 * (0.004f64).powf(depth));
            for (o, f) in out.iter_mut().zip(&mut self.low) {
                let dry = *o;
                let (low, _) = f.tick(f64::from(dry), g, DAMPING);
                *o = dry + (low as f32 - dry) * mix;
            }
        } else {
            let g = self.warp(20.0 * (400f64).powf(depth));
            for (o, f) in out.iter_mut().zip(&mut self.high) {
                let dry = *o;
                let (low, band) = f.tick(f64::from(dry), g, DAMPING);
                let high = f64::from(dry) - DAMPING * band - low;
                *o = dry + (high as f32 - dry) * mix;
            }
        }
        finite(out)
    }
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("filter/tests.rs");
}
