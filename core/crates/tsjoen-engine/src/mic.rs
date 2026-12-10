//! The microphone channel: gain, tone, echo and reverb, and talkover, which takes the music down
//! while someone speaks.
use tsjoen_core::{MicSettings, db_to_gain};
use tsjoen_dsp::{
    Frame, finite,
    fx::{Beat, Kind, Settings, Slot},
    smooth::Smooth,
};

/// Above this level (about -34 dBFS after the gain) someone is speaking.
const SPEAKING: f32 = 0.02;
/// Pauses between words shorter than this keep the music down, so it does not pump.
const HOLD: f32 = 0.35;

pub struct Mic {
    on: Smooth,
    gain: Smooth,
    low: Smooth,
    high: Smooth,
    /// One-pole low-passes for the shelves, at 250 Hz and 3 kHz.
    lp_low: f64,
    lp_high: f64,
    k_low: f64,
    k_high: f64,
    echo: Slot,
    reverb: Slot,
    talkover: bool,
    depth: f32,
    envelope: f32,
    held: f32,
    duck: f32,
    attack: f32,
    release: f32,
    follow: [f32; 2],
    level: f32,
    fall: f32,
    sample_rate: f32,
}

impl Mic {
    /// A microphone channel that is off, for a signal at `sample_rate` Hz. Allocates the memory of
    /// its echo and reverb, so call it off the audio thread.
    pub fn new(sample_rate: f32) -> Self {
        let k = |hz: f64| 1.0 - (-std::f64::consts::TAU * hz / f64::from(sample_rate)).exp();
        let coeff = |seconds: f32| 1.0 - (-1.0 / (seconds * sample_rate)).exp();
        Self {
            on: Smooth::new(0.0, 0.01, sample_rate),
            gain: Smooth::new(1.0, 0.02, sample_rate),
            low: Smooth::new(1.0, 0.02, sample_rate),
            high: Smooth::new(1.0, 0.02, sample_rate),
            lp_low: 0.0,
            lp_high: 0.0,
            k_low: k(250.0),
            k_high: k(3000.0),
            echo: Slot::new(sample_rate),
            reverb: Slot::new(sample_rate),
            talkover: false,
            depth: 1.0,
            envelope: 0.0,
            held: 0.0,
            duck: 1.0,
            // The music goes down in 40 ms and comes back in 400 ms.
            attack: coeff(0.04),
            release: coeff(0.4),
            follow: [coeff(0.005), coeff(0.15)],
            level: 0.0,
            fall: (-1.0 / (0.17 * sample_rate)).exp(),
            sample_rate,
        }
    }

    /// Applies the settings. Values that are not numbers keep what was there.
    pub fn set(&mut self, s: MicSettings) {
        self.on.set(if s.on { 1.0 } else { 0.0 });
        if !s.gain_db.is_nan() {
            self.gain.set(db_to_gain(s.gain_db.clamp(-24.0, 24.0)));
        }
        self.low.set(s.low.clamp(0.0, 2.0));
        self.high.set(s.high.clamp(0.0, 2.0));
        self.talkover = s.talkover && s.on;
        if !s.depth_db.is_nan() {
            self.depth = db_to_gain(s.depth_db.clamp(-40.0, 0.0));
        }
        let effect = |kind, amount: f32, color, beats| Settings {
            kind,
            on: amount > 0.0,
            amount: amount.clamp(0.0, 1.0),
            color,
            beats,
        };
        self.echo.set(effect(Kind::Echo, s.echo, 0.45, 0.75));
        self.reverb.set(effect(Kind::Reverb, s.reverb, 0.6, 1.0));
    }

    /// One frame: the voice to add to the master, and the gain for the music. Real-time safe.
    #[inline]
    pub fn tick(&mut self, input: Frame, beat: Beat) -> (Frame, f32) {
        let on = self.on.tick();
        let gain = self.gain.tick();
        let (low, high) = (self.low.tick(), self.high.tick());
        // Microphones are mono: the first input channel. Damage becomes silence before it can
        // reach the filters.
        let x = f64::from(finite([input[0] * gain * on, 0.0])[0]);
        self.lp_low += (x - self.lp_low) * self.k_low;
        self.lp_high += (x - self.lp_high) * self.k_high;
        let y = (x + f64::from(low - 1.0) * self.lp_low + f64::from(high - 1.0) * (x - self.lp_high)) as f32;
        let y = if y.is_finite() {
            y
        } else {
            (self.lp_low, self.lp_high) = (0.0, 0.0);
            0.0
        };
        let wet = self.reverb.tick(self.echo.tick([y, y], beat), beat);
        self.level = y.abs().max(self.level * self.fall);
        let a = y.abs();
        self.envelope += (a - self.envelope) * if a > self.envelope { self.follow[0] } else { self.follow[1] };
        if self.talkover && self.envelope > SPEAKING {
            self.held = HOLD;
        } else {
            self.held = (self.held - 1.0 / self.sample_rate).max(0.0);
        }
        let target = if self.talkover && self.held > 0.0 { self.depth } else { 1.0 };
        self.duck += (target - self.duck) * if target < self.duck { self.attack } else { self.release };
        if !self.duck.is_finite() {
            self.duck = 1.0;
        }
        (finite(wet), self.duck)
    }

    /// Level of the voice, linear, for the meter.
    pub fn level(&self) -> f32 {
        self.level
    }

    /// How far the music is down, in dB.
    pub fn ducking_db(&self) -> f32 {
        tsjoen_core::gain_to_db(self.duck)
    }
}
