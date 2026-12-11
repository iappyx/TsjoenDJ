//! Beat-synced effects. One `Slot` can be any of them and switches without allocating.
//!
//! Times are in beats; `Beat` says how long a beat is and where in the music we are. Effects with
//! a tail (echo, ping-pong, reverb) let it ring out when they are switched off.
use crate::{Frame, finite, smooth::Smooth};
use std::f32::consts::{FRAC_PI_2, TAU};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Echo,
    PingPong,
    Reverb,
    Flanger,
    Phaser,
    Gate,
    Crusher,
    Roll,
    Riser,
    /// A filter that sweeps by itself in time with the music.
    Wobble,
    /// An echo with the wow, flutter and warmth of tape.
    TapeEcho,
    /// An echo whose repeats rise in pitch.
    Spiral,
    /// An old record: thin, wavering and crackling.
    Vinyl,
    /// The music ducks on every beat and swells back, like a sidechain.
    Pump,
    /// Up or down by as much as an octave, at the same tempo.
    Pitch,
    /// Denser and louder.
    Compressor,
}

impl Kind {
    /// In the order of their numbers in saved sets: new effects go at the end.
    pub const ALL: [Self; 16] = [
        Self::Echo,
        Self::PingPong,
        Self::Reverb,
        Self::Flanger,
        Self::Phaser,
        Self::Gate,
        Self::Crusher,
        Self::Roll,
        Self::Riser,
        Self::Wobble,
        Self::TapeEcho,
        Self::Spiral,
        Self::Vinyl,
        Self::Pump,
        Self::Pitch,
        Self::Compressor,
    ];

    fn has_tail(self) -> bool {
        matches!(self, Self::Echo | Self::PingPong | Self::Reverb | Self::TapeEcho | Self::Spiral)
    }
}

/// Musical time for one output frame.
#[derive(Debug, Clone, Copy)]
pub struct Beat {
    /// Beats since some downbeat; only its position within a bar or loop matters.
    pub position: f64,
    /// Output frames per beat.
    pub frames: f64,
}

/// What the knobs say.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Settings {
    pub kind: Kind,
    pub on: bool,
    /// How much of the effect is heard, 0 to 1.
    pub amount: f32,
    /// Character of the effect, 0 to 1: feedback, size, depth…
    pub color: f32,
    /// Length of the effect in beats.
    pub beats: f32,
}

impl Default for Settings {
    fn default() -> Self {
        Self { kind: Kind::Echo, on: false, amount: 0.5, color: 0.5, beats: 0.5 }
    }
}

/// Seconds of memory for echoes and rolls.
const MEMORY: f32 = 8.0;
/// Delay lines of the reverb in ms. No common factors, so echoes never pile up.
const LINES: [f32; 8] = [29.7, 37.1, 41.1, 43.7, 53.3, 61.7, 71.9, 83.3];

/// A delay line that forgets by counting instead of clearing, which would take too long.
struct Memory {
    data: Vec<Frame>,
    at: usize,
    valid: usize,
}

impl Memory {
    fn new(frames: usize) -> Self {
        Self { data: vec![[0.0; 2]; frames.next_power_of_two()], at: 0, valid: 0 }
    }

    fn forget(&mut self) {
        self.valid = 0;
    }

    #[inline]
    fn write(&mut self, x: Frame) {
        self.data[self.at] = x;
        self.at = (self.at + 1) & (self.data.len() - 1);
        self.valid = (self.valid + 1).min(self.data.len());
    }

    /// Frame written `back` frames ago (1 is the latest).
    #[inline]
    fn whole(&self, back: usize) -> Frame {
        if back == 0 || back > self.valid {
            return [0.0; 2];
        }
        self.data[(self.at + self.data.len() - back) & (self.data.len() - 1)]
    }

    #[inline]
    fn read(&self, back: f32) -> Frame {
        let back = back.clamp(1.0, self.data.len() as f32 - 2.0);
        let (i, f) = (back as usize, back.fract());
        let (a, b) = (self.whole(i), self.whole(i + 1));
        [a[0] + (b[0] - a[0]) * f, a[1] + (b[1] - a[1]) * f]
    }
}

pub struct Slot {
    settings: Settings,
    /// Effect being rendered; changes only once the previous one has faded out.
    active: Kind,
    send: Smooth,
    wet: Smooth,
    amount: Smooth,
    color: Smooth,
    memory: Memory,
    lines: [Vec<f32>; 8],
    line_at: [usize; 8],
    damp: [f32; 8],
    delay: f32,
    low: Frame,
    high: Frame,
    stages: [Frame; 6],
    feedback: Frame,
    held: Frame,
    hold: f32,
    roll_from: Option<usize>,
    age: usize,
    noise: u32,
    band: [f32; 2],
    /// State-variable filter of the wobble, per channel: low and band.
    svf: [[f32; 2]; 2],
    /// Low- and high-pass state of the vinyl sound, per channel.
    thin: [[f32; 2]; 2],
    /// Where the read heads of the pitch shifter are, 0 to 1 of the window.
    heads: f32,
    /// Level the compressor follows.
    envelope: f32,
    /// Frames since anything was heard from the tail.
    quiet: usize,
    sample_rate: f32,
}

impl Slot {
    /// An echo that is off, for a signal at `sample_rate` Hz. Allocates 8 seconds of memory for
    /// echoes and rolls, so call it off the audio thread.
    pub fn new(sample_rate: f32) -> Self {
        Self {
            settings: Settings::default(),
            active: Kind::Echo,
            send: Smooth::new(0.0, 0.004, sample_rate),
            wet: Smooth::new(0.0, 0.006, sample_rate),
            amount: Smooth::new(0.5, 0.02, sample_rate),
            color: Smooth::new(0.5, 0.03, sample_rate),
            memory: Memory::new((MEMORY * sample_rate) as usize),
            lines: LINES.map(|ms| vec![0.0; (ms * 0.001 * sample_rate) as usize]),
            line_at: [0; 8],
            damp: [0.0; 8],
            delay: 0.0,
            low: [0.0; 2],
            high: [0.0; 2],
            stages: [[0.0; 2]; 6],
            feedback: [0.0; 2],
            held: [0.0; 2],
            hold: 0.0,
            roll_from: None,
            age: 0,
            noise: 0x2545_F491,
            band: [0.0; 2],
            svf: [[0.0; 2]; 2],
            thin: [[0.0; 2]; 2],
            heads: 0.0,
            envelope: 0.0,
            quiet: usize::MAX,
            sample_rate,
        }
    }

    /// Turns the knobs. `amount` and `color` are clamped to 0 to 1 and `beats` to 1/32 to 32 beats;
    /// settings that are not finite numbers are ignored. Switching on, or to another effect,
    /// starts it fresh.
    pub fn set(&mut self, s: Settings) {
        if ![s.amount, s.color, s.beats].iter().all(|v| v.is_finite()) {
            return;
        }
        let starts = s.on && (!self.settings.on || s.kind != self.settings.kind);
        self.settings = Settings {
            amount: s.amount.clamp(0.0, 1.0),
            color: s.color.clamp(0.0, 1.0),
            beats: s.beats.clamp(1.0 / 32.0, 32.0),
            ..s
        };
        self.amount.set(self.settings.amount);
        self.color.set(self.settings.color);
        if starts && s.kind == self.active {
            self.begin();
        }
    }

    /// Fresh start of the active effect. An echo that still rings keeps ringing.
    fn begin(&mut self) {
        if !self.active.has_tail() {
            self.memory.forget();
            self.stages = [[0.0; 2]; 6];
            self.feedback = [0.0; 2];
        }
        self.roll_from = None;
        self.age = 0;
    }

    /// True when the slot changes nothing, so it can be skipped.
    pub fn is_idle(&self) -> bool {
        !self.settings.on && self.quiet > self.sample_rate as usize
    }

    #[inline]
    fn noise(&mut self) -> f32 {
        self.noise ^= self.noise << 13;
        self.noise ^= self.noise >> 17;
        self.noise ^= self.noise << 5;
        self.noise as f32 / u32::MAX as f32 * 2.0 - 1.0
    }

    /// One frame through the effect. A sample that is not a finite number counts as silence, and
    /// an effect whose state overflowed starts over, so it can never stay silent for good.
    #[inline]
    pub fn tick(&mut self, x: Frame, beat: Beat) -> Frame {
        if self.is_idle() {
            return x;
        }
        let x = finite(x);
        let out = self.render(x, beat);
        if out[0].is_finite() && out[1].is_finite() {
            out
        } else {
            self.clear();
            x
        }
    }

    /// Forgets everything the effect holds.
    fn clear(&mut self) {
        self.memory.forget();
        for l in &mut self.lines {
            l.fill(0.0);
        }
        self.damp = [0.0; 8];
        self.delay = 0.0;
        self.low = [0.0; 2];
        self.high = [0.0; 2];
        self.stages = [[0.0; 2]; 6];
        self.feedback = [0.0; 2];
        self.held = [0.0; 2];
        self.hold = 0.0;
        self.roll_from = None;
        self.band = [0.0; 2];
        self.svf = [[0.0; 2]; 2];
        self.thin = [[0.0; 2]; 2];
        self.heads = 0.0;
        self.envelope = 0.0;
    }

    #[inline]
    fn render(&mut self, x: Frame, beat: Beat) -> Frame {
        let same = self.settings.kind == self.active;
        let on = self.settings.on && same;
        self.send.set(if on { 1.0 } else { 0.0 });
        let rings = self.active.has_tail() && same;
        self.wet.set(if on || rings { 1.0 } else { 0.0 });
        let (send, wet) = (self.send.tick(), self.wet.tick());
        if !same && wet == 0.0 {
            // The old effect is gone; start the new one.
            self.active = self.settings.kind;
            self.memory.forget();
            for l in &mut self.lines {
                l.fill(0.0);
            }
            self.damp = [0.0; 8];
            self.delay = 0.0;
            self.begin();
            return x;
        }
        self.age += 1;
        let (a, c) = (self.amount.tick(), self.color.tick());
        let length = (f64::from(self.settings.beats) * beat.frames) as f32;
        let phase = (beat.position / f64::from(self.settings.beats)).rem_euclid(1.0) as f32;
        let into = [x[0] * send, x[1] * send];
        let y = match self.active {
            Kind::Echo => self.echo(into, length, c, false),
            Kind::PingPong => self.echo(into, length, c, true),
            Kind::Reverb => self.reverb(into, c),
            Kind::Flanger => self.flanger(x, phase, c),
            Kind::Phaser => self.phaser(x, phase, c),
            Kind::Gate => gate(x, phase, c),
            Kind::Crusher => self.crusher(x, c),
            Kind::Roll => self.roll(x, length),
            Kind::Riser => self.riser(length, c),
            Kind::Wobble => self.wobble(x, phase, c),
            Kind::TapeEcho => self.tape(into, length, c),
            Kind::Spiral => self.spiral(into, length, c),
            Kind::Vinyl => self.vinyl(x, c),
            Kind::Pump => pump(x, phase, c),
            Kind::Pitch => self.pitch(x, c),
            Kind::Compressor => self.compress(x, c),
        };
        let mix = a * wet;
        let out = match self.active {
            // These add to the music...
            Kind::Echo | Kind::PingPong | Kind::Riser | Kind::TapeEcho | Kind::Spiral => {
                [x[0] + y[0] * mix, x[1] + y[1] * mix]
            }
            Kind::Reverb => [0, 1].map(|ch| x[ch] * (1.0 - 0.4 * mix * send) + y[ch] * mix),
            // ...and these replace it.
            Kind::Flanger
            | Kind::Phaser
            | Kind::Gate
            | Kind::Crusher
            | Kind::Roll
            | Kind::Wobble
            | Kind::Vinyl
            | Kind::Pump
            | Kind::Pitch
            | Kind::Compressor => [0, 1].map(|ch| x[ch] + (y[ch] - x[ch]) * mix),
        };
        let heard = on || (y[0].abs().max(y[1].abs()) * mix > 1e-5);
        self.quiet = if heard { 0 } else { self.quiet.saturating_add(1) };
        // An echo that is shorter than a second has surely said everything by then.
        if self.quiet == self.sample_rate as usize {
            let longest = length as usize + 1;
            if rings && longest > self.quiet && self.memory.valid > 0 && self.age < self.quiet + longest {
                self.quiet -= 1;
            }
        }
        out
    }

    fn echo(&mut self, x: Frame, length: f32, color: f32, cross: bool) -> Frame {
        // A new length glides like a tape machine, quickly enough to stay in time.
        self.delay = if self.delay == 0.0 { length } else { self.delay + (length - self.delay) * 0.0006 };
        if (self.delay - length).abs() < 0.01 {
            self.delay = length;
        }
        let y = self.memory.read(self.delay);
        let repeat = 0.25 + 0.67 * color;
        let mut back = [0.0; 2];
        for ch in 0..2 {
            // Every repeat loses some highs and lows, so echoes step back behind the music.
            self.low[ch] += (y[ch] - self.low[ch]) * 0.45;
            self.high[ch] += (self.low[ch] - self.high[ch]) * 0.012;
            back[ch] = ((self.low[ch] - self.high[ch]) * repeat).clamp(-1.5, 1.5);
        }
        self.memory.write(if cross {
            [f32::midpoint(x[0], x[1]) + back[1], back[0]]
        } else {
            [x[0] + back[0], x[1] + back[1]]
        });
        y
    }

    /// Feedback delay network with a Householder matrix (Jot and Chaigne, "Digital Delay
    /// Networks for Designing Artificial Reverberators", AES 1991).
    fn reverb(&mut self, x: Frame, size: f32) -> Frame {
        let seconds = 0.6 + 7.0 * size * size;
        let mut read = [0.0f32; 8];
        for (i, r) in read.iter_mut().enumerate() {
            let v = self.lines[i][self.line_at[i]];
            self.damp[i] += (v - self.damp[i]) * (0.62 - 0.25 * size);
            let loss = 10f32.powf(-3.0 * LINES[i] * 0.001 / seconds);
            *r = self.damp[i] * loss;
        }
        let sum = read.iter().sum::<f32>() * 0.25;
        let mut out = [0.0f32; 2];
        for i in 0..8 {
            let input = x[i % 2] * 0.45 * if i < 4 { 1.0 } else { -1.0 };
            let at = self.line_at[i];
            self.lines[i][at] = input + read[i] - sum;
            self.line_at[i] = (at + 1) % self.lines[i].len();
            out[i % 2] += read[i] * if (i / 2) % 2 == 0 { 1.0 } else { -1.0 };
        }
        out
    }

    fn flanger(&mut self, x: Frame, phase: f32, color: f32) -> Frame {
        let depth = 0.0035 * self.sample_rate;
        let y = [0, 1].map(|ch| {
            let sweep = 0.5 - 0.5 * (TAU * (phase + ch as f32 * 0.12)).cos();
            self.memory.read(0.0006 * self.sample_rate + depth * sweep)[ch]
        });
        let fb = 0.3 + 0.55 * color;
        self.memory.write([x[0] + y[0] * fb, x[1] + y[1] * fb].map(|v| v.clamp(-2.0, 2.0)));
        [0, 1].map(|ch| (x[ch] + y[ch]) * 0.72)
    }

    fn phaser(&mut self, x: Frame, phase: f32, color: f32) -> Frame {
        let mut out = [0.0; 2];
        for ch in 0..2 {
            let sweep = 0.5 - 0.5 * (TAU * (phase + ch as f32 * 0.1)).cos();
            let hz = 220.0 * 18f32.powf(sweep);
            let t = (std::f32::consts::PI * hz / self.sample_rate).tan();
            let k = (t - 1.0) / (t + 1.0);
            let mut v = x[ch] + self.feedback[ch] * 0.7 * color;
            for s in &mut self.stages {
                // First-order all-pass.
                let y = k * v + s[ch];
                s[ch] = v - k * y;
                v = y;
            }
            self.feedback[ch] = v.clamp(-2.0, 2.0);
            out[ch] = (x[ch] + v) * 0.72;
        }
        out
    }

    fn crusher(&mut self, x: Frame, color: f32) -> Frame {
        let step = 1.0 + 30.0 * color * color * self.sample_rate / 48_000.0;
        self.hold += 1.0;
        if self.hold >= step {
            self.hold -= step;
            let levels = 2f32.powf(9.0 - 5.5 * color);
            self.held = x.map(|v| (v * levels).round() / levels);
        }
        self.held
    }

    /// Plays the last piece over and over, from the moment it is switched on.
    fn roll(&mut self, x: Frame, length: f32) -> Frame {
        let length = (length.round() as usize).clamp(64, self.memory.data.len() - 1);
        let Some(captured) = self.roll_from else {
            self.memory.write(x);
            if self.age >= length {
                self.roll_from = Some(0);
            }
            return x;
        };
        let at = captured % length;
        self.roll_from = Some(at + 1);
        // Short fades hide the seam.
        let edge = (at.min(length - at) as f32 / 96.0).min(1.0);
        let y = self.memory.whole((self.memory.valid.min(length)).saturating_sub(at).max(1));
        [y[0] * edge, y[1] * edge]
    }

    /// A resonant low-pass that sweeps between 200 Hz and 8 kHz over the length of the effect.
    /// `color` sets the resonance. Same filter as the filter knob (Simper, Cytomic 2013).
    fn wobble(&mut self, x: Frame, phase: f32, color: f32) -> Frame {
        let sweep = 0.5 - 0.5 * (TAU * phase).cos();
        let hz = 200.0 * 40f32.powf(sweep);
        let g = (std::f32::consts::PI * (hz / self.sample_rate).min(0.45)).tan();
        let k = 2.0 - 1.85 * color;
        let a1 = 1.0 / (1.0 + g * (g + k));
        [0, 1].map(|ch| {
            let [ic1, ic2] = &mut self.svf[ch];
            let v3 = x[ch] - *ic2;
            let v1 = a1 * (*ic1 + g * v3);
            let v2 = *ic2 + g * v1;
            *ic1 = 2.0 * v1 - *ic1;
            *ic2 = 2.0 * v2 - *ic2;
            v2.clamp(-2.0, 2.0)
        })
    }

    /// An echo through tape: the delay wavers slowly, repeats get darker and gently saturate.
    fn tape(&mut self, x: Frame, length: f32, color: f32) -> Frame {
        let t = self.age as f32 / self.sample_rate;
        let wow = 1.0 + 0.0025 * (TAU * 0.6 * t).sin() + 0.0008 * (TAU * 6.3 * t).sin();
        self.delay = if self.delay == 0.0 { length } else { self.delay + (length - self.delay) * 0.0004 };
        let y = self.memory.read(self.delay * wow);
        let repeat = 0.3 + 0.6 * color;
        let mut back = [0.0; 2];
        for ch in 0..2 {
            self.low[ch] += (y[ch] - self.low[ch]) * 0.28;
            self.high[ch] += (self.low[ch] - self.high[ch]) * 0.02;
            back[ch] = ((self.low[ch] - self.high[ch]) * repeat * 1.3).tanh() / 1.3;
        }
        self.memory.write([x[0] + back[0], x[1] + back[1]]);
        y
    }

    /// An echo whose delay shrinks while it repeats, so every repeat sounds higher, and starts
    /// over every eight lengths.
    fn spiral(&mut self, x: Frame, length: f32, color: f32) -> Frame {
        let cycle = (self.age as f32 / (length.max(64.0) * 8.0)).fract();
        let delay = length * (1.0 - 0.45 * cycle);
        let y = self.memory.read(delay);
        let repeat = 0.45 + 0.45 * color;
        let mut back = [0.0; 2];
        for ch in 0..2 {
            self.low[ch] += (y[ch] - self.low[ch]) * 0.5;
            self.high[ch] += (self.low[ch] - self.high[ch]) * 0.01;
            back[ch] = ((self.low[ch] - self.high[ch]) * repeat).clamp(-1.5, 1.5);
        }
        self.memory.write([x[0] + back[0], x[1] + back[1]]);
        y
    }

    /// Thin like an old record, with a slow waver and crackle; `color` makes it older.
    fn vinyl(&mut self, x: Frame, color: f32) -> Frame {
        let t = self.age as f32 / self.sample_rate;
        let back = 0.0015 * self.sample_rate * (1.0 + 0.6 * (TAU * 0.55 * t).sin());
        self.memory.write(x);
        let w = self.memory.read(back.max(2.0));
        let top = 1.0 - (-TAU * (5500.0 - 3500.0 * color) / self.sample_rate).exp();
        let bottom = 1.0 - (-TAU * 180.0 / self.sample_rate).exp();
        let crackle = {
            let n = self.noise();
            if n.abs() > 1.0 - 0.0006 * (0.3 + color) { n * 0.25 } else { 0.0 }
        };
        let hiss = self.noise() * 0.004 * color;
        [0, 1].map(|ch| {
            let [lp, hp] = &mut self.thin[ch];
            *lp += (w[ch] - *lp) * top;
            *hp += (*lp - *hp) * bottom;
            (*lp - *hp) * 1.2 + crackle + hiss
        })
    }

    /// Shifts the pitch by -12 to +12 semitones (`color` 0 to 1, 0.5 is none) with two read
    /// heads that move through a 50 ms window at another speed than the music, and cross-fade so
    /// that neither is heard at the moment it jumps back.
    fn pitch(&mut self, x: Frame, color: f32) -> Frame {
        self.memory.write(x);
        let semitones = ((color - 0.5) * 24.0).round();
        let ratio = 2f32.powf(semitones / 12.0);
        let window = 0.05 * self.sample_rate;
        self.heads = (self.heads + (1.0 - ratio) / window).rem_euclid(1.0);
        let mut out = [0.0f32; 2];
        for k in 0..2 {
            let p = (self.heads + k as f32 * 0.5).fract();
            let gain = (std::f32::consts::PI * p).sin().powi(2);
            let y = self.memory.read(2.0 + p * window);
            out = [out[0] + y[0] * gain, out[1] + y[1] * gain];
        }
        out
    }

    /// A feed-forward compressor: 4 to 1 above a threshold that `color` lowers from -6 to -30 dB,
    /// with most of the gain it takes away given back.
    fn compress(&mut self, x: Frame, color: f32) -> Frame {
        let level = x[0].abs().max(x[1].abs());
        let attack = 1.0 - (-1.0 / (0.004 * self.sample_rate)).exp();
        let release = 1.0 - (-1.0 / (0.15 * self.sample_rate)).exp();
        self.envelope += (level - self.envelope) * if level > self.envelope { attack } else { release };
        let threshold = -6.0 - 24.0 * color;
        let over = (20.0 * self.envelope.max(1e-6).log10() - threshold).max(0.0);
        let reduce = over * (1.0 - 1.0 / 4.0);
        let makeup = -threshold * 0.75 * 0.6;
        let g = 10f32.powf((makeup - reduce) / 20.0);
        [x[0] * g, x[1] * g]
    }

    /// Noise that climbs over eight lengths of the effect, then starts again.
    fn riser(&mut self, length: f32, color: f32) -> Frame {
        let t = (self.age as f32 / length.max(1.0) / 8.0).fract();
        let hz = 180.0 * (20.0 + 40.0 * color).powf(t);
        let f = 2.0 * (std::f32::consts::PI * (hz / self.sample_rate).min(0.2)).sin();
        let n = self.noise();
        self.band[0] += f * self.band[1];
        let high = n - self.band[0] - 0.35 * self.band[1];
        self.band[1] += f * high;
        let v = self.band[1] * 0.22 * (0.15 + 0.85 * t);
        [v, v]
    }
}

/// Ducks on the beat and swells back over its length; `color` sets how deep.
fn pump(x: Frame, phase: f32, color: f32) -> Frame {
    let depth = 0.5 + 0.48 * color;
    // A quick drop and a smooth curve back up, like a compressor keyed by a kick.
    let g = 1.0 - depth * (1.0 - phase).powi(3);
    [x[0] * g, x[1] * g]
}

/// Opens on the beat and closes halfway; `color` sets how long it stays open.
fn gate(x: Frame, phase: f32, color: f32) -> Frame {
    let open = 0.2 + 0.6 * color;
    let edge = 0.03;
    let g = if phase < edge {
        (phase / edge * FRAC_PI_2).sin()
    } else if phase < open {
        1.0
    } else {
        (1.0 - (phase - open) / edge).clamp(0.0, 1.0)
    };
    [x[0] * g, x[1] * g]
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("fx/tests.rs");
}
