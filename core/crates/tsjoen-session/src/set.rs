//! A set on disk with its edits, and the edits the replay screen makes.
use crate::{Edit, Edits, Entry, Log, Result, Sources, Story, Trace, Version, edit::snap, replay, story::deck_name};
use std::{
    fmt::Write,
    path::{Path, PathBuf},
};
use tsjoen_core::{Command, DECKS, Mark, MixerState, SyncMode};
use tsjoen_engine::QUANTUM;

/// A set log and the folder next to it with its edits.
pub struct SetFile {
    pub log_path: PathBuf,
    pub original: Log,
    pub edits: Edits,
}

impl SetFile {
    pub fn open(log_path: &Path) -> Result<Self> {
        let original = Log::read_set(log_path)?;
        let edits = Edits::read(&Self::edits_path(log_path))?;
        Ok(Self { log_path: log_path.to_path_buf(), original, edits })
    }

    /// The folder `<log>.tsjset` keeps the edits; its presence also keeps the log from being
    /// cleaned up.
    fn edits_path(log: &Path) -> PathBuf {
        log.with_extension("tsjset").join("edits.bin")
    }

    pub fn save(&self) -> Result<()> {
        self.edits.write(&Self::edits_path(&self.log_path))
    }

    pub fn version(&self) -> Version {
        self.edits.apply(&self.original)
    }

    /// Tracks the set needs, tracks whose voice it switches, and tracks whose drums or bass it
    /// switches, in both versions.
    pub fn needs(&self) -> (Vec<i64>, Vec<i64>, Vec<i64>) {
        let mut tracks = vec![];
        let mut voices = vec![];
        let mut stems = vec![];
        for v in [Version::original(&self.original), self.version()] {
            let mut state = MixerState::default();
            for (_, e) in &v.entries {
                state.apply(&e.command);
                match &e.command {
                    Command::Load { track, .. } if !tracks.contains(&track.track_id) => tracks.push(track.track_id),
                    Command::Stems { deck, music, voice } if *music < 0.99 || *voice < 0.99 => {
                        if let Some(t) = &state.decks[*deck as usize % DECKS].track
                            && !voices.contains(&t.track_id)
                        {
                            voices.push(t.track_id);
                        }
                    }
                    Command::DrumsBass { deck, drums, bass } if *drums < 0.99 || *bass < 0.99 => {
                        if let Some(t) = &state.decks[*deck as usize % DECKS].track
                            && !stems.contains(&t.track_id)
                        {
                            stems.push(t.track_id);
                        }
                    }
                    _ => {}
                }
            }
        }
        (tracks, voices, stems)
    }
}

/// The first output frame at which two versions differ.
pub fn first_difference(a: &Version, b: &Version) -> u64 {
    let same = a.entries.iter().zip(&b.entries).take_while(|(x, y)| x.1 == y.1).count();
    [a.entries.get(same), b.entries.get(same)].into_iter().flatten().map(|(_, e)| e.frame).min().unwrap_or(u64::MAX)
}

/// Commands just before `at`, so the set's own at `at` still count, that put everything the new commands changed back to how `version` has it,
/// so the rest of the set goes on as it was played.
fn hand_back(version: &Version, trace: &Trace, at: u64, before: u64, new: &[Entry], sources: &Sources) -> Vec<Entry> {
    let mut theirs = MixerState::default();
    let mut ours = MixerState::default();
    for (_, e) in &version.entries {
        if e.frame < at {
            theirs.apply(&e.command);
        }
        if e.frame < before {
            ours.apply(&e.command);
        }
    }
    for e in new {
        ours.apply(&e.command);
    }
    let cue = replay::cue(version, trace, at, sources);
    let touched = |deck: u8| {
        new.iter().any(|e| {
            e.command.deck() == Some(deck)
                && !matches!(
                    e.command,
                    Command::Trim { .. }
                        | Command::Eq { .. }
                        | Command::Filter { .. }
                        | Command::Fader { .. }
                        | Command::Pfl { .. }
                )
        })
    };
    let (a, b) = (theirs.to_commands(), ours.to_commands());
    let mut out: Vec<Command> = vec![];
    for c in &a {
        // Loads and voices only where the deck holds another track now.
        if let Command::Load { deck, track } = c {
            let mine = ours.decks[*deck as usize % DECKS].track.as_ref().map(|t| t.track_id);
            if mine != Some(track.track_id) {
                out.extend(
                    cue.setup
                        .iter()
                        .filter(|s| {
                            s.deck() == Some(*deck)
                                && matches!(
                                    s,
                                    Command::Load { .. } | Command::SetVocals { .. } | Command::SetStem { .. }
                                )
                        })
                        .cloned(),
                );
            }
            continue;
        }
        if matches!(c, Command::SetVocals { .. } | Command::SetStem { .. }) || b.contains(c) {
            continue;
        }
        out.push(c.clone());
    }
    for (i, d) in theirs.decks.iter().enumerate() {
        if d.track.is_none() && ours.decks[i].track.is_some() {
            out.push(Command::Eject { deck: i as u8 });
        }
    }
    // A deck keeps the speed that sync gave it, so without sync it gets its own back.
    if let Some(p) = trace.points.iter().rev().find(|p| p.frame <= at) {
        for (i, (t, o)) in theirs.decks.iter().zip(&ours.decks).enumerate() {
            if t.sync == SyncMode::Off && o.sync != SyncMode::Off && p.decks[i].rate > 0.0 {
                out.push(Command::Tempo { deck: i as u8, ratio: f64::from(p.decks[i].rate) });
            }
        }
    }
    let before = at.saturating_sub(QUANTUM as u64);
    let mut out: Vec<Entry> = out.into_iter().map(|command| Entry { frame: before, command }).collect();
    // Decks whose place in the track the new commands changed go back to where they were.
    for c in &cue.setup {
        if let Command::Restore { deck, playing, .. } = c
            && touched(*deck)
        {
            if !playing {
                out.push(Entry { frame: at, command: Command::Play { deck: *deck, on: false } });
            }
            out.push(Entry { frame: at, command: c.clone() });
        }
    }
    out
}

/// The edit for a take: what the DJ played from `from` to `to` replaces the set there, and the
/// set takes over again after it. Frames are output frames of the set.
pub fn take(version: &Version, trace: &Trace, from: u64, to: u64, played: Vec<Entry>, sources: &Sources) -> Edit {
    let to = trace.points.iter().rev().find(|p| p.frame <= to).map_or(to, |p| p.frame).max(snap(from as i64));
    let mut with: Vec<Entry> = played.into_iter().filter(|e| e.frame >= from && e.frame < to).collect();
    let back = hand_back(version, trace, to, from, &with, sources);
    with.extend(back);
    Edit::Replace { from, to: to + 1, with }
}

/// Moves a transition `frames` earlier (negative) or later: the commands of both decks and the
/// crossfader from the moment the new track started until the old one was gone. `None` when the
/// tracks before or after it leave no room.
pub fn move_transition(version: &Version, story: &Story, index: usize, frames: i64) -> Option<Edit> {
    let t = story.transitions.get(index)?;
    let (a, b) = (story.plays.get(t.from)?, story.plays.get(t.to)?);
    // The new track's start, which may come a little before it was heard.
    let start = version
        .entries
        .iter()
        .rev()
        .find(|(_, e)| e.frame <= t.start && matches!(e.command, Command::Play { deck, on: true } if deck == b.deck))
        .map_or(t.start, |(_, e)| e.frame);
    let by = frames.unsigned_abs();
    let (mut ready, mut gone) = (start, t.end);
    if frames < 0 {
        // Getting the new track ready comes along when it would come too late otherwise.
        let before = |e: &&Entry| e.command.deck() == Some(b.deck) && e.frame < start;
        let entries = || version.entries.iter().map(|(_, e)| e).filter(before);
        let load = entries().rev().find(|e| matches!(e.command, Command::Load { .. })).map_or(start, |e| e.frame);
        if entries().any(|e| e.frame >= start.saturating_sub(by)) {
            let free = story.plays.iter().filter(|p| p.deck == b.deck && p.end <= start).map(|p| p.end).max();
            if load < by + free.unwrap_or(0) {
                return None;
            }
            ready = load;
        }
    } else {
        // What was done with the old deck right after it stays after it.
        while let Some((_, e)) = version
            .entries
            .iter()
            .find(|(_, e)| e.command.deck() == Some(a.deck) && e.frame > gone && e.frame <= gone + by)
        {
            if matches!(e.command, Command::Load { .. } | Command::Eject { .. } | Command::Play { on: true, .. }) {
                return None;
            }
            gone = e.frame;
        }
    }
    let ids = version
        .entries
        .iter()
        .filter(|(_, e)| match e.command.deck() {
            Some(d) if d == a.deck => e.frame >= start && e.frame <= gone,
            Some(d) if d == b.deck => e.frame >= ready && e.frame <= t.end,
            Some(_) => false,
            None => {
                e.frame >= start
                    && e.frame <= t.end
                    && matches!(e.command, Command::Crossfader { .. } | Command::Fx { .. } | Command::Mark { .. })
            }
        })
        .map(|(id, _)| *id)
        .collect();
    Some(Edit::Move { ids, by: frames })
}

/// One moment of a transition from the Mix button, as the app plays it.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct MixStep {
    /// Fader, low and high gain (linear, 1 is neutral), filter (-1 to 1), music and voice levels.
    pub out: [f32; 6],
    pub into: [f32; 6],
    pub echo: bool,
}

/// Puts a transition of the Mix button in place of the one that was played. `steps` are evenly
/// spread over `frames`, from the moment the new track was first heard. The set takes over again
/// when both transitions are done.
pub fn replace_transition(
    version: &Version,
    trace: &Trace,
    story: &Story,
    index: usize,
    steps: &[MixStep],
    frames: u64,
    sources: &Sources,
) -> Option<Edit> {
    let t = story.transitions.get(index)?;
    let (a, b) = (story.plays.get(t.from)?.deck, story.plays.get(t.to)?.deck);
    let from = snap(t.start as i64);
    let to = from + frames.max(1);
    // Long enough for the sound of the old track to fade.
    let over = (to + u64::from(version.sample_rate) / 2).max(t.end);
    let end = trace.points.iter().map(|p| p.frame).find(|f| *f >= over).unwrap_or_else(|| snap(over as i64));
    let mut state = MixerState::default();
    for (_, e) in version.entries.iter().take_while(|(_, e)| e.frame < from) {
        state.apply(&e.command);
    }
    let unit = (0..state.fx_decks.len()).find(|u| state.fx_decks[*u] & (1 << a) != 0);
    let echo = unit.map(|u| {
        let slot = state.fx[u].iter().position(|s| s.kind == 0).unwrap_or(0);
        (u as u8, slot as u8, state.fx[u][slot])
    });
    let mut with = vec![
        Entry { frame: from, command: Command::Sync { deck: b, mode: SyncMode::Beat } },
        Entry { frame: from, command: Command::Play { deck: b, on: true } },
    ];
    if state.crossfader != 0.5 {
        with.push(Entry { frame: from, command: Command::Crossfader { position: 0.5 } });
    }
    let mut last: Option<MixStep> = None;
    for (i, s) in steps.iter().enumerate() {
        let frame = snap((from + frames * i as u64 / steps.len().max(1) as u64) as i64);
        let mut add = |command| with.push(Entry { frame, command });
        for (deck, c, was) in [(a, s.out, last.map(|l| l.out)), (b, s.into, last.map(|l| l.into))] {
            if was.is_none_or(|w| w[0] != c[0]) {
                add(Command::Fader { deck, level: c[0] });
            }
            if was.is_none_or(|w| w[1] != c[1] || w[2] != c[2]) {
                add(Command::Eq { deck, low: c[1], mid: 1.0, high: c[2] });
            }
            if was.is_none_or(|w| w[3] != c[3]) {
                add(Command::Filter { deck, amount: c[3] });
            }
            if was.is_none_or(|w| w[4] != c[4] || w[5] != c[5]) {
                add(Command::Stems { deck, music: c[4], voice: c[5] });
            }
        }
        if let Some((unit, slot, fx)) = echo
            && last.is_none_or(|l| l.echo != s.echo)
        {
            let settings = if s.echo {
                tsjoen_core::FxSlot { kind: 0, on: true, amount: 0.9, color: 0.6, beats: 0.75 }
            } else {
                fx
            };
            add(Command::Fx { unit, slot, settings });
        }
        last = Some(*s);
    }
    with.push(Entry { frame: to, command: Command::Play { deck: a, on: false } });
    // What else the DJ did meanwhile stays.
    let others =
        version.entries.iter().map(|(_, e)| e).filter(|e| e.frame >= from && e.frame < end).filter(|e| {
            match e.command.deck() {
                Some(d) => d != a && d != b,
                None => !matches!(
                    e.command,
                    Command::Crossfader { .. }
                        | Command::Fx { .. }
                        | Command::FxAssign { .. }
                        | Command::Mark { mark: Mark::MixStarted { .. } | Mark::MixEnded | Mark::MixStopped }
                ),
            }
        });
    let others: Vec<Entry> = others.cloned().collect();
    let mut back = hand_back(version, trace, end, from, &with, sources);
    // The other decks never left the set.
    back.retain(|e| e.command.deck().is_none_or(|d| d == a || d == b));
    with.extend(others);
    with.extend(back);
    Some(Edit::Replace { from, to: end, with })
}

/// When someone sings around a transition, so a Mix button transition put in its place can hand
/// the voice over as the button does live.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Singing {
    /// Where the old track sings, in beats from the start of the transition.
    pub out: Vec<(f64, f64)>,
    /// Where the new track sings, in beats from the start, once it runs in time with the old one.
    pub into: Vec<(f64, f64)>,
    /// Whether each voice was on (not switched off by hand) when the transition starts.
    pub out_voice: bool,
    pub in_voice: bool,
    /// Whether each voice is separated, so it can be switched off.
    pub out_separated: bool,
    pub in_separated: bool,
}

/// Finds when the two tracks of transition `index` sing, as the set had them at its start.
pub fn singing(
    version: &Version,
    trace: &Trace,
    story: &Story,
    index: usize,
    names: &crate::Names,
    sources: &Sources,
) -> Option<Singing> {
    let t = story.transitions.get(index)?;
    let (a, b) = (story.plays.get(t.from)?.deck, story.plays.get(t.to)?.deck);
    let from = snap(t.start as i64);
    let mut state = MixerState::default();
    for (_, e) in version.entries.iter().take_while(|(_, e)| e.frame < from) {
        state.apply(&e.command);
    }
    let point = trace.points.iter().find(|p| p.frame >= from).or_else(|| trace.points.last())?;
    let bpm = if t.bpm > 0.0 { t.bpm } else { 120.0 };
    let per_second = bpm / 60.0;
    // Seconds of a track from its playhead, at `speed`, as beats of the transition.
    let beats = |deck: usize, speed: f64| -> Vec<(f64, f64)> {
        let d = point.decks[deck];
        let Some(info) = names.tracks.get(&d.track_id).filter(|i| i.sample_rate > 0.0) else { return vec![] };
        let now = d.position / info.sample_rate;
        let speed = speed.max(0.01);
        info.vocals
            .iter()
            .filter(|(s, e)| e > s)
            .map(|(s, e)| ((s - now) / speed * per_second, (e - now) / speed * per_second))
            .collect()
    };
    // The new track is synced to the old one, at half or double time if that is nearer.
    let own = state.decks[b as usize]
        .track
        .as_ref()
        .and_then(|l| l.grid.as_ref())
        .map(|g| g.bpm_at(point.decks[b as usize].position));
    let in_speed = own.filter(|o| *o > 0.0).map_or(1.0, |o| {
        [0.5, 1.0, 2.0]
            .map(|k| bpm * k / o)
            .into_iter()
            .min_by(|x, y| x.ln().abs().total_cmp(&y.ln().abs()))
            .unwrap_or(1.0)
    });
    let separated = |deck: u8| {
        point.decks[deck as usize].track_id != 0 && sources.vocals.contains_key(&point.decks[deck as usize].track_id)
    };
    Some(Singing {
        out: beats(a as usize, f64::from(point.decks[a as usize].rate)),
        into: beats(b as usize, in_speed),
        out_voice: state.decks[a as usize].stems[1] > 0.5,
        in_voice: state.decks[b as usize].stems[1] > 0.5,
        out_separated: separated(a),
        in_separated: separated(b),
    })
}

/// The track list of a recording that starts at output frame `from`.
pub fn tracklist(story: &Story, names: &crate::Names, from: u64) -> String {
    let mut out = String::new();
    for p in &story.plays {
        let s = p.start.saturating_sub(from) as f64 / f64::from(story.sample_rate);
        let s = s.max(0.0) as u64;
        let time = if s >= 3600 {
            format!("{}:{:02}:{:02}", s / 3600, s / 60 % 60, s % 60)
        } else {
            format!("{:02}:{:02}", s / 60, s % 60)
        };
        let _ = writeln!(out, "{time}  {}", name(names, p.track_id));
    }
    out
}

/// Text from tags as one safe line: no control characters such as line breaks, which could
/// start a line of their own in a CUE sheet or track list, and no double quotes.
fn one_line(text: &str) -> String {
    text.chars()
        .map(|c| {
            if c == '"' {
                '\''
            } else if c.is_control() {
                ' '
            } else {
                c
            }
        })
        .collect()
}

/// A CUE sheet for a recording that starts at output frame `from`, so players show each track.
pub fn cue_sheet(story: &Story, names: &crate::Names, wav: &str, from: u64) -> String {
    let mut out = format!("TITLE \"Tsjoen DJ set\"\nFILE \"{}\" WAVE\n", one_line(wav));
    for (i, p) in story.plays.iter().enumerate() {
        let t = names.tracks.get(&p.track_id);
        // CUE sheets count 75 frames a second.
        let f = (p.start.saturating_sub(from) as f64 / f64::from(story.sample_rate) * 75.0).round() as u64;
        let f = if i == 0 { 0 } else { f };
        let _ = write!(
            out,
            "  TRACK {:02} AUDIO\n    TITLE \"{}\"\n    PERFORMER \"{}\"\n    INDEX 01 {:02}:{:02}:{:02}\n",
            i + 1,
            one_line(t.map_or("Unknown", |t| &t.title)),
            one_line(t.map_or("", |t| &t.artist)),
            f / 75 / 60,
            f / 75 % 60,
            f % 75
        );
    }
    out
}

fn name(names: &crate::Names, id: i64) -> String {
    let clean = |s: &str| s.chars().map(|c| if c.is_control() { ' ' } else { c }).collect::<String>();
    names.tracks.get(&id).map_or_else(
        || "Unknown track".into(),
        |t| {
            if t.artist.is_empty() { clean(&t.title) } else { format!("{} - {}", clean(&t.artist), clean(&t.title)) }
        },
    )
}

/// "A bar earlier" and the like, for the undo menu.
pub fn move_label(bars: f64) -> String {
    let n = bars.abs();
    let unit = if (n - 1.0).abs() < 1e-9 { "bar" } else { "bars" };
    format!("Transition {n} {unit} {}", if bars < 0.0 { "earlier" } else { "later" })
}

pub fn deck_letter(deck: u8) -> char {
    deck_name(deck)
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("set/tests.rs");
}
