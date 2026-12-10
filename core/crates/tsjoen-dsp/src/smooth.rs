//! Parameter smoothing, so moving a control never causes zipper noise.

/// One-pole smoother that lands exactly on its target.
#[derive(Debug, Clone, Copy)]
pub struct Smooth {
    // 64-bit, because 32-bit steps round to nothing just before the target.
    value: f64,
    target: f32,
    coeff: f64,
}

impl Smooth {
    /// `seconds` is the time to cover about 63 % of a change.
    pub fn new(value: f32, seconds: f32, sample_rate: f32) -> Self {
        Self { value: f64::from(value), target: value, coeff: 1.0 - (-1.0 / f64::from(seconds * sample_rate)).exp() }
    }

    /// Where the parameter should glide to, in its own units. A value that is not a finite number
    /// is ignored.
    pub fn set(&mut self, target: f32) {
        if target.is_finite() {
            self.target = target;
        }
    }

    /// Jumps to a value without smoothing.
    pub fn snap(&mut self, value: f32) {
        self.set(value);
        self.value = f64::from(self.target);
    }

    /// Where the parameter is right now.
    pub fn value(&self) -> f32 {
        self.value as f32
    }

    /// Where the parameter is gliding to, in its own units.
    pub fn target(&self) -> f32 {
        self.target
    }

    /// Advances one output frame and returns the new value.
    #[inline]
    pub fn tick(&mut self) -> f32 {
        let target = f64::from(self.target);
        let d = target - self.value;
        self.value = if d.abs() < 1e-6 { target } else { self.value + d * self.coeff };
        self.value as f32
    }
}
