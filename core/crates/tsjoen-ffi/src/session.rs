//! Sets for Swift: the list of logs, the story of a set, edits, replaying and exporting.
use crate::{CoreError, TimeRange};
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, MutexGuard, PoisonError},
};
use tsjoen_core::Command;
use tsjoen_session::{
    Edits, Entry, Log, MixStep, Names, Render, SetFile, Sources, Story, Trace, TrackInfo, Version, WavWriter,
    replay::{self, convert},
    set, story,
};

type Result<T> = std::result::Result<T, CoreError>;

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct SetLogInfo {
    pub path: String,
    /// When the engine started, Unix milliseconds.
    pub started_ms: u64,
    pub seconds: f64,
    /// Library ids of the tracks that were played, in order.
    pub tracks: Vec<i64>,
    pub edited: bool,
}

/// The set logs in `folder` that have music in them, newest first. A log that goes on with
/// another one, after the engine moved to another sample rate, is part of that set.
#[uniffi::export]
pub fn set_logs(folder: String) -> Vec<SetLogInfo> {
    let Ok(dir) = std::fs::read_dir(&folder) else { return vec![] };
    let mut out: Vec<SetLogInfo> = dir
        .filter_map(|e| Some(e.ok()?.path()))
        .filter(|p| p.extension().is_some_and(|x| x == "tsjlog"))
        .filter_map(|p| set_info(&p))
        .collect();
    out.sort_by_key(|s| std::cmp::Reverse(s.started_ms));
    out
}

/// The set of one log, with the logs next to it that go on with it. `None` without music, and
/// for a log that is itself part of an earlier set.
#[uniffi::export]
pub fn set_log(path: String) -> Option<SetLogInfo> {
    set_info(Path::new(&path))
}

/// Whether a log is part of the set of an earlier log next to it.
#[uniffi::export]
pub fn set_log_continues(path: String) -> bool {
    let path = Path::new(&path);
    tsjoen_session::log::continues(path).is_some_and(|ms| path.with_file_name(format!("{ms}.tsjlog")).exists())
}

fn set_info(path: &Path) -> Option<SetLogInfo> {
    if set_log_continues(path.to_string_lossy().into_owned()) {
        return None;
    }
    let log = Log::read_set(path).ok()?;
    let mut loaded: [Option<i64>; tsjoen_core::DECKS] = [None; tsjoen_core::DECKS];
    let mut tracks = vec![];
    // Replays of other sets are not part of this one.
    let mut replaying = false;
    for e in &log.entries {
        match &e.command {
            Command::Mark { mark: tsjoen_core::Mark::Replaying { on } } => replaying = *on,
            _ if replaying => {}
            Command::Load { deck, track } => loaded[*deck as usize % loaded.len()] = Some(track.track_id),
            Command::Play { deck, on: true } => {
                if let Some(id) = loaded[*deck as usize % loaded.len()].take()
                    && tracks.last() != Some(&id)
                {
                    tracks.push(id);
                }
            }
            _ => {}
        }
    }
    let edited = Edits::read(&path.with_extension("tsjset").join("edits.bin")).is_ok_and(|e| !e.is_empty());
    (!tracks.is_empty()).then(|| SetLogInfo {
        path: path.to_string_lossy().into_owned(),
        started_ms: log.started_ms,
        seconds: log.frames() as f64 / f64::from(log.sample_rate.max(1)),
        tracks,
        edited,
    })
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct SetNeeds {
    pub tracks: Vec<i64>,
    /// Tracks whose separated voice the set uses.
    pub voices: Vec<i64>,
    /// Tracks whose separated drums and bass the set uses.
    pub stems: Vec<i64>,
}

/// Today's working files with the separated parts of the set's tracks, by library id.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct SetParts {
    pub voices: HashMap<i64, String>,
    pub drums: HashMap<i64, String>,
    pub bass: HashMap<i64, String>,
}

fn paths(files: HashMap<i64, String>) -> HashMap<i64, PathBuf> {
    files.into_iter().map(|(k, v)| (k, PathBuf::from(v))).collect()
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct SetTrack {
    pub id: i64,
    pub title: String,
    pub artist: String,
    /// Of the working file.
    pub sample_rate: f64,
    pub vocals: Vec<TimeRange>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum SetActionKind {
    Track,
    Transport,
    Mixer,
    Effects,
    Tempo,
    Voice,
    MixButton,
    Setup,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum SetIssueKind {
    BassClash,
    OutOfStep,
    TooLoud,
    Silence,
    TwoSingers,
    Jump,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct SetPlay {
    pub deck: u8,
    pub track_id: i64,
    pub loaded: u64,
    pub start: u64,
    pub end: u64,
    pub number: u32,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct SetAction {
    pub index: u32,
    pub start: u64,
    pub end: u64,
    pub deck: Option<u8>,
    pub kind: SetActionKind,
    pub text: String,
    /// Index into the plays of the story.
    pub chapter: Option<u32>,
    pub minor: bool,
    pub note: Option<String>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct SetTransition {
    pub index: u32,
    pub from: u32,
    pub to: u32,
    pub start: u64,
    pub end: u64,
    pub name: String,
    pub bars: f64,
    pub bpm: f64,
}

/// When the two tracks of a transition sing; ranges are in beats from its start.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct TransitionSinging {
    pub out: Vec<TimeRange>,
    pub into: Vec<TimeRange>,
    /// Each voice was on, not switched off by hand, when the transition starts.
    pub out_voice: bool,
    pub in_voice: bool,
    /// Each voice is separated, so it can be switched off.
    pub out_separated: bool,
    pub in_separated: bool,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct SetIssue {
    pub index: u32,
    pub kind: SetIssueKind,
    pub question: bool,
    pub start: u64,
    pub end: u64,
    pub deck: Option<u8>,
    pub text: String,
    /// What the fix button says.
    pub fix: Option<String>,
}

/// A set as the replay screen shows it. Frames are output frames of the set.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct SetStory {
    pub sample_rate: u32,
    pub frames: u64,
    /// Frames between `level` values.
    pub step: u64,
    pub level: Vec<f32>,
    pub plays: Vec<SetPlay>,
    pub actions: Vec<SetAction>,
    pub transitions: Vec<SetTransition>,
    pub issues: Vec<SetIssue>,
    /// Tracks that are missing now, so they play as silence.
    pub missing: Vec<i64>,
}

/// One moment of a Mix button transition. Gains are linear, 1 is neutral.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Record)]
pub struct MixMoment {
    pub out_fader: f32,
    pub out_low: f32,
    pub out_high: f32,
    pub out_filter: f32,
    pub out_music: f32,
    pub out_voice: f32,
    pub in_fader: f32,
    pub in_low: f32,
    pub in_high: f32,
    pub in_filter: f32,
    pub in_music: f32,
    pub in_voice: f32,
    pub echo: bool,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct SetExport {
    pub seconds: f64,
    pub tracklist: String,
}

/// Progress of a long job, 0 to 1. Returning false stops it.
#[uniffi::export(with_foreign)]
pub trait SetProgress: Send + Sync {
    fn progress(&self, done: f64) -> bool;
}

/// What the engine needs to replay a set from a moment, for `Player::replay`.
#[derive(uniffi::Object)]
pub struct ReplayCue {
    pub(crate) setup: Vec<Command>,
    pub(crate) entries: Vec<(u64, Command)>,
    frame: u64,
}

#[uniffi::export]
impl ReplayCue {
    /// The frame of the set where the replay starts.
    pub fn frame(&self) -> u64 {
        self.frame
    }
}

/// What the DJ played after taking over, from `PlayerListener::take`.
#[derive(uniffi::Object)]
pub struct Take {
    pub(crate) entries: Vec<(u64, Command)>,
}

#[uniffi::export]
impl Take {
    pub fn count(&self) -> u32 {
        self.entries.len() as u32
    }
}

struct Rendered {
    version: Version,
    trace: Trace,
    story: Story,
    missing: Vec<i64>,
}

struct Inner {
    file: SetFile,
    sources: Sources,
    names: Names,
    original: Option<Arc<Rendered>>,
    edited: Option<Arc<Rendered>>,
}

/// One set being replayed and edited.
#[derive(uniffi::Object)]
pub struct SetSession {
    inner: Mutex<Inner>,
}

fn lock(m: &Mutex<Inner>) -> MutexGuard<'_, Inner> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Inner {
    /// What the "after" view shows: the edited set, or the original while there are no edits.
    fn after(&self) -> Option<&Arc<Rendered>> {
        if self.file.edits.is_empty() { self.original.as_ref() } else { self.edited.as_ref() }
    }

    fn push(&mut self, label: String, edit: tsjoen_session::Edit) -> Result<String> {
        self.file.edits.push(label.clone(), edit);
        self.file.save().map_err(CoreError::new)?;
        Ok(label)
    }
}

fn story_record(r: &Rendered) -> SetStory {
    let s = &r.story;
    let kind = |k: story::Kind| match k {
        story::Kind::Track => SetActionKind::Track,
        story::Kind::Transport => SetActionKind::Transport,
        story::Kind::Mixer => SetActionKind::Mixer,
        story::Kind::Effects => SetActionKind::Effects,
        story::Kind::Tempo => SetActionKind::Tempo,
        story::Kind::Voice => SetActionKind::Voice,
        story::Kind::MixButton => SetActionKind::MixButton,
        story::Kind::Setup => SetActionKind::Setup,
    };
    let issue = |k: story::IssueKind| match k {
        story::IssueKind::BassClash => SetIssueKind::BassClash,
        story::IssueKind::OutOfStep => SetIssueKind::OutOfStep,
        story::IssueKind::TooLoud => SetIssueKind::TooLoud,
        story::IssueKind::Silence => SetIssueKind::Silence,
        story::IssueKind::TwoSingers => SetIssueKind::TwoSingers,
        story::IssueKind::Jump => SetIssueKind::Jump,
    };
    SetStory {
        sample_rate: s.sample_rate,
        frames: s.frames,
        step: s.step,
        level: s.level.clone(),
        plays: s
            .plays
            .iter()
            .map(|p| SetPlay {
                deck: p.deck,
                track_id: p.track_id,
                loaded: p.loaded,
                start: p.start,
                end: p.end,
                number: p.number,
            })
            .collect(),
        actions: s
            .actions
            .iter()
            .enumerate()
            .map(|(i, a)| SetAction {
                index: i as u32,
                start: a.start,
                end: a.end,
                deck: a.deck,
                kind: kind(a.kind),
                text: a.text.clone(),
                chapter: a.chapter.map(|c| c as u32),
                minor: a.minor,
                note: a.note.clone(),
            })
            .collect(),
        transitions: s
            .transitions
            .iter()
            .enumerate()
            .map(|(i, t)| SetTransition {
                index: i as u32,
                from: t.from as u32,
                to: t.to as u32,
                start: t.start,
                end: t.end,
                name: t.name.clone(),
                bars: t.bars,
                bpm: t.bpm,
            })
            .collect(),
        issues: s
            .issues
            .iter()
            .enumerate()
            .map(|(i, x)| SetIssue {
                index: i as u32,
                kind: issue(x.kind),
                question: x.question,
                start: x.start,
                end: x.end,
                deck: x.deck,
                text: x.text.clone(),
                fix: x.fix.as_ref().map(|f| f.label.clone()),
            })
            .collect(),
        missing: r.missing.clone(),
    }
}

fn not_ready() -> CoreError {
    CoreError::Message("The set is still being prepared.".into())
}

#[uniffi::export]
impl SetSession {
    #[uniffi::constructor]
    pub fn open(path: String) -> Result<Arc<Self>> {
        let file = SetFile::open(Path::new(&path)).map_err(CoreError::new)?;
        Ok(Arc::new(Self {
            inner: Mutex::new(Inner {
                file,
                sources: Sources::default(),
                names: Names::default(),
                original: None,
                edited: None,
            }),
        }))
    }

    pub fn needs(&self) -> SetNeeds {
        let (tracks, voices, stems) = lock(&self.inner).file.needs();
        SetNeeds { tracks, voices, stems }
    }

    /// Today's working files and what the library knows about the tracks.
    pub fn prepare(
        &self,
        tracks: HashMap<i64, String>,
        parts: SetParts,
        info: Vec<SetTrack>,
        recipes: Vec<String>,
        samples: HashMap<String, String>,
    ) {
        let mut inner = lock(&self.inner);
        inner.sources = Sources {
            tracks: tracks.into_iter().map(|(k, v)| (k, PathBuf::from(v))).collect(),
            vocals: paths(parts.voices),
            drums: paths(parts.drums),
            bass: paths(parts.bass),
        };
        inner.names = Names {
            tracks: info
                .into_iter()
                .map(|t| {
                    let i = TrackInfo {
                        title: t.title,
                        artist: t.artist,
                        sample_rate: t.sample_rate,
                        vocals: t.vocals.iter().map(|r| (r.start, r.end)).collect(),
                    };
                    (t.id, i)
                })
                .collect(),
            recipes,
            samples,
        };
        // New files can change what is heard.
        inner.original = None;
        inner.edited = None;
    }

    /// Plays the set offline to understand it; after an edit only from where it changed. Takes
    /// seconds; call it off the main thread.
    pub fn analyse(&self, listener: Arc<dyn SetProgress>) -> Result<()> {
        let (log, sources, names, original, edited, version, earlier) = {
            let inner = lock(&self.inner);
            let earlier = inner.edited.clone().or_else(|| inner.original.clone());
            (
                inner.file.original.clone(),
                inner.sources.clone(),
                inner.names.clone(),
                inner.original.clone(),
                inner.edited.clone(),
                inner.file.version(),
                earlier,
            )
        };
        let render =
            |log: Log, version: Version, from: Option<(&Trace, u64)>, share: (f64, f64)| -> Result<Option<Rendered>> {
                let mut r = Render::new(log, sources.clone());
                if let Some((trace, frame)) = from {
                    r.resume(trace, frame);
                }
                let mut stopped = false;
                let trace = r
                    .run(None, &mut |p| {
                        stopped = !listener.progress(share.0 + p * share.1);
                        !stopped
                    })
                    .map_err(CoreError::new)?;
                if stopped {
                    return Ok(None);
                }
                let story = Story::build(&version, &trace, &names);
                Ok(Some(Rendered { version, trace, story, missing: r.missing.clone() }))
            };
        let has_edits = !lock(&self.inner).file.edits.is_empty();
        let original = if let Some(o) = original {
            o
        } else {
            let share = if has_edits { (0.0, 0.5) } else { (0.0, 1.0) };
            let Some(o) = render(log.clone(), Version::original(&log), None, share)? else { return Ok(()) };
            let o = Arc::new(o);
            lock(&self.inner).original = Some(o.clone());
            o
        };
        if has_edits && edited.as_ref().is_none_or(|e| e.version != version) {
            let base = earlier.filter(|e| e.trace.step == original.trace.step).unwrap_or_else(|| original.clone());
            let changed = set::first_difference(&base.version, &version);
            let share = if edited.is_none() && original.version == base.version { (0.5, 0.5) } else { (0.0, 1.0) };
            if let Some(e) = render(version.to_log(), version.clone(), Some((&base.trace, changed)), share)? {
                lock(&self.inner).edited = Some(Arc::new(e));
            }
        }
        listener.progress(1.0);
        Ok(())
    }

    /// `after` is the set with its edits.
    pub fn story(&self, after: bool) -> Option<SetStory> {
        let inner = lock(&self.inner);
        let r = if after { inner.after() } else { inner.original.as_ref() };
        r.map(|r| story_record(r))
    }

    pub fn has_edits(&self) -> bool {
        !lock(&self.inner).file.edits.is_empty()
    }

    pub fn undo_label(&self) -> Option<String> {
        lock(&self.inner).file.edits.next_undo().map(String::from)
    }

    pub fn redo_label(&self) -> Option<String> {
        lock(&self.inner).file.edits.next_redo().map(String::from)
    }

    pub fn undo(&self) -> Result<Option<String>> {
        let mut inner = lock(&self.inner);
        let label = inner.file.edits.undo().map(String::from);
        inner.file.save().map_err(CoreError::new)?;
        Ok(label)
    }

    pub fn redo(&self) -> Result<Option<String>> {
        let mut inner = lock(&self.inner);
        let label = inner.file.edits.redo().map(String::from);
        inner.file.save().map_err(CoreError::new)?;
        Ok(label)
    }

    /// Throws all edits away. The set is as it was played again.
    pub fn revert(&self) -> Result<()> {
        let mut inner = lock(&self.inner);
        inner.file.edits = Edits::default();
        inner.edited = None;
        inner.file.save().map_err(CoreError::new)
    }

    /// Applies the fix of a tip of the edited set. Returns what it did.
    pub fn fix(&self, issue: u32) -> Result<String> {
        let mut inner = lock(&self.inner);
        let fix = inner.after().and_then(|r| r.story.issues.get(issue as usize)?.fix.clone()).ok_or_else(not_ready)?;
        inner.push(fix.label, fix.edit)
    }

    /// Leaves an action of the edited set out.
    pub fn leave_out(&self, action: u32) -> Result<String> {
        let mut inner = lock(&self.inner);
        let a = inner.after().and_then(|r| r.story.actions.get(action as usize).cloned()).ok_or_else(not_ready)?;
        inner.push(format!("Leave out “{}”", a.text), tsjoen_session::Edit::Remove(a.ids))
    }

    /// Moves a transition of the edited set by bars; negative is earlier.
    pub fn move_transition(&self, index: u32, bars: f64) -> Result<String> {
        let mut inner = lock(&self.inner);
        let r = inner.after().cloned().ok_or_else(not_ready)?;
        let t = r.story.transitions.get(index as usize).ok_or_else(not_ready)?;
        let bpm = if t.bpm > 0.0 { t.bpm } else { 120.0 };
        let frames = (bars * 4.0 * 60.0 / bpm * f64::from(r.story.sample_rate)) as i64;
        let edit = set::move_transition(&r.version, &r.story, index as usize, frames).ok_or_else(|| {
            CoreError::Message(if bars < 0.0 {
                "This transition can’t start earlier: the new track can’t be loaded before that.".into()
            } else {
                "This transition can’t start later: the old deck gets its next track right after it.".into()
            })
        })?;
        inner.push(set::move_label(bars), edit)
    }

    /// When the two tracks of a transition sing, in beats from its start, for a Mix button
    /// transition to hand the voice over as it does live. `None` before the set is worked out.
    pub fn transition_singing(&self, index: u32) -> Option<TransitionSinging> {
        let inner = lock(&self.inner);
        let r = inner.after()?;
        let s = set::singing(&r.version, &r.trace, &r.story, index as usize, &inner.names, &inner.sources)?;
        let ranges = |v: Vec<(f64, f64)>| v.into_iter().map(|(start, end)| TimeRange { start, end }).collect();
        Some(TransitionSinging {
            out: ranges(s.out),
            into: ranges(s.into),
            out_voice: s.out_voice,
            in_voice: s.in_voice,
            out_separated: s.out_separated,
            in_separated: s.in_separated,
        })
    }

    /// Puts a Mix button transition of `beats` in place of a transition of the edited set.
    pub fn use_mix(&self, index: u32, name: String, moments: Vec<MixMoment>, beats: f64) -> Result<String> {
        let mut inner = lock(&self.inner);
        let r = inner.after().cloned().ok_or_else(not_ready)?;
        let t = r.story.transitions.get(index as usize).ok_or_else(not_ready)?;
        let bpm = if t.bpm > 0.0 { t.bpm } else { 120.0 };
        let frames = (beats * 60.0 / bpm * f64::from(r.story.sample_rate)) as u64;
        let steps: Vec<MixStep> = moments
            .iter()
            .map(|m| MixStep {
                out: [m.out_fader, m.out_low, m.out_high, m.out_filter, m.out_music, m.out_voice],
                into: [m.in_fader, m.in_low, m.in_high, m.in_filter, m.in_music, m.in_voice],
                echo: m.echo,
            })
            .collect();
        let edit =
            set::replace_transition(&r.version, &r.trace, &r.story, index as usize, &steps, frames, &inner.sources)
                .ok_or_else(not_ready)?;
        inner.push(format!("{name} instead"), edit)
    }

    /// Puts what the DJ played in place of that part of the edited set. `base` and `start` map
    /// engine frames to the set: engine frame `base` was frame `start` of the set; `from` and
    /// `to` are the engine frames of taking over and handing back.
    pub fn take(&self, take: &Take, base: u64, start: u64, engine_rate: u32, from: u64, to: u64) -> Result<String> {
        let mut inner = lock(&self.inner);
        let r = inner.after().cloned().ok_or_else(not_ready)?;
        let rate = r.story.sample_rate;
        let map = |f: u64| start + convert(f.saturating_sub(base), engine_rate, rate);
        let played: Vec<Entry> =
            take.entries.iter().map(|(f, c)| Entry { frame: map(*f), command: c.clone() }).collect();
        let edit = set::take(&r.version, &r.trace, map(from), map(to), played, &inner.sources);
        let secs = (map(to) - map(from)) as f64 / f64::from(rate);
        inner.push(format!("Played again, {secs:.0} s"), edit)
    }

    /// What the engine needs to replay from `frame` of the set, at the engine's rate.
    pub fn cue(&self, after: bool, frame: u64, engine_rate: u32) -> Result<Arc<ReplayCue>> {
        let inner = lock(&self.inner);
        let r = if after { inner.after() } else { inner.original.as_ref() }.ok_or_else(not_ready)?;
        let cue = replay::cue(&r.version, &r.trace, frame, &inner.sources);
        let rate = r.story.sample_rate;
        Ok(Arc::new(ReplayCue {
            setup: cue.setup,
            entries: cue.rest.into_iter().map(|e| (convert(e.frame, rate, engine_rate), e.command)).collect(),
            frame: cue.frame,
        }))
    }

    /// Renders the edited set to a WAV file with a CUE sheet next to it, from just before the
    /// first track to just after the last.
    pub fn export(&self, wav: String, cue_sheet: String, listener: Arc<dyn SetProgress>) -> Result<SetExport> {
        let (version, sources, names, story) = {
            let inner = lock(&self.inner);
            let r = inner.after().cloned().ok_or_else(not_ready)?;
            (r.version.clone(), inner.sources.clone(), inner.names.clone(), r.story.clone())
        };
        let rate = u64::from(version.sample_rate);
        let from = story.plays.iter().map(|p| p.start).min().unwrap_or(0).saturating_sub(rate);
        let to = story.plays.iter().map(|p| p.end).max().unwrap_or(0) + rate * 4;
        let path = Path::new(&wav);
        let mut writer = WavWriter::create(path, version.sample_rate).map_err(CoreError::new)?;
        let mut render = Render::new(version.to_log(), sources);
        render.window = Some((from, to));
        let mut stopped = false;
        render
            .run(Some(&mut writer), &mut |p| {
                stopped = !listener.progress(p);
                !stopped
            })
            .map_err(CoreError::new)?;
        drop(writer);
        if stopped {
            let _ = std::fs::remove_file(path);
            return Err(CoreError::Message("Saving was stopped.".into()));
        }
        let name = path.file_name().map_or_else(String::new, |n| n.to_string_lossy().into_owned());
        std::fs::write(&cue_sheet, set::cue_sheet(&story, &names, &name, from)).map_err(CoreError::new)?;
        listener.progress(1.0);
        Ok(SetExport { seconds: (to - from) as f64 / rate as f64, tracklist: set::tracklist(&story, &names, from) })
    }
}

/// Commands that change what the audience hears, so touching them during a replay takes over.
pub(crate) fn takes_over(c: &Command) -> bool {
    !matches!(
        c,
        Command::Pfl { .. }
            | Command::CueMix { .. }
            | Command::HeadphoneLevel { .. }
            | Command::SplitCue { .. }
            | Command::Output { .. }
            | Command::Outputs { .. }
            | Command::Phones { .. }
            | Command::Record { .. }
            | Command::Quantize { .. }
            | Command::SetGrid { .. }
            | Command::SetVocals { .. }
            | Command::SetStem { .. }
            | Command::SetSample { .. }
            | Command::SetHotCue { .. }
            | Command::Master { .. }
            | Command::SamplerLevel { .. }
            | Command::Mark { .. }
            | Command::Mic { .. }
            | Command::MicInput { .. }
            | Command::Grab { .. }
            | Command::Shutdown
    )
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("session/tests.rs");
}
