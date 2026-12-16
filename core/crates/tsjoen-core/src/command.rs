//! Commands from the app to the engine, and the state they add up to.
use crate::{Beatgrid, DECKS, HOT_CUES, Snapshot, snapshot::flags};
use serde::{Deserialize, Serialize};
use std::path::PathBuf;

/// Deck index, 0 to `DECKS - 1`.
pub type DeckId = u8;

/// Output pairs of the audio device that `Command::Outputs` can fill: channels 1–2, 3–4 and so on.
pub const OUTPUT_PAIRS: usize = 8;

/// What a pair of outputs of the audio device plays.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum Route {
    #[default]
    Off,
    /// The mix of the app: what the audience hears when the app mixes.
    Mix,
    /// The headphones, when they are on the same device.
    Phones,
    /// One deck alone, before the app's trim, EQ, filter, fader and crossfader: for a mixer outside
    /// the app. With its automatic gain, its parts and key.
    Deck(DeckId),
    /// The stack, the sampler and the microphone together, also for a mixer outside the app.
    Extras,
}

impl Route {
    /// The app mixes: the mix on 1–2, the headphones on 3–4.
    pub const USUAL: [Route; OUTPUT_PAIRS] =
        [Route::Mix, Route::Phones, Route::Off, Route::Off, Route::Off, Route::Off, Route::Off, Route::Off];
}

fn usual_routes() -> [Route; OUTPUT_PAIRS] {
    Route::USUAL
}

/// What a `Command::Queue` does once its beat comes: the deck commands of the same names.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub enum Queued {
    Play { deck: DeckId },
    HotCue { deck: DeckId, index: u8 },
    Loop { deck: DeckId, beats: Option<f64> },
    BeatJump { deck: DeckId, beats: f64 },
    Stems { deck: DeckId, music: f32, voice: f32 },
    DrumsBass { deck: DeckId, drums: f32, bass: f32 },
}

impl Queued {
    /// The deck command it stands for.
    pub fn command(self) -> Command {
        match self {
            Self::Play { deck } => Command::Play { deck, on: true },
            Self::HotCue { deck, index } => Command::HotCue { deck, index },
            Self::Loop { deck, beats } => Command::Loop { deck, beats },
            Self::BeatJump { deck, beats } => Command::BeatJump { deck, beats },
            Self::Stems { deck, music, voice } => Command::Stems { deck, music, voice },
            Self::DrumsBass { deck, drums, bass } => Command::DrumsBass { deck, drums, bass },
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum SyncMode {
    #[default]
    Off,
    /// Follow the leader's tempo only.
    Tempo,
    /// Follow tempo and keep beats aligned.
    Beat,
}

/// What a sampler pad does with its sound.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum SampleMode {
    /// Plays to the end; another press starts over.
    #[default]
    OneShot,
    /// Plays while the pad is held.
    Hold,
    /// Repeats until the next press.
    Loop,
}

/// Everything the engine needs for a sampler pad.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LoadSample {
    /// Decoded working file.
    pub pcm: PathBuf,
    pub gain_db: f32,
    pub mode: SampleMode,
    /// Tempo of a loop, so that it can follow the music.
    pub bpm: Option<f64>,
}

/// Things a record can do by itself.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Motion {
    /// Plays backwards until released, then goes on from there.
    Reverse,
    /// Plays backwards until released, then continues where the song would have been.
    Censor,
    /// Slows down to a stop, like switching off a turntable.
    Brake,
    /// Throws the record backwards and stops.
    SpinBack,
}

/// Everything the engine needs to play a track.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LoadTrack {
    /// Library id, echoed in snapshots.
    pub track_id: i64,
    /// Decoded working file (see `tsjoen-media`).
    pub pcm: PathBuf,
    pub grid: Option<Beatgrid>,
    /// Loudness correction in dB, applied before the trim knob.
    pub auto_gain_db: f32,
    /// Hot cues in source samples.
    pub hot_cues: [Option<f64>; HOT_CUES],
    /// Beats of the loop each hot cue starts; `None` for one that only jumps. Set logs from
    /// before loops on hot cues have none.
    #[serde(default)]
    pub hot_loops: [Option<f64>; HOT_CUES],
    /// Where the deck parks after loading, in source samples.
    pub start: f64,
}

/// The microphone channel.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct MicSettings {
    pub on: bool,
    /// Gain in dB.
    pub gain_db: f32,
    /// Low and high shelves, linear gain, 1.0 is neutral.
    pub low: f32,
    pub high: f32,
    /// How much echo and reverb the voice gets, 0 to 1.
    pub echo: f32,
    pub reverb: f32,
    /// The music goes down while someone speaks.
    pub talkover: bool,
    /// How far, in dB below 0.
    pub depth_db: f32,
}

impl Default for MicSettings {
    fn default() -> Self {
        Self { on: false, gain_db: 0.0, low: 1.0, high: 1.0, echo: 0.0, reverb: 0.0, talkover: true, depth_db: -12.0 }
    }
}

/// Effect units, and effects per unit.
pub const FX_UNITS: usize = 2;
pub const FX_SLOTS: usize = 3;

/// Settings of one effect. See `tsjoen_dsp::fx`.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct FxSlot {
    /// Index into `tsjoen_dsp::fx::Kind::ALL`.
    pub kind: u8,
    pub on: bool,
    /// 0 to 1.
    pub amount: f32,
    /// 0 to 1.
    pub color: f32,
    /// Length in beats.
    pub beats: f32,
}

impl Default for FxSlot {
    fn default() -> Self {
        Self { kind: 0, on: false, amount: 0.5, color: 0.5, beats: 0.5 }
    }
}

/// A note in the set log about what the app did. The engine ignores it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Mark {
    /// The Mix button started a transition. `recipe` is the app's number for it.
    MixStarted {
        recipe: u8,
        from: DeckId,
        to: DeckId,
    },
    /// The transition ran to its end.
    MixEnded,
    /// The DJ stopped the transition halfway.
    MixStopped,
    Automix {
        on: bool,
    },
    /// A replay of an earlier set started or stopped; what lies between is not a set of its own.
    Replaying {
        on: bool,
    },
    /// The first entry of a log that goes on with the set of the log started at `from_ms` (Unix
    /// milliseconds), after the engine moved to another sample rate. New marks go at the end.
    Continues {
        from_ms: u64,
    },
}

/// A part of a track that a model separates, next to the voice.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Stem {
    Drums,
    Bass,
}

/// Set logs store commands by their place in this list, so new commands go at the end, and
/// existing ones never change their fields.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub enum Command {
    Load {
        deck: DeckId,
        track: Box<LoadTrack>,
    },
    Eject {
        deck: DeckId,
    },
    /// Replaces the grid of the loaded track, after analysis or an edit.
    SetGrid {
        deck: DeckId,
        track_id: i64,
        grid: Option<Beatgrid>,
        auto_gain_db: f32,
    },

    /// Adds the separated voice of the loaded track, which may still be growing.
    SetVocals {
        deck: DeckId,
        track_id: i64,
        pcm: PathBuf,
    },
    /// How loud the music and the voice of a track are, linear. Both 1.0 is the track itself.
    Stems {
        deck: DeckId,
        music: f32,
        voice: f32,
    },

    Play {
        deck: DeckId,
        on: bool,
    },
    /// Cue button as on a club player: it sets the cue point, or plays from it while held.
    Cue {
        deck: DeckId,
        pressed: bool,
    },
    /// Jumps to a position in source samples.
    Seek {
        deck: DeckId,
        sample: f64,
    },
    /// Moves by beats; needs a grid.
    BeatJump {
        deck: DeckId,
        beats: f64,
    },
    HotCue {
        deck: DeckId,
        index: u8,
    },
    /// Stores or clears a hot cue, in source samples. With `loop_beats` the hot cue starts a loop
    /// of that many beats from where it is.
    SetHotCue {
        deck: DeckId,
        index: u8,
        sample: Option<f64>,
        #[serde(default)]
        loop_beats: Option<f64>,
    },
    /// Starts a loop of `beats` at the playhead, or stops looping with `None`.
    Loop {
        deck: DeckId,
        beats: Option<f64>,
    },
    /// Like `Loop`, but the song runs on underneath and continues from there afterwards.
    LoopRoll {
        deck: DeckId,
        beats: Option<f64>,
    },
    /// Lets the song run on underneath loops, scratches and reverse play.
    Slip {
        deck: DeckId,
        on: bool,
    },
    /// Starts a motion, or ends one that lasts until released.
    Move {
        deck: DeckId,
        motion: Option<Motion>,
    },
    /// Halves (0.5) or doubles (2.0) the active loop.
    LoopScale {
        deck: DeckId,
        factor: f64,
    },

    /// Playback speed, 1.0 is the original tempo.
    Tempo {
        deck: DeckId,
        ratio: f64,
    },
    /// Temporary speed offset while nudging, 0.0 when released.
    Bend {
        deck: DeckId,
        amount: f64,
    },
    Keylock {
        deck: DeckId,
        on: bool,
    },
    KeyShift {
        deck: DeckId,
        semitones: f32,
    },
    Sync {
        deck: DeckId,
        mode: SyncMode,
    },
    Quantize {
        on: bool,
    },
    /// Hand on the record: how far it has moved since it took hold, in source samples. The engine
    /// follows it until `None` lets go. Positions and not speeds, because only the engine knows
    /// where the record is without the delay of the output device.
    Scratch {
        deck: DeckId,
        moved: Option<f64>,
    },

    /// Puts a deck back after an engine or device restart. Positions are source samples.
    Restore {
        deck: DeckId,
        position: f64,
        cue_point: f64,
        looped: Option<(f64, f64)>,
        playing: bool,
    },

    Trim {
        deck: DeckId,
        db: f32,
    },
    /// Isolator gains as linear factors, 0.0 is a full kill and 1.0 is neutral.
    Eq {
        deck: DeckId,
        low: f32,
        mid: f32,
        high: f32,
    },
    /// -1.0 full low-pass, 0.0 off, 1.0 full high-pass.
    Filter {
        deck: DeckId,
        amount: f32,
    },
    /// Channel fader, 0.0 to 1.0.
    Fader {
        deck: DeckId,
        level: f32,
    },
    /// Sends the deck to the headphones.
    Pfl {
        deck: DeckId,
        on: bool,
    },
    /// 0.0 is fully A, 1.0 is fully B.
    Crossfader {
        position: f32,
    },
    /// Master gain, linear.
    Master {
        level: f32,
    },
    /// Headphone blend: 0.0 is cue only, 1.0 is master only.
    CueMix {
        amount: f32,
    },
    HeadphoneLevel {
        level: f32,
    },
    /// Cue on the left and master on the right of the main output.
    SplitCue {
        on: bool,
    },

    /// Fills or empties a sampler pad.
    SetSample {
        slot: u8,
        sample: Option<Box<LoadSample>>,
    },
    /// A sampler pad is pressed or released.
    Sample {
        slot: u8,
        pressed: bool,
    },
    /// Stops all samples.
    StopSamples,
    SamplerLevel {
        level: f32,
    },

    /// Changes one effect.
    Fx {
        unit: u8,
        slot: u8,
        settings: FxSlot,
    },
    /// Which decks go through an effect unit, as a bit mask. A deck uses one unit at a time.
    FxAssign {
        unit: u8,
        decks: u8,
    },

    /// Selects the output device by Core Audio UID; `None` follows the system default.
    Output {
        uid: Option<String>,
        buffer_frames: u32,
    },
    /// Plays the headphone signal on a second device, by Core Audio UID, or on none.
    Phones {
        uid: Option<String>,
    },
    /// Starts (path) or stops (`None`) recording the master to a WAV file.
    Record {
        path: Option<PathBuf>,
    },
    Shutdown,
    /// Changes nothing; written in the set log. See `Mark`.
    Mark {
        mark: Mark,
    },
    /// Settings of the microphone channel.
    Mic {
        settings: MicSettings,
    },
    /// Which input the microphone comes from, by Core Audio UID; `None` is the system default.
    MicInput {
        uid: Option<String>,
    },
    /// Takes the last `beats` of the master, ending on the last beat, writes them to `pcm` and
    /// puts them on sampler pad `slot` as a loop that follows the tempo.
    Grab {
        slot: u8,
        beats: f32,
        pcm: PathBuf,
    },
    /// What the filter knob of a deck does: 0 filter, 1 noise, 2 crush, 3 space, 4 dub echo.
    ColorFx {
        deck: DeckId,
        kind: u8,
    },
    /// The slicer: hold beat `slice` (0 to 7) of the two bars the song is in; `None` lets go.
    Slice {
        deck: DeckId,
        slice: Option<u8>,
    },
    /// Adds the separated drums or bass of the loaded track, which may still be growing.
    SetStem {
        deck: DeckId,
        track_id: i64,
        stem: Stem,
        pcm: PathBuf,
    },
    /// How loud the drums and the bass of a track are, linear. Both 1.0 leaves them as they are
    /// in the music.
    DrumsBass {
        deck: DeckId,
        drums: f32,
        bass: f32,
    },
    /// Waits until deck `watch` plays beat `beat` (of its grid), then does `action`: the next
    /// phrase, for a cue, a loop, a start or a part. `id` calls it off with `Unqueue`.
    Queue {
        id: u32,
        watch: DeckId,
        beat: f64,
        action: Queued,
    },
    /// Calls off a `Queue` that has not happened yet.
    Unqueue {
        id: u32,
    },
    /// What each pair of outputs of the device plays. `Route::USUAL` is the app mixing.
    Outputs {
        routes: [Route; OUTPUT_PAIRS],
    },
    /// Stack: loops caught from the decks and the microphone, layered on a clock of their own.
    Stack {
        action: StackAction,
    },
}

/// Stack: layers that can be filled.
pub const LAYERS: usize = 8;

/// Stack: a loop for a layer, cut from one part of a track. Beats are counted on the stack's own
/// clock (`Snapshot::stack_beat`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LoadLayer {
    /// Decoded working file with exactly `beats` beats of music.
    pub pcm: PathBuf,
    pub beats: f64,
    /// Stack beat at which the loop's first frame plays.
    pub anchor: f64,
    /// Stack beat from which it is heard: until then the deck still plays what was caught.
    pub from: f64,
}

/// Stack: what can be done with it. Layers are numbered 0 to `LAYERS` - 1.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub enum StackAction {
    /// Puts a loop on a layer, or takes it away with `None`.
    Layer { slot: u8, layer: Option<Box<LoadLayer>> },
    /// Catches `beats` beats of the microphone on a layer, from stack beat `anchor`, at the tempo
    /// of the stack then. It is heard once it is caught.
    Mic { slot: u8, beats: f64, anchor: f64 },
    /// Level of the whole stack, linear, 0.0 to 1.5.
    Level { level: f32 },
    /// Level of one layer, linear, 0.0 to 1.5; 0.0 mutes it.
    LayerLevel { slot: u8, level: f32 },
    /// A chopped layer is silent, except for the slice a pad plays.
    Chop { slot: u8, on: bool },
    /// Plays slice `slice` (0 to 15) of a chopped layer from the next sixteenth note on, until
    /// `None`.
    Pad { slot: u8, slice: Option<u8> },
    /// Mutes every layer but `keep`. `None` brings them all back on the next bar of the stack;
    /// with `into`, that deck starts on that bar instead and the stack goes silent.
    Drop { keep: Option<u8>, into: Option<DeckId> },
    /// Starts a deck on the next bar of the stack, in time with it.
    StartDeck { deck: DeckId },
    /// Switches a layer on or off on the next bar.
    LayerOn { slot: u8, on: bool },
    /// Repeats only the first `span` of a layer's loop: 1, ½, ¼ or ⅛.
    Span { slot: u8, span: f64 },
    /// Plays a layer backwards.
    Reverse { slot: u8, on: bool },
    /// The slice of 16 each of 16 steps plays, -1 for a silent step; `None` plays the loop as it is.
    Pattern { slot: u8, steps: Option<[i8; 16]> },
    /// Shifts a layer's key by `semitones`, -12 to 12, at the same tempo.
    Key { slot: u8, semitones: f32 },
    /// A layer's filter: -1.0 low-pass, 0.0 off, 1.0 high-pass.
    Filter { slot: u8, amount: f32 },
    /// An effect on a layer: 0 echo, 1 roll; `None` off.
    Effect { slot: u8, kind: Option<u8> },
    /// Catches `beats` beats of what the other layers play on a layer, from stack beat `anchor`.
    Bounce { slot: u8, beats: f64, anchor: f64 },
    /// The crossfader runs from deck A through the stack to deck B instead of from A to B.
    ThreeWay { on: bool },
    /// Forgets a deck that `StartDeck` would start, if it has not started yet.
    CancelStart,
}

/// Mixer and transport settings of one deck. Positions live in the snapshot instead.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DeckState {
    pub track: Option<Box<LoadTrack>>,
    /// Working file with the separated voice of `track`.
    pub vocals: Option<PathBuf>,
    /// Working files with the separated drums and bass of `track`.
    pub drums: Option<PathBuf>,
    pub bass: Option<PathBuf>,
    /// Level of the music, the voice, the drums and the bass.
    pub stems: [f32; 4],
    pub tempo: f64,
    pub keylock: bool,
    pub slip: bool,
    pub key_shift: f32,
    pub sync: SyncMode,
    pub trim_db: f32,
    pub eq: [f32; 3],
    pub filter: f32,
    pub fader: f32,
    pub pfl: bool,
    /// What the filter knob does, see `Command::ColorFx`.
    pub color_fx: u8,
}

impl Default for DeckState {
    fn default() -> Self {
        Self {
            track: None,
            vocals: None,
            drums: None,
            bass: None,
            stems: [1.0; 4],
            tempo: 1.0,
            keylock: true,
            slip: false,
            key_shift: 0.0,
            sync: SyncMode::Off,
            trim_db: 0.0,
            eq: [1.0; 3],
            filter: 0.0,
            fader: 1.0,
            pfl: false,
            color_fx: 0,
        }
    }
}

/// What all commands so far add up to. Both sides keep one: the app restores a crashed engine
/// from it, and a restarted app reads the engine's copy to pick up where it was.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MixerState {
    pub decks: [DeckState; DECKS],
    pub crossfader: f32,
    pub master: f32,
    pub cue_mix: f32,
    pub headphones: f32,
    pub split_cue: bool,
    pub quantize: bool,
    pub fx: [[FxSlot; FX_SLOTS]; FX_UNITS],
    pub fx_decks: [u8; FX_UNITS],
    pub samples: [Option<Box<LoadSample>>; crate::SAMPLES],
    pub sampler_level: f32,
    pub output: Option<String>,
    pub phones: Option<String>,
    pub buffer_frames: u32,
    pub mic: MicSettings,
    pub mic_input: Option<String>,
    #[serde(default = "usual_routes")]
    pub outputs: [Route; OUTPUT_PAIRS],
}

impl Default for MixerState {
    fn default() -> Self {
        Self {
            decks: Default::default(),
            crossfader: 0.5,
            master: 1.0,
            cue_mix: 0.0,
            headphones: 0.8,
            split_cue: false,
            quantize: true,
            // Echo, reverb and roll on one side; flanger, gate and riser on the other.
            fx: [[0, 2, 7], [3, 5, 8]].map(|unit| unit.map(|kind| FxSlot { kind, ..FxSlot::default() })),
            fx_decks: [0b01, 0b10],
            samples: Default::default(),
            sampler_level: 0.8,
            output: None,
            phones: None,
            buffer_frames: 256,
            mic: MicSettings::default(),
            mic_input: None,
            outputs: Route::USUAL,
        }
    }
}

impl MixerState {
    /// Folds a command into the state. Momentary commands (seek, bend…) change nothing.
    pub fn apply(&mut self, command: &Command) {
        use Command as C;
        match command {
            C::Crossfader { position } => self.crossfader = *position,
            C::Master { level } => self.master = *level,
            C::CueMix { amount } => self.cue_mix = *amount,
            C::HeadphoneLevel { level } => self.headphones = *level,
            C::SplitCue { on } => self.split_cue = *on,
            C::Quantize { on } => self.quantize = *on,
            C::Phones { uid } => self.phones.clone_from(uid),
            C::SetSample { slot, sample } => {
                if let Some(s) = self.samples.get_mut(*slot as usize) {
                    s.clone_from(sample);
                }
            }
            C::SamplerLevel { level } => self.sampler_level = *level,
            C::Fx { unit, slot, settings } => {
                if let Some(s) = self.fx.get_mut(*unit as usize).and_then(|u| u.get_mut(*slot as usize)) {
                    *s = *settings;
                }
            }
            C::FxAssign { unit, decks } => {
                for (i, mask) in self.fx_decks.iter_mut().enumerate() {
                    *mask = if i == *unit as usize { *decks } else { *mask & !*decks };
                }
            }
            C::Output { uid, buffer_frames } => {
                self.output.clone_from(uid);
                self.buffer_frames = *buffer_frames;
            }
            C::Mic { settings } => self.mic = *settings,
            C::MicInput { uid } => self.mic_input.clone_from(uid),
            C::Outputs { routes } => self.outputs = *routes,
            _ => {
                if let Some(deck) = command.deck().and_then(|d| self.decks.get_mut(d as usize)) {
                    deck.apply(command);
                }
            }
        }
    }

    /// Commands that bring a fresh engine to where `last` left off, `gap` seconds later.
    pub fn restore_commands(&self, last: &Snapshot, gap: f64) -> Vec<Command> {
        let mut state = self.clone();
        for (deck, seen) in state.decks.iter_mut().zip(&last.decks) {
            if seen.rate > 0.0 {
                deck.tempo = seen.rate;
            }
        }
        let mut out = state.to_commands();
        for (i, d) in last.decks.iter().enumerate() {
            let loaded = self.decks[i].track.as_ref().is_some_and(|t| t.track_id == d.track_id);
            if loaded {
                out.push(Command::Restore {
                    deck: i as DeckId,
                    position: d.position + d.velocity.max(0.0) * gap,
                    cue_point: d.cue_point,
                    looped: (d.flags & flags::LOOPING != 0).then_some((d.loop_start, d.loop_end)),
                    playing: d.flags & flags::PLAYING != 0,
                });
            }
        }
        out
    }

    /// Commands that rebuild this state in a fresh engine, without positions.
    pub fn to_commands(&self) -> Vec<Command> {
        use Command as C;
        let mut out = vec![
            C::Output { uid: self.output.clone(), buffer_frames: self.buffer_frames },
            C::Phones { uid: self.phones.clone() },
            C::Quantize { on: self.quantize },
            C::Crossfader { position: self.crossfader },
            C::Master { level: self.master },
            C::CueMix { amount: self.cue_mix },
            C::HeadphoneLevel { level: self.headphones },
            C::SplitCue { on: self.split_cue },
        ];
        out.push(C::SamplerLevel { level: self.sampler_level });
        out.push(C::Outputs { routes: self.outputs });
        out.push(C::MicInput { uid: self.mic_input.clone() });
        out.push(C::Mic { settings: self.mic });
        for (i, sample) in self.samples.iter().enumerate().filter(|(_, s)| s.is_some()) {
            out.push(C::SetSample { slot: i as u8, sample: sample.clone() });
        }
        for (u, unit) in self.fx.iter().enumerate() {
            out.push(C::FxAssign { unit: u as u8, decks: self.fx_decks[u] });
            for (s, settings) in unit.iter().enumerate() {
                out.push(C::Fx { unit: u as u8, slot: s as u8, settings: *settings });
            }
        }
        for (i, d) in self.decks.iter().enumerate() {
            let deck = i as DeckId;
            if let Some(track) = &d.track {
                out.push(C::Load { deck, track: track.clone() });
                if let Some(pcm) = &d.vocals {
                    out.push(C::SetVocals { deck, track_id: track.track_id, pcm: pcm.clone() });
                }
                for (stem, pcm) in [(Stem::Drums, &d.drums), (Stem::Bass, &d.bass)] {
                    if let Some(pcm) = pcm {
                        out.push(C::SetStem { deck, track_id: track.track_id, stem, pcm: pcm.clone() });
                    }
                }
            }
            out.extend([
                C::Stems { deck, music: d.stems[0], voice: d.stems[1] },
                C::DrumsBass { deck, drums: d.stems[2], bass: d.stems[3] },
                C::Tempo { deck, ratio: d.tempo },
                C::Keylock { deck, on: d.keylock },
                C::Slip { deck, on: d.slip },
                C::KeyShift { deck, semitones: d.key_shift },
                C::Trim { deck, db: d.trim_db },
                C::Eq { deck, low: d.eq[0], mid: d.eq[1], high: d.eq[2] },
                C::ColorFx { deck, kind: d.color_fx },
                C::Filter { deck, amount: d.filter },
                C::Fader { deck, level: d.fader },
                C::Pfl { deck, on: d.pfl },
                C::Sync { deck, mode: d.sync },
            ]);
        }
        out
    }
}

impl DeckState {
    /// A new track starts whole, with nothing separated yet.
    fn whole(&mut self) {
        (self.vocals, self.drums, self.bass, self.stems) = (None, None, None, [1.0; 4]);
    }

    fn apply(&mut self, command: &Command) {
        use Command as C;
        match command {
            C::Load { track, .. } => {
                self.track = Some(track.clone());
                self.whole();
            }
            C::SetVocals { track_id, pcm, .. } => {
                if self.track.as_ref().is_some_and(|t| t.track_id == *track_id) {
                    self.vocals = Some(pcm.clone());
                }
            }
            C::SetStem { track_id, stem, pcm, .. } => {
                if self.track.as_ref().is_some_and(|t| t.track_id == *track_id) {
                    *match stem {
                        Stem::Drums => &mut self.drums,
                        Stem::Bass => &mut self.bass,
                    } = Some(pcm.clone());
                }
            }
            C::Stems { music, voice, .. } => (self.stems[0], self.stems[1]) = (*music, *voice),
            C::DrumsBass { drums, bass, .. } => (self.stems[2], self.stems[3]) = (*drums, *bass),
            C::Eject { .. } => {
                self.track = None;
                self.whole();
            }
            C::SetGrid { track_id, grid, auto_gain_db, .. } => {
                if let Some(t) = self.track.as_mut().filter(|t| t.track_id == *track_id) {
                    t.grid.clone_from(grid);
                    t.auto_gain_db = *auto_gain_db;
                }
            }
            C::SetHotCue { index, sample, loop_beats, .. } => {
                if let Some(t) = self.track.as_mut()
                    && let (Some(slot), Some(beats)) =
                        (t.hot_cues.get_mut(*index as usize), t.hot_loops.get_mut(*index as usize))
                {
                    (*slot, *beats) = (*sample, loop_beats.filter(|_| sample.is_some()));
                }
            }
            C::Tempo { ratio, .. } => self.tempo = *ratio,
            C::Keylock { on, .. } => self.keylock = *on,
            C::Slip { on, .. } => self.slip = *on,
            C::KeyShift { semitones, .. } => self.key_shift = *semitones,
            C::Sync { mode, .. } => self.sync = *mode,
            C::Trim { db, .. } => self.trim_db = *db,
            C::Eq { low, mid, high, .. } => self.eq = [*low, *mid, *high],
            C::Filter { amount, .. } => self.filter = *amount,
            C::Fader { level, .. } => self.fader = *level,
            C::Pfl { on, .. } => self.pfl = *on,
            C::ColorFx { kind, .. } => self.color_fx = *kind,
            _ => {}
        }
    }
}

impl Command {
    /// The deck this command is for, if any.
    pub fn deck(&self) -> Option<DeckId> {
        use Command as C;
        match self {
            C::Load { deck, .. }
            | C::Eject { deck }
            | C::SetGrid { deck, .. }
            | C::SetVocals { deck, .. }
            | C::SetStem { deck, .. }
            | C::Stems { deck, .. }
            | C::DrumsBass { deck, .. }
            | C::Play { deck, .. }
            | C::Cue { deck, .. }
            | C::Seek { deck, .. }
            | C::BeatJump { deck, .. }
            | C::HotCue { deck, .. }
            | C::SetHotCue { deck, .. }
            | C::Loop { deck, .. }
            | C::LoopScale { deck, .. }
            | C::LoopRoll { deck, .. }
            | C::Slip { deck, .. }
            | C::Move { deck, .. }
            | C::Tempo { deck, .. }
            | C::Bend { deck, .. }
            | C::Keylock { deck, .. }
            | C::KeyShift { deck, .. }
            | C::Sync { deck, .. }
            | C::Scratch { deck, .. }
            | C::Restore { deck, .. }
            | C::Trim { deck, .. }
            | C::Eq { deck, .. }
            | C::Filter { deck, .. }
            | C::Fader { deck, .. }
            | C::Pfl { deck, .. }
            | C::ColorFx { deck, .. }
            | C::Slice { deck, .. } => Some(*deck),
            _ => None,
        }
    }
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("command/tests.rs");
}
