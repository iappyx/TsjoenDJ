//! One deck: transport, loops, cues, varispeed and keylock playback, and its channel strip.
//!
//! Positions are source samples (`f64`). `rate` is speed relative to the original tempo.
//! `step` is source samples per output frame at normal speed, so it also converts sample rates.
use crate::{Audio, Track, engine::QUANTUM};
use tsjoen_core::{Beatgrid, DeckSnapshot, Motion, Stem, SyncMode, db_to_gain, snapshot::flags};
use tsjoen_dsp::{
    Frame,
    color::{ColorFx, ColorKind},
    eq::Isolator,
    finite,
    fx::Beat,
    sinc::Sinc,
    smooth::Smooth,
    stretch::Stretch,
};

/// Frames the old audio takes to fade out after a jump (about 5 ms).
const TAIL: usize = 256;
/// Fade-in after a jump. Short, so a kick on the cue point keeps its punch.
const ATTACK: usize = 32;
/// Frames before the end of a loop, at normal speed, that fade into what comes before its start. The
/// start itself then plays whole, so a kick there keeps its attack.
const SEAM: f64 = 128.0;
/// How far before the start of the track a beat may lie and still count as its start, in seconds.
/// The beat of a track that starts on its first kick is found up to a few ms early.
const BEFORE_START: f64 = 0.005;
/// Seconds in which the stretcher makes up for a change of speed. Only its speed changes meanwhile,
/// not its pitch, so this cannot be heard.
const REALIGN: f64 = 0.1;
/// Fastest playback in either direction.
const MAX_RATE: f64 = 8.0;
/// Seconds the record trails the hand while scratching.
const FOLLOW: f64 = 0.024;
/// Seconds the record needs to change speed. Less than a quarter of FOLLOW never overshoots.
const WEIGHT: f64 = 0.0055;
/// Seconds a turntable takes to stop.
const BRAKE: f64 = 0.9;
/// Speed of a spin-back at the start, and how long it lasts in seconds.
const SPIN: f64 = -5.0;
const SPIN_TIME: f64 = 0.8;
/// Below this tempo change (0.9 cents) varispeed is inaudible and keylock stays out of the way.
const KEYLOCK_FROM: f64 = 0.0005;
/// Keylock starts up a little per quantum, so that four decks jumping at once still fit in one
/// quantum: source frames of history read, and output frames of the stretcher's latency thrown
/// away, per quantum. At 48 kHz the stretcher takes over after 13 quanta (17 ms); until then the
/// deck plays at the right place without keylock.
const WARM_HISTORY: usize = 2048;
const WARM_DISCARD: usize = 512;

/// The stretcher starting up while the deck plays without it.
#[derive(Clone, Copy)]
struct Warmup {
    /// Where the deck will be, in source samples, when the stretcher takes over.
    target: f64,
    /// Next source sample of the history to read.
    at: f64,
    /// History frames read so far.
    filled: usize,
    /// Output frames still to throw away before the stretcher's output is the audio at `target`.
    left: usize,
}

/// The tempo reference other decks follow.
#[derive(Clone, Copy)]
pub struct Leader {
    pub bpm: f64,
    pub beat: f64,
    /// Beats after which the leader's beat repeats: 1, or less inside a loop shorter than a beat.
    pub period: f64,
}

pub struct Deck {
    pub track: Option<Box<Track>>,
    pub playing: bool,
    pub sync: SyncMode,
    pub pfl: bool,
    pos: f64,
    tempo: f64,
    bend: f64,
    bent: bool,
    /// Whether the speed came from a leader in the last quantum.
    following: bool,
    keylock: bool,
    semitones: f32,
    /// Where the hand holds the record, and where it took hold.
    scratch: Option<f64>,
    scratch_from: f64,
    scratch_speed: f64,
    motion: Option<Motion>,
    /// Levels of the music, the voice, the drums and the bass: wanted, and on their way there.
    stems: [f32; 4],
    stems_now: [Smooth; 4],
    /// The last quantum before the channel strip; see `dry`.
    dry: [Frame; QUANTUM],
    slip: bool,
    /// Where the song would be without the loop, scratch or motion on top.
    ghost: Option<f64>,
    /// A slice of the slicer is held.
    slicing: bool,
    /// The loop the DJ had before the slicer borrowed it.
    loop_before_slice: Option<(f64, f64)>,
    /// A roll is held, and the DJ's loop from before it.
    rolling: bool,
    loop_before_roll: Option<(f64, f64)>,
    /// Where the deck and the ghost were when the slicer took over, in source samples, and
    /// whether the slicer made that ghost (rather than slip, which still needs it afterwards).
    slice_start: Option<(f64, f64, bool)>,
    /// The same for a reverse or censor that ends where the song would have been.
    motion_start: Option<(f64, f64, bool)>,
    cue_point: f64,
    previewing: bool,
    looped: Option<(f64, f64)>,
    /// Speed without nudges and phase corrections; what other decks follow.
    base_rate: f64,
    rate: f64,
    phase_error: f64,
    /// Beat offset the user chose by nudging a synced deck.
    phase_offset: f64,

    step: f64,
    stretch: Stretch,
    stretching: bool,
    warming: Option<Warmup>,
    /// Next source sample to feed the stretcher. Runs ahead of `pos` by its latency.
    feed: f64,
    owed: f64,
    /// The speed at which the stretcher's output is exactly the audio at `pos`. Its output comes
    /// a fixed time after its input, which is more of the track the faster the deck plays.
    aligned: f64,
    input: Vec<f32>,
    history: Vec<f32>,
    tail: [Frame; TAIL],
    tail_at: usize,
    attack_at: usize,

    auto_gain: Smooth,
    trim: Smooth,
    eq: Isolator,
    /// The filter knob, which can also be noise, crush, space or dub echo.
    filter: ColorFx,
    fader: Smooth,
    out_rate: f64,
    peak: f32,
    pre_peak: f32,
    bass: f32,
}

fn wrap_half(x: f64) -> f64 {
    x - x.round()
}

/// Source samples per beat of a track without a grid, counted at `BPM_WITHOUT_GRID`.
fn samples_per_beat_without_grid(track: &Track) -> f64 {
    track.audio.sample_rate() * 60.0 / tsjoen_core::BPM_WITHOUT_GRID
}

impl Deck {
    /// An empty, stopped deck for output at `out_rate` Hz, with a neutral channel strip. Allocates
    /// its buffers, so call it off the audio thread.
    pub fn new(out_rate: f32) -> Self {
        let stretch = Stretch::new(out_rate);
        let preroll = stretch.preroll();
        Self {
            track: None,
            playing: false,
            sync: SyncMode::Off,
            pfl: false,
            pos: 0.0,
            tempo: 1.0,
            bend: 0.0,
            bent: false,
            following: false,
            keylock: true,
            semitones: 0.0,
            scratch: None,
            scratch_from: 0.0,
            scratch_speed: 0.0,
            motion: None,
            stems: [1.0; 4],
            stems_now: [Smooth::new(1.0, 0.005, out_rate); 4],
            dry: [[0.0; 2]; QUANTUM],
            slip: false,
            ghost: None,
            slicing: false,
            loop_before_slice: None,
            rolling: false,
            loop_before_roll: None,
            slice_start: None,
            motion_start: None,
            cue_point: 0.0,
            previewing: false,
            looped: None,
            base_rate: 1.0,
            rate: 1.0,
            phase_error: 0.0,
            phase_offset: 0.0,
            step: 1.0,
            stretch,
            stretching: false,
            warming: None,
            feed: 0.0,
            owed: 0.0,
            aligned: 1.0,
            input: vec![0.0; (QUANTUM * (MAX_RATE as usize + 1) + 8) * 2],
            history: vec![0.0; preroll * 2],
            tail: [[0.0; 2]; TAIL],
            tail_at: TAIL,
            attack_at: ATTACK,
            auto_gain: Smooth::new(1.0, 0.02, out_rate),
            trim: Smooth::new(1.0, 0.008, out_rate),
            eq: Isolator::new(out_rate),
            filter: ColorFx::new(out_rate),
            fader: Smooth::new(1.0, 0.004, out_rate),
            out_rate: f64::from(out_rate),
            peak: 0.0,
            pre_peak: 0.0,
            bass: 0.0,
        }
    }

    fn grid(&self) -> Option<&Beatgrid> {
        self.track.as_ref()?.grid.as_deref()
    }

    fn length(&self) -> f64 {
        self.track.as_ref().map_or(0.0, |t| t.audio.frames() as f64)
    }

    // ---- loading -------------------------------------------------------------------------

    /// Swaps the track and returns the old one, to be freed elsewhere.
    pub fn load(&mut self, track: Option<Box<Track>>, sinc: &Sinc) -> Option<Box<Track>> {
        self.fade_out(sinc);
        self.playing = false;
        self.previewing = false;
        self.looped = None;
        self.scratch = None;
        self.motion = None;
        self.ghost = None;
        self.slicing = false;
        self.loop_before_slice = None;
        self.rolling = false;
        self.loop_before_roll = None;
        self.slice_start = None;
        self.stretching = false;
        self.warming = None;
        self.phase_offset = 0.0;
        // Nothing of the old track stays in the filters, unless its last moment is still fading
        // out through them; they heal by themselves if a damaged track poisoned them.
        if self.tail_at >= TAIL {
            self.eq.reset();
            self.filter.reset();
        }
        let old = std::mem::replace(&mut self.track, track);
        self.stems = [1.0; 4];
        self.stems_now.iter_mut().for_each(|s| s.snap(1.0));
        if let Some(t) = &self.track {
            self.step = t.audio.sample_rate() / self.out_rate;
            self.pos = if t.start.is_finite() { t.start.clamp(0.0, t.audio.frames() as f64) } else { 0.0 };
            self.auto_gain.snap(db_to_gain(t.auto_gain_db.clamp(-24.0, 12.0)));
        } else {
            self.pos = 0.0;
        }
        self.cue_point = self.pos;
        old
    }

    /// Adds the separated voice. Returns what is no longer needed, to be freed elsewhere.
    pub fn set_vocals(&mut self, id: i64, vocals: Audio) -> Option<Audio> {
        match &mut self.track {
            Some(t) if t.id == id => t.vocals.replace(vocals),
            _ => Some(vocals),
        }
    }

    /// Adds separated drums or bass. Returns what is no longer needed, to be freed elsewhere.
    pub fn set_stem(&mut self, id: i64, stem: Stem, audio: Audio) -> Option<Audio> {
        match &mut self.track {
            Some(t) if t.id == id => t.stem_mut(stem).replace(audio),
            _ => Some(audio),
        }
    }

    /// Levels of the music and the voice, linear 0 to 1.
    pub fn set_stems(&mut self, music: f32, voice: f32, sinc: &Sinc) {
        self.set_levels([music, voice, self.stems[2], self.stems[3]], sinc);
    }

    /// Levels of the drums and the bass, linear 0 to 1.
    pub fn set_drums_bass(&mut self, drums: f32, bass: f32, sinc: &Sinc) {
        self.set_levels([self.stems[0], self.stems[1], drums, bass], sinc);
    }

    fn set_levels(&mut self, levels: [f32; 4], sinc: &Sinc) {
        if levels.iter().any(|v| !v.is_finite()) {
            return;
        }
        let next = levels.map(|v| v.clamp(0.0, 1.0));
        // The stretcher has already read ahead with the old levels, so it starts over here.
        if self.stretching && next != self.stems {
            self.jump(self.pos, sinc);
        }
        if next != self.stems {
            self.warming = None;
        }
        self.stems = next;
        for (s, v) in self.stems_now.iter_mut().zip(next) {
            s.set(v);
        }
    }

    /// Replaces the grid and returns the old one, to be freed elsewhere.
    pub fn set_grid(
        &mut self,
        id: i64,
        grid: Option<Box<Beatgrid>>,
        gain_db: f32,
        sinc: &Sinc,
    ) -> Option<Box<Beatgrid>> {
        let Some(t) = self.track.as_mut().filter(|t| t.id == id) else {
            return grid;
        };
        self.auto_gain.set(db_to_gain(gain_db.clamp(-24.0, 12.0)));
        let old = std::mem::replace(&mut t.grid, grid);
        self.fit_loop(old.as_deref(), sinc);
        old
    }

    /// A loop that plays while the grid under it arrives or changes (analysis finishing after the
    /// DJ looped, or a tempo set by hand) keeps its number of beats, rounded to a size the loop
    /// buttons make, and moves onto the nearest beat of the new grid. Otherwise its beat would
    /// jump on every repeat, and decks synced to it with it.
    fn fit_loop(&mut self, old: Option<&Beatgrid>, sinc: &Sinc) {
        let (Some((a, b)), Some(track)) = (self.looped, self.track.as_ref()) else {
            return;
        };
        let Some(g) = track.grid.as_deref() else {
            return;
        };
        // Without a grid, loops are counted at `BPM_WITHOUT_GRID`.
        let before = old.map_or((b - a) / samples_per_beat_without_grid(track), |o| o.beat_at(b) - o.beat_at(a));
        if !before.is_finite() || before <= 0.0 {
            return;
        }
        let beats = before.log2().round().exp2().clamp(1.0 / 32.0, 512.0);
        let snap = beats.min(1.0);
        let start = (g.beat_at(a) / snap).round() * snap;
        let next = self.place_loop(g, start, beats, snap).filter(|next| *next != (a, b));
        if next.is_some() {
            self.change_loop(next, sinc);
        }
    }

    // ---- transport -----------------------------------------------------------------------

    /// Play or pause. Playing at the end of the track starts from the cue point; with beat sync
    /// on, the deck jumps into line with `leader` at once. Play during a brake or spin-back drops
    /// straight back in. Pausing fades the sound out.
    pub fn play(&mut self, on: bool, leader: Option<Leader>, sinc: &Sinc) {
        if self.track.is_none() {
            return;
        }
        if self.previewing && on {
            // Play while holding cue: keep going after the button is released.
            self.previewing = false;
            self.snap_to(leader, sinc);
            return;
        }
        if on && self.playing && matches!(self.motion, Some(Motion::Brake | Motion::SpinBack)) {
            self.motion = None;
            self.jump(self.pos, sinc);
            self.snap_to(leader, sinc);
            return;
        }
        if on == self.playing {
            return;
        }
        if on {
            if self.pos >= self.length() {
                self.pos = self.cue_point;
            }
            // Before it starts: nothing was heard yet that would have to fade out.
            self.snap_to(leader, sinc);
            self.start();
        } else {
            self.fade_out(sinc);
            self.playing = false;
            self.motion = None;
            self.ghost = None;
        }
    }

    fn start(&mut self) {
        self.playing = true;
        self.stretching = false;
        self.warming = None;
        self.attack_at = 0;
        self.phase_offset = 0.0;
    }

    /// Cue button as on a club player: it sets the cue point, or plays from it while held.
    pub fn cue(&mut self, pressed: bool, quantize: bool, sinc: &Sinc) {
        if self.track.is_none() {
            return;
        }
        match (pressed, self.playing) {
            (true, true) => {
                self.play(false, None, sinc);
                self.pos = self.cue_point;
            }
            (true, false) if (self.pos - self.cue_point).abs() < 2.0 => {
                self.start();
                self.previewing = true;
            }
            (true, false) => {
                if quantize && let Some(g) = self.grid() {
                    self.pos = g.nearest_beat(self.pos).clamp(0.0, self.length());
                }
                self.cue_point = self.pos;
            }
            (false, _) if self.previewing => {
                self.fade_out(sinc);
                self.playing = false;
                self.previewing = false;
                self.pos = self.cue_point;
            }
            (false, _) => {}
        }
    }

    /// Jumps to `target`. With `in_time`, a playing deck lands on the same place within the
    /// beat as it was, so the rhythm does not break.
    pub fn seek(&mut self, target: f64, in_time: bool, sinc: &Sinc) {
        if !target.is_finite() {
            return;
        }
        self.ghost = None;
        let mut to = target;
        if in_time
            && self.playing
            && let Some(g) = self.grid()
        {
            let beat = g.beat_at(target);
            to = g.sample_at(beat + wrap_half(g.beat_at(self.pos) - beat));
        }
        if let Some((a, b)) = self.looped
            && !(a..b).contains(&to)
        {
            self.fade_out(sinc);
            self.looped = None;
        }
        self.jump(to, sinc);
    }

    /// Jumps forwards (positive) or backwards by `beats` beats, taking the loop along. Near the
    /// start or end it jumps as many whole beats as fit. Needs a grid.
    pub fn beat_jump(&mut self, beats: f64, sinc: &Sinc) {
        let Some(g) = self.grid() else { return };
        let length = self.length();
        // Past the start or the end, as many whole beats as fit, so the beat stays in place. A loop
        // around the playhead has to fit as well.
        if beats.is_nan() {
            return;
        }
        let now = g.beat_at(self.pos);
        let around = self.looped.filter(|(a, b)| (*a..*b).contains(&self.pos));
        let first = Self::first_beat(g);
        let back = around.map_or(now, |(a, _)| g.beat_at(a)) - first + 1e-9;
        let mut room = g.beat_at(length) - now - 1e-9;
        if let Some((_, b)) = around {
            room = room.min(g.beat_at(length) - g.beat_at(b) + 1e-9);
        }
        let beats = if (-back..=room).contains(&beats) {
            beats
        } else if beats < 0.0 {
            -back.floor().max(0.0)
        } else {
            room.floor().max(0.0)
        };
        if beats == 0.0 || !beats.is_finite() {
            return;
        }
        let moved = |s: f64| g.sample_at(g.beat_at(s) + beats);
        let to = moved(self.pos).max(0.0);
        if to >= length {
            return;
        }
        // A loop elsewhere comes along if there is room for it.
        let looped = self
            .looped
            .map(|(a, b)| Self::within_track(g, moved(a), moved(b)))
            .filter(|(a, b)| *a >= 0.0 && *b <= length + 1e-3);
        let ghost = self.ghost.map(moved);
        self.fade_out(sinc);
        self.looped = looped;
        self.ghost = ghost;
        self.jump(to, sinc);
    }

    /// The first beat number in the track, with a little room before its start.
    fn first_beat(g: &Beatgrid) -> f64 {
        g.beat_at(0.0) - BEFORE_START * g.bpm_at(0.0) / 60.0
    }

    /// A loop (source samples) that begins just before the track moves to its start, as long as it was.
    fn within_track(g: &Beatgrid, a: f64, b: f64) -> (f64, f64) {
        let early = -a;
        if early > 0.0 && early <= BEFORE_START * g.sample_rate() { (0.0, b + early) } else { (a, b) }
    }

    /// A loop of `beats` beats from beat `start`, in source samples. Where it would reach past the
    /// start or the end of the track, it moves by whole steps of `snap` beats until it fits.
    /// `None` if it is longer than the track.
    fn place_loop(&self, g: &Beatgrid, start: f64, beats: f64, snap: f64) -> Option<(f64, f64)> {
        let length = self.length();
        let late = start + beats - g.beat_at(length) - 1e-6;
        let start = if late > 0.0 { start - (late / snap).ceil() * snap } else { start };
        let early = Self::first_beat(g) - 1e-6 - start;
        let start = if early > 0.0 { start + (early / snap).ceil() * snap } else { start };
        let (a, b) = Self::within_track(g, g.sample_at(start), g.sample_at(start + beats));
        (a >= 0.0 && b > a && b <= length + 0.5).then_some((a, b.min(length)))
    }

    /// Jumps to hot cue `index` and plays from there. With `quantize`, a playing deck lands on the
    /// same place within the beat as it was. A stopped deck with beat sync on starts in line with
    /// `leader`, as with Play. A hot cue with a loop starts that loop from the cue, a whole number
    /// of beats long. An empty hot cue does nothing.
    pub fn hot_cue(&mut self, index: u8, quantize: bool, leader: Option<Leader>, sinc: &Sinc) {
        let cue = self.track.as_ref().and_then(|t| *t.hot_cues.get(index as usize)?).filter(|c| c.is_finite());
        let beats = self.track.as_ref().and_then(|t| *t.hot_loops.get(index as usize)?);
        if let Some(cue) = cue {
            self.seek(cue, quantize, sinc);
            // In time, the jump may land up to half a beat before the cue: it plays into the loop.
            let looped = beats
                .filter(|b| (0.01..=512.0).contains(b))
                .and_then(|b| self.grid().and_then(|g| self.place_loop(g, g.beat_at(cue), b, b.min(1.0))));
            if looped.is_some() {
                self.change_loop(looped, sinc);
                self.leave_ghost(self.slip);
            }
            if !self.playing {
                self.snap_to(leader, sinc);
                self.start();
            }
        }
    }

    /// Stores hot cue `index` at `sample` (source samples), or clears it with `None`. With
    /// `loop_beats` it starts a loop of that many beats.
    pub fn set_hot_cue(&mut self, index: u8, sample: Option<f64>, loop_beats: Option<f64>) {
        if let Some(t) = self.track.as_mut()
            && let (Some(slot), Some(beats)) = (t.hot_cues.get_mut(index as usize), t.hot_loops.get_mut(index as usize))
        {
            (*slot, *beats) = (sample, loop_beats.filter(|_| sample.is_some()));
        }
    }

    /// Loops `beats` beats (0.01 to 512) from the playhead, or ends the loop with `None`. With
    /// `quantize`, the loop starts on the beat, or on the fraction of a beat for loops shorter than
    /// one. Near the end of the track it starts as many beats earlier as it needs to fit. Without a
    /// grid, beats are counted at `BPM_WITHOUT_GRID`. Ending the loop goes back to
    /// where the song would have been, if it ran on underneath.
    pub fn set_loop(&mut self, beats: Option<f64>, quantize: bool, sinc: &Sinc) {
        let next = beats.filter(|b| (0.01..=512.0).contains(b)).and_then(|beats| {
            let track = self.track.as_ref()?;
            let at = |beats: f64| {
                let Some(g) = track.grid.as_deref() else {
                    let len = beats * samples_per_beat_without_grid(track);
                    let a = self.pos.min(self.length() - len);
                    return (a >= 0.0).then_some((a, a + len));
                };
                let now = g.beat_at(self.pos);
                let snap = beats.min(1.0);
                let start = if quantize { ((now + 1e-6) / snap).floor() * snap } else { now };
                self.place_loop(g, start, beats, snap)
            };
            // In a track too short for it, the longest loop that fits.
            std::iter::successors(Some(beats), |b| Some(b / 2.0).filter(|b| *b >= 1.0 / 32.0)).find_map(at)
        });
        self.change_loop(next, sinc);
        if next.is_some() {
            self.leave_ghost(self.slip);
        } else if self.scratch.is_none() && self.motion.is_none() {
            self.catch_up(sinc);
        }
    }

    /// A loop that only borrows the time.
    /// The DJ's own loop comes back afterwards, with the song where it would have been in it.
    pub fn roll(&mut self, beats: Option<f64>, quantize: bool, sinc: &Sinc) {
        if beats.is_some() {
            if !self.rolling {
                self.rolling = true;
                self.loop_before_roll = self.looped;
            }
            self.leave_ghost(true);
            self.set_loop(beats, quantize, sinc);
            return;
        }
        // Letting go of a roll that is not running leaves the DJ's own loop alone.
        if !self.rolling {
            return;
        }
        self.set_loop(None, quantize, sinc);
        if std::mem::take(&mut self.rolling)
            && let Some((a, b)) = self.loop_before_roll.take()
            && b > a
        {
            let to = if self.pos >= b { a + (self.pos - a) % (b - a) } else { self.pos };
            self.looped = Some((a, b));
            if to != self.pos {
                self.jump(to, sinc);
            }
        }
    }

    /// The slicer: plays beat `slice` (0 to 7) of the two bars the song is in, over and over,
    /// while it is held; `None` goes back to where the song would have been. Needs a grid.
    pub fn slice(&mut self, slice: Option<u8>, sinc: &Sinc) {
        let Some(i) = slice else {
            if std::mem::take(&mut self.slicing) {
                // The DJ's own loop comes back, with the song where it would have been in it.
                let before = self.loop_before_slice.take();
                self.fade_out(sinc);
                self.looped = before;
                let start = self.slice_start.take();
                if let (Some(ghost), Some((pos, ghost_then, made)), true) = (self.ghost, start, self.playing) {
                    // As far on as the song went meanwhile, inside the DJ's loop if there is one.
                    let to = pos + (ghost - ghost_then);
                    let to = match before {
                        Some((a, b)) if to >= b => a + (to - a) % (b - a),
                        _ => to,
                    };
                    if made {
                        self.ghost = None;
                    }
                    self.jump(to, sinc);
                } else if start.is_some_and(|s| s.2) {
                    self.ghost = None;
                }
            }
            return;
        };
        // Where the slice is comes first: without a grid, or outside the song, nothing changes at all.
        let at = self.ghost.unwrap_or(self.pos);
        let Some((start, end)) = self.grid().map(|g| {
            let beat = (g.beat_at(at) / 8.0).floor() * 8.0 + f64::from(i.min(7));
            Self::within_track(g, g.sample_at(beat), g.sample_at(beat + 1.0))
        }) else {
            return;
        };
        if end <= start || start < 0.0 || end > self.length() {
            return;
        }
        if !self.slicing {
            self.loop_before_slice = self.looped;
            let made = self.ghost.is_none();
            self.leave_ghost(true);
            self.slice_start = self.ghost.map(|g| (self.pos, g, made));
        }
        self.jump(start, sinc);
        self.looped = Some((start, end));
        self.slicing = true;
    }

    /// With slip off, an action that is going on still ends where the song would have been.
    pub fn set_slip(&mut self, on: bool) {
        self.slip = on;
    }

    /// Remembers where the song goes on, if it is not remembered already.
    fn leave_ghost(&mut self, wanted: bool) {
        if wanted && self.playing && self.ghost.is_none() {
            self.ghost = Some(self.pos);
        }
    }

    /// Returns to where the song would have been.
    fn catch_up(&mut self, sinc: &Sinc) {
        if let Some(ghost) = self.ghost.take().filter(|_| self.playing) {
            self.fade_out(sinc);
            self.looped = None;
            self.jump(ghost, sinc);
        }
    }

    /// Starts a motion (reverse, censor, brake or spin-back) on a playing deck. `None` ends a
    /// reverse or censor; a brake or spin-back ends by itself.
    pub fn set_motion(&mut self, motion: Option<Motion>, sinc: &Sinc) {
        match motion {
            Some(m) if self.playing => {
                let made = self.ghost.is_none();
                let returns = m == Motion::Censor || (self.slip && m == Motion::Reverse);
                self.leave_ghost(returns);
                if self.motion.is_none() {
                    self.motion_start = None;
                }
                if returns && self.motion_start.is_none() {
                    self.motion_start = self.ghost.map(|g| (self.pos, g, made));
                }
                self.scratch_speed = if m == Motion::SpinBack { SPIN } else { self.rate };
                if self.motion.is_none() {
                    self.fade_out(sinc);
                    self.attack_at = 0;
                }
                self.motion = Some(m);
            }
            None if matches!(self.motion, Some(Motion::Reverse | Motion::Censor)) => {
                self.motion = None;
                let start = self.motion_start.take();
                if let (Some(ghost), Some((a, b)), Some((pos, ghost_then, made))) = (self.ghost, self.looped, start) {
                    // The loop goes on, with the song where it would have been in it.
                    let to = pos + (ghost - ghost_then);
                    if made {
                        self.ghost = None;
                    }
                    self.jump(if pos < b && to >= b { a + (to - a) % (b - a) } else { to }, sinc);
                } else if self.ghost.is_some() {
                    self.catch_up(sinc);
                } else {
                    self.jump(self.pos, sinc);
                }
            }
            _ => {}
        }
    }

    /// Halves (`factor` 0.5) or doubles (2.0) the active loop, keeping its start. Other factors, a
    /// loop shorter than 5 ms, or one past the end of the track change nothing.
    pub fn scale_loop(&mut self, factor: f64, sinc: &Sinc) {
        if let Some((a, b)) = self.looped
            && [0.5, 2.0].contains(&factor)
        {
            let len = (b - a) * factor;
            if len > self.out_rate * self.step * 0.005 && a + len <= self.length() {
                self.change_loop(Some((a, a + len)), sinc);
            }
        }
    }

    fn change_loop(&mut self, next: Option<(f64, f64)>, sinc: &Sinc) {
        let pos = match next {
            Some((a, b)) if self.pos >= b => a + (self.pos - a) % (b - a),
            _ => self.pos,
        };
        // The stretcher has read ahead under the old loop, so it has to start over; and the fade at
        // the end of a loop must not break off halfway.
        if pos != self.pos || self.stretching || self.in_seam(self.looped) || self.in_seam(next) {
            self.fade_out(sinc);
            self.looped = next;
            self.jump(pos, sinc);
        }
        self.looped = next;
        self.warming = None;
    }

    /// Puts the deck back where it was before an engine or device restart.
    pub fn restore(&mut self, position: f64, cue_point: f64, looped: Option<(f64, f64)>, playing: bool) {
        let length = self.length();
        if self.track.is_none() || !position.is_finite() || !cue_point.is_finite() {
            return;
        }
        self.cue_point = cue_point.clamp(0.0, length);
        self.looped = looped.filter(|(a, b)| *a >= 0.0 && b > a);
        self.pos = match self.looped {
            Some((a, b)) if position >= b => a + (position - a) % (b - a),
            _ => position.clamp(0.0, length),
        };
        self.stretching = false;
        self.warming = None;
        if playing {
            self.start();
        }
    }

    fn jump(&mut self, to: f64, sinc: &Sinc) {
        if !to.is_finite() {
            return;
        }
        self.fade_out(sinc);
        self.pos = to.clamp(0.0, self.length());
        self.stretching = false;
        self.warming = None;
        self.attack_at = 0;
    }

    // ---- tempo ---------------------------------------------------------------------------

    /// Speed from the tempo fader, as a ratio: 1.0 is the original tempo, clamped to 0.25 to 4.0.
    pub fn set_tempo(&mut self, ratio: f64) {
        if ratio.is_finite() {
            self.tempo = ratio.clamp(0.25, 4.0);
        }
    }

    /// Temporary nudge on top of the tempo, as a fraction of the speed: 0.02 is 2 % faster, 0.0
    /// when released. Clamped to -0.5 to 0.5.
    pub fn set_bend(&mut self, amount: f64) {
        if amount.is_finite() {
            self.bend = amount.clamp(-0.5, 0.5);
        }
    }

    /// With keylock on, a tempo change keeps the pitch of the music.
    pub fn set_keylock(&mut self, on: bool) {
        self.keylock = on;
    }

    /// Shifts the key by `semitones`, -12 to 12; 0 keeps it. Works with keylock on or off.
    pub fn set_semitones(&mut self, semitones: f32) {
        if semitones.is_finite() {
            self.semitones = semitones.clamp(-12.0, 12.0);
            self.stretch.set_semitones(self.semitones);
        }
    }

    /// Takes hold of the record, moves it, or lets go. `moved` is in source samples since the
    /// hand took hold.
    pub fn set_scratch(&mut self, moved: Option<f64>, sinc: &Sinc) {
        let Some(moved) = moved else {
            if self.scratch.take().is_some() {
                match self.looped {
                    None => self.catch_up(sinc),
                    // The record left the loop through its end: back to the same place in it.
                    Some((a, b)) if self.playing && (a..b).contains(&self.scratch_from) && self.pos >= b => {
                        self.jump(a + (self.pos - a) % (b - a), sinc);
                    }
                    Some(_) => {}
                }
            }
            self.phase_offset = 0.0;
            return;
        };
        if self.track.is_none() || !moved.is_finite() {
            return;
        }
        if self.scratch.is_none() {
            self.scratch_speed = if self.playing { self.rate } else { 0.0 };
            self.scratch_from = self.pos;
            self.motion = None;
            self.leave_ghost(self.slip);
        }
        self.scratch = Some((self.scratch_from + moved).clamp(0.0, self.length()));
    }

    /// Follows `leader` in tempo, or in tempo and beat. Turning sync off keeps the speed the deck
    /// had. With beat sync, a playing deck jumps into line at once.
    pub fn set_sync(&mut self, mode: SyncMode, leader: Option<Leader>, sinc: &Sinc) {
        if mode == SyncMode::Off && self.sync != SyncMode::Off {
            // Keep the speed the deck had, instead of falling back to the old fader position.
            self.tempo = self.base_rate;
        }
        self.sync = mode;
        self.phase_offset = 0.0;
        if self.playing {
            self.snap_to(leader, sinc);
        }
    }

    /// What this deck offers as a reference, if it can lead.
    pub fn as_leader(&self) -> Option<Leader> {
        // Others keep following the song itself while it runs on underneath.
        let free = self.scratch.is_none() && self.motion.is_none();
        let at = self.ghost.unwrap_or(self.pos);
        let g = self.grid().filter(|_| self.playing && (free || self.ghost.is_some()))?;
        Some(Leader { bpm: g.bpm_at(at) * self.base_rate, beat: g.beat_at(at), period: self.loop_period(g) })
    }

    /// Whether a leading deck stays the leader: it plays and has a grid, even while a hand or a
    /// motion holds the record for a moment.
    pub fn keeps_lead(&self) -> bool {
        self.playing && self.grid().is_some()
    }

    /// Beats after which this deck's beat repeats: the length of a loop shorter than a beat that
    /// plays now (not one the song runs on under), otherwise 1.
    fn loop_period(&self, g: &Beatgrid) -> f64 {
        match (self.ghost, self.looped) {
            (None, Some((a, b))) => (g.beat_at(b) - g.beat_at(a)).clamp(1e-3, 1.0),
            _ => 1.0,
        }
    }

    /// Speed that matches the leader, and how many of our beats go into one of its beats.
    /// 87 BPM follows 174 at half time instead of doubling in speed.
    fn follow(&self, leader: Leader) -> Option<(f64, f64)> {
        let own = self.grid()?.bpm_at(self.pos);
        let ratio = leader.bpm / own;
        let per_beat =
            [0.5, 1.0, 2.0].into_iter().min_by(|a, b| (ratio * a).ln().abs().total_cmp(&(ratio * b).ln().abs()))?;
        Some((ratio * per_beat, per_beat))
    }

    /// Beats this deck is behind the leader, -0.5 to 0.5.
    /// Inside a loop shorter than a beat, on this deck or the leader, the beats repeat with the
    /// loop, so the deck lines up within the loop's length; chasing a whole beat would wobble its
    /// speed on every repeat.
    fn phase_to(&self, leader: Leader, per_beat: f64) -> f64 {
        let at = self.ghost.unwrap_or(self.pos);
        self.grid().map_or(0.0, |g| {
            let error = leader.beat * per_beat - g.beat_at(at);
            let period = self.loop_period(g).min(leader.period * per_beat).clamp(1e-3, 1.0);
            error - period * (error / period).round()
        })
    }

    /// Lines up with the leader at once, when sync or play is pressed.
    fn snap_to(&mut self, leader: Option<Leader>, sinc: &Sinc) {
        let Some(leader) = leader.filter(|_| self.sync == SyncMode::Beat) else {
            return;
        };
        let Some((_, per_beat)) = self.follow(leader) else {
            return;
        };
        let error = self.phase_to(leader, per_beat);
        if let Some(g) = self.grid()
            && error.abs() > 1e-4
        {
            // At the very start of a track there may be no room to move back.
            let moved = |at: f64| {
                let to = g.sample_at(g.beat_at(at) + error);
                if to < 0.0 { g.sample_at(g.beat_at(at) + error + 1.0) } else { to }
            };
            // A deck in a loop stays in it.
            let to = match (moved(self.pos), self.looped) {
                (to, Some((a, b))) if (a..b).contains(&self.pos) => a + (to - a).rem_euclid(b - a),
                (to, _) => to,
            };
            // The song running on underneath a slicer, roll or slip moves along, so the deck is
            // in time while it is held and after letting go.
            // (It may already be past the end, which letting go then reaches; it is not held back.)
            let ghost = self.ghost.map(moved);
            if ghost.is_some() {
                self.ghost = ghost;
            }
            self.jump(to, sinc);
        }
    }

    /// Sets the speed for the next quantum. `leader` is `None` for the leading deck itself.
    pub fn update_rate(&mut self, leader: Option<Leader>) {
        // A synced deck that was following and now leads keeps the speed it had, as it does
        // when sync goes off, instead of falling back to the old fader position.
        if self.following && self.sync != SyncMode::Off && leader.is_none() {
            self.tempo = self.base_rate;
        }
        self.following = false;
        self.base_rate = self.tempo;
        self.phase_error = 0.0;
        let mut correction = 0.0;
        if self.sync != SyncMode::Off
            && let Some(leader) = leader
            && let Some((rate, per)) = self.follow(leader)
        {
            if rate.is_finite() {
                self.base_rate = rate.clamp(0.25, 4.0);
                self.following = true;
            }
            let error = self.phase_to(leader, per);
            self.phase_error = error;
            if self.sync == SyncMode::Beat && self.playing {
                if self.bend != 0.0 {
                    self.bent = true;
                } else if std::mem::take(&mut self.bent) {
                    self.phase_offset = error;
                }
                if !self.bent && error.is_finite() {
                    correction = (wrap_half(error - self.phase_offset) * 0.5).clamp(-0.005, 0.005);
                }
            }
        } else {
            self.bent = false;
        }
        let rate = self.base_rate * (1.0 + correction) * (1.0 + self.bend);
        // A speed that is not a number would stop the deck for good.
        self.rate = if rate.is_finite() { rate.clamp(0.1, MAX_RATE) } else { 1.0 };
    }

    // ---- audio ---------------------------------------------------------------------------

    /// Captures what the deck would have played next, to fade out under whatever follows.
    fn fade_out(&mut self, sinc: &Sinc) {
        // With nothing played since the last one, what was heard is in it already.
        if (!self.playing && self.scratch.is_none()) || self.tail_at == 0 {
            return;
        }
        let mut tail = [[0.0; 2]; TAIL];
        // A jump during a fade keeps the rest of that fade.
        for (t, old) in tail.iter_mut().zip(&self.tail[self.tail_at.min(TAIL)..]) {
            *t = *old;
        }
        let mut chunk = [[0.0; 2]; QUANTUM];
        let mut pos = self.pos;
        for (block, out) in tail.chunks_mut(QUANTUM).enumerate() {
            if self.stretching {
                self.run_stretch(&mut chunk, self.rate, sinc);
            } else if let Some(track) = &self.track {
                let free = self.scratch.is_some() || self.motion.is_some();
                let speed = self.step * if free { self.scratch_speed } else { self.rate };
                let (looped, stems) = (self.looped.filter(|_| !free), self.stems_now.map(|s| s.value()));
                for c in &mut chunk {
                    *c = Self::read(track, sinc, looped, pos, speed, self.step, stems);
                    pos = Self::wrap(looped, pos, pos + speed);
                }
            }
            for (i, (o, c)) in out.iter_mut().zip(&chunk).enumerate() {
                let fade = 1.0 - (block * QUANTUM + i) as f32 / TAIL as f32;
                *o = [o[0] + c[0] * fade, o[1] + c[1] * fade];
            }
        }
        self.tail = tail;
        self.tail_at = 0;
    }

    /// Advances a read position by one step, going round the loop if there is one.
    #[inline]
    fn wrap(looped: Option<(f64, f64)>, from: f64, to: f64) -> f64 {
        match looped {
            Some((a, b)) if from < b && to >= b => a + (to - b) % (b - a),
            _ => to,
        }
    }

    /// How long the fade at the end of a loop is, in source samples.
    #[inline]
    fn seam((a, b): (f64, f64), step: f64) -> f64 {
        (SEAM * step).min((b - a) * 0.5)
    }

    /// Whether the deck plays the fade at the end of this loop.
    fn in_seam(&self, looped: Option<(f64, f64)>) -> bool {
        let seam = |l: (f64, f64)| (l.1 - Self::seam(l, self.step)..l.1).contains(&self.pos);
        self.playing && looped.is_some_and(seam)
    }

    /// One frame of the track at `pos` (source samples) at `speed` (source samples per output
    /// frame), fading at the end of the loop into what comes before its start.
    #[inline]
    fn read(
        track: &Track,
        sinc: &Sinc,
        looped: Option<(f64, f64)>,
        pos: f64,
        speed: f64,
        step: f64,
        stems: [f32; 4],
    ) -> Frame {
        let x = track.read(sinc, pos, speed, stems);
        let Some((a, b)) = looped else { return x };
        let seam = Self::seam((a, b), step);
        if pos >= b || pos < b - seam {
            return x;
        }
        let g = (1.0 - (b - pos) / seam) as f32;
        let y = track.read(sinc, pos - (b - a), speed, stems);
        [x[0] + (y[0] - x[0]) * g, x[1] + (y[1] - x[1]) * g]
    }

    /// Starts the stretcher up over the next quanta, so that once it is ready its output is
    /// exactly the audio where the deck is then. Doing it all at once would cost about a
    /// millisecond of the audio thread per deck.
    fn warm_up(&mut self) {
        let frames = self.history.len() / 2;
        let latency = self.stretch.output_latency();
        let quanta = frames.div_ceil(WARM_HISTORY) + latency.div_ceil(WARM_DISCARD);
        // Where the deck will be after those quanta, in source samples.
        let to = self.pos + (quanta * QUANTUM) as f64 * self.rate * self.step;
        let target = Self::wrap(self.looped, self.pos, to);
        let ahead = self.stretch.input_latency() as f64;
        let at = target - (frames as f64 - ahead) * self.step;
        self.warming = Some(Warmup { target, at, filled: 0, left: latency });
    }

    /// One quantum's worth of starting up the stretcher. Returns where the deck is, in source
    /// samples, when the stretcher is ready to take over in this quantum.
    fn warm(&mut self, sinc: &Sinc) -> Option<f64> {
        let mut w = self.warming?;
        let frames = self.history.len() / 2;
        if w.filled == frames && w.left == 0 {
            self.warming = None;
            return Some(w.target);
        }
        if w.filled < frames {
            let track = self.track.as_ref()?;
            let end = (w.filled + WARM_HISTORY).min(frames);
            for f in self.history[w.filled * 2..end * 2].as_chunks_mut::<2>().0 {
                f.copy_from_slice(&Self::read(track, sinc, self.looped, w.at, self.step, self.step, self.stems));
                w.at = Self::wrap(self.looped, w.at, w.at + self.step);
            }
            w.filled = end;
            if w.filled == frames {
                self.stretch.seek(&self.history, self.rate);
                self.feed = w.at;
                self.owed = 0.0;
                self.aligned = 0.0;
            }
        } else {
            // Throw away output that belongs to the time before `target`.
            let mut sink = [[0.0; 2]; QUANTUM];
            let mut todo = w.left.min(WARM_DISCARD);
            w.left -= todo;
            while todo > 0 {
                let n = todo.min(QUANTUM);
                self.run_stretch(&mut sink[..n], self.rate, sinc);
                self.aligned += self.rate * n as f64 / self.stretch.output_latency() as f64;
                todo -= n;
            }
        }
        self.warming = Some(w);
        None
    }

    /// Feeds the stretcher a little more or less of the track after a change of speed, until its
    /// output is the audio at the playhead again.
    fn realign(&mut self) {
        let latency = self.stretch.output_latency() as f64;
        let limit = 0.5 * self.rate * QUANTUM as f64;
        let part = QUANTUM as f64 / (REALIGN * self.out_rate);
        let extra = ((self.rate - self.aligned) * latency * part).clamp(-limit, limit);
        self.owed += extra;
        self.aligned += extra / latency.max(1.0);
    }

    fn run_stretch(&mut self, out: &mut [Frame], rate: f64, sinc: &Sinc) {
        let Some(track) = &self.track else { return };
        self.owed += out.len() as f64 * rate;
        let n = (self.owed as usize).min(self.input.len() / 2);
        self.owed -= n as f64;
        for f in self.input[..n * 2].as_chunks_mut::<2>().0 {
            f.copy_from_slice(&Self::read(track, sinc, self.looped, self.feed, self.step, self.step, self.stems));
            self.feed = Self::wrap(self.looped, self.feed, self.feed + self.step);
        }
        self.stretch.process(&self.input[..n * 2], out.as_flattened_mut());
    }

    /// Renders raw track audio into `out` (one quantum) and moves the playhead.
    fn render_track(&mut self, out: &mut [Frame; QUANTUM], sinc: &Sinc) {
        out.fill([0.0; 2]);
        let moving = self.playing || self.scratch.is_some();
        if let (true, Some(track)) = (moving, &self.track) {
            let ready = (track.audio.samples().len() / 2) as f64;
            let length = track.audio.frames() as f64;
            // Wait for the decoder instead of playing silence past it.
            let margin = self.step * self.rate * (QUANTUM + self.stretch.preroll()) as f64;
            let waiting = ready < length && self.pos + margin > ready;
            if !waiting {
                let runs = self.playing && self.ghost.is_some();
                self.advance(out, sinc);
                if let Some(g) = self.ghost.as_mut().filter(|_| runs) {
                    *g += QUANTUM as f64 * self.rate * self.step;
                }
            }
            if self.playing && self.scratch.is_none() && self.pos >= length {
                self.playing = false;
                self.previewing = false;
                self.pos = length;
                // A brake or other motion that ran into the end is over too.
                self.motion = None;
                self.ghost = None;
            }
        }
        for o in out.iter_mut() {
            if self.attack_at < ATTACK {
                let g = self.attack_at as f32 / ATTACK as f32;
                *o = [o[0] * g, o[1] * g];
                self.attack_at += 1;
            }
            if self.tail_at < TAIL {
                let t = self.tail[self.tail_at];
                *o = [o[0] + t[0], o[1] + t[1]];
                self.tail_at += 1;
            }
        }
    }

    fn advance(&mut self, out: &mut [Frame; QUANTUM], sinc: &Sinc) {
        let want_stretch = self.scratch.is_none()
            && self.motion.is_none()
            && (self.semitones != 0.0 || (self.keylock && (self.base_rate - 1.0).abs() > KEYLOCK_FROM));
        if !want_stretch {
            self.warming = None;
            if self.stretching {
                // Right after a jump the tail is already running and there is nothing to fade.
                if self.attack_at >= ATTACK {
                    self.fade_out(sinc);
                    self.attack_at = 0;
                }
                self.stretching = false;
            }
        } else if !self.stretching && self.warming.is_none() {
            self.warm_up();
        }
        if self.stretching {
            self.realign();
            self.run_stretch(out, self.rate, sinc);
            let to = self.pos + QUANTUM as f64 * self.rate * self.step;
            self.pos = Self::wrap(self.looped, self.pos, to);
            return;
        }
        let ready = self.warm(sinc);
        self.play_free(out, sinc);
        if let Some(target) = ready {
            // The stretcher takes over where the deck is, with a short cross-fade.
            let mut kept = [[0.0; 2]; QUANTUM];
            self.pos = target;
            self.stretching = true;
            self.run_stretch(&mut kept, self.rate, sinc);
            for (i, (o, k)) in out.iter_mut().zip(&kept).enumerate() {
                let g = (i + 1) as f32 / QUANTUM as f32;
                *o = [o[0] + (k[0] - o[0]) * g, o[1] + (k[1] - o[1]) * g];
            }
            let to = self.pos + QUANTUM as f64 * self.rate * self.step;
            self.pos = Self::wrap(self.looped, self.pos, to);
        }
    }

    /// Plays one quantum by reading the track at the speed of the deck, the hand or a motion.
    fn play_free(&mut self, out: &mut [Frame; QUANTUM], sinc: &Sinc) {
        for o in out.iter_mut() {
            let speed = if let Some(target) = self.scratch {
                // The record is pulled towards the hand and has a little weight. Together that
                // smooths the steps between pointer events without overshooting.
                let gap = (target - self.pos) / (self.step * self.out_rate);
                let pull = (gap / FOLLOW).clamp(-MAX_RATE, MAX_RATE);
                self.scratch_speed += (pull - self.scratch_speed) / (WEIGHT * self.out_rate);
                self.scratch_speed
            } else if let Some(m) = self.motion {
                self.glide(m)
            } else {
                self.rate
            } * self.step;
            let Some(track) = &self.track else { return };
            let stems = self.stems_now.each_mut().map(Smooth::tick);
            let held = self.scratch.is_some() || self.motion.is_some();
            let looped = self.looped.filter(|_| !held);
            *o = Self::read(track, sinc, looped, self.pos, speed, self.step, stems);
            self.pos = Self::wrap(looped, self.pos, self.pos + speed).max(0.0);
        }
    }

    /// Speed of the record one frame further into a motion.
    fn glide(&mut self, motion: Motion) -> f64 {
        match motion {
            Motion::Reverse | Motion::Censor => {
                self.scratch_speed += (-self.rate - self.scratch_speed) / (0.006 * self.out_rate);
            }
            Motion::Brake | Motion::SpinBack => {
                let (from, time) = if motion == Motion::Brake { (1.0, BRAKE) } else { (SPIN, SPIN_TIME) };
                let next = self.scratch_speed - from / (time * self.out_rate);
                // Crossing zero means the record stands still.
                if next * from <= 0.0 {
                    self.scratch_speed = 0.0;
                    self.motion = None;
                    self.ghost = None;
                    self.playing = false;
                } else {
                    self.scratch_speed = next;
                }
            }
        }
        self.scratch_speed
    }

    // ---- channel strip -------------------------------------------------------------------

    /// Gain before the EQ in dB; -60 and below is silence, at most +12.
    pub fn set_trim(&mut self, db: f32) {
        if db.is_nan() {
            return;
        }
        self.trim.set(if db <= -60.0 { 0.0 } else { db_to_gain(db.min(12.0)) });
    }

    /// Isolator band gains, linear: 0.0 is a full kill, 1.0 is neutral, at most 4.0.
    pub fn set_eq(&mut self, low: f32, mid: f32, high: f32) {
        self.eq.set(low, mid, high);
    }

    /// The filter knob, -1.0 to 1.0, 0.0 in the middle. As a filter, -1.0 is full low-pass and 1.0
    /// full high-pass.
    pub fn set_filter(&mut self, amount: f32) {
        self.filter.set(amount);
    }

    /// What the filter knob does, by its number in `ColorKind::ALL`.
    pub fn set_color(&mut self, kind: u8) {
        if let Some(k) = ColorKind::ALL.get(kind as usize) {
            self.filter.set_kind(*k);
        }
    }

    /// Channel fader position, 0.0 to 1.0. The gain is its square, so 0.5 is a linear gain of 0.25.
    pub fn set_fader(&mut self, level: f32) {
        // A square law feels even under the finger and is exact at both ends.
        self.fader.set(level.clamp(0.0, 1.0).powi(2));
    }

    /// The last quantum before the trim, EQ, filter and fader, with the automatic gain: what a
    /// mixer outside the app gets.
    pub fn dry(&self) -> &[Frame; QUANTUM] {
        &self.dry
    }

    /// Renders one quantum. Returns the signal before and after the fader. `beat` is the
    /// musical time at its first frame, for the echoes of the filter knob.
    pub fn render(&mut self, pre: &mut [Frame; QUANTUM], post: &mut [Frame; QUANTUM], sinc: &Sinc, beat: Beat) {
        self.render_track(pre, sinc);
        let (mut pre_peak, mut peak) = (0.0f32, 0.0f32);
        for (i, (a, b)) in pre.iter_mut().zip(post.iter_mut()).enumerate() {
            let auto = self.auto_gain.tick();
            let gain = auto * self.trim.tick();
            let at = Beat { position: beat.position + i as f64 / beat.frames, frames: beat.frames };
            self.dry[i] = finite([a[0] * auto, a[1] * auto]);
            *a = finite(self.filter.tick(self.eq.tick([a[0] * gain, a[1] * gain]), at));
            let fader = self.fader.tick();
            *b = [a[0] * fader, a[1] * fader];
            pre_peak = pre_peak.max(a[0].abs()).max(a[1].abs());
            peak = peak.max(b[0].abs()).max(b[1].abs());
        }
        // Meters fall 20 dB in about 0.4 s.
        let fall = (-(QUANTUM as f64) / (0.17 * self.out_rate)).exp() as f32;
        self.pre_peak = pre_peak.max(self.pre_peak * fall);
        self.peak = peak.max(self.peak * fall);
        self.bass = self.eq.take_bass().max(self.bass * fall);
    }

    /// The deck's state for the interface; positions are in source samples. `is_leader` says whether
    /// this deck is the sync leader. An empty deck gives the default snapshot.
    pub fn snapshot(&self, is_leader: bool) -> DeckSnapshot {
        let Some(track) = &self.track else {
            return DeckSnapshot::default();
        };
        let sample_rate = track.audio.sample_rate();
        let ready = track.audio.samples().len() / 2;
        let speed = match self.scratch {
            Some(_) => self.scratch_speed,
            None if self.motion.is_some() => self.scratch_speed,
            None if self.playing => self.rate,
            None => 0.0,
        };
        let flag = |on: bool, bit: u64| if on { bit } else { 0 };
        let (loop_start, loop_end) = self.looped.unwrap_or_default();
        DeckSnapshot {
            track_id: track.id,
            position: self.pos,
            length: track.audio.frames() as f64,
            sample_rate,
            velocity: speed * sample_rate,
            rate: self.base_rate,
            bpm: track.grid.as_ref().map_or(0.0, |g| g.bpm_at(self.pos) * self.base_rate),
            cue_point: self.cue_point,
            loop_start,
            loop_end,
            peak: f64::from(self.peak),
            pre_peak: f64::from(self.pre_peak),
            bass: f64::from(self.bass),
            phase_error: self.phase_error,
            flags: flag(self.playing, flags::PLAYING)
                | flag(self.sync != SyncMode::Off, flags::SYNCED)
                | flag(is_leader, flags::LEADER)
                | flag(self.looped.is_some(), flags::LOOPING)
                | flag(self.keylock, flags::KEYLOCK)
                | flag(self.slip, flags::SLIP)
                | flag(self.ghost.is_some(), flags::GHOST)
                | flag(track.has_vocals(self.pos), flags::VOCALS)
                | flag(track.has_drums_bass(self.pos), flags::DRUMS_BASS)
                | flag(
                    self.playing && (self.previewing || matches!(self.motion, Some(Motion::Brake | Motion::SpinBack))),
                    flags::STOPS_SOON,
                )
                | flag(ready < track.audio.frames(), flags::LOADING),
        }
    }
}
