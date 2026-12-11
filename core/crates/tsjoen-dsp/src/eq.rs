//! Three-band isolator EQ with Linkwitz-Riley crossovers (S. Linkwitz, "Active Crossover
//! Networks for Noncoincident Drivers", JAES 1976). Any band can be removed completely.
use crate::{Frame, finite, smooth::Smooth};
use std::f64::consts::{FRAC_1_SQRT_2, TAU};

pub const LOW_HZ: f64 = 220.0;
pub const HIGH_HZ: f64 = 2500.0;

#[derive(Debug, Clone, Copy)]
struct Coeffs {
    b: [f64; 3],
    a: [f64; 2],
}

impl Coeffs {
    fn new(hz: f64, sample_rate: f64, kind: Kind) -> Self {
        let w = TAU * hz / sample_rate;
        let (sin, cos) = w.sin_cos();
        let alpha = sin / (2.0 * FRAC_1_SQRT_2);
        let a0 = 1.0 + alpha;
        let b = match kind {
            Kind::Low => [(1.0 - cos) / 2.0, 1.0 - cos, (1.0 - cos) / 2.0],
            Kind::High => [f64::midpoint(1.0, cos), -(1.0 + cos), f64::midpoint(1.0, cos)],
            Kind::All => [1.0 - alpha, -2.0 * cos, 1.0 + alpha],
        };
        Self { b: b.map(|v| v / a0), a: [-2.0 * cos / a0, (1.0 - alpha) / a0] }
    }
}

#[derive(Clone, Copy)]
enum Kind {
    Low,
    High,
    All,
}

/// Transposed direct form II biquad state.
#[derive(Debug, Clone, Copy, Default)]
struct Biquad([f64; 2]);

impl Biquad {
    #[inline]
    fn tick(&mut self, c: &Coeffs, x: f64) -> f64 {
        let y = c.b[0] * x + self.0[0];
        self.0[0] = c.b[1] * x - c.a[0] * y + self.0[1];
        self.0[1] = c.b[2] * x - c.a[1] * y;
        y
    }
}

#[derive(Debug, Clone, Copy, Default)]
struct Channel {
    low: [Biquad; 2],
    rest: [Biquad; 2],
    mid: [Biquad; 2],
    high: [Biquad; 2],
    align: Biquad,
}

/// Splits a signal into low, mid and high bands that add up to a flat response.
#[derive(Debug, Clone)]
pub struct Splitter {
    channels: [Channel; 2],
    low: [Coeffs; 3],
    high: [Coeffs; 2],
}

impl Splitter {
    /// Crossovers at [`LOW_HZ`] and [`HIGH_HZ`] for a signal at `sample_rate` Hz.
    pub fn new(sample_rate: f32) -> Self {
        let sr = f64::from(sample_rate);
        Self {
            channels: Default::default(),
            low: [
                Coeffs::new(LOW_HZ, sr, Kind::Low),
                Coeffs::new(LOW_HZ, sr, Kind::High),
                Coeffs::new(HIGH_HZ, sr, Kind::All),
            ],
            high: [Coeffs::new(HIGH_HZ, sr, Kind::Low), Coeffs::new(HIGH_HZ, sr, Kind::High)],
        }
    }

    /// Returns `[low, mid, high]` for one channel (0 or 1). A sample that is not a finite number
    /// counts as silence, and a state that overflowed starts over, so the filters always recover.
    #[inline]
    pub fn tick(&mut self, channel: usize, x: f32) -> [f64; 3] {
        let c = &mut self.channels[channel];
        let x = f64::from(crate::finite([x, 0.0])[0]);
        let mut low = x;
        let mut rest = x;
        for i in 0..2 {
            low = c.low[i].tick(&self.low[0], low);
            rest = c.rest[i].tick(&self.low[1], rest);
        }
        // The low band needs the phase shift that the upper crossover gives the other two.
        low = c.align.tick(&self.low[2], low);
        let (mut mid, mut high) = (rest, rest);
        for i in 0..2 {
            mid = c.mid[i].tick(&self.high[0], mid);
            high = c.high[i].tick(&self.high[1], high);
        }
        if !(low + mid + high).is_finite() {
            *c = Channel::default();
            return [0.0; 3];
        }
        [low, mid, high]
    }
}

pub struct Isolator {
    split: Splitter,
    gains: [Smooth; 3],
    /// 0 bypasses the EQ, so a neutral channel stays bit-exact.
    mix: Smooth,
    /// Peak of the low band since the last `take_bass`.
    bass: f32,
}

impl Isolator {
    /// A neutral EQ for a signal at `sample_rate` Hz, with every band at 1.0.
    pub fn new(sample_rate: f32) -> Self {
        Self {
            split: Splitter::new(sample_rate),
            gains: [Smooth::new(1.0, 0.008, sample_rate); 3],
            mix: Smooth::new(0.0, 0.008, sample_rate),
            bass: 0.0,
        }
    }

    /// Linear band gains; 0.0 is a full kill, 1.0 is neutral.
    pub fn set(&mut self, low: f32, mid: f32, high: f32) {
        for (g, v) in self.gains.iter_mut().zip([low, mid, high]) {
            g.set(v.clamp(0.0, 4.0));
        }
        self.mix.set(if [low, mid, high] == [1.0; 3] { 0.0 } else { 1.0 });
    }

    /// Forgets the signal that went through, keeping the settings.
    pub fn reset(&mut self) {
        self.split.channels = Default::default();
        self.bass = 0.0;
    }

    /// Peak of the low band (after its EQ gain) since the last call, linear.
    pub fn take_bass(&mut self) -> f32 {
        std::mem::take(&mut self.bass)
    }

    /// One stereo frame through the EQ, with each band gain gliding to its new setting over a few
    /// ms. A sample that is not a finite number counts as silence.
    #[inline]
    pub fn tick(&mut self, x: Frame) -> Frame {
        let g = [self.gains[0].tick(), self.gains[1].tick(), self.gains[2].tick()];
        let mix = self.mix.tick();
        let mut out = finite(x);
        for (ch, o) in out.iter_mut().enumerate() {
            let b = self.split.tick(ch, *o);
            let low = b[0] as f32 * g[0];
            self.bass = self.bass.max(low.abs());
            if mix > 0.0 {
                let wet = low + b[1] as f32 * g[1] + b[2] as f32 * g[2];
                *o += (wet - *o) * mix;
            }
        }
        finite(out)
    }
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("eq/tests.rs");
}
