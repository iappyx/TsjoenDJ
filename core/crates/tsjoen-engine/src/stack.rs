//! Stack: loops caught from the decks and the microphone, layered on a clock of their own. The
//! clock follows the leading deck while one plays and runs on by itself when none does, so the
//! layers keep going after the decks stop. Every layer plays where the clock is, so layers never
//! drift apart.
use crate::{Audio, engine::QUANTUM};
use std::sync::Arc;
use tsjoen_core::{DeckId, LAYERS};
use tsjoen_dsp::{
    Frame,
    filter::KnobFilter,
    finite,
    fx::{Beat, Kind, Settings, Slot as Effect},
    sinc::Sinc,
    smooth::Smooth,
};

/// Frames at each end of a loop or a pattern step that fade, so a seam does not click (about 1.3 ms).
const SEAM: f64 = 64.0;
/// Slices of a chopped layer, and steps of a pattern.
pub const SLICES: usize = 16;
/// Beats in a bar of the stack.
const BAR: f64 = 4.0;
/// Beats the clock may be off from the leading deck before it lines up again: a jump in the deck.
const SLACK: f64 = 0.25;
/// Frames of memory of the key shifter: twice its window of 50 ms at 48 kHz and more.
const PITCH_MEMORY: usize = 8192;

/// What a layer is being filled from, if anything.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Record {
    No,
    /// The microphone.
    Mic,
    /// What the other layers play: a bounce.
    Stack,
}

/// A loop for a layer, prepared off the audio thread.
pub struct Layer {
    pub audio: Audio,
    /// Beats the loop lasts.
    pub beats: f64,
    /// Stack beat at which the loop's first frame plays.
    pub anchor: f64,
    /// Stack beat from which it is heard.
    pub from: f64,
    /// Filled here until `from`. Its audio is then `Audio::Memory` that nobody else holds, so it
    /// can be written on the audio thread.
    pub record: Record,
}

/// Shifts the key of a layer by up to an octave without changing its tempo: two read heads glide
/// through 50 ms of memory, crossfading. Its delay averages half a window, which the layer makes
/// up for by reading that much ahead.
struct Pitch {
    memory: Box<[Frame]>,
    at: usize,
    heads: f32,
    window: f32,
}

impl Pitch {
    fn new(out_rate: f32) -> Self {
        Self { memory: vec![[0.0; 2]; PITCH_MEMORY].into_boxed_slice(), at: 0, heads: 0.0, window: 0.05 * out_rate }
    }

    /// Frames it delays the sound on average.
    fn delay(&self) -> f64 {
        f64::from(self.window) / 2.0 + 2.0
    }

    fn read(&self, back: f32) -> Frame {
        let n = self.memory.len();
        let i = back.floor();
        let f = back - i;
        let at = |k: usize| self.memory[(self.at + n - (k % n)) % n];
        let (a, b) = (at(i as usize), at(i as usize + 1));
        [a[0] + (b[0] - a[0]) * f, a[1] + (b[1] - a[1]) * f]
    }

    fn tick(&mut self, x: Frame, semitones: f32) -> Frame {
        self.at = (self.at + 1) % self.memory.len();
        self.memory[self.at] = x;
        let ratio = 2f32.powf(semitones / 12.0);
        self.heads = (self.heads + (1.0 - ratio) / self.window).rem_euclid(1.0);
        let mut out = [0.0f32; 2];
        for k in 0..2 {
            let p = (self.heads + k as f32 * 0.5).fract();
            let gain = (std::f32::consts::PI * p).sin().powi(2);
            let y = self.read(2.0 + p * self.window);
            out = [out[0] + y[0] * gain, out[1] + y[1] * gain];
        }
        out
    }
}

/// What a layer does to its loop.
#[derive(Clone, Copy)]
struct Shape {
    /// Share of the loop that repeats: 1, ½, ¼ or ⅛.
    span: f64,
    reverse: bool,
    /// The slice each of the 16 steps plays; a negative number is a silent step.
    pattern: Option<[i8; SLICES]>,
    semitones: f32,
}

impl Default for Shape {
    fn default() -> Self {
        Self { span: 1.0, reverse: false, pattern: None, semitones: 0.0 }
    }
}

struct Slot {
    layer: Option<Box<Layer>>,
    /// Level the DJ set, linear.
    level: f32,
    /// Switched on; a switch waits for its bar.
    on: bool,
    switch: Option<(bool, f64)>,
    gain: Smooth,
    shape: Shape,
    chopped: bool,
    /// Slice a pad plays, and the stack beat it starts at.
    pad: Option<(u8, f64)>,
    /// Fading out before the layer goes.
    leaving: bool,
    filter: KnobFilter,
    effect: Effect,
    /// The DJ put a roll on this layer, and whether it rolls now: only while the layer plays.
    roll: bool,
    rolling: bool,
    pitch: Pitch,
}

/// A roll of a quarter beat, on or off.
fn roll(on: bool) -> Settings {
    Settings { kind: Kind::Roll, on, amount: 1.0, color: 0.5, beats: 0.25 }
}

pub struct Stack {
    slots: [Slot; LAYERS],
    /// Layers that faded out, to be freed elsewhere.
    done: [Option<Box<Layer>>; LAYERS],
    /// Clock in beats at the start of the quantum being rendered.
    beat: f64,
    /// Whole beats between the clock and the leading deck's beat.
    offset: f64,
    locked: bool,
    /// Beat on which the first bar starts.
    origin: f64,
    level: Smooth,
    /// Its share of the crossfader: 1 unless the crossfader runs from A through the stack to B.
    mash: Smooth,
    /// Layer that stays during a drop.
    keep: Option<u8>,
    dropped: bool,
    /// Stack beat at which a drop ends, and the deck that starts then.
    release: Option<(f64, Option<DeckId>)>,
    /// Deck to start, and the stack beat to start it at.
    start: Option<(DeckId, f64)>,
    sounding: u64,
    /// Loudest sample heard in the last quantum, linear.
    peak: f32,
    /// Output frames between a sound reaching the microphone and the frame it is mixed into.
    mic_delay: f64,
}

impl Stack {
    /// An empty stack for output at `out_rate` Hz. Allocates the effects of every layer, so not
    /// for the audio thread.
    pub fn new(out_rate: f32) -> Self {
        Self {
            slots: std::array::from_fn(|_| Slot {
                layer: None,
                level: 1.0,
                on: true,
                switch: None,
                // Mutes and pads switch within about 4 ms: quick, without a click.
                gain: Smooth::new(0.0, 0.004, out_rate),
                shape: Shape::default(),
                chopped: false,
                pad: None,
                leaving: false,
                filter: KnobFilter::new(out_rate),
                effect: Effect::new(out_rate),
                roll: false,
                rolling: false,
                pitch: Pitch::new(out_rate),
            }),
            done: Default::default(),
            beat: 0.0,
            offset: 0.0,
            locked: false,
            origin: 0.0,
            level: Smooth::new(1.0, 0.01, out_rate),
            mash: Smooth::new(1.0, 0.002, out_rate),
            keep: None,
            dropped: false,
            release: None,
            start: None,
            sounding: 0,
            peak: 0.0,
            mic_delay: 0.0,
        }
    }

    /// Puts a loop on layer `slot`, or lets the loop there fade out with `None`. Returns what can
    /// be freed elsewhere now: the loop that was there, or `layer` if the slot does not exist.
    /// The first loop of an empty stack starts its first bar. A new loop starts switched on, plain.
    pub fn load(&mut self, slot: u8, layer: Option<Box<Layer>>) -> Option<Box<Layer>> {
        let empty = self.layers() == 0;
        let Some(s) = self.slots.get_mut(slot as usize) else { return layer };
        let Some(new) = layer else {
            s.leaving = s.layer.is_some();
            return None;
        };
        if empty {
            self.origin = new.anchor;
        }
        let old = s.layer.replace(new);
        (s.level, s.on, s.switch, s.shape, s.chopped, s.pad, s.leaving) =
            (1.0, true, None, Shape::default(), false, None, false);
        s.gain.snap(0.0);
        s.filter.set(0.0);
        s.filter.reset();
        s.effect.set(Settings::default());
        (s.roll, s.rolling) = (false, false);
        old
    }

    /// A layer that finished fading out, to be freed elsewhere.
    pub fn take_done(&mut self) -> Option<Box<Layer>> {
        self.done.iter_mut().find_map(Option::take)
    }

    fn slot(&mut self, slot: u8) -> Option<&mut Slot> {
        self.slots.get_mut(slot as usize)
    }

    /// Level of the whole stack, linear, 0.0 to 1.5.
    pub fn set_level(&mut self, level: f32) {
        self.level.set(if level.is_nan() { 0.0 } else { level.clamp(0.0, 1.5) });
    }

    /// The stack's share of the crossfader, linear, 0.0 to 1.0.
    pub fn set_mash(&mut self, gain: f32) {
        self.mash.set(if gain.is_nan() { 0.0 } else { gain.clamp(0.0, 1.0) });
    }

    /// Level of one layer, linear, 0.0 to 1.5.
    pub fn set_layer_level(&mut self, slot: u8, level: f32) {
        if let Some(s) = self.slot(slot) {
            s.level = if level.is_nan() { 0.0 } else { level.clamp(0.0, 1.5) };
        }
    }

    /// Switches a layer on or off on the next bar.
    pub fn switch(&mut self, slot: u8, on: bool) {
        let at = self.next_bar();
        if let Some(s) = self.slot(slot) {
            s.switch = Some((on, at));
        }
    }

    /// Repeats only the first `span` of a layer's loop: 1, ½, ¼ or ⅛.
    pub fn set_span(&mut self, slot: u8, span: f64) {
        let span = if span.is_finite() { span.clamp(0.125, 1.0) } else { 1.0 };
        if let Some(s) = self.slot(slot) {
            s.shape.span = span;
        }
    }

    pub fn set_reverse(&mut self, slot: u8, on: bool) {
        if let Some(s) = self.slot(slot) {
            s.shape.reverse = on;
        }
    }

    /// Which slice each of the 16 steps plays, a negative number for silence; `None` plays the
    /// loop as it is.
    pub fn set_pattern(&mut self, slot: u8, steps: Option<[i8; SLICES]>) {
        if let Some(s) = self.slot(slot) {
            s.shape.pattern = steps.map(|p| p.map(|v| if (v as usize) < SLICES { v } else { -1 }));
        }
    }

    /// Shifts the key of a layer by `semitones`, -12 to 12, keeping its tempo.
    pub fn set_key(&mut self, slot: u8, semitones: f32) {
        if let Some(s) = self.slot(slot) {
            s.shape.semitones = if semitones.is_finite() { semitones.clamp(-12.0, 12.0) } else { 0.0 };
        }
    }

    /// The filter of a layer: -1.0 low-pass, 0.0 off, 1.0 high-pass.
    pub fn set_filter(&mut self, slot: u8, amount: f32) {
        if let Some(s) = self.slot(slot).filter(|_| amount.is_finite()) {
            s.filter.set(amount);
        }
    }

    /// An effect on a layer: 0 an echo of ¾ beat, 1 a roll of a quarter beat; `None` switches it
    /// off, letting an echo ring out. A roll only rolls while its layer plays: it stops with it
    /// and catches afresh when it plays again.
    pub fn set_effect(&mut self, slot: u8, kind: Option<u8>) {
        if let Some(s) = self.slot(slot) {
            let settings = match kind {
                Some(0) => Settings { kind: Kind::Echo, on: true, amount: 0.55, color: 0.45, beats: 0.75 },
                Some(_) => roll(true),
                None => Settings { on: false, ..Settings::default() },
            };
            let kind = if settings.on { settings.kind } else { Kind::Echo };
            s.effect.set(Settings { kind, ..settings });
            s.roll = kind == Kind::Roll && settings.on;
            s.rolling = s.roll;
        }
    }

    /// A chopped layer only sounds where a pad plays it.
    pub fn set_chopped(&mut self, slot: u8, on: bool) {
        if let Some(s) = self.slot(slot) {
            (s.chopped, s.pad) = (on, None);
        }
    }

    /// Plays slice `slice` (0 to 15) of a chopped layer from the next sixteenth note, or stops.
    pub fn pad(&mut self, slot: u8, slice: Option<u8>) {
        let next = (self.beat * 4.0).ceil() / 4.0;
        if let Some(s) = self.slot(slot) {
            s.pad = slice.filter(|k| usize::from(*k) < SLICES).map(|k| (k, next));
        }
    }

    /// Mutes every layer but `keep`; `None` brings them back on the next bar, with `into`
    /// starting that deck instead while the stack goes silent.
    pub fn drop_to(&mut self, keep: Option<u8>, into: Option<DeckId>) {
        match keep {
            Some(k) => (self.dropped, self.keep, self.release) = (true, Some(k), None),
            None if self.dropped => self.release = Some((self.next_bar(), into)),
            None => {}
        }
    }

    /// Starts `deck` on the next bar.
    pub fn start_deck(&mut self, deck: DeckId) {
        self.start = Some((deck, self.next_bar()));
    }

    /// Forgets the deck `start_deck` would start.
    pub fn cancel_start(&mut self) {
        self.start = None;
    }

    /// Output frames between a sound reaching the microphone and the frame it is mixed into:
    /// what is caught from the microphone moves that much earlier, so it lands on the beat the
    /// singer heard. Real-time safe.
    pub fn set_mic_delay(&mut self, frames: f64) {
        self.mic_delay = if frames.is_finite() { frames.clamp(0.0, 1e6) } else { 0.0 };
    }

    /// Stack beat of the next bar line after now.
    fn next_bar(&self) -> f64 {
        self.origin + BAR * (((self.beat - self.origin) / BAR).floor() + 1.0)
    }

    /// Layers that hold a loop or are catching one, one bit each.
    pub fn layers(&self) -> u64 {
        self.slots.iter().enumerate().filter(|(_, s)| s.layer.is_some() && !s.leaving).fold(0, |m, (i, _)| m | 1 << i)
    }

    /// Layers heard now, one bit each.
    pub fn sounding(&self) -> u64 {
        self.sounding
    }

    /// Loudest sample of the stack in the last quantum, linear.
    pub fn peak(&self) -> f32 {
        self.peak
    }

    /// The clock, in beats, at the start of the quantum being rendered.
    pub fn beat(&self) -> f64 {
        self.beat
    }

    /// Beat on which the first bar starts.
    pub fn origin(&self) -> f64 {
        self.origin
    }

    /// Whether decks can follow the stack: it holds a loop and can be heard.
    pub fn leads(&self) -> bool {
        self.layers() != 0 && self.level.target() > 0.0 && self.mash.target() > 0.0
    }

    /// Lines the clock up with the leading deck's beat at the start of this quantum, keeping a
    /// whole number of beats between them; without one the clock runs on.
    pub fn follow(&mut self, deck_beat: Option<f64>) {
        match deck_beat {
            Some(d) => {
                if !self.locked || (self.beat - (d + self.offset)).abs() > SLACK {
                    self.offset = (self.beat - d).round();
                    self.locked = true;
                }
                self.beat = d + self.offset;
            }
            None => self.locked = false,
        }
    }

    /// Adds one quantum to `out`, catching `mic` where a layer records it, with `beat_frames`
    /// output frames per beat. Moves the clock on. Returns a deck to start now. Real-time safe.
    pub fn render(
        &mut self,
        out: &mut [Frame; QUANTUM],
        mic: &[Frame; QUANTUM],
        beat_frames: f64,
        sinc: &Sinc,
    ) -> Option<DeckId> {
        let per_frame = 1.0 / beat_frames.max(1.0);
        let end = self.beat + QUANTUM as f64 * per_frame;
        let mut start = None;
        if let Some((_, into)) = self.release.filter(|(at, _)| *at < end) {
            (self.dropped, self.keep, self.release) = (false, None, None);
            if let Some(d) = into {
                start = Some(d);
                self.level.set(0.0);
            }
        }
        if let Some((d, _)) = self.start.filter(|(_, at)| *at < end) {
            start = Some(d);
            self.start = None;
        }
        if self.slots.iter().all(|s| s.layer.is_none() && s.effect.is_idle()) {
            (self.sounding, self.peak) = (0, 0.0);
            self.beat = end;
            return start;
        }
        let (mut sounding, mut peak) = (0, 0.0f32);
        let mic_late = self.mic_delay * per_frame;
        for (f, o) in out.iter_mut().enumerate() {
            let b = self.beat + f as f64 * per_frame;
            let level = self.level.tick() * self.mash.tick();
            let mut mix = [0.0f32; 2];
            for (i, s) in self.slots.iter_mut().enumerate() {
                let y = s.frame(i, b, beat_frames, (self.dropped, self.keep), (mic[f], mic_late), sinc);
                if y[0].abs().max(y[1].abs()) * level > 0.01 {
                    sounding |= 1 << i;
                }
                mix = [mix[0] + y[0], mix[1] + y[1]];
            }
            for s in &mut self.slots {
                if let Some(l) = s.layer.as_deref_mut().filter(|l| l.record == Record::Stack) {
                    record(l, b, mix);
                }
            }
            let y = [mix[0] * level, mix[1] * level];
            peak = peak.max(y[0].abs()).max(y[1].abs());
            *o = [o[0] + y[0], o[1] + y[1]];
        }
        for (s, done) in self.slots.iter_mut().zip(&mut self.done) {
            if s.leaving && s.gain.value() < 1e-4 && s.effect.is_idle() && done.is_none() {
                *done = s.layer.take();
                s.leaving = false;
            }
        }
        (self.sounding, self.peak) = (sounding, peak);
        self.beat = end;
        start
    }
}

impl Slot {
    /// One frame of this layer at stack beat `b`: its loop shaped, keyed, filtered and through its
    /// effect, at its gain. `drop` says whether a drop is on and which layer it keeps; `mic` is
    /// the microphone's frame and how many beats late it arrives.
    #[inline]
    fn frame(
        &mut self,
        i: usize,
        b: f64,
        beat_frames: f64,
        drop: (bool, Option<u8>),
        mic: (Frame, f64),
        sinc: &Sinc,
    ) -> Frame {
        if let Some((on, _)) = self.switch.filter(|(_, at)| b >= *at) {
            (self.on, self.switch) = (on, None);
        }
        let Some(l) = self.layer.as_deref_mut() else {
            let y = self.filter.tick([0.0; 2]);
            return self.effect.tick(y, Beat { position: b, frames: beat_frames });
        };
        if l.record == Record::Mic {
            record(l, b - mic.1, mic.0);
        }
        let pad = self.pad.filter(|(_, at)| b >= *at);
        let heard = b >= l.from && l.record == Record::No && !self.leaving;
        let kept = !drop.0 || drop.1 == Some(i as u8);
        let on = heard && kept && self.on && (!self.chopped || pad.is_some());
        self.gain.set(if on { self.level } else { 0.0 });
        let g = self.gain.tick();
        if self.roll && on && !self.rolling {
            self.effect.set(roll(true));
            self.rolling = true;
        } else if self.rolling && !on && g < 1e-4 {
            self.effect.set(roll(false));
            self.rolling = false;
        }
        let shifting = self.shape.semitones != 0.0;
        let mut x = [0.0f32; 2];
        if g >= 1e-4 {
            // A shifted key comes out late by half a window, so it is read that much ahead.
            let ahead = if shifting { self.pitch.delay() / beat_frames } else { 0.0 };
            let frames = l.audio.frames() as f64;
            let beats = l.beats.max(1e-3);
            let at = match pad {
                Some((k, at)) if self.chopped => {
                    let rel = (f64::from(k) * beats / SLICES as f64 + (b + ahead - at)).rem_euclid(beats);
                    let pos = rel / beats * frames;
                    Some((rel, (pos.min(frames - pos) / SEAM).clamp(0.0, 1.0)))
                }
                _ => self.shape.place(b + ahead - l.anchor, beats, SEAM * beats / frames.max(1.0)),
            };
            if let Some((rel, seam)) = at {
                let pos = rel / beats * frames;
                let step = frames / beats / beat_frames.max(1.0);
                let v = finite(sinc.read(l.audio.samples(), pos, step));
                let gain = g * seam as f32;
                x = [v[0] * gain, v[1] * gain];
            }
        }
        if shifting {
            x = self.pitch.tick(x, self.shape.semitones);
        }
        let x = self.filter.tick(x);
        let y = self.effect.tick(x, Beat { position: b, frames: beat_frames });
        if self.rolling {
            // What the roll repeats fades with the layer.
            let fade = if self.level > 0.0 { (g / self.level).clamp(0.0, 1.0) } else { 0.0 };
            return [y[0] * fade, y[1] * fade];
        }
        y
    }
}

impl Shape {
    /// Where in the loop to play at `rel` beats after its anchor, in beats from its start, and a
    /// gain from 0 to 1 that fades the seams, over `seam` beats where the part that repeats starts
    /// again, and at the edges of pattern steps; `None` for a silent step.
    fn place(&self, rel: f64, beats: f64, seam: f64) -> Option<(f64, f64)> {
        let beats = beats.max(1e-3);
        let length = beats * self.span;
        let mut at = rel.rem_euclid(length);
        let ends = (at.min(length - at) / seam.max(1e-9)).clamp(0.0, 1.0);
        if self.reverse {
            at = length - at;
        }
        let Some(pattern) = self.pattern else { return Some((at, ends)) };
        let per = length / SLICES as f64;
        let step = ((at / per) as usize).min(SLICES - 1);
        let slice = pattern[step];
        if slice < 0 {
            return None;
        }
        let into = at - step as f64 * per;
        // A step is cut where it starts and ends, so a slice that follows another one does not click.
        let edge = into.min(per - into) / per * 32.0;
        Some(((f64::from(slice) * beats / SLICES as f64 + into).rem_euclid(beats), edge.clamp(0.0, 1.0)))
    }
}

/// Writes one frame into a layer that catches it, at stack beat `b`.
fn record(l: &mut Layer, b: f64, x: Frame) {
    if b >= l.from {
        l.record = Record::No;
        return;
    }
    if b < l.anchor {
        return;
    }
    let frames = l.audio.frames();
    let i = ((b - l.anchor) / l.beats.max(1e-3) * frames as f64) as usize;
    if let Audio::Memory { samples, .. } = &mut l.audio
        && let Some(buf) = Arc::get_mut(samples)
        && let Some(slot) = buf.get_mut(i * 2..i * 2 + 2)
    {
        slot.copy_from_slice(&finite(x));
    }
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("stack/tests.rs");
}
