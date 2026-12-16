//! The mixer graph and the two halves of the engine: `Engine` on the audio thread and
//! `Control` everywhere else, connected by lock-free rings.
use crate::{
    Audio,
    Track,
    deck::{Deck, Leader},
    mic::Mic,
    sampler::{Sample, Sampler},
    stack::{Layer, Stack}, // Stack.
};
use rtrb::{Consumer, Producer, RingBuffer};
use std::sync::{
    Arc,
    atomic::{AtomicU64, Ordering},
};
use tsjoen_core::{Beatgrid, Command, DECKS, FX_SLOTS, FX_UNITS, FxSlot, LoadTrack, Snapshot, StackAction, Stem};
use tsjoen_dsp::{
    Frame,
    fx::{Beat, Kind, Settings, Slot},
    limiter::Limiter,
    sinc::Sinc,
    smooth::Smooth,
};

/// Frames rendered at a time. Commands take effect on these boundaries (1.3 ms at 48 kHz), so
/// a render does not depend on the buffer size of the device.
pub const QUANTUM: usize = 64;

/// Microphone frames that can wait for the engine.
const INPUT: usize = 8192;

/// Master left, master right, headphones left, headphones right.
pub type OutputFrame = [f32; 4];

/// Stack: seconds the decks take to their new level when the crossfader starts or stops running
/// through the stack, so the change is never a jump.
const GLIDE_SECONDS: f32 = 1.5;

/// What a mixer outside the app gets, per frame: the decks, then the extras (stack, sampler,
/// microphone).
pub const TAPS: usize = DECKS + 1;

/// Actions that can wait for a beat at once.
const WAITING: usize = 16;

/// An action waiting for beat `beat` of deck `watch`.
#[derive(Debug, Clone, Copy)]
struct Waiting {
    id: u32,
    watch: usize,
    beat: f64,
    action: tsjoen_core::Queued,
}

/// True-peak ceiling of the master: -1 dBTP.
const CEILING: f32 = 0.891_25;

enum Rt {
    Load(u8, Option<Box<Track>>),
    Sample(u8, Option<Box<Sample>>),
    /// Stack.
    Layer(u8, Option<Box<Layer>>),
    Grid(u8, i64, Option<Box<Beatgrid>>, f32),
    Vocals(u8, i64, Audio),
    Stem(u8, i64, Stem, Audio),
    /// Only commands that own no heap memory.
    Plain(Command),
}

struct Message {
    seq: u64,
    body: Rt,
    /// Output frame to apply it at, for scheduled messages.
    at: u64,
    /// Scheduled messages from an older replay are thrown away.
    generation: u64,
}

/// Memory the audio thread is done with.
enum Garbage {
    Track(#[allow(dead_code)] Box<Track>),
    Grid(#[allow(dead_code)] Box<Beatgrid>),
    Sample(#[allow(dead_code)] Box<Sample>),
    /// Stack.
    Layer(#[allow(dead_code)] Box<Layer>),
    Audio(#[allow(dead_code)] Audio),
}

/// Confirms when a command took effect, in output frames since the engine started.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Applied {
    pub seq: u64,
    pub frame: u64,
}

#[derive(Debug, PartialEq, Eq)]
pub enum SendError {
    /// The audio thread is not keeping up or not running.
    Full,
    /// This command is not for the audio thread.
    NotRealtime,
}

/// The non-real-time half.
pub struct Control {
    commands: Producer<Message>,
    scheduled: Producer<Message>,
    generation: Arc<AtomicU64>,
    garbage: Consumer<Garbage>,
    applied: Consumer<Applied>,
    seq: u64,
}

impl Control {
    /// Puts a prepared track on a deck, or empties it.
    pub fn load(&mut self, deck: u8, track: Option<Track>) -> Result<u64, SendError> {
        self.push(Rt::Load(deck, track.map(Box::new)))
    }

    /// Adds the separated voice to a loaded track.
    pub fn load_vocals(&mut self, deck: u8, track_id: i64, vocals: Audio) -> Result<u64, SendError> {
        self.push(Rt::Vocals(deck, track_id, vocals))
    }

    /// Adds separated drums or bass to a loaded track.
    pub fn load_stem(&mut self, deck: u8, track_id: i64, stem: Stem, audio: Audio) -> Result<u64, SendError> {
        self.push(Rt::Stem(deck, track_id, stem, audio))
    }

    /// Like `load_stem`, at output frame `at`. Returns the sequence number.
    pub fn schedule_stem(
        &mut self,
        at: u64,
        deck: u8,
        track_id: i64,
        stem: Stem,
        audio: Audio,
    ) -> Result<u64, SendError> {
        self.push_at(at, Rt::Stem(deck, track_id, stem, audio))
    }

    /// Stack: puts a prepared loop on a layer, or lets the one there fade out.
    pub fn load_layer(&mut self, slot: u8, layer: Option<Layer>) -> Result<u64, SendError> {
        self.push(Rt::Layer(slot, layer.map(Box::new)))
    }

    /// Puts a prepared sound on a sampler pad, or empties it.
    pub fn load_sample(&mut self, slot: u8, sample: Option<Sample>) -> Result<u64, SendError> {
        self.push(Rt::Sample(slot, sample.map(Box::new)))
    }

    /// Queues a command and returns its sequence number.
    pub fn send(&mut self, command: Command) -> Result<u64, SendError> {
        let body = Self::body(command)?;
        self.push(body)
    }

    /// Queues a command to take effect at output frame `at`. Scheduled commands must come in
    /// order; `cancel_scheduled` drops the ones that have not happened yet.
    pub fn schedule(&mut self, at: u64, command: Command) -> Result<u64, SendError> {
        let body = Self::body(command)?;
        self.push_at(at, body)
    }

    /// Like `load`, at output frame `at`.
    pub fn schedule_load(&mut self, at: u64, deck: u8, track: Option<Track>) -> Result<u64, SendError> {
        self.push_at(at, Rt::Load(deck, track.map(Box::new)))
    }

    /// Like `load_vocals`, at output frame `at`. Returns the sequence number.
    pub fn schedule_vocals(&mut self, at: u64, deck: u8, track_id: i64, vocals: Audio) -> Result<u64, SendError> {
        self.push_at(at, Rt::Vocals(deck, track_id, vocals))
    }

    /// Like `load_sample`, at output frame `at`. Returns the sequence number.
    pub fn schedule_sample(&mut self, at: u64, slot: u8, sample: Option<Sample>) -> Result<u64, SendError> {
        self.push_at(at, Rt::Sample(slot, sample.map(Box::new)))
    }

    /// Drops every scheduled command that has not taken effect yet.
    pub fn cancel_scheduled(&mut self) {
        self.generation.fetch_add(1, Ordering::AcqRel);
    }

    fn body(command: Command) -> Result<Rt, SendError> {
        Ok(match command {
            Command::SetGrid { deck, track_id, grid, auto_gain_db } => {
                Rt::Grid(deck, track_id, grid.map(Box::new), auto_gain_db)
            }
            Command::Eject { deck } => Rt::Load(deck, None),
            Command::SetSample { slot, sample: None } => Rt::Sample(slot, None),
            // Stack.
            Command::Stack { action: StackAction::Layer { slot, layer: None } } => Rt::Layer(slot, None),
            Command::Load { .. }
            | Command::SetSample { .. }
            | Command::Stack { action: StackAction::Layer { .. } | StackAction::Mic { .. } | StackAction::Bounce { .. } } // Stack.
            | Command::SetVocals { .. }
            | Command::SetStem { .. }
            | Command::Output { .. }
            | Command::Phones { .. }
            | Command::Record { .. }
            | Command::MicInput { .. }
            | Command::Grab { .. }
            | Command::Shutdown => return Err(SendError::NotRealtime),
            c => Rt::Plain(c),
        })
    }

    fn push(&mut self, body: Rt) -> Result<u64, SendError> {
        self.collect();
        self.seq += 1;
        self.commands.push(Message { seq: self.seq, body, at: 0, generation: 0 }).map_err(|_| SendError::Full)?;
        Ok(self.seq)
    }

    fn push_at(&mut self, at: u64, body: Rt) -> Result<u64, SendError> {
        self.collect();
        self.seq += 1;
        let generation = self.generation.load(Ordering::Acquire);
        self.scheduled.push(Message { seq: self.seq, body, at, generation }).map_err(|_| SendError::Full)?;
        Ok(self.seq)
    }

    /// Frees memory the audio thread handed back. Call regularly.
    pub fn collect(&mut self) {
        while self.garbage.pop().is_ok() {}
    }

    /// Next confirmation, if any.
    pub fn applied(&mut self) -> Option<Applied> {
        self.applied.pop().ok()
    }
}

/// The real-time half.
pub struct Engine {
    decks: [Deck; DECKS],
    sinc: Sinc,
    leader: Option<usize>,
    quantize: bool,
    crossfader: [Smooth; 2],
    master: Smooth,
    cue_mix: Smooth,
    headphones: Smooth,
    split_cue: bool,
    sampler: Sampler,
    /// Stack.
    stack: Stack,
    /// Where the crossfader is, 0 (A) to 1 (B).
    crossfade: f32,
    /// Stack: the crossfader runs from A through the stack to B.
    three_way: bool,
    /// Actions waiting for a beat of a deck: the next phrase.
    waiting: [Option<Waiting>; WAITING],
    /// What each pair of device outputs plays.
    routes: [tsjoen_core::Route; tsjoen_core::OUTPUT_PAIRS],
    /// The decks and the extras of the current block, for a mixer outside the app.
    taps: [[Frame; TAPS]; QUANTUM],
    /// Stack: after the crossfader changed between running through the stack and not, the decks
    /// glide from these sides to the new ones; `glide` runs from 1 down to 0, by `glide_step` a frame.
    glide_from: [f32; 2],
    glide: f32,
    glide_step: f32,
    mic: Mic,
    /// Microphone frames waiting for their quantum: a ring with read and write positions.
    input: Box<[Frame]>,
    input_read: usize,
    input_written: usize,
    fx: [[Slot; FX_SLOTS]; FX_UNITS],
    fx_decks: [u8; FX_UNITS],
    /// Musical time for the effects; runs on by itself when nothing plays.
    beat: f64,
    beat_frames: f64,
    limiter: Limiter,
    cue_limiter: Limiter,
    block: [OutputFrame; QUANTUM],
    block_at: usize,
    frames: u64,
    sample_rate: f32,
    peaks: [f32; 2],
    reduction: f32,
    commands: Consumer<Message>,
    scheduled: Consumer<Message>,
    generation: Arc<AtomicU64>,
    garbage: Producer<Garbage>,
    applied: Producer<Applied>,
}

impl Engine {
    /// `sample_rate` is the output rate in Hz.
    pub fn new(sample_rate: u32) -> (Self, Control) {
        let sr = sample_rate as f32;
        let (commands, command_rx) = RingBuffer::new(1024);
        let (scheduled, scheduled_rx) = RingBuffer::new(4096);
        let generation = Arc::new(AtomicU64::new(0));
        let (garbage_tx, garbage) = RingBuffer::new(256);
        let (applied_tx, applied) = RingBuffer::new(4096);
        let engine = Self {
            decks: std::array::from_fn(|_| Deck::new(sr)),
            sinc: Sinc::new(),
            leader: None,
            quantize: true,
            crossfader: [Smooth::new(1.0, 0.002, sr); 2],
            master: Smooth::new(1.0, 0.01, sr),
            cue_mix: Smooth::new(0.0, 0.01, sr),
            headphones: Smooth::new(0.8, 0.01, sr),
            split_cue: false,
            sampler: Sampler::new(sr),
            stack: Stack::new(sr),
            crossfade: 0.5,
            three_way: false,
            waiting: [None; WAITING],
            routes: tsjoen_core::Route::USUAL,
            taps: [[[0.0; 2]; TAPS]; QUANTUM],
            glide_from: [1.0; 2],
            glide: 0.0,
            glide_step: 1.0 / (GLIDE_SECONDS * sr),
            mic: Mic::new(sr),
            input: vec![[0.0; 2]; INPUT].into_boxed_slice(),
            input_read: 0,
            input_written: 0,
            fx: std::array::from_fn(|_| std::array::from_fn(|_| Slot::new(sr))),
            fx_decks: [0b01, 0b10],
            beat: 0.0,
            beat_frames: f64::from(sr) / 2.0,
            limiter: Limiter::new(CEILING, sr),
            cue_limiter: Limiter::new(CEILING, sr),
            block: [[0.0; 4]; QUANTUM],
            block_at: QUANTUM,
            frames: 0,
            sample_rate: sr,
            peaks: [0.0; 2],
            reduction: 1.0,
            commands: command_rx,
            scheduled: scheduled_rx,
            generation: generation.clone(),
            garbage: garbage_tx,
            applied: applied_tx,
        };
        (engine, Control { commands, scheduled, generation, garbage, applied, seq: 0 })
    }

    /// Output sample rate in Hz.
    pub fn sample_rate(&self) -> u32 {
        self.sample_rate as u32
    }

    /// True when the headphone bus carries cue left and master right. A device with only two
    /// outputs should then play that bus instead of the master.
    pub fn split_cue(&self) -> bool {
        self.split_cue
    }

    /// Stack: seconds between a sound reaching the microphone and the output frame its input
    /// frame is mixed into, so loops caught from the microphone land on the beat. Real-time safe.
    pub fn set_input_delay(&mut self, seconds: f64) {
        self.stack.set_mic_delay(seconds * f64::from(self.sample_rate));
    }

    /// Like `process`, with the microphone frames that arrived for these frames. Real-time safe.
    pub fn process_with_input(&mut self, out: &mut [OutputFrame], input: &[Frame]) {
        self.push_input(input);
        self.process(out);
    }

    /// Microphone frames for the next `process` calls. Real-time safe.
    pub fn push_input(&mut self, input: &[Frame]) {
        for f in input {
            if self.input_written - self.input_read < INPUT {
                self.input[self.input_written % INPUT] = *f;
                self.input_written += 1;
            }
        }
    }

    /// Fills `out` with the next frames. Real-time safe.
    pub fn process(&mut self, out: &mut [OutputFrame]) {
        for o in out {
            if self.block_at == QUANTUM {
                self.render();
                self.block_at = 0;
            }
            *o = self.block[self.block_at];
            self.block_at += 1;
        }
    }

    /// Like `process`, and fills `taps` with the decks and the extras of the same frames, for a
    /// mixer outside the app. Real-time safe.
    pub fn process_with_taps(&mut self, out: &mut [OutputFrame], taps: &mut [[Frame; TAPS]]) {
        for (o, t) in out.iter_mut().zip(taps.iter_mut()) {
            if self.block_at == QUANTUM {
                self.render();
                self.block_at = 0;
            }
            *o = self.block[self.block_at];
            *t = self.taps[self.block_at];
            self.block_at += 1;
        }
    }

    /// What each pair of device outputs plays.
    pub fn routes(&self) -> &[tsjoen_core::Route; tsjoen_core::OUTPUT_PAIRS] {
        &self.routes
    }

    /// Whether a pair of outputs plays a deck or the extras on its own.
    pub fn uses_taps(&self) -> bool {
        self.routes.iter().any(|r| matches!(r, tsjoen_core::Route::Deck(_) | tsjoen_core::Route::Extras))
    }

    fn discard(&mut self, garbage: Garbage) {
        if let Err(rtrb::PushError::Full(g)) = self.garbage.push(garbage) {
            // Leaking is better than freeing memory on the audio thread.
            std::mem::forget(g);
        }
    }

    fn leader_for(&self, deck: usize) -> Option<Leader> {
        match self.leader {
            Some(l) => Some(l).filter(|l| *l != deck).and_then(|l| self.decks[l].as_leader()),
            // Stack: with no deck leading, a deck follows the stack.
            None => self.stack.leads().then(|| self.stack_leader()),
        }
    }

    /// Stack: the stack's clock as a tempo reference.
    fn stack_leader(&self) -> Leader {
        Leader { bpm: f64::from(self.sample_rate) * 60.0 / self.beat_frames, beat: self.stack.beat(), period: 1.0 }
    }

    /// Keeps the current leader while it plays, also while a hand or a motion holds it (the
    /// followers keep their speed meanwhile); otherwise prefers a deck that is not synced.
    fn pick_leader(&mut self) {
        let can = |d: &Deck| d.as_leader().is_some();
        if self.leader.is_none_or(|l| !self.decks[l].keeps_lead()) {
            // Stack: while it is heard and no deck leads, it keeps the tempo; a deck that starts
            // then follows it instead of taking over.
            self.leader = if self.stack.leads() {
                None
            } else {
                (0..DECKS)
                    .filter(|i| can(&self.decks[*i]))
                    .min_by_key(|i| self.decks[*i].sync != tsjoen_core::SyncMode::Off)
            };
        }
    }

    fn apply(&mut self, body: Rt) {
        match body {
            Rt::Load(i, track) => {
                let old = match self.decks.get_mut(i as usize) {
                    Some(d) => d.load(track, &self.sinc),
                    None => track,
                };
                if let Some(old) = old {
                    self.discard(Garbage::Track(old));
                }
            }
            Rt::Grid(i, id, grid, gain) => {
                let old = match self.decks.get_mut(i as usize) {
                    Some(d) => d.set_grid(id, grid, gain, &self.sinc),
                    None => grid,
                };
                if let Some(old) = old {
                    self.discard(Garbage::Grid(old));
                }
            }
            Rt::Vocals(i, id, vocals) => {
                let old = match self.decks.get_mut(i as usize) {
                    Some(d) => d.set_vocals(id, vocals),
                    None => Some(vocals),
                };
                if let Some(old) = old {
                    self.discard(Garbage::Audio(old));
                }
            }
            Rt::Stem(i, id, stem, audio) => {
                let old = match self.decks.get_mut(i as usize) {
                    Some(d) => d.set_stem(id, stem, audio),
                    None => Some(audio),
                };
                if let Some(old) = old {
                    self.discard(Garbage::Audio(old));
                }
            }
            // Stack.
            Rt::Layer(slot, layer) => {
                if let Some(old) = self.stack.load(slot, layer) {
                    self.discard(Garbage::Layer(old));
                }
            }
            Rt::Sample(slot, sample) => {
                if let Some(old) = self.sampler.load(slot, sample) {
                    self.discard(Garbage::Sample(old));
                }
            }
            Rt::Plain(c) => self.command(&c),
        }
        self.pick_leader();
    }

    fn command(&mut self, command: &Command) {
        use Command as C;
        match command {
            C::Quantize { on } => self.quantize = *on,
            C::Crossfader { position } if !position.is_nan() => self.set_crossfader(*position),
            C::Master { level } => self.master.set(level.clamp(0.0, 2.0)),
            C::CueMix { amount } => self.cue_mix.set(amount.clamp(0.0, 1.0)),
            C::HeadphoneLevel { level } => self.headphones.set(level.clamp(0.0, 1.5)),
            C::SplitCue { on } => self.split_cue = *on,
            C::Crossfader { .. } => {}
            C::Sample { slot, pressed } => self.sampler.trigger(*slot, *pressed),
            C::StopSamples => self.sampler.stop_all(),
            C::SamplerLevel { level } => self.sampler.set_level(*level),
            C::Queue { id, watch, beat, action } => self.queue(*id, *watch, *beat, *action),
            C::Outputs { routes } => self.routes = *routes,
            C::Unqueue { id } => {
                self.waiting.iter_mut().filter(|w| w.is_some_and(|w| w.id == *id)).for_each(|w| *w = None);
            }
            C::Stack { action } => self.stack_action(action), // Stack.
            C::Fx { unit, slot, settings } => self.set_fx(*unit, *slot, settings),
            C::Mic { settings } => self.mic.set(*settings),
            C::FxAssign { unit, decks } => {
                for (i, mask) in self.fx_decks.iter_mut().enumerate() {
                    *mask = if i == *unit as usize { *decks } else { *mask & !*decks };
                }
            }
            _ => self.deck_command(command),
        }
    }

    /// Sides of the crossfader at `position`, 0 (A) to 1 (B). Both sides are at full level in the
    /// middle and silent at the far end. Stack: running through the stack, the stack plays alone
    /// within 0.05 of the middle, so a hand that does not land exactly there hears no deck; from
    /// there to a quarter a deck comes in with the stack, and from a quarter on the stack fades.
    /// The usual crossfader leaves the stack where it last put it: loops still finishing their bar
    /// do not come back in.
    fn set_crossfader(&mut self, position: f32) {
        let x = position.clamp(0.0, 1.0);
        self.crossfade = x;
        let ramp = |v: f32| (v / 0.25).clamp(0.0, 1.0);
        let deck = |v: f32| ((v - 0.05) / 0.2).clamp(0.0, 1.0);
        if self.three_way {
            self.crossfader[0].set(deck(0.5 - x));
            self.crossfader[1].set(deck(x - 0.5));
            self.stack.set_mash(ramp(x.min(1.0 - x)));
        } else {
            self.crossfader[0].set((2.0 * (1.0 - x)).min(1.0));
            self.crossfader[1].set((2.0 * x).min(1.0));
        }
    }

    /// Keeps `action` until deck `watch` plays beat `beat`. A full list drops the oldest wish
    /// rather than the newest. The same `id` again replaces what it waited for.
    fn queue(&mut self, id: u32, watch: tsjoen_core::DeckId, beat: f64, action: tsjoen_core::Queued) {
        let watch = usize::from(watch);
        if watch >= DECKS || !beat.is_finite() || action.command().deck().is_none_or(|d| usize::from(d) >= DECKS) {
            return;
        }
        let wish = Some(Waiting { id, watch, beat, action });
        let slot = self
            .waiting
            .iter()
            .position(|w| w.is_some_and(|w| w.id == id))
            .or_else(|| self.waiting.iter().position(Option::is_none));
        if let Some(i) = slot {
            self.waiting[i] = wish;
        } else {
            self.waiting.rotate_left(1);
            self.waiting[WAITING - 1] = wish;
        }
    }

    /// Does what waited for a beat that comes within half a quantum, so it lands on that beat
    /// to within 0.7 ms either way.
    fn run_waiting(&mut self) {
        for i in 0..WAITING {
            let Some(w) = self.waiting[i] else { continue };
            let Some(now) = self.decks[w.watch].as_leader() else { continue };
            let half = now.bpm / 60.0 * (QUANTUM as f64 / 2.0) / f64::from(self.sample_rate);
            if now.beat + half >= w.beat {
                self.waiting[i] = None;
                self.deck_command(&w.action.command());
            }
        }
    }

    /// Stack: how loud a side of the crossfader is right now, gliding included, 0 to 1.
    fn side(&self, side: usize) -> f32 {
        let now = self.crossfader[side].value();
        now * (1.0 - self.glide) + self.glide_from[side] * self.glide
    }

    /// Stack.
    fn stack_action(&mut self, action: &StackAction) {
        use StackAction as A;
        match *action {
            A::Level { level } => self.stack.set_level(level),
            A::LayerLevel { slot, level } => self.stack.set_layer_level(slot, level),
            A::Chop { slot, on } => self.stack.set_chopped(slot, on),
            A::Pad { slot, slice } => self.stack.pad(slot, slice),
            A::Drop { keep, into } => self.stack.drop_to(keep, into.filter(|d| usize::from(*d) < DECKS)),
            A::StartDeck { deck } if usize::from(deck) < DECKS => self.stack.start_deck(deck),
            A::LayerOn { slot, on } => self.stack.switch(slot, on),
            A::Span { slot, span } => self.stack.set_span(slot, span),
            A::Reverse { slot, on } => self.stack.set_reverse(slot, on),
            A::Pattern { slot, steps } => self.stack.set_pattern(slot, steps),
            A::Key { slot, semitones } => self.stack.set_key(slot, semitones),
            A::Filter { slot, amount } => self.stack.set_filter(slot, amount),
            A::Effect { slot, kind } => self.stack.set_effect(slot, kind),
            A::ThreeWay { on } if on != self.three_way => {
                self.glide_from = [0, 1].map(|s| self.side(s));
                self.glide = 1.0;
                self.three_way = on;
                self.set_crossfader(self.crossfade);
            }
            A::CancelStart => self.stack.cancel_start(),
            A::StartDeck { .. } | A::ThreeWay { .. } | A::Layer { .. } | A::Mic { .. } | A::Bounce { .. } => {}
        }
    }

    fn set_fx(&mut self, unit: u8, slot: u8, s: &FxSlot) {
        let slot = self.fx.get_mut(unit as usize).and_then(|u| u.get_mut(slot as usize));
        if let (Some(slot), Some(kind)) = (slot, Kind::ALL.get(s.kind as usize)) {
            slot.set(Settings { kind: *kind, on: s.on, amount: s.amount, color: s.color, beats: s.beats });
        }
    }

    fn deck_command(&mut self, command: &Command) {
        use Command as C;
        let Some(i) = command.deck().map(usize::from).filter(|i| *i < DECKS) else {
            return;
        };
        let leader = self.leader_for(i);
        let quantize = self.quantize;
        let sinc = &self.sinc;
        let d = &mut self.decks[i];
        match *command {
            C::Play { on, .. } => d.play(on, leader, sinc),
            C::Cue { pressed, .. } => d.cue(pressed, quantize, sinc),
            C::Seek { sample, .. } => d.seek(sample, quantize, sinc),
            C::BeatJump { beats, .. } => d.beat_jump(beats, sinc),
            C::HotCue { index, .. } => d.hot_cue(index, quantize, leader, sinc),
            C::SetHotCue { index, sample, loop_beats, .. } => d.set_hot_cue(index, sample, loop_beats),
            C::Loop { beats, .. } => d.set_loop(beats, quantize, sinc),
            C::LoopScale { factor, .. } => d.scale_loop(factor, sinc),
            C::LoopRoll { beats, .. } => d.roll(beats, quantize, sinc),
            C::Slip { on, .. } => d.set_slip(on),
            C::Move { motion, .. } => d.set_motion(motion, sinc),
            C::Tempo { ratio, .. } => d.set_tempo(ratio),
            C::Bend { amount, .. } => d.set_bend(amount),
            C::Keylock { on, .. } => d.set_keylock(on),
            C::KeyShift { semitones, .. } => d.set_semitones(semitones),
            C::Sync { mode, .. } => d.set_sync(mode, leader, sinc),
            C::Scratch { moved, .. } => d.set_scratch(moved, sinc),
            C::Restore { position, cue_point, looped, playing, .. } => {
                d.restore(position, cue_point, looped, playing);
            }
            C::Stems { music, voice, .. } => d.set_stems(music, voice, sinc),
            C::DrumsBass { drums, bass, .. } => d.set_drums_bass(drums, bass, sinc),
            C::Trim { db, .. } => d.set_trim(db),
            C::Eq { low, mid, high, .. } => d.set_eq(low, mid, high),
            C::Filter { amount, .. } => d.set_filter(amount),
            C::ColorFx { kind, .. } => d.set_color(kind),
            C::Slice { slice, .. } => d.slice(slice, sinc),
            C::Fader { level, .. } => d.set_fader(level),
            C::Pfl { on, .. } => d.pfl = on,
            _ => {}
        }
    }

    /// Hands back the memory of a message that will never be applied.
    fn drop_message(&mut self, body: Rt) {
        match body {
            Rt::Load(_, Some(t)) => self.discard(Garbage::Track(t)),
            Rt::Sample(_, Some(s)) => self.discard(Garbage::Sample(s)),
            Rt::Layer(_, Some(l)) => self.discard(Garbage::Layer(l)), // Stack.
            Rt::Grid(_, _, Some(g), _) => self.discard(Garbage::Grid(g)),
            Rt::Vocals(_, _, a) | Rt::Stem(_, _, _, a) => self.discard(Garbage::Audio(a)),
            _ => {}
        }
    }

    fn render(&mut self) {
        while let Ok(Message { seq, body, .. }) = self.commands.pop() {
            self.apply(body);
            let _ = self.applied.push(Applied { seq, frame: self.frames });
        }
        let generation = self.generation.load(Ordering::Acquire);
        while let Ok(m) = self.scheduled.peek() {
            let (current, due) = (m.generation == generation, m.at <= self.frames);
            if current && !due {
                break;
            }
            let Ok(Message { seq, body, .. }) = self.scheduled.pop() else { break };
            if current {
                self.apply(body);
                let _ = self.applied.push(Applied { seq, frame: self.frames });
            } else {
                self.drop_message(body);
            }
        }
        self.run_waiting();
        self.pick_leader();
        for i in 0..DECKS {
            let leader = self.leader_for(i);
            self.decks[i].update_rate(leader);
        }

        let mut main = [[0.0f32; 2]; QUANTUM];
        let mut cue = [[0.0f32; 2]; QUANTUM];
        let mut pre = [[[0.0f32; 2]; QUANTUM]; DECKS];
        let mut post = [[[0.0f32; 2]; QUANTUM]; DECKS];
        for ((deck, pre), post) in self.decks.iter_mut().zip(&mut pre).zip(&mut post) {
            deck.render(pre, post, &self.sinc, Beat { position: self.beat, frames: self.beat_frames });
        }
        let leader = self.leader.and_then(|l| self.decks[l].as_leader());
        self.sampler.render(&mut main, leader.map(|l| l.bpm), &self.sinc);
        while let Some(old) = self.sampler.take_done() {
            self.discard(Garbage::Sample(old));
        }
        if let Some(l) = leader {
            // The decks have just moved on, so this quantum started one step earlier.
            self.beat_frames = f64::from(self.sample_rate) * 60.0 / l.bpm.max(20.0);
            self.beat = l.beat - QUANTUM as f64 / self.beat_frames;
        }
        let mut mic = [[0.0f32; 2]; QUANTUM];
        for m in &mut mic {
            if self.input_read < self.input_written {
                *m = self.input[self.input_read % INPUT];
                self.input_read += 1;
            }
        }
        // Stack. Inside a loop shorter than a beat the leading deck's beat jumps back all the
        // time; the stack runs on meanwhile instead of stuttering along.
        self.stack.follow(leader.filter(|l| l.period >= 1.0).map(|_| self.beat));
        if let Some(d) = self.stack.render(&mut main, &mic, self.beat_frames, &self.sinc) {
            // A deck the stack starts falls in with it, also when the stack goes silent then, and
            // keeps its tempo once it leads.
            let leader =
                if self.leader.is_some() { self.leader_for(usize::from(d)) } else { Some(self.stack_leader()) };
            if let Some(deck) = self.decks.get_mut(usize::from(d)) {
                deck.play(true, leader, &self.sinc);
                deck.update_rate(leader);
            }
        }
        while let Some(old) = self.stack.take_done() {
            self.discard(Garbage::Layer(old));
        }
        // So far the main bus holds the sampler and the stack: the extras, for a mixer outside.
        for (t, m) in self.taps.iter_mut().zip(&main) {
            t[DECKS] = *m;
        }
        for (f, t) in self.taps.iter_mut().enumerate() {
            for (d, deck) in self.decks.iter().enumerate() {
                t[d] = deck.dry()[f];
            }
        }
        for f in 0..QUANTUM {
            let sides = [self.crossfader[0].tick(), self.crossfader[1].tick()].map(|v| v * (1.0 - self.glide));
            let sides = [sides[0] + self.glide_from[0] * self.glide, sides[1] + self.glide_from[1] * self.glide];
            self.glide = (self.glide - self.glide_step).max(0.0);
            let beat = Beat { position: self.beat + f as f64 / self.beat_frames, frames: self.beat_frames };
            let mut units = [[0.0f32; 2]; FX_UNITS];
            for d in 0..DECKS {
                for ch in 0..2 {
                    let v = post[d][f][ch] * sides[d % 2];
                    match (0..FX_UNITS).find(|u| self.fx_decks[*u] & (1 << d) != 0) {
                        Some(u) => units[u][ch] += v,
                        None => main[f][ch] += v,
                    }
                    if self.decks[d].pfl {
                        cue[f][ch] += pre[d][f][ch];
                    }
                }
            }
            for (unit, slots) in units.iter_mut().zip(&mut self.fx) {
                for slot in slots {
                    *unit = slot.tick(*unit, beat);
                }
                main[f] = [main[f][0] + unit[0], main[f][1] + unit[1]];
            }
            // The voice goes over the music, which makes room for it while it speaks.
            let (voice, duck) = self.mic.tick(mic[f], beat);
            main[f] = [main[f][0] * duck + voice[0], main[f][1] * duck + voice[1]];
            let extras = &mut self.taps[f][DECKS];
            *extras = [extras[0] + voice[0], extras[1] + voice[1]];
        }

        self.beat += QUANTUM as f64 / self.beat_frames;
        let mut peaks = [0.0f32; 2];
        for ((m, c), out) in main.iter().zip(&cue).zip(&mut self.block) {
            let gain = self.master.tick();
            let m: Frame = self.limiter.tick([m[0] * gain, m[1] * gain]);
            let mix = self.cue_mix.tick();
            let level = self.headphones.tick();
            // The cue bus has the same latency as the master, so both line up in the headphones.
            let c = self.cue_limiter.tick(*c);
            let h = [0, 1].map(|ch| (c[ch] * (1.0 - mix) + m[ch] * mix) * level);
            peaks = [peaks[0].max(m[0].abs()), peaks[1].max(m[1].abs())];
            let h = if self.split_cue { [f32::midpoint(c[0], c[1]) * level, f32::midpoint(m[0], m[1])] } else { h };
            *out = [m[0], m[1], h[0], h[1]];
        }
        let fall = (-(QUANTUM as f32) / (0.17 * self.sample_rate)).exp();
        self.peaks = [peaks[0].max(self.peaks[0] * fall), peaks[1].max(self.peaks[1] * fall)];
        let reduction = self.limiter.take_reduction();
        self.reduction = reduction.min(1.0 - (1.0 - self.reduction) * fall);
        self.frames += QUANTUM as u64;
    }

    /// Current state. The caller fills in timing, load and xruns. Real-time safe.
    pub fn snapshot(&self) -> Snapshot {
        let behind = (QUANTUM - self.block_at) as f64 / f64::from(self.sample_rate);
        let mut s = Snapshot {
            frames: self.frames - (QUANTUM - self.block_at) as u64,
            sample_rate: f64::from(self.sample_rate),
            master_left: f64::from(self.peaks[0]),
            master_right: f64::from(self.peaks[1]),
            limiter_db: f64::from(tsjoen_core::gain_to_db(self.reduction)),
            samples: self.sampler.playing(),
            mic_level: f64::from(self.mic.level()),
            beat: self.beat - (QUANTUM - self.block_at) as f64 / self.beat_frames,
            talkover_db: f64::from(self.mic.ducking_db()),
            // Stack.
            stack_beat: self.stack.beat() - (QUANTUM - self.block_at) as f64 / self.beat_frames,
            stack_origin: self.stack.origin(),
            stack_bpm: f64::from(self.sample_rate) * 60.0 / self.beat_frames,
            stack_layers: self.stack.layers(),
            stack_sounding: self.stack.sounding(),
            stack_peak: f64::from(self.stack.peak()),
            ..Snapshot::default()
        };
        for (i, d) in self.decks.iter().enumerate() {
            let mut deck = d.snapshot(self.leader == Some(i));
            // Frames rendered but not handed out yet are not part of "now". Inside a loop that
            // just jumped back, "now" is still near its end.
            let mut position = deck.position - deck.velocity * behind;
            let looping = deck.flags & tsjoen_core::snapshot::flags::LOOPING != 0 && deck.loop_end > deck.loop_start;
            if looping && deck.position >= deck.loop_start && deck.position <= deck.loop_end {
                let length = deck.loop_end - deck.loop_start;
                if position < deck.loop_start {
                    position += length;
                } else if position > deck.loop_end {
                    position -= length;
                }
            }
            deck.position = position.max(0.0);
            s.decks[i] = deck;
        }
        s
    }
}

/// Convenience for tests and offline rendering.
impl Control {
    /// Loads a track that is already in memory.
    pub fn load_memory(
        &mut self,
        deck: u8,
        load: &LoadTrack,
        samples: Vec<f32>,
        sample_rate: u32,
    ) -> Result<u64, SendError> {
        let audio = crate::Audio::Memory { samples: samples.into(), sample_rate };
        self.load(deck, Some(Track::new(load, audio)))
    }
}
