//! What happened in a set, in DJ language: which tracks played when, every action in plain
//! words, the transitions, and moments that probably went wrong, with a fix where there is one.
use crate::{Edit, Entry, Id, Trace, Version, edit::snap, render::Point};
use std::collections::HashMap;
use tsjoen_core::{Beatgrid, Command, DECKS, Mark, MixerState, Motion, SyncMode};

/// What the story needs to know from the library.
#[derive(Debug, Clone, Default)]
pub struct Names {
    pub tracks: HashMap<i64, TrackInfo>,
    /// The app's names of its transitions, by `Mark::MixStarted::recipe`.
    pub recipes: Vec<String>,
    /// Names of sampler sounds, by the path of their working file.
    pub samples: HashMap<String, String>,
}

#[derive(Debug, Clone, Default)]
pub struct TrackInfo {
    pub title: String,
    pub artist: String,
    /// Of the audio file, to turn positions into times.
    pub sample_rate: f64,
    /// Where someone sings, in seconds of the track.
    pub vocals: Vec<(f64, f64)>,
}

/// A track that the audience heard.
#[derive(Debug, Clone, PartialEq)]
pub struct Play {
    pub deck: u8,
    pub track_id: i64,
    /// Output frames: when it was loaded, first heard and last heard.
    pub loaded: u64,
    pub start: u64,
    pub end: u64,
    /// 1 for the first track of the set.
    pub number: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Kind {
    /// Loading and ejecting.
    Track,
    /// Play, cue, jumps, loops, scratching.
    Transport,
    /// Faders, crossfader, EQ, filter, gain.
    Mixer,
    /// Effects and the sampler.
    Effects,
    /// Tempo, sync, keylock and key.
    Tempo,
    /// Voice and music apart.
    Voice,
    /// What the Mix button and Automix did.
    MixButton,
    /// Things the audience does not hear: headphones, settings, grids.
    Setup,
}

/// One thing the DJ did, possibly a whole gesture such as a fader pulled down over 8 bars.
#[derive(Debug, Clone, PartialEq)]
pub struct Action {
    /// The commands it is made of.
    pub ids: Vec<Id>,
    /// Output frames.
    pub start: u64,
    pub end: u64,
    pub deck: Option<u8>,
    pub kind: Kind,
    pub text: String,
    /// Index into `Story::plays` of the track whose part of the set this falls in.
    pub chapter: Option<usize>,
    /// Small adjustments and setup, hidden unless asked for.
    pub minor: bool,
    /// A move with a name, such as "bass swap".
    pub note: Option<String>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Transition {
    /// Indexes into `Story::plays`.
    pub from: usize,
    pub to: usize,
    /// Output frames in which both were heard; equal for a cut.
    pub start: u64,
    pub end: u64,
    pub name: String,
    /// Length in bars, 0 when unknown.
    pub bars: f64,
    /// Tempo heard when it began, 0 when unknown.
    pub bpm: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum IssueKind {
    BassClash,
    OutOfStep,
    TooLoud,
    Silence,
    TwoSingers,
    Jump,
}

/// A moment that probably went wrong.
#[derive(Debug, Clone, PartialEq)]
pub struct Issue {
    pub kind: IssueKind,
    /// A question rather than a likely mistake: jumps are often meant.
    pub question: bool,
    pub start: u64,
    pub end: u64,
    pub deck: Option<u8>,
    pub text: String,
    pub fix: Option<Fix>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Fix {
    /// What the button says, such as "Kill the bass of A".
    pub label: String,
    pub edit: Edit,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct Story {
    pub sample_rate: u32,
    /// Output frames from the start of the log to the end of the music.
    pub frames: u64,
    pub plays: Vec<Play>,
    pub actions: Vec<Action>,
    pub transitions: Vec<Transition>,
    pub issues: Vec<Issue>,
    /// Loudness of the master per trace point, RMS, linear.
    pub level: Vec<f32>,
    /// Output frames between `level` values.
    pub step: u64,
}

/// Levels below this are not heard: -30 dB.
const HEARD: f32 = 0.032;
/// Loud enough to matter in a clash: -20 dB.
const PRESENT: f32 = 0.1;

pub fn deck_name(deck: u8) -> char {
    char::from(b'A' + deck.min(25))
}

/// What one trace point adds up to.
struct Moment {
    frame: u64,
    /// Level of each deck as the audience hears it, crossfader included.
    heard: [f32; DECKS],
    /// Beat and tempo of each deck, if it has a grid.
    beat: [Option<(f64, f64)>; DECKS],
    low: [f32; DECKS],
    trim: [f32; DECKS],
    voice: [bool; DECKS],
    seconds: [f64; DECKS],
    point: Point,
}

impl Story {
    pub fn build(version: &Version, trace: &Trace, names: &Names) -> Self {
        let rate = version.sample_rate;
        let moments = moments(version, trace, names);
        let plays = plays(&moments, version, rate);
        let bpm = |frame: u64| tempo_at(&moments, trace.step, frame);
        let actions = actions(version, &plays, names, &bpm);
        let transitions = transitions(&plays, version, &moments, names, &bpm);
        let issues = issues(&moments, &plays, &actions, version, names, rate);
        let end = plays.iter().map(|p| p.end).max().unwrap_or(0).max(version.entries.last().map_or(0, |e| e.1.frame));
        Self {
            sample_rate: rate,
            frames: end,
            plays,
            actions,
            transitions,
            issues,
            level: trace.points.iter().map(|p| p.rms).collect(),
            step: trace.step,
        }
    }
}

fn moments(version: &Version, trace: &Trace, names: &Names) -> Vec<Moment> {
    let mut state = MixerState::default();
    let mut next = version.entries.iter().peekable();
    let mut out = Vec::with_capacity(trace.points.len());
    for p in &trace.points {
        // The snapshot at a point is taken before the commands of that frame.
        while let Some((_, e)) = next.next_if(|(_, e)| e.frame < p.frame) {
            state.apply(&e.command);
        }
        let x = state.crossfader.clamp(0.0, 1.0);
        let side = [(2.0 * (1.0 - x)).min(1.0), (2.0 * x).min(1.0)];
        let mut m = Moment {
            frame: p.frame,
            heard: [0.0; DECKS],
            beat: [None; DECKS],
            low: [1.0; DECKS],
            trim: [0.0; DECKS],
            voice: [true; DECKS],
            seconds: [0.0; DECKS],
            point: *p,
        };
        for (d, dp) in p.decks.iter().enumerate() {
            let s = &state.decks[d];
            let loaded = s.track.as_ref().filter(|t| t.track_id == dp.track_id && dp.track_id != 0);
            if dp.playing() {
                m.heard[d] = dp.peak * side[d % 2];
            }
            m.low[d] = s.eq[0];
            m.trim[d] = s.trim_db;
            m.voice[d] = s.stems[1] > 0.5;
            let grid: Option<&Beatgrid> = loaded.and_then(|t| t.grid.as_ref());
            m.beat[d] = grid.map(|g| (g.beat_at(dp.position), g.bpm_at(dp.position) * f64::from(dp.rate)));
            let sr = names.tracks.get(&dp.track_id).map_or(0.0, |t| t.sample_rate);
            let sr = if sr > 0.0 { sr } else { grid.map_or(44_100.0, Beatgrid::sample_rate) };
            m.seconds[d] = dp.position / sr;
        }
        out.push(m);
    }
    out
}

/// Tempo the audience hears at a frame: that of the loudest deck with a grid.
fn tempo_at(moments: &[Moment], step: u64, frame: u64) -> Option<f64> {
    let i = (frame / step.max(1)) as usize;
    let m = moments.get(i.min(moments.len().saturating_sub(1)))?;
    (0..DECKS)
        .filter(|d| m.heard[*d] > HEARD)
        .max_by(|a, b| m.heard[*a].total_cmp(&m.heard[*b]))
        .and_then(|d| m.beat[d])
        .map(|b| b.1)
}

fn plays(moments: &[Moment], version: &Version, rate: u32) -> Vec<Play> {
    let shortest = u64::from(rate) * 10;
    // Loads per deck, to tell a track coming back from a new play of the same track.
    let loads: Vec<(u8, u64)> = version
        .entries
        .iter()
        .filter_map(|(_, e)| match e.command {
            Command::Load { deck, .. } | Command::Eject { deck } => Some((deck, e.frame)),
            _ => None,
        })
        .collect();
    let reloaded = |deck: u8, from: u64, to: u64| loads.iter().any(|(d, f)| *d == deck && *f > from && *f <= to);
    let mut out: Vec<Play> = vec![];
    let mut open: [Option<usize>; DECKS] = [None; DECKS];
    for m in moments {
        for (d, slot) in open.iter_mut().enumerate() {
            let id = m.point.decks[d].track_id;
            if m.heard[d] < HEARD || id == 0 {
                continue;
            }
            match slot.map(|i| &mut out[i]) {
                Some(p) if p.track_id == id && !reloaded(p.deck, p.end, m.frame) => p.end = m.frame,
                _ => {
                    out.push(Play { deck: d as u8, track_id: id, loaded: 0, start: m.frame, end: m.frame, number: 0 });
                    *slot = Some(out.len() - 1);
                }
            }
        }
    }
    out.retain(|p| p.end - p.start >= shortest);
    out.sort_by_key(|p| p.start);
    for (i, p) in out.iter_mut().enumerate() {
        p.number = i as u32 + 1;
        p.loaded = version
            .entries
            .iter()
            .rev()
            .find(|(_, e)| e.frame <= p.start && matches!(&e.command, Command::Load { deck, track } if *deck == p.deck && track.track_id == p.track_id))
            .map_or(p.start, |(_, e)| e.frame);
    }
    out
}

/// What a command changes, to merge a stream of them into one gesture.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum Target {
    Fader(u8),
    Eq(u8),
    Filter(u8),
    Trim(u8),
    Tempo(u8),
    Bend(u8),
    Scratch(u8),
    Seek(u8),
    KeyShift(u8),
    Crossfader,
    Master,
    FxKnobs(u8, u8),
    Setup(u8),
}

fn target(c: &Command) -> Option<Target> {
    use Command as C;
    Some(match *c {
        C::Fader { deck, .. } => Target::Fader(deck),
        C::Eq { deck, .. } => Target::Eq(deck),
        C::Filter { deck, .. } => Target::Filter(deck),
        C::Trim { deck, .. } => Target::Trim(deck),
        C::Tempo { deck, .. } => Target::Tempo(deck),
        C::Bend { deck, .. } => Target::Bend(deck),
        C::Scratch { deck, .. } => Target::Scratch(deck),
        C::Seek { deck, .. } => Target::Seek(deck),
        C::KeyShift { deck, .. } => Target::KeyShift(deck),
        C::Crossfader { .. } => Target::Crossfader,
        C::Master { .. } => Target::Master,
        C::CueMix { .. } => Target::Setup(0),
        C::HeadphoneLevel { .. } => Target::Setup(1),
        C::SamplerLevel { .. } => Target::Setup(2),
        _ => return None,
    })
}

/// A gesture or a press being put together.
struct Open {
    action: usize,
    last: u64,
    before: MixerState,
}

fn actions(version: &Version, plays: &[Play], names: &Names, bpm: &dyn Fn(u64) -> Option<f64>) -> Vec<Action> {
    let rate = f64::from(version.sample_rate);
    let window = (rate * 0.6) as u64;
    let first_load =
        version.entries.iter().find(|(_, e)| matches!(e.command, Command::Load { .. })).map(|(_, e)| e.frame);
    let mut by_load: Vec<(u64, usize)> = plays.iter().enumerate().map(|(i, p)| (p.loaded, i)).collect();
    by_load.sort_unstable();
    let chapter = |frame: u64| by_load.iter().rev().find(|(at, _)| *at <= frame).map(|(_, i)| *i);
    let mut state = MixerState::default();
    let mut out: Vec<Action> = vec![];
    let mut gestures: HashMap<Target, Open> = HashMap::new();
    // Presses waiting for their release: (deck or slot, what) to action index and start state.
    let mut held: HashMap<(u8, u8), usize> = HashMap::new();
    let ctx = Ctx { rate, names, bpm };
    for (id, e) in &version.entries {
        let before = state.clone();
        state.apply(&e.command);
        let setup = first_load.is_none_or(|f| e.frame < f);
        let new = |kind: Kind, deck: Option<u8>, text: String, minor: bool| Action {
            ids: vec![*id],
            start: e.frame,
            end: e.frame,
            deck,
            kind,
            text,
            chapter: chapter(e.frame),
            minor: minor || setup,
            note: None,
        };
        if let Some(t) = target(&e.command) {
            if let Some(g) = gestures.get_mut(&t).filter(|g| e.frame.saturating_sub(g.last) <= window) {
                g.last = e.frame;
                let a = &mut out[g.action];
                a.ids.push(*id);
                a.end = e.frame;
                a.text = ctx.gesture(t, &g.before, &state, a.start, a.end - a.start);
                if let (Target::Seek(_), Command::Seek { sample, .. }) = (t, &e.command) {
                    a.text = ctx.seek_text(&state, a.deck.unwrap_or(0), *sample, a.ids.len());
                }
                continue;
            }
            if before == state && !matches!(t, Target::Bend(_) | Target::Scratch(_) | Target::Seek(_)) {
                continue;
            }
            let (kind, deck, minor) = match t {
                Target::Fader(d) | Target::Eq(d) | Target::Filter(d) | Target::Trim(d) => (Kind::Mixer, Some(d), false),
                Target::Tempo(d) | Target::KeyShift(d) => (Kind::Tempo, Some(d), false),
                Target::Bend(d) | Target::Scratch(d) | Target::Seek(d) => (Kind::Transport, Some(d), false),
                Target::Crossfader | Target::Master => (Kind::Mixer, None, false),
                Target::FxKnobs(..) => (Kind::Effects, None, false),
                Target::Setup(_) => (Kind::Setup, None, true),
            };
            let mut first = new(kind, deck, ctx.gesture(t, &before, &state, e.frame, 0), minor);
            if let (Target::Seek(d), Command::Seek { sample, .. }) = (t, &e.command) {
                first.text = ctx.seek_text(&state, d, *sample, 1);
            }
            out.push(first);
            gestures.insert(t, Open { action: out.len() - 1, last: e.frame, before });
            continue;
        }
        // Releases finish the action of their press.
        if let Some((key, done)) = release(&e.command)
            && let Some(i) = held.remove(&key)
        {
            let a = &mut out[i];
            a.ids.push(*id);
            a.end = e.frame;
            let secs = (a.end - a.start) as f64 / rate;
            if secs >= 0.5 {
                a.text = format!("{a_text}, {done} {secs:.0} s", a_text = a.text);
            }
            continue;
        }
        let Some((kind, deck, text, minor)) = ctx.describe(&e.command, &before, &state) else { continue };
        let mut action = new(kind, deck, text, minor);
        if let Some(key) = press(&e.command) {
            held.insert(key, out.len());
        }
        if let Command::Fx { unit, slot, settings } = e.command
            && before.fx[unit as usize % 2][slot as usize % 3].on == settings.on
        {
            // Turning knobs of an effect is a gesture of its own.
            gestures.insert(Target::FxKnobs(unit, slot), Open { action: out.len(), last: e.frame, before });
            action.text = Ctx::fx_knobs(unit, slot, &state);
        }
        out.push(action);
    }
    out
}

/// Things that are pressed and later released.
fn press(c: &Command) -> Option<(u8, u8)> {
    use Command as C;
    match *c {
        C::Cue { deck, pressed: true } => Some((deck, 0)),
        C::LoopRoll { deck, beats: Some(_) } => Some((deck, 1)),
        C::Move { deck, motion: Some(Motion::Reverse | Motion::Censor) } => Some((deck, 2)),
        C::Sample { slot, pressed: true } => Some((slot, 3)),
        C::Slice { deck, slice: Some(_) } => Some((deck, 4)),
        _ => None,
    }
}

fn release(c: &Command) -> Option<((u8, u8), &'static str)> {
    use Command as C;
    match *c {
        C::Cue { deck, pressed: false } => Some(((deck, 0), "held")),
        C::LoopRoll { deck, beats: None } => Some(((deck, 1), "for")),
        C::Move { deck, motion: None } => Some(((deck, 2), "for")),
        C::Sample { slot, pressed: false } => Some(((slot, 3), "held")),
        C::Slice { deck, slice: None } => Some(((deck, 4), "for")),
        _ => None,
    }
}

struct Ctx<'a> {
    rate: f64,
    names: &'a Names,
    bpm: &'a dyn Fn(u64) -> Option<f64>,
}

const FX: [&str; 16] = [
    "Echo",
    "Ping-Pong",
    "Reverb",
    "Flanger",
    "Phaser",
    "Gate",
    "Crusher",
    "Roll",
    "Riser",
    "Wobble",
    "Tape Echo",
    "Spiral",
    "Vinyl",
    "Pump",
    "Pitch",
    "Compressor",
];

fn percent(x: f32) -> String {
    format!("{:.0} %", x * 100.0)
}

fn band(g: f32) -> String {
    if g <= 0.02 {
        "off".into()
    } else if (g - 1.0).abs() < 0.03 {
        "normal".into()
    } else {
        format!("{:+.0} dB", tsjoen_core::gain_to_db(g))
    }
}

fn beats_text(b: f64) -> String {
    match b {
        b if b >= 1.0 => format!("{} {}", b.round(), if (b.round() - 1.0).abs() < 1e-9 { "beat" } else { "beats" }),
        b if b > 0.0 => format!("1/{} beat", (1.0 / b).round()),
        _ => "0 beats".into(),
    }
}

fn clock(seconds: f64) -> String {
    let s = seconds.max(0.0).round() as u64;
    format!("{}:{:02}", s / 60, s % 60)
}

impl Ctx<'_> {
    /// "over 8 bars" or "over 3 s" for a gesture of `frames`, or nothing when it was quick.
    fn over(&self, frames: u64, at: u64) -> String {
        let secs = frames as f64 / self.rate;
        if secs < 1.0 {
            return String::new();
        }
        match (self.bpm)(at) {
            Some(bpm) if bpm > 0.0 => {
                let bars = secs * bpm / 60.0 / 4.0;
                if bars >= 0.75 {
                    let b = bars.round().max(1.0);
                    return format!(", over {b} {}", if b == 1.0 { "bar" } else { "bars" });
                }
                format!(", over {:.0} beats", (bars * 4.0).round().max(1.0))
            }
            _ => format!(", over {secs:.0} s"),
        }
    }

    fn gesture(&self, t: Target, before: &MixerState, now: &MixerState, at: u64, frames: u64) -> String {
        let over = self.over(frames, at);
        let deck = |d: u8| deck_name(d);
        let d = |d: u8| &now.decks[d as usize % DECKS];
        let b = |d: u8| &before.decks[d as usize % DECKS];
        match t {
            Target::Fader(n) => {
                let to = d(n).fader;
                let how = if to <= 0.01 {
                    "down".into()
                } else if to >= 0.99 {
                    "up".into()
                } else {
                    format!("to {}", percent(to))
                };
                format!("Fader {} {how}{over}", deck(n))
            }
            Target::Eq(n) => {
                let parts: Vec<String> = ["Low", "Mid", "High"]
                    .iter()
                    .enumerate()
                    .filter(|(i, _)| (d(n).eq[*i] - b(n).eq[*i]).abs() > 0.005)
                    .map(|(i, name)| match (band(b(n).eq[i]).as_str(), band(d(n).eq[i]).as_str()) {
                        ("off", "normal") => format!("{name} back"),
                        (_, to) => format!("{name} {to}"),
                    })
                    .collect();
                let what = if parts.is_empty() { "EQ".to_string() } else { parts.join(", ") };
                format!("{} {what}{over}", deck(n))
            }
            Target::Filter(n) => {
                let a = d(n).filter;
                let what = if a.abs() < 0.02 {
                    "off".to_string()
                } else if a < 0.0 {
                    format!("low-pass {}", percent(-a))
                } else {
                    format!("high-pass {}", percent(a))
                };
                format!("Filter {} {what}{over}", deck(n))
            }
            Target::Trim(n) => format!("Gain {} {:+.1} dB", deck(n), d(n).trim_db),
            Target::Tempo(n) => format!("Tempo {} {:+.1} %{over}", deck(n), (d(n).tempo - 1.0) * 100.0),
            Target::KeyShift(n) => match d(n).key_shift {
                k if k.abs() < 0.01 => format!("Key {} back to normal", deck(n)),
                k => format!("Key {} {k:+.0}", deck(n)),
            },
            Target::Bend(n) => format!("Nudge {}{over}", deck(n)),
            Target::Seek(n) => format!("Jump {}", deck(n)),
            Target::Scratch(n) => format!(
                "Scratch {}{}",
                deck(n),
                if frames as f64 > self.rate { format!(", {:.0} s", frames as f64 / self.rate) } else { String::new() }
            ),
            Target::Crossfader => {
                let x = now.crossfader;
                let where_ = if x <= 0.02 {
                    "to A".into()
                } else if x >= 0.98 {
                    "to B".into()
                } else if (x - 0.5).abs() < 0.02 {
                    "to the middle".into()
                } else if x > 0.5 {
                    format!("{} towards B", percent((x - 0.5) * 2.0))
                } else {
                    format!("{} towards A", percent((0.5 - x) * 2.0))
                };
                format!("Crossfader {where_}{over}")
            }
            Target::Master => format!("Master volume {}", percent(now.master)),
            Target::FxKnobs(u, s) => Self::fx_knobs(u, s, now),
            Target::Setup(0) => format!("Headphones: cue and mix {}", percent(now.cue_mix)),
            Target::Setup(1) => format!("Headphone volume {}", percent(now.headphones)),
            Target::Setup(_) => format!("Sampler volume {}", percent(now.sampler_level)),
        }
    }

    /// "Jump A to 1:23", or "Scrub A to 1:23" for many small jumps.
    fn seek_text(&self, now: &MixerState, d: u8, sample: f64, jumps: usize) -> String {
        let sr = now.decks[d as usize % DECKS].track.as_ref().and_then(|t| {
            self.names
                .tracks
                .get(&t.track_id)
                .map(|i| i.sample_rate)
                .filter(|r| *r > 0.0)
                .or(t.grid.as_ref().map(Beatgrid::sample_rate))
        });
        let to = sr.map_or(String::new(), |sr| format!(" to {}", clock(sample / sr)));
        format!("{} {}{to}", if jumps > 2 { "Scrub" } else { "Jump" }, deck_name(d))
    }

    fn fx_knobs(unit: u8, slot: u8, now: &MixerState) -> String {
        let s = now.fx[unit as usize % 2][slot as usize % 3];
        format!(
            "{}: mix {}, {} (Effects {})",
            FX.get(s.kind as usize).unwrap_or(&"Effect"),
            percent(s.amount),
            beats_text(f64::from(s.beats)),
            unit + 1
        )
    }

    /// One discrete command in words, or nothing when it changed nothing worth saying.
    fn describe(&self, c: &Command, before: &MixerState, now: &MixerState) -> Option<(Kind, Option<u8>, String, bool)> {
        use Command as C;
        let deck = |d: u8| deck_name(d);
        let track = |id: i64| {
            self.names.tracks.get(&id).map_or_else(
                || "a track".to_string(),
                |t| if t.title.is_empty() { "a track".into() } else { format!("“{}”", t.title) },
            )
        };
        Some(match c {
            C::Load { deck: d, track: t } => {
                (Kind::Track, Some(*d), format!("Load {} on {}", track(t.track_id), deck(*d)), false)
            }
            C::Eject { deck: d } => (Kind::Track, Some(*d), format!("Eject {}", deck(*d)), false),
            C::Play { deck: d, on } => {
                (Kind::Transport, Some(*d), format!("{} {}", if *on { "Play" } else { "Pause" }, deck(*d)), false)
            }
            C::Cue { deck: d, pressed: true } => (Kind::Transport, Some(*d), format!("Cue {}", deck(*d)), false),
            C::BeatJump { deck: d, beats } => (
                Kind::Transport,
                Some(*d),
                format!(
                    "Jump {} {} {}",
                    deck(*d),
                    beats_text(beats.abs()),
                    if *beats < 0.0 { "back" } else { "ahead" }
                ),
                false,
            ),
            C::HotCue { deck: d, index } => {
                (Kind::Transport, Some(*d), format!("Hot cue {} on {}", index + 1, deck(*d)), false)
            }
            C::SetHotCue { deck: d, index, sample, .. } => (
                Kind::Setup,
                Some(*d),
                format!("{} hot cue {} on {}", if sample.is_some() { "Set" } else { "Clear" }, index + 1, deck(*d)),
                true,
            ),
            C::Loop { deck: d, beats: Some(b) } => {
                (Kind::Transport, Some(*d), format!("Loop {}, {}", deck(*d), beats_text(*b)), false)
            }
            C::Loop { deck: d, beats: None } => (Kind::Transport, Some(*d), format!("Loop {} off", deck(*d)), false),
            C::LoopScale { deck: d, factor } => (
                Kind::Transport,
                Some(*d),
                format!("Loop {} {}", deck(*d), if *factor < 1.0 { "halved" } else { "doubled" }),
                false,
            ),
            C::Slice { deck: d, slice: Some(i) } => {
                (Kind::Transport, Some(*d), format!("Slice {} on {}", i + 1, deck(*d)), false)
            }
            C::LoopRoll { deck: d, beats: Some(b) } => {
                (Kind::Transport, Some(*d), format!("Loop roll {}, {}", deck(*d), beats_text(*b)), false)
            }
            C::Slip { deck: d, on } => (Kind::Transport, Some(*d), format!("Slip {} {}", deck(*d), on_off(*on)), true),
            C::Move { deck: d, motion: Some(m) } => {
                let what = match m {
                    Motion::Reverse => "Reverse",
                    Motion::Censor => "Censor",
                    Motion::Brake => "Brake",
                    Motion::SpinBack => "Spin back",
                };
                (Kind::Transport, Some(*d), format!("{what} {}", deck(*d)), false)
            }
            C::Keylock { deck: d, on } if before.decks[*d as usize % DECKS].keylock != *on => {
                (Kind::Tempo, Some(*d), format!("Keylock {} {}", deck(*d), on_off(*on)), true)
            }
            C::Sync { deck: d, mode } if before.decks[*d as usize % DECKS].sync != *mode => {
                (Kind::Tempo, Some(*d), format!("Sync {} {}", deck(*d), on_off(*mode != SyncMode::Off)), false)
            }
            C::Stems { deck: d, music, voice } => {
                let was = before.decks[*d as usize % DECKS].stems;
                let mut parts = vec![];
                if (was[1] > 0.5) != (*voice > 0.5) {
                    parts.push(format!("Voice {} {}", deck(*d), on_off(*voice > 0.5)));
                }
                if (was[0] > 0.5) != (*music > 0.5) {
                    parts.push(format!("Music {} {}", deck(*d), on_off(*music > 0.5)));
                }
                if parts.is_empty() {
                    return None;
                }
                (Kind::Voice, Some(*d), parts.join(", "), false)
            }
            C::DrumsBass { deck: d, drums, bass } => {
                let was = before.decks[*d as usize % DECKS].stems;
                let mut parts = vec![];
                if (was[2] > 0.5) != (*drums > 0.5) {
                    parts.push(format!("Drums {} {}", deck(*d), on_off(*drums > 0.5)));
                }
                if (was[3] > 0.5) != (*bass > 0.5) {
                    parts.push(format!("Bass {} {}", deck(*d), on_off(*bass > 0.5)));
                }
                if parts.is_empty() {
                    return None;
                }
                (Kind::Voice, Some(*d), parts.join(", "), false)
            }
            C::Pfl { deck: d, on } if before.decks[*d as usize % DECKS].pfl != *on => {
                (Kind::Setup, Some(*d), format!("Headphones: {} {}", deck(*d), on_off(*on)), true)
            }
            C::SplitCue { on } if before.split_cue != *on => {
                (Kind::Setup, None, format!("Split cue {}", on_off(*on)), true)
            }
            C::Quantize { on } if before.quantize != *on => {
                (Kind::Setup, None, format!("Quantize {}", on_off(*on)), true)
            }
            C::SetGrid { deck: d, .. } => (Kind::Setup, Some(*d), format!("Beatgrid of {} changed", deck(*d)), true),
            C::Restore { deck: d, .. } => {
                (Kind::Setup, Some(*d), format!("{} picked up after a restart", deck(*d)), true)
            }
            C::Fx { unit, slot, settings } => {
                let was = before.fx[*unit as usize % 2][*slot as usize % 3];
                let name = FX.get(settings.kind as usize).unwrap_or(&"Effect");
                if was.on != settings.on {
                    (Kind::Effects, None, format!("{name} {} (Effects {})", on_off(settings.on), unit + 1), false)
                } else if was.kind != settings.kind {
                    (Kind::Effects, None, format!("{name} chosen (Effects {})", unit + 1), true)
                } else if was == *settings {
                    return None;
                } else {
                    (Kind::Effects, None, String::new(), false)
                }
            }
            C::FxAssign { unit, decks } if before.fx_decks != now.fx_decks => {
                let on: Vec<String> =
                    (0..DECKS as u8).filter(|d| decks & (1 << d) != 0).map(|d| deck(d).to_string()).collect();
                let to = if on.is_empty() { "nothing".to_string() } else { on.join(" and ") };
                (Kind::Effects, None, format!("Effects {} on {to}", unit + 1), false)
            }
            C::Sample { slot, pressed: true } => {
                let name = now.samples[*slot as usize % now.samples.len()]
                    .as_ref()
                    .and_then(|s| self.names.samples.get(&s.pcm.to_string_lossy().into_owned()).cloned())
                    .unwrap_or_else(|| format!("pad {}", slot + 1));
                (Kind::Effects, None, format!("Sampler: {name}"), false)
            }
            C::StopSamples => (Kind::Effects, None, "Sampler stopped".into(), false),
            C::ColorFx { deck: d, kind } if before.decks[*d as usize % DECKS].color_fx != *kind => {
                let name = ["Filter", "Noise", "Crush", "Space", "Dub Echo"].get(*kind as usize).unwrap_or(&"Filter");
                (Kind::Effects, Some(*d), format!("Filter knob of {} is {name}", deck(*d)), false)
            }
            C::Mark { mark } => match mark {
                Mark::MixStarted { recipe, from, to } => {
                    let name = self.names.recipes.get(*recipe as usize).map_or("a transition", String::as_str);
                    (Kind::MixButton, None, format!("Mix button: {name} from {} to {}", deck(*from), deck(*to)), false)
                }
                Mark::MixStopped => (Kind::MixButton, None, "Mix stopped by hand".into(), false),
                Mark::MixEnded | Mark::Continues { .. } => return None,
                Mark::Automix { on } => (Kind::MixButton, None, format!("Automix {}", on_off(*on)), false),
                Mark::Replaying { on } => (
                    Kind::Setup,
                    None,
                    format!("Replay of an earlier set {}", if *on { "started" } else { "stopped" }),
                    true,
                ),
            },
            _ => return None,
        })
    }
}

fn on_off(on: bool) -> &'static str {
    if on { "on" } else { "off" }
}

fn transitions(
    plays: &[Play],
    version: &Version,
    moments: &[Moment],
    names: &Names,
    bpm: &dyn Fn(u64) -> Option<f64>,
) -> Vec<Transition> {
    let rate = f64::from(version.sample_rate);
    let mut out = vec![];
    for (i, a) in plays.iter().enumerate() {
        // The next track to start that outlasts this one.
        let Some((j, b)) = plays.iter().enumerate().skip(i + 1).find(|(_, b)| b.end > a.end && b.deck != a.deck) else {
            continue;
        };
        let (start, end) = if b.start <= a.end {
            // Until the old track is gone: two seconds without hearing it.
            let gone = moments
                .iter()
                .filter(|m| m.frame >= b.start && m.frame <= a.end)
                .collect::<Vec<_>>()
                .windows(20)
                .find(|w| w.iter().all(|m| m.heard[a.deck as usize] < HEARD))
                .map_or(a.end, |w| w[0].frame);
            (b.start, gone.max(b.start))
        } else {
            (a.end, a.end)
        };
        let secs = (end - start) as f64 / rate;
        let bars = bpm(start).map_or(0.0, |t| (secs * t / 240.0 * 4.0).round() / 4.0);
        let window = |e: &Entry| e.frame + (rate * 4.0) as u64 >= start && e.frame <= end + (rate * 2.0) as u64;
        let mark = version.entries.iter().map(|(_, e)| e).filter(|e| window(e)).find_map(|e| match e.command {
            Command::Mark { mark: Mark::MixStarted { recipe, .. } } => names.recipes.get(recipe as usize).cloned(),
            _ => None,
        });
        let name = mark.unwrap_or_else(|| guess(a, b, start, end, moments, version, rate));
        out.push(Transition { from: i, to: j, start, end, name, bars, bpm: bpm(start).unwrap_or(0.0) });
    }
    out
}

/// Names a transition from what the decks did.
fn guess(a: &Play, b: &Play, start: u64, end: u64, moments: &[Moment], version: &Version, rate: f64) -> String {
    if (end - start) as f64 / rate < 1.0 {
        return "Cut".into();
    }
    let during: Vec<&Moment> = moments.iter().filter(|m| m.frame >= start && m.frame <= end).collect();
    let (da, db) = (a.deck as usize, b.deck as usize);
    let low_a = during.iter().any(|m| m.low[da] < 0.2);
    let low_b_rose = during.first().is_some_and(|m| m.low[db] < 0.2) && during.last().is_some_and(|m| m.low[db] > 0.8);
    if low_a && low_b_rose {
        return "Bass swap".into();
    }
    let echo = version.entries.iter().any(|(_, e)| {
        e.frame >= start
            && e.frame <= end
            && matches!(e.command, Command::Fx { settings, .. } if settings.on && matches!(settings.kind, 0 | 1 | 10 | 11))
    });
    if echo {
        return "Echo out".into();
    }
    let filtered = version.entries.iter().any(|(_, e)| {
        e.frame >= start
            && e.frame <= end
            && matches!(e.command, Command::Filter { deck, amount } if deck == a.deck && amount.abs() > 0.5)
    });
    if filtered { "Filter fade".into() } else { "Blend".into() }
}

/// Stretches where `test` holds for at least `shortest` frames; gaps up to `bridge` are ignored.
fn runs<'a>(
    moments: impl IntoIterator<Item = &'a Moment>,
    shortest: u64,
    bridge: u64,
    test: impl Fn(&Moment) -> bool,
) -> Vec<(u64, u64)> {
    let mut out: Vec<(u64, u64)> = vec![];
    let mut open: Option<(u64, u64)> = None;
    for m in moments {
        if test(m) {
            open = Some(match open {
                Some((s, e)) if m.frame - e <= bridge => (s, m.frame),
                Some(run) => {
                    out.push(run);
                    (m.frame, m.frame)
                }
                None => (m.frame, m.frame),
            });
        }
    }
    out.extend(open);
    out.retain(|(s, e)| e - s >= shortest);
    out
}

fn issues(
    moments: &[Moment],
    plays: &[Play],
    actions: &[Action],
    version: &Version,
    names: &Names,
    rate: u32,
) -> Vec<Issue> {
    let r = u64::from(rate);
    let secs = |a: u64, b: u64| (b - a) as f64 / f64::from(rate);
    let mut out = vec![];
    let at = |frame: u64| moments.iter().find(|m| m.frame >= frame);
    // Which of two decks was there first.
    let older = |a: usize, b: usize, frame: u64| -> (usize, usize) {
        let since = |d: usize| {
            plays.iter().filter(|p| p.deck as usize == d && p.start <= frame).map(|p| p.start).max().unwrap_or(0)
        };
        if since(a) <= since(b) { (a, b) } else { (b, a) }
    };
    for a in 0..DECKS {
        for b in a + 1..DECKS {
            let both = |m: &Moment| m.heard[a] > PRESENT && m.heard[b] > PRESENT;
            for (s, e) in runs(moments, r * 3, r / 2, |m| both(m) && m.low[a] >= 0.5 && m.low[b] >= 0.5) {
                let (old, _) = older(a, b, s);
                let fix = Some(Fix {
                    label: format!("Kill the bass of {}", deck_name(old as u8)),
                    edit: Edit::Insert(vec![Entry {
                        frame: snap(s as i64),
                        command: eq_with_low(version, old as u8, s),
                    }]),
                });
                out.push(Issue {
                    question: false,
                    kind: IssueKind::BassClash,
                    start: s,
                    end: e,
                    deck: Some(old as u8),
                    text: format!("Two basslines at once for {:.0} s", secs(s, e)),
                    fix,
                });
            }
            let apart = |m: &Moment| -> Option<f64> {
                let ((ba, ta), (bb, tb)) = (m.beat[a]?, m.beat[b]?);
                // Half and double time count as in step.
                let ratio = [0.5, 1.0, 2.0]
                    .into_iter()
                    .min_by(|x, y| ((ta / tb) - x).abs().total_cmp(&((ta / tb) - y).abs()))?;
                let d = ba - bb * ratio;
                let d = d - d.round();
                Some(d.abs() * 60.0 / ta)
            };
            for (s, e) in runs(moments, r * 2, r / 2, |m| both(m) && apart(m).is_some_and(|x| x > 0.025)) {
                let (_, new) = older(a, b, s);
                let ms = at(s + (e - s) / 2).and_then(apart).unwrap_or(0.0) * 1000.0;
                out.push(Issue {
                    question: false,
                    kind: IssueKind::OutOfStep,
                    start: s,
                    end: e,
                    deck: Some(new as u8),
                    text: format!("Beats out of step by about {ms:.0} ms for {:.0} s", secs(s, e)),
                    fix: Some(Fix {
                        label: format!("Sync {}", deck_name(new as u8)),
                        edit: Edit::Insert(vec![Entry {
                            frame: snap(s as i64),
                            command: Command::Sync { deck: new as u8, mode: SyncMode::Beat },
                        }]),
                    }),
                });
            }
            let sung = |m: &Moment, d: usize| {
                m.voice[d]
                    && names
                        .tracks
                        .get(&m.point.decks[d].track_id)
                        .is_some_and(|t| t.vocals.iter().any(|(from, to)| m.seconds[d] >= *from && m.seconds[d] < *to))
            };
            for (s, e) in runs(moments, r * 3, r, |m| both(m) && sung(m, a) && sung(m, b)) {
                let (old, _) = older(a, b, s);
                let music = at(s).map_or(1.0, |m| if m.voice[old] { 1.0 } else { 0.0 });
                out.push(Issue {
                    question: false,
                    kind: IssueKind::TwoSingers,
                    start: s,
                    end: e,
                    deck: Some(old as u8),
                    text: format!("Two singers at once for {:.0} s", secs(s, e)),
                    fix: Some(Fix {
                        label: format!("Voice of {} off", deck_name(old as u8)),
                        edit: Edit::Insert(vec![
                            Entry {
                                frame: snap(s as i64),
                                command: Command::Stems { deck: old as u8, music, voice: 0.0 },
                            },
                            Entry {
                                frame: snap(e as i64),
                                command: Command::Stems { deck: old as u8, music, voice: 1.0 },
                            },
                        ]),
                    }),
                });
            }
        }
    }
    for (s, e) in runs(moments, r * 2, r * 15, |m| m.point.limiter_db < -4.0) {
        let worst =
            moments.iter().filter(|m| m.frame >= s && m.frame <= e).map(|m| m.point.limiter_db).fold(0.0, f32::min);
        let loudest =
            at(s).and_then(|m| (0..DECKS).max_by(|x, y| m.heard[*x].total_cmp(&m.heard[*y])).map(|d| (d, m.trim[d])));
        out.push(Issue {
            question: false,
            kind: IssueKind::TooLoud,
            start: s,
            end: e,
            deck: loudest.map(|(d, _)| d as u8),
            text: if secs(s, e) >= 60.0 {
                format!(
                    "Too loud for {:.0} minutes: the limiter held it back by up to {:.0} dB",
                    secs(s, e) / 60.0,
                    -worst
                )
            } else {
                format!("Too loud: the limiter held it back by up to {:.0} dB", -worst)
            },
            fix: loudest.map(|(d, trim)| Fix {
                label: format!("Turn {} down {:.0} dB", deck_name(d as u8), -worst + 1.0),
                edit: Edit::Insert(vec![Entry {
                    frame: snap(s as i64),
                    command: Command::Trim { deck: d as u8, db: trim + worst - 1.0 },
                }]),
            }),
        });
    }
    if let (Some(first), Some(last)) = (plays.iter().map(|p| p.start).min(), plays.iter().map(|p| p.end).max()) {
        let step = moments.first().map_or(0, |m| m.frame);
        for (s, e) in runs(moments, r * 3, step, |m| m.frame > first && m.frame < last && m.point.peak < 0.003) {
            // A track often fades before it stops; only where nothing plays can time be taken out.
            let quiet = moments.iter().filter(|m| m.frame >= s && m.frame <= e);
            let idle = runs(quiet, r * 2, step, |m| m.point.decks.iter().all(|d| !d.playing()));
            out.push(Issue {
                question: false,
                kind: IssueKind::Silence,
                start: s,
                end: e,
                deck: None,
                text: format!("Silence for {:.0} s", secs(s, e)),
                fix: idle.first().map(|(from, to)| Fix {
                    label: "Remove the silence".into(),
                    edit: Edit::Squeeze { from: *from, to: *to },
                }),
            });
        }
    }
    // Jumps the audience heard. Often meant, so this is only a question.
    for a in actions.iter().filter(|a| {
        a.kind == Kind::Transport
            && (a.text.starts_with("Jump") || a.text.starts_with("Scrub") || a.text.starts_with("Hot cue"))
    }) {
        let Some(deck) = a.deck else { continue };
        let d = deck as usize % DECKS;
        let i = moments.partition_point(|m| m.frame <= a.start);
        let j = moments.partition_point(|m| m.frame <= a.end);
        let (Some(before), Some(after)) = (i.checked_sub(1).and_then(|i| moments.get(i)), moments.get(j)) else {
            continue;
        };
        let loudest = (0..DECKS).max_by(|x, y| before.heard[*x].total_cmp(&before.heard[*y])) == Some(d);
        let moved =
            (after.seconds[d] - before.seconds[d]).abs() - (after.frame - before.frame) as f64 / f64::from(rate);
        if loudest && before.heard[d] > PRESENT && after.point.decks[d].playing() && moved.abs() > 2.0 {
            let what =
                a.text.split(" on ").next().unwrap_or(&a.text).split(" to ").next().unwrap_or(&a.text).to_string();
            out.push(Issue {
                question: true,
                kind: IssueKind::Jump,
                start: a.start,
                end: a.end,
                deck: Some(deck),
                text: format!("{what} while the audience heard it"),
                fix: Some(Fix { label: format!("Leave out “{what}”"), edit: Edit::Remove(a.ids.clone()) }),
            });
        }
    }
    out.sort_by_key(|i| i.start);
    out
}

/// The EQ command that kills the low band of a deck and keeps the rest as it was at `frame`.
fn eq_with_low(version: &Version, deck: u8, frame: u64) -> Command {
    let mut state = MixerState::default();
    for (_, e) in version.entries.iter().take_while(|(_, e)| e.frame < frame) {
        state.apply(&e.command);
    }
    let eq = state.decks[deck as usize % DECKS].eq;
    Command::Eq { deck, low: 0.0, mid: eq[1], high: eq[2] }
}
