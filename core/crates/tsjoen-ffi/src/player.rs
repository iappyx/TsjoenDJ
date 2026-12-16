//! The engine for Swift: one method per thing a DJ can do.
use crate::{CoreError, Grid, ReplayCue, Take, TrackDetails, ffi::CLIENT, session::takes_over};
use std::{
    path::Path,
    sync::{
        Arc, OnceLock,
        atomic::{AtomicBool, Ordering},
    },
};
use tsjoen_client::{Client, Event};
use tsjoen_core::{
    Command as C, FxSlot, HOT_CUES, LoadSample, LoadTrack, Mark, MicSettings, MixerState, Motion, SampleMode,
    StackAction, Stem, SyncMode,
};

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct DeviceInfo {
    pub uid: String,
    pub name: String,
    /// Output channels; 0 for a microphone.
    pub channels: u32,
    /// Input channels; 0 for speakers.
    pub inputs: u32,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct OutputStatus {
    /// Empty when there is no output device.
    pub name: String,
    pub channels: u32,
    pub sample_rate: u32,
    pub buffer_frames: u32,
    pub fallback: bool,
    /// Second device for the headphones; empty when there is none.
    pub phones: String,
    /// Where the microphone comes from; empty while it is off.
    pub mic: String,
}

/// Settings of one deck, to set the interface to what is already playing.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct DeckSettings {
    pub track_id: Option<i64>,
    pub has_vocals: bool,
    pub has_drums_bass: bool,
    pub music: f32,
    pub voice: f32,
    pub drums: f32,
    pub bass: f32,
    pub tempo: f64,
    pub keylock: bool,
    pub slip: bool,
    pub key_shift: f32,
    pub synced: bool,
    pub trim_db: f32,
    pub low: f32,
    pub mid: f32,
    pub high: f32,
    pub filter: f32,
    pub fader: f32,
    pub pfl: bool,
    /// What the filter knob does, see `Player::color_fx`.
    pub color_fx: u8,
}

/// One effect. `kind` counts through echo, ping-pong, reverb, flanger, phaser, gate, crusher,
/// roll and riser.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct FxSettings {
    pub kind: u8,
    pub on: bool,
    pub amount: f32,
    pub color: f32,
    pub beats: f32,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct MixerSettings {
    /// Effects per unit.
    pub fx: Vec<Vec<FxSettings>>,
    /// Decks per unit as a bit mask.
    pub fx_decks: Vec<u8>,
    pub decks: Vec<DeckSettings>,
    pub crossfader: f32,
    pub master: f32,
    pub cue_mix: f32,
    pub headphones: f32,
    pub split_cue: bool,
    pub quantize: bool,
    /// Sampler pads that are filled.
    pub sample_count: u32,
    pub sampler_level: f32,
    pub output_uid: Option<String>,
    pub phones_uid: Option<String>,
    pub buffer_frames: u32,
}

impl From<MixerState> for MixerSettings {
    fn from(s: MixerState) -> Self {
        Self {
            decks: s
                .decks
                .iter()
                .map(|d| DeckSettings {
                    track_id: d.track.as_ref().map(|t| t.track_id),
                    has_vocals: d.vocals.is_some(),
                    has_drums_bass: d.drums.is_some() && d.bass.is_some(),
                    music: d.stems[0],
                    voice: d.stems[1],
                    drums: d.stems[2],
                    bass: d.stems[3],
                    tempo: d.tempo,
                    keylock: d.keylock,
                    slip: d.slip,
                    key_shift: d.key_shift,
                    synced: d.sync != SyncMode::Off,
                    trim_db: d.trim_db,
                    low: d.eq[0],
                    mid: d.eq[1],
                    high: d.eq[2],
                    filter: d.filter,
                    fader: d.fader,
                    pfl: d.pfl,
                    color_fx: d.color_fx,
                })
                .collect(),
            fx: s
                .fx
                .iter()
                .map(|u| {
                    u.iter()
                        .map(|f| FxSettings {
                            kind: f.kind,
                            on: f.on,
                            amount: f.amount,
                            color: f.color,
                            beats: f.beats,
                        })
                        .collect()
                })
                .collect(),
            fx_decks: s.fx_decks.to_vec(),
            crossfader: s.crossfader,
            master: s.master,
            cue_mix: s.cue_mix,
            headphones: s.headphones,
            split_cue: s.split_cue,
            quantize: s.quantize,
            sample_count: s.samples.iter().flatten().count() as u32,
            sampler_level: s.sampler_level,
            output_uid: s.output,
            phones_uid: s.phones,
            buffer_frames: s.buffer_frames,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum PadSoundMode {
    OneShot,
    Hold,
    Loop,
}

/// What a pair of outputs of the audio device plays; see `Player::set_outputs`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum OutputRoute {
    Off,
    Mix,
    Phones,
    Deck { deck: u8 },
    Extras,
}

impl From<OutputRoute> for tsjoen_core::Route {
    fn from(r: OutputRoute) -> Self {
        match r {
            OutputRoute::Off => Self::Off,
            OutputRoute::Mix => Self::Mix,
            OutputRoute::Phones => Self::Phones,
            OutputRoute::Deck { deck } => Self::Deck(deck),
            OutputRoute::Extras => Self::Extras,
        }
    }
}

/// What can wait for the next phrase; see `Player::queue`.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Enum)]
pub enum WaitingAction {
    Play { deck: u8 },
    HotCue { deck: u8, index: u8 },
    Loop { deck: u8, beats: Option<f64> },
    BeatJump { deck: u8, beats: f64 },
    Stems { deck: u8, music: f32, voice: f32 },
    DrumsBass { deck: u8, drums: f32, bass: f32 },
}

impl From<WaitingAction> for tsjoen_core::Queued {
    fn from(a: WaitingAction) -> Self {
        use WaitingAction as W;
        match a {
            W::Play { deck } => Self::Play { deck },
            W::HotCue { deck, index } => Self::HotCue { deck, index },
            W::Loop { deck, beats } => Self::Loop { deck, beats },
            W::BeatJump { deck, beats } => Self::BeatJump { deck, beats },
            W::Stems { deck, music, voice } => Self::Stems { deck, music, voice },
            W::DrumsBass { deck, drums, bass } => Self::DrumsBass { deck, drums, bass },
        }
    }
}

/// Things a record can do by itself.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum RecordMotion {
    Reverse,
    Censor,
    Brake,
    SpinBack,
}

/// Called on a background thread.
#[uniffi::export(with_foreign)]
pub trait PlayerListener: Send + Sync {
    /// `restored` is true when the engine came back after a crash.
    fn connected(&self, settings: MixerSettings, restored: bool);
    fn lost(&self);
    fn output_changed(&self, output: OutputStatus);
    fn devices_changed(&self, devices: Vec<DeviceInfo>);
    fn problem(&self, message: String);
    /// A replay starts at this output frame of the engine.
    fn replaying(&self, base: u64);
    /// The replay changed settings; these are the settings now.
    fn replayed(&self, settings: MixerSettings);
    /// The DJ touched a control during a replay, so the replay stopped and they play on.
    fn taken_over(&self);
    /// What the DJ played since taking over, after `end_take`.
    fn take(&self, take: Arc<Take>);
    /// The answer to a grab onto sampler pad `slot`, saved at the path `pcm`: on the pad as a
    /// loop at `bpm`, or `None` when it failed (`problem` says why).
    fn grabbed(&self, slot: u8, pcm: String, bpm: Option<f64>);
    /// The output moved to another sample rate, so the recording goes on in the new file `path`.
    fn recording_continues(&self, path: String);
    /// The replay or the take ended by itself, because the engine started over.
    fn replay_stopped(&self);
}

#[derive(uniffi::Object)]
pub struct Player {
    client: Arc<Client>,
    listener: Arc<dyn PlayerListener>,
    replaying: Arc<AtomicBool>,
}

impl Player {
    /// Sends a command; one that the audience hears ends a replay first.
    fn send(&self, command: C) {
        if takes_over(&command) && self.replaying.swap(false, Ordering::AcqRel) {
            self.client.stop_replay(true);
            self.listener.taken_over();
        }
        self.client.send(command);
    }
}

#[uniffi::export]
impl Player {
    /// Connects to the engine, starting it if needed. `silent` plays to nothing, for tests.
    /// There is one player per process.
    #[uniffi::constructor]
    pub fn start(
        engine: &str,
        directory: &str,
        silent: bool,
        listener: Arc<dyn PlayerListener>,
    ) -> Result<Arc<Self>, CoreError> {
        let me: Arc<OnceLock<Arc<Client>>> = Arc::new(OnceLock::new());
        let slot = me.clone();
        let events = listener.clone();
        let listener = events.clone();
        let replaying = Arc::new(AtomicBool::new(false));
        let replays = replaying.clone();
        let client = Client::start(Path::new(engine), Path::new(directory), silent, move |e| match e {
            Event::Connected { state, restored } => {
                listener.connected((*state).into(), restored);
                if restored {
                    replays.store(false, Ordering::Release);
                    listener.replay_stopped();
                }
            }
            Event::Lost => listener.lost(),
            Event::Output(o) => listener.output_changed(OutputStatus {
                name: o.name,
                channels: o.channels,
                sample_rate: o.sample_rate,
                buffer_frames: o.buffer_frames,
                fallback: o.fallback,
                phones: o.phones,
                mic: o.mic,
            }),
            Event::Devices(d) => listener.devices_changed(
                d.into_iter()
                    .map(|d| DeviceInfo { uid: d.uid, name: d.name, channels: d.channels, inputs: d.inputs })
                    .collect(),
            ),
            Event::Problem(m) => listener.problem(m),
            Event::Replaying(base) => listener.replaying(base),
            Event::Replayed(_) => {
                if let Some(c) = slot.get() {
                    listener.replayed(c.state().into());
                }
            }
            Event::Take(entries) => listener.take(Arc::new(Take { entries })),
            Event::RecordingContinues(path) => listener.recording_continues(path.to_string_lossy().into_owned()),
            Event::ReplayStopped => {
                replays.store(false, Ordering::Release);
                listener.replay_stopped();
            }
            Event::Grabbed { slot, pcm, bpm } => listener.grabbed(slot, pcm.to_string_lossy().into_owned(), bpm),
        })
        .map_err(CoreError::new)?;
        let _ = me.set(client.clone());
        let _ = CLIENT.set(client.clone());
        Ok(Arc::new(Self { client, listener: events, replaying }))
    }

    /// Plays a set again from a cue. Touching a control that the audience hears takes over.
    pub fn replay(&self, cue: &ReplayCue) {
        self.replaying.store(true, Ordering::Release);
        self.client.replay(cue.setup.clone(), cue.entries.clone(), 150);
    }

    /// Stops a replay. With `take`, what is played next is kept until `end_take`.
    pub fn stop_replay(&self, take: bool) {
        self.replaying.store(false, Ordering::Release);
        self.client.stop_replay(take);
    }

    /// Hands back after taking over; the take arrives through the listener.
    pub fn end_take(&self) {
        self.client.end_take();
    }

    /// The microphone channel. Gains are linear with 1 as neutral, levels from 0 to 1.
    #[allow(clippy::too_many_arguments)]
    pub fn mic(
        &self,
        on: bool,
        gain_db: f32,
        low: f32,
        high: f32,
        echo: f32,
        reverb: f32,
        talkover: bool,
        depth_db: f32,
    ) {
        self.send(C::Mic { settings: MicSettings { on, gain_db, low, high, echo, reverb, talkover, depth_db } });
    }

    /// Puts the last `beats` of the mix on sampler pad `slot`, saved as `pcm`.
    pub fn grab(&self, slot: u8, beats: f32, pcm: String) {
        self.send(C::Grab { slot, beats, pcm: pcm.into() });
    }

    /// The input the microphone comes from, by Core Audio UID; `None` is the system default.
    pub fn mic_input(&self, uid: Option<String>) {
        self.send(C::MicInput { uid });
    }

    /// Notes in the set log that the Mix button started a transition.
    pub fn mix_started(&self, recipe: u8, from: u8, to: u8) {
        self.send(C::Mark { mark: Mark::MixStarted { recipe, from, to } });
    }

    /// Notes that a transition ended by itself, or was stopped by hand.
    pub fn mix_ended(&self, stopped: bool) {
        self.send(C::Mark { mark: if stopped { Mark::MixStopped } else { Mark::MixEnded } });
    }

    pub fn automix(&self, on: bool) {
        self.send(C::Mark { mark: Mark::Automix { on } });
    }

    pub fn settings(&self) -> MixerSettings {
        self.client.state().into()
    }

    /// Loads a decoded working file. `start` is in source samples.
    pub fn load(&self, deck: u8, track_id: i64, pcm: String, details: &TrackDetails, start: f64) {
        let mut hot_cues = [None; HOT_CUES];
        for (to, from) in hot_cues.iter_mut().zip(&details.hot_cues) {
            *to = *from;
        }
        let mut hot_loops = [None; HOT_CUES];
        for (to, from) in hot_loops.iter_mut().zip(&details.hot_loops) {
            *to = *from;
        }
        let track = LoadTrack {
            track_id,
            pcm: pcm.into(),
            grid: details.grid.as_ref().and_then(Grid::to_core),
            auto_gain_db: details.auto_gain_db,
            hot_cues,
            hot_loops,
            start,
        };
        self.send(C::Load { deck, track: Box::new(track) });
    }

    pub fn eject(&self, deck: u8) {
        self.send(C::Eject { deck });
    }

    pub fn set_grid(&self, deck: u8, track_id: i64, grid: Option<Grid>, auto_gain_db: f32) {
        self.send(C::SetGrid { deck, track_id, grid: grid.as_ref().and_then(Grid::to_core), auto_gain_db });
    }

    /// Adds the separated voice of the loaded track; the file may still be growing.
    pub fn set_vocals(&self, deck: u8, track_id: i64, pcm: String) {
        self.send(C::SetVocals { deck, track_id, pcm: pcm.into() });
    }

    /// Levels of the music and of the voice, 0 to 1.
    pub fn stems(&self, deck: u8, music: f32, voice: f32) {
        self.send(C::Stems { deck, music, voice });
    }

    /// Adds the separated drums and bass of the loaded track; the files may still be growing.
    pub fn set_drums_bass(&self, deck: u8, track_id: i64, drums: String, bass: String) {
        self.send(C::SetStem { deck, track_id, stem: Stem::Drums, pcm: drums.into() });
        self.send(C::SetStem { deck, track_id, stem: Stem::Bass, pcm: bass.into() });
    }

    /// Levels of the drums and of the bass, 0 to 1.
    pub fn drums_bass(&self, deck: u8, drums: f32, bass: f32) {
        self.send(C::DrumsBass { deck, drums, bass });
    }

    pub fn play(&self, deck: u8, on: bool) {
        self.send(C::Play { deck, on });
    }

    pub fn cue(&self, deck: u8, pressed: bool) {
        self.send(C::Cue { deck, pressed });
    }

    pub fn seek(&self, deck: u8, sample: f64) {
        self.send(C::Seek { deck, sample });
    }

    pub fn beat_jump(&self, deck: u8, beats: f64) {
        self.send(C::BeatJump { deck, beats });
    }

    /// Does `action` once deck `watch` plays beat `beat` of its grid; `id` calls it off.
    pub fn queue(&self, id: u32, watch: u8, beat: f64, action: WaitingAction) {
        self.send(C::Queue { id, watch, beat, action: action.into() });
    }

    pub fn unqueue(&self, id: u32) {
        self.send(C::Unqueue { id });
    }

    /// What each pair of outputs of the device plays, from outputs 1–2 on; pairs not given play
    /// nothing. An empty list is the app mixing: the mix on 1–2, the headphones on 3–4.
    pub fn set_outputs(&self, routes: Vec<OutputRoute>) {
        let mut all = if routes.is_empty() {
            tsjoen_core::Route::USUAL
        } else {
            [tsjoen_core::Route::Off; tsjoen_core::OUTPUT_PAIRS]
        };
        for (to, from) in all.iter_mut().zip(routes) {
            *to = from.into();
        }
        self.send(C::Outputs { routes: all });
    }

    pub fn hot_cue(&self, deck: u8, slot: u8) {
        self.send(C::HotCue { deck, index: slot });
    }

    /// Stores or clears a hot cue; with `loop_beats` it starts a loop of that many beats.
    pub fn set_hot_cue(&self, deck: u8, slot: u8, sample: Option<f64>, loop_beats: Option<f64>) {
        self.send(C::SetHotCue { deck, index: slot, sample, loop_beats });
    }

    /// Loops `beats` from here, or stops looping.
    pub fn set_loop(&self, deck: u8, beats: Option<f64>) {
        self.send(C::Loop { deck, beats });
    }

    /// A loop that only borrows the time: the song runs on underneath.
    pub fn loop_roll(&self, deck: u8, beats: Option<f64>) {
        self.send(C::LoopRoll { deck, beats });
    }

    pub fn slip(&self, deck: u8, on: bool) {
        self.send(C::Slip { deck, on });
    }

    /// Starts a motion; `None` ends reverse and censor.
    pub fn motion(&self, deck: u8, motion: Option<RecordMotion>) {
        let motion = motion.map(|m| match m {
            RecordMotion::Reverse => Motion::Reverse,
            RecordMotion::Censor => Motion::Censor,
            RecordMotion::Brake => Motion::Brake,
            RecordMotion::SpinBack => Motion::SpinBack,
        });
        self.send(C::Move { deck, motion });
    }

    pub fn scale_loop(&self, deck: u8, factor: f64) {
        self.send(C::LoopScale { deck, factor });
    }

    pub fn tempo(&self, deck: u8, ratio: f64) {
        self.send(C::Tempo { deck, ratio });
    }

    pub fn bend(&self, deck: u8, amount: f64) {
        self.send(C::Bend { deck, amount });
    }

    pub fn keylock(&self, deck: u8, on: bool) {
        self.send(C::Keylock { deck, on });
    }

    pub fn key_shift(&self, deck: u8, semitones: f32) {
        self.send(C::KeyShift { deck, semitones });
    }

    pub fn sync(&self, deck: u8, on: bool) {
        self.send(C::Sync { deck, mode: if on { SyncMode::Beat } else { SyncMode::Off } });
    }

    pub fn quantize(&self, on: bool) {
        self.send(C::Quantize { on });
    }

    /// Follows a hand on the record. `moved` is the distance since it took hold, in source samples;
    /// `None` lets go.
    pub fn scratch(&self, deck: u8, moved: Option<f64>) {
        self.send(C::Scratch { deck, moved });
    }

    pub fn trim(&self, deck: u8, db: f32) {
        self.send(C::Trim { deck, db });
    }

    pub fn eq(&self, deck: u8, low: f32, mid: f32, high: f32) {
        self.send(C::Eq { deck, low, mid, high });
    }

    pub fn filter(&self, deck: u8, amount: f32) {
        self.send(C::Filter { deck, amount });
    }

    /// The slicer: hold beat `slice` (0 to 7) of the two bars the song is in; `None` lets go.
    pub fn slice(&self, deck: u8, slice: Option<u8>) {
        self.send(C::Slice { deck, slice });
    }

    /// What the filter knob does: 0 filter, 1 noise, 2 crush, 3 space, 4 dub echo.
    pub fn color_fx(&self, deck: u8, kind: u8) {
        self.send(C::ColorFx { deck, kind });
    }

    pub fn fader(&self, deck: u8, level: f32) {
        self.send(C::Fader { deck, level });
    }

    pub fn pfl(&self, deck: u8, on: bool) {
        self.send(C::Pfl { deck, on });
    }

    pub fn crossfader(&self, position: f32) {
        self.send(C::Crossfader { position });
    }

    pub fn master(&self, level: f32) {
        self.send(C::Master { level });
    }

    pub fn cue_mix(&self, amount: f32) {
        self.send(C::CueMix { amount });
    }

    pub fn headphones(&self, level: f32) {
        self.send(C::HeadphoneLevel { level });
    }

    pub fn split_cue(&self, on: bool) {
        self.send(C::SplitCue { on });
    }

    pub fn output(&self, uid: Option<String>, buffer_frames: u32) {
        self.send(C::Output { uid, buffer_frames });
    }

    pub fn fx(&self, unit: u8, slot: u8, s: FxSettings) {
        let settings = FxSlot { kind: s.kind, on: s.on, amount: s.amount, color: s.color, beats: s.beats };
        self.send(C::Fx { unit, slot, settings });
    }

    /// Stack: puts the loop in working file `pcm`, `beats` beats long, on layer `slot`. Its first
    /// frame plays at stack beat `anchor`, and it is heard from stack beat `from`.
    pub fn stack_layer(&self, slot: u8, pcm: String, beats: f64, anchor: f64, from: f64) {
        let layer = Some(Box::new(tsjoen_core::LoadLayer { pcm: pcm.into(), beats, anchor, from }));
        self.send(C::Stack { action: StackAction::Layer { slot, layer } });
    }

    /// Stack: lets the loop on layer `slot` fade out and go.
    pub fn stack_clear(&self, slot: u8) {
        self.send(C::Stack { action: StackAction::Layer { slot, layer: None } });
    }

    /// Stack: catches `beats` beats of the microphone on layer `slot`, from stack beat `anchor`.
    pub fn stack_mic(&self, slot: u8, beats: f64, anchor: f64) {
        self.send(C::Stack { action: StackAction::Mic { slot, beats, anchor } });
    }

    /// Stack: level of the whole stack, linear.
    pub fn stack_level(&self, level: f32) {
        self.send(C::Stack { action: StackAction::Level { level } });
    }

    /// Stack: level of one layer, linear; 0 mutes it.
    pub fn stack_layer_level(&self, slot: u8, level: f32) {
        self.send(C::Stack { action: StackAction::LayerLevel { slot, level } });
    }

    /// Stack: a chopped layer only sounds where a pad plays it.
    pub fn stack_chop(&self, slot: u8, on: bool) {
        self.send(C::Stack { action: StackAction::Chop { slot, on } });
    }

    /// Stack: plays slice `slice` (0 to 15) of a chopped layer from the next sixteenth, or stops.
    pub fn stack_pad(&self, slot: u8, slice: Option<u8>) {
        self.send(C::Stack { action: StackAction::Pad { slot, slice } });
    }

    /// Stack: mutes every layer but `keep`; `None` brings them back on the next bar, or starts
    /// deck `into` on that bar while the stack goes silent.
    pub fn stack_drop(&self, keep: Option<u8>, into: Option<u8>) {
        self.send(C::Stack { action: StackAction::Drop { keep, into } });
    }

    /// Stack: switches a layer on or off on the next bar.
    pub fn stack_layer_on(&self, slot: u8, on: bool) {
        self.send(C::Stack { action: StackAction::LayerOn { slot, on } });
    }

    /// Stack: repeats only the first `span` of a layer's loop: 1, ½, ¼ or ⅛.
    pub fn stack_span(&self, slot: u8, span: f64) {
        self.send(C::Stack { action: StackAction::Span { slot, span } });
    }

    /// Stack: plays a layer backwards.
    pub fn stack_reverse(&self, slot: u8, on: bool) {
        self.send(C::Stack { action: StackAction::Reverse { slot, on } });
    }

    /// Stack: the slice each of 16 steps plays, -1 silent; empty plays the loop as it is.
    pub fn stack_pattern(&self, slot: u8, steps: Vec<i8>) {
        let steps = <[i8; 16]>::try_from(steps).ok();
        self.send(C::Stack { action: StackAction::Pattern { slot, steps } });
    }

    /// Stack: shifts a layer's key by `semitones`, at the same tempo.
    pub fn stack_key(&self, slot: u8, semitones: f32) {
        self.send(C::Stack { action: StackAction::Key { slot, semitones } });
    }

    /// Stack: a layer's filter, -1 low-pass to 1 high-pass.
    pub fn stack_filter(&self, slot: u8, amount: f32) {
        self.send(C::Stack { action: StackAction::Filter { slot, amount } });
    }

    /// Stack: an effect on a layer, 0 echo or 1 roll; `None` off.
    pub fn stack_effect(&self, slot: u8, kind: Option<u8>) {
        self.send(C::Stack { action: StackAction::Effect { slot, kind } });
    }

    /// Stack: catches `beats` beats of what the other layers play on layer `slot`, from stack beat `anchor`.
    pub fn stack_bounce(&self, slot: u8, beats: f64, anchor: f64) {
        self.send(C::Stack { action: StackAction::Bounce { slot, beats, anchor } });
    }

    /// Stack: the crossfader runs from A through the stack to B.
    pub fn stack_three_way(&self, on: bool) {
        self.send(C::Stack { action: StackAction::ThreeWay { on } });
    }

    /// Stack: starts a deck on the next bar of the stack.
    pub fn stack_start_deck(&self, deck: u8) {
        self.send(C::Stack { action: StackAction::StartDeck { deck } });
    }

    /// Stack: a deck that `stack_start_deck` would start does not, if it has not started yet.
    pub fn stack_cancel_start(&self) {
        self.send(C::Stack { action: StackAction::CancelStart });
    }

    /// Fills a sampler pad with a decoded working file.
    pub fn set_sample(&self, slot: u8, pcm: String, gain_db: f32, mode: PadSoundMode, bpm: Option<f64>) {
        let mode = match mode {
            PadSoundMode::OneShot => SampleMode::OneShot,
            PadSoundMode::Hold => SampleMode::Hold,
            PadSoundMode::Loop => SampleMode::Loop,
        };
        let sample = Some(Box::new(LoadSample { pcm: pcm.into(), gain_db, mode, bpm }));
        self.send(C::SetSample { slot, sample });
    }

    pub fn clear_sample(&self, slot: u8) {
        self.send(C::SetSample { slot, sample: None });
    }

    pub fn sample(&self, slot: u8, pressed: bool) {
        self.send(C::Sample { slot, pressed });
    }

    pub fn stop_samples(&self) {
        self.send(C::StopSamples);
    }

    pub fn sampler_level(&self, level: f32) {
        self.send(C::SamplerLevel { level });
    }

    /// `decks` is a bit mask. A deck uses one unit at a time.
    pub fn fx_assign(&self, unit: u8, decks: u8) {
        self.send(C::FxAssign { unit, decks });
    }

    /// Plays the headphones on a second device, or on none.
    pub fn phones(&self, uid: Option<String>) {
        self.send(C::Phones { uid });
    }

    /// Records the master to a new WAV file, or stops.
    pub fn record(&self, path: Option<String>) {
        self.send(C::Record { path: path.map(Into::into) });
    }

    /// Leaves the engine playing.
    pub fn close(&self) {
        self.client.close();
    }

    /// Stops the engine.
    pub fn quit(&self) {
        self.client.quit();
    }
}
