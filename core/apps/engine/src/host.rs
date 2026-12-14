//! Everything in the engine process that is not real-time: the socket, loading tracks, choosing
//! devices, recording and logging.
use crate::ffi;
use rtrb::{Consumer, RingBuffer};
use std::{
    collections::{HashMap, HashSet, VecDeque},
    net::Shutdown,
    os::unix::net::{UnixListener, UnixStream},
    path::{Path, PathBuf},
    sync::{
        Arc,
        atomic::Ordering,
        mpsc::{Receiver, RecvTimeoutError, Sender, channel},
    },
    time::{Duration, Instant},
};
use tsjoen_audio_io::{
    ClockOutput, DevicesChanged, MicLink, Output, PhonesLink, Renderer, Shared,
    bridge::bridge,
    devices,
    ffi::{
        DeviceOutput, MicInput, PhonesOutput, Target, Watcher, find, find_input, host_time, set_buffer,
        ticks_per_second,
    },
};
use tsjoen_core::{Command, LoadSample, MicSettings, MixerState, SampleMode, Snapshot, StackAction, snapshot::flags};
use tsjoen_engine::{Audio, Control, Engine, Layer, Record, Sample, SendError, Track};
use tsjoen_ipc::{FromEngine, OutputInfo, PROTOCOL, ToEngine, read_message, shm::SharedSnapshot, write_message};
use tsjoen_media::{PcmReader, PcmWriter, times_not_locked};
use tsjoen_session::{LogWriter, WavWriter};

/// Set logs kept on disk.
const KEEP_LOGS: usize = 50;
/// Said once when macOS would not keep a track in memory.
const NOT_LOCKED: &str =
    "The Mac is short of memory, so a track may stutter when the disk is busy. Close other apps to be safe.";
/// Said when the audio thread did not take a command in time, so it was not carried out.
const BUSY: &str = "The sound did not keep up, so the last action did not happen. Try it again.";
/// Seconds of the master kept for grabbing.
const HISTORY: usize = 16;
/// Scheduled commands go to the engine this long before they are due, so tracks are opened in time.
const REPLAY_AHEAD: f64 = 0.5;

/// How often the host does its chores: locking decoded audio, writing the recording.
const TICK: Duration = Duration::from_millis(10);
/// An engine without an app stops this long after the last sound, also while it records.
const ORPHAN: Duration = Duration::from_secs(60);
/// Core Audio sends changes in bursts; wait for the end of one.
const SETTLE: Duration = Duration::from_millis(40);
/// The set log reaches the disk at least this often.
const FLUSH: Duration = Duration::from_secs(1);
/// An output that renders nothing for this long is started again; after each restart that did
/// not help, it gets twice as long, up to `STALLED_MAX`.
const STALLED: Duration = Duration::from_secs(1);
const STALLED_MAX: Duration = Duration::from_secs(30);
/// An output that does not start is tried again after this long, twice as long each time.
const RETRY: Duration = Duration::from_secs(2);
const RETRY_MAX: Duration = Duration::from_secs(60);
/// Softer than this is silence: -60 dB.
const SILENT: f64 = 0.001;

/// Notices an output that stopped rendering.
struct Stall {
    /// Frames of the last snapshot.
    frames: u64,
    /// Since when they stand still, or since the output (re)started.
    since: Instant,
    limit: Duration,
}

impl Stall {
    fn new(now: Instant) -> Self {
        Self { frames: 0, since: now, limit: STALLED }
    }

    /// An output just started: it gets the whole limit to begin rendering.
    fn started(&mut self, now: Instant) {
        self.since = now;
    }

    /// True when the output should be started again. `frames` is what the engine rendered.
    fn due(&mut self, frames: u64, now: Instant) -> bool {
        if frames != self.frames {
            *self = Self { frames, since: now, limit: STALLED };
            return false;
        }
        if now.duration_since(self.since) <= self.limit {
            return false;
        }
        self.since = now;
        self.limit = (self.limit * 2).min(STALLED_MAX);
        true
    }
}

/// When to try an output again that did not start.
struct Retry {
    at: Option<Instant>,
    wait: Duration,
}

impl Retry {
    fn new() -> Self {
        Self { at: None, wait: RETRY }
    }

    fn failed(&mut self, now: Instant) {
        self.at = Some(now + self.wait);
        self.wait = (self.wait * 2).min(RETRY_MAX);
    }

    /// True once for every failure, when it is time.
    fn due(&mut self, now: Instant) -> bool {
        self.at.take_if(|at| *at <= now).is_some()
    }
}

/// Connections that have not said hello yet.
const MAX_PENDING: usize = 8;

enum Event {
    Client(UnixStream),
    Message(u64, ToEngine),
    Gone(u64),
}

pub struct Host {
    state: MixerState,
    control: Control,
    output: Option<Output>,
    /// The device in use and its rate, to notice real changes.
    current: Option<(String, u32)>,
    info: OutputInfo,
    phones_link: PhonesLink,
    mic_link: MicLink,
    mic: Option<MicInput>,
    /// What the microphone connection was made for, to notice changes.
    mic_for: Option<(String, u32, u32)>,
    phones: Option<PhonesOutput>,
    /// What the headphone connection was made for, to notice changes.
    phones_for: Option<(String, u32, u32, u32)>,
    null: bool,
    snapshot: SharedSnapshot,
    shared: Arc<Shared>,
    tape: Consumer<f32>,
    recorder: Option<(PathBuf, WavWriter)>,
    /// A recording that a new sample rate cut off; it goes on once the output runs.
    cut_off: Option<PathBuf>,
    /// The last seconds of the master, interleaved, for grabbing.
    history: VecDeque<f32>,
    /// Master frames that passed through `history` since the engine started.
    heard: u64,
    log: LogWriter,
    dir: PathBuf,
    loading: Vec<Audio>,
    /// The app, once it said hello.
    client: Option<(u64, UnixStream)>,
    /// Connections that have not said hello yet, such as a second engine checking whether one
    /// already runs.
    pending: HashMap<u64, UnixStream>,
    flushed: Instant,
    /// When the DJ was last told that an action did not happen, so it is said once, not per action.
    told_busy: Option<Instant>,
    /// Whether the DJ was told that macOS would not keep a track in memory. Once is enough.
    told_not_locked: bool,
    stall: Stall,
    retry: Retry,
    /// The last moment there was an app or sound.
    quiet_since: Instant,
    orphan: Duration,
    watcher: Option<Watcher>,
    changes: Receiver<DevicesChanged>,
    _changes_tx: Sender<DevicesChanged>,
    change_at: Option<Instant>,
    running: bool,
    /// A set is being replayed.
    replay_on: bool,
    /// Commands of a replay still to schedule, at output frames of the engine.
    replay: VecDeque<(u64, Command)>,
    /// Scheduled commands not applied yet.
    replaying: HashSet<u64>,
    /// What the DJ plays after taking over, while they are at it.
    take: Option<Vec<(u64, Command)>>,
}

impl Host {
    pub fn new(dir: &Path, null: bool) -> anyhow::Result<Self> {
        let path = SharedSnapshot::path_in(dir);
        let shared = Arc::new(Shared::default());
        let (tx, changes) = channel();
        let watcher = (!null).then(|| Watcher::new(tx.clone(), shared.clone()));
        let target = if null { None } else { find(None).ok() };
        let rate = target.as_ref().map_or(48_000, |t| t.sample_rate);
        let (engine, control) = Engine::new(rate);
        let (tape_tx, tape) = RingBuffer::new(1 << 20);
        let (renderer, phones_link, mic_link) =
            Renderer::new(engine, SharedSnapshot::open(&path)?, tape_tx, shared.clone());
        let mut host = Self {
            state: MixerState::default(),
            control,
            output: None,
            current: None,
            info: OutputInfo::default(),
            phones_link,
            mic_link,
            mic: None,
            mic_for: None,
            phones: None,
            phones_for: None,
            null,
            snapshot: SharedSnapshot::open(&path)?,
            shared,
            tape,
            recorder: None,
            cut_off: None,
            history: VecDeque::with_capacity(48_000 * 2 * HISTORY),
            heard: 0,
            log: LogWriter::start(&dir.join("sessions"), rate, KEEP_LOGS),
            dir: dir.to_path_buf(),
            loading: vec![],
            client: None,
            pending: HashMap::new(),
            flushed: Instant::now(),
            told_busy: None,
            told_not_locked: false,
            stall: Stall::new(Instant::now()),
            retry: Retry::new(),
            quiet_since: Instant::now(),
            orphan: ORPHAN,
            watcher,
            changes,
            _changes_tx: tx,
            change_at: None,
            running: true,
            replay_on: false,
            replay: VecDeque::new(),
            replaying: HashSet::new(),
            take: None,
        };
        host.start_output(Box::new(renderer), target);
        Ok(host)
    }

    pub fn run(mut self, listener: UnixListener) {
        let (tx, rx) = channel();
        let clients = tx.clone();
        std::thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                if clients.send(Event::Client(stream)).is_err() {
                    return;
                }
            }
        });
        let mut next_id = 0;
        while self.running {
            match rx.recv_timeout(TICK) {
                Ok(Event::Client(stream)) => {
                    next_id += 1;
                    self.accept(next_id, stream, &tx);
                }
                // Messages from an app that was replaced by a newer one are ignored.
                Ok(Event::Message(id, m)) if self.client.as_ref().is_some_and(|c| c.0 == id) => self.handle(m),
                Ok(Event::Message(id, hello @ ToEngine::Hello { .. })) if self.pending.contains_key(&id) => {
                    self.take_over(id, hello);
                }
                Ok(Event::Gone(id)) => {
                    self.pending.remove(&id);
                    if self.client.as_ref().is_some_and(|c| c.0 == id) {
                        self.app_gone();
                    }
                }
                Ok(Event::Message(..)) | Err(RecvTimeoutError::Timeout) => {}
                Err(RecvTimeoutError::Disconnected) => return,
            }
            if ffi::terminated() {
                self.running = false;
            }
            self.tick();
        }
        self.stop_recording();
        self.log.flush();
        if let Some(o) = self.output.take() {
            o.stop();
        }
    }

    /// A new connection. It becomes the app once it says hello.
    fn accept(&mut self, id: u64, stream: UnixStream, tx: &Sender<Event>) {
        // Only programs of the same user may steer the engine.
        if !ffi::same_user(&stream) {
            let _ = stream.shutdown(Shutdown::Both);
            return;
        }
        let Ok(mut reader) = stream.try_clone() else {
            return;
        };
        // A stuck app must never block the engine.
        let _ = stream.set_write_timeout(Some(Duration::from_millis(50)));
        if self.pending.len() >= MAX_PENDING
            && let Some(oldest) = self.pending.keys().min().copied()
            && let Some(s) = self.pending.remove(&oldest)
        {
            let _ = s.shutdown(Shutdown::Both);
        }
        self.pending.insert(id, stream);
        let tx = tx.clone();
        std::thread::spawn(move || {
            while let Ok(m) = read_message::<ToEngine>(&mut reader) {
                if tx.send(Event::Message(id, m)).is_err() {
                    return;
                }
            }
            let _ = tx.send(Event::Gone(id));
        });
    }

    /// A connection said hello: it is the app from now on. An app that was connected before
    /// hears that it was replaced, instead of being left talking to nobody.
    fn take_over(&mut self, id: u64, hello: ToEngine) {
        let Some(stream) = self.pending.remove(&id) else { return };
        if let Some((_, mut old)) = self.client.take() {
            let _ = write_message(&mut old, &FromEngine::Replaced);
            let _ = old.shutdown(Shutdown::Both);
        }
        self.mic_off();
        self.client = Some((id, stream));
        self.handle(hello);
        // This app did not start the replay, or lost sight of it.
        self.end_replay();
    }

    fn app_gone(&mut self) {
        self.client = None;
        self.quiet_since = Instant::now();
        self.mic_off();
    }

    /// Without its app nobody could switch the microphone off, and an app that is opened again
    /// shows it off.
    fn mic_off(&mut self) {
        if self.state.mic.on {
            let command = Command::Mic { settings: MicSettings { on: false, ..self.state.mic } };
            self.state.apply(&command);
            self.execute(command);
            self.check_mic();
        }
    }

    /// Says that the audio thread did not take a command, at most every few seconds.
    fn busy(&mut self) {
        if self.told_busy.is_none_or(|t| t.elapsed() >= Duration::from_secs(5)) {
            self.told_busy = Some(Instant::now());
            self.tell(&FromEngine::Problem { message: BUSY.into() });
        }
    }

    fn tell(&mut self, message: &FromEngine) {
        if let Some((_, stream)) = &mut self.client
            && write_message(stream, message).is_err()
        {
            let _ = stream.shutdown(std::net::Shutdown::Both);
        }
    }

    fn handle(&mut self, message: ToEngine) {
        match message {
            ToEngine::Hello { .. } => self.tell(&FromEngine::Hello {
                protocol: PROTOCOL,
                state: Box::new(self.state.clone()),
                output: self.info.clone(),
                devices: devices(),
            }),
            ToEngine::Do(command) => {
                self.state.apply(&command);
                let mic = matches!(command, Command::Mic { .. } | Command::MicInput { .. });
                self.execute(command);
                if mic {
                    self.check_mic();
                }
            }
            ToEngine::Replay { setup, entries, lead_ms } => {
                self.stop_replay();
                self.replay_on = true;
                self.execute(Command::Mark { mark: tsjoen_core::Mark::Replaying { on: true } });
                // A replay only sets the stage: it never records or writes files.
                for c in setup
                    .into_iter()
                    .filter(|c| !matches!(c, Command::Record { .. } | Command::Grab { .. } | Command::Shutdown))
                {
                    self.state.apply(&c);
                    self.execute(c);
                }
                let q = tsjoen_engine::QUANTUM as u64;
                let lead = u64::from(self.info.sample_rate.max(1)) * u64::from(lead_ms) / 1000;
                let base = (self.last().frames + lead).div_ceil(q) * q;
                self.replay = entries.into_iter().map(|(f, c)| (base + f, c)).collect();
                self.tell(&FromEngine::Replaying { base });
            }
            ToEngine::StopReplay { take } => {
                self.stop_replay();
                self.replay_on = false;
                self.execute(Command::Mark { mark: tsjoen_core::Mark::Replaying { on: false } });
                self.take = take.then(Vec::new);
            }
            ToEngine::EndTake => {
                // Commands sent just before may still be on their way back.
                std::thread::sleep(Duration::from_millis(20));
                self.collect_applied();
                let take = self.take.take().unwrap_or_default();
                self.tell(&FromEngine::Take(take));
            }
        }
    }

    /// Writes what the engine applied to the log, and tells the app about replayed commands.
    fn collect_applied(&mut self) {
        let mut replayed = vec![];
        while let Some(a) = self.control.applied() {
            let Some(command) = self.log.applied(a.seq, a.frame) else { continue };
            if self.replaying.remove(&a.seq) {
                self.state.apply(&command);
                replayed.push(command.clone());
            }
            // Notes are not something the DJ played.
            if let Some(take) = self.take.as_mut().filter(|_| !matches!(command, Command::Mark { .. })) {
                take.push((a.frame, command));
            }
        }
        if !replayed.is_empty() {
            self.tell(&FromEngine::Replayed(replayed));
        }
    }

    fn stop_replay(&mut self) {
        self.control.cancel_scheduled();
        // What the engine already applied is part of the set; only the rest is called off.
        self.collect_applied();
        self.log.cancel_scheduled();
        self.replay.clear();
        self.replaying.clear();
    }

    /// Ends a replay or a take from this side, and says so.
    fn end_replay(&mut self) {
        let on = std::mem::take(&mut self.replay_on);
        if self.take.take().is_none() && !on {
            return;
        }
        self.stop_replay();
        if on {
            self.execute(Command::Mark { mark: tsjoen_core::Mark::Replaying { on: false } });
        }
        self.tell(&FromEngine::ReplayStopped);
    }

    /// Schedules the next part of a replay.
    fn feed_replay(&mut self) {
        let horizon = self.last().frames + (f64::from(self.info.sample_rate.max(1)) * REPLAY_AHEAD) as u64;
        while self.replay.front().is_some_and(|(at, _)| *at <= horizon) {
            let Some((at, command)) = self.replay.pop_front() else { return };
            let open = |path: &Path| {
                PcmReader::open(path).ok().map(|f| {
                    f.lock_ready();
                    Audio::File(Arc::new(f))
                })
            };
            let sent = match &command {
                Command::Load { deck, track } => match Track::open(track) {
                    Ok(t) => {
                        self.loading.push(t.audio.clone());
                        self.control.schedule_load(at, *deck, Some(t))
                    }
                    Err(_) => self.control.schedule_load(at, *deck, None),
                },
                Command::SetVocals { deck, track_id, pcm } => match open(pcm) {
                    Some(audio) => {
                        self.loading.push(audio.clone());
                        self.control.schedule_vocals(at, *deck, *track_id, audio)
                    }
                    None => continue,
                },
                Command::SetStem { deck, track_id, stem, pcm } => match open(pcm) {
                    Some(audio) => {
                        self.loading.push(audio.clone());
                        self.control.schedule_stem(at, *deck, *track_id, *stem, audio)
                    }
                    None => continue,
                },
                Command::SetSample { slot, sample: Some(s) } => match open(&s.pcm) {
                    Some(audio) => {
                        let sample = Sample { audio, gain_db: s.gain_db, mode: s.mode, bpm: s.bpm };
                        self.control.schedule_sample(at, *slot, Some(sample))
                    }
                    None => continue,
                },
                c => self.control.schedule(at, c.clone()),
            };
            match sent {
                Ok(seq) => {
                    self.log.scheduled(seq, command);
                    self.replaying.insert(seq);
                }
                Err(SendError::Full) => {
                    // The engine is behind; try again on the next tick.
                    self.replay.push_front((at, command));
                    return;
                }
                Err(SendError::NotRealtime) => {}
            }
        }
    }

    fn execute(&mut self, command: Command) {
        match command {
            Command::Shutdown => self.running = false,
            Command::Output { .. } => self.check_output(true),
            Command::Phones { .. } => self.check_phones(),
            Command::Record { path } => {
                self.stop_recording();
                if let Some(path) = path {
                    if recording_allowed(&path) {
                        self.start_recording(&path);
                    } else {
                        self.tell(&FromEngine::RecordingFailed {
                            message: "A recording can only be a new WAV file in a folder that exists. Choose another \
                                      folder for recordings in Settings."
                                .into(),
                        });
                    }
                }
            }
            Command::Grab { slot, beats, ref pcm } => {
                let done = if self.grab_allowed(pcm) {
                    self.grab(slot, beats, pcm)
                } else {
                    Err("The grab could not be saved.".into())
                };
                // Every grab gets an answer, so the app can free the pad it kept for it.
                if let Err(message) = &done {
                    self.tell(&FromEngine::Problem { message: message.clone() });
                }
                self.tell(&FromEngine::Grabbed { slot, pcm: pcm.clone(), bpm: done.ok() });
            }
            Command::SetVocals { deck, track_id, ref pcm } => match PcmReader::open(pcm) {
                Ok(file) => {
                    file.lock_ready();
                    let audio = Audio::File(Arc::new(file));
                    self.loading.push(audio.clone());
                    if let Ok(seq) = self.control.load_vocals(deck, track_id, audio) {
                        self.log.sent(seq, command);
                    }
                }
                // The track plays on without its voice on a separate button.
                Err(_) => self.tell(&FromEngine::Problem {
                    message: "The voice of this track could not be separated. It plays whole.".into(),
                }),
            },
            Command::SetStem { deck, track_id, stem, ref pcm } => match PcmReader::open(pcm) {
                Ok(file) => {
                    file.lock_ready();
                    let audio = Audio::File(Arc::new(file));
                    self.loading.push(audio.clone());
                    if let Ok(seq) = self.control.load_stem(deck, track_id, stem, audio) {
                        self.log.sent(seq, command);
                    }
                }
                Err(_) => self.tell(&FromEngine::Problem {
                    message: "The drums and bass of this track could not be separated. They stay in the music.".into(),
                }),
            },
            Command::SetSample { slot, sample: Some(ref s) } => match PcmReader::open(&s.pcm) {
                Ok(file) => {
                    file.lock_ready();
                    let audio = Audio::File(Arc::new(file));
                    self.loading.push(audio.clone());
                    let sample = Sample { audio, gain_db: s.gain_db, mode: s.mode, bpm: s.bpm };
                    match self.control.load_sample(slot, Some(sample)) {
                        Ok(seq) => self.log.sent(seq, command),
                        Err(_) => self.busy(),
                    }
                }
                Err(_) => self.tell(&FromEngine::Problem {
                    message: format!(
                        "The sound on sampler pad {} is missing. Put a sound on that pad again.",
                        slot + 1
                    ),
                }),
            },
            // Stack.
            Command::Stack { action: StackAction::Layer { slot, layer: Some(ref l) } } => match PcmReader::open(&l.pcm)
            {
                Ok(file) => {
                    file.lock_ready();
                    let audio = Audio::File(Arc::new(file));
                    self.loading.push(audio.clone());
                    let layer = Layer { audio, beats: l.beats, anchor: l.anchor, from: l.from, record: Record::No };
                    match self.control.load_layer(slot, Some(layer)) {
                        Ok(seq) => self.log.sent(seq, command),
                        Err(_) => self.busy(),
                    }
                }
                Err(_) => {
                    self.tell(&FromEngine::Problem { message: "The loop could not be caught. Try again.".into() });
                }
            },
            // Stack: room for what the microphone or a bounce catches, at the tempo of the stack now.
            Command::Stack {
                action: StackAction::Mic { slot, beats, anchor } | StackAction::Bounce { slot, beats, anchor },
            } => {
                let bounce = matches!(command, Command::Stack { action: StackAction::Bounce { .. } });
                let rate = self.info.sample_rate.max(8000);
                let bpm = self.last().stack_bpm;
                let beats = beats.clamp(0.25, 64.0);
                let frames = (beats * 60.0 / bpm.clamp(20.0, 400.0) * f64::from(rate)).ceil() as usize;
                let audio = Audio::Memory { samples: vec![0.0; frames.max(1) * 2].into(), sample_rate: rate };
                let layer = Layer {
                    audio,
                    beats,
                    anchor,
                    from: anchor + beats,
                    record: if bounce { Record::Stack } else { Record::Mic },
                };
                match self.control.load_layer(slot, Some(layer)) {
                    Ok(seq) => self.log.sent(seq, command),
                    Err(_) => self.busy(),
                }
            }
            Command::Load { deck, ref track } => match Track::open(track) {
                Ok(t) => {
                    self.loading.push(t.audio.clone());
                    match self.control.load(deck, Some(t)) {
                        Ok(seq) => self.log.sent(seq, command),
                        Err(_) => self.tell(&FromEngine::LoadFailed { deck, message: BUSY.into() }),
                    }
                }
                Err(e) => self.tell(&FromEngine::LoadFailed { deck, message: e.to_string() }),
            },
            c => {
                // The queue only fills up when no audio is running; give it a moment.
                for _ in 0..50 {
                    match self.control.send(c.clone()) {
                        Ok(seq) => return self.log.sent(seq, c),
                        Err(SendError::Full) => std::thread::sleep(Duration::from_millis(2)),
                        Err(SendError::NotRealtime) => return,
                    }
                }
                self.busy();
            }
        }
    }

    fn tick(&mut self) {
        if self.flushed.elapsed() >= FLUSH {
            self.log.flush();
            self.flushed = Instant::now();
        }
        self.watch_output();
        self.control.collect();
        self.phones_link.collect();
        self.mic_link.collect();
        self.collect_applied();
        self.feed_replay();
        self.loading.retain(|a| match a {
            // Once nobody else holds the track it was ejected; stop working on it.
            Audio::File(f) => Arc::strong_count(f) > 1 && !f.lock_ready(),
            Audio::Memory { .. } => false,
        });
        if !self.told_not_locked && times_not_locked() > 0 {
            self.told_not_locked = true;
            self.tell(&FromEngine::Problem { message: NOT_LOCKED.into() });
        }
        self.write_tape();

        if self.changes.try_iter().count() > 0 {
            self.change_at = Some(Instant::now());
        }
        if self.change_at.is_some_and(|t| t.elapsed() > SETTLE) {
            self.change_at = None;
            self.check_output(false);
            self.check_phones();
            self.check_mic();
            let list = devices();
            self.tell(&FromEngine::Devices(list));
        }
        if self.client.is_none() {
            let s = self.last();
            let playing = s.decks.iter().any(|d| d.flags & flags::PLAYING != 0);
            if playing || s.master_left.max(s.master_right) > SILENT {
                self.quiet_since = Instant::now();
            } else if self.quiet_since.elapsed() > self.orphan {
                self.running = false;
            }
        }
    }

    fn last(&self) -> Snapshot {
        self.snapshot.read().unwrap_or_default()
    }

    /// The engine renders all the time, also when nothing plays. If it stopped, for example
    /// because the device stopped calling back after the Mac slept, the output starts again.
    fn watch_output(&mut self) {
        let frames = self.last().frames;
        if self.stall.due(frames, Instant::now()) && self.output.is_some() {
            self.check_output(true);
        }
        if self.retry.due(Instant::now()) {
            self.check_output(false);
        }
    }

    /// Whether a grab may be saved at `path`: a new working file inside the app's own folder,
    /// the one that holds the engine's folder.
    fn grab_allowed(&self, path: &Path) -> bool {
        let home = self.dir.parent().and_then(|d| d.canonicalize().ok());
        let folder = path.parent().and_then(|d| d.canonicalize().ok());
        let inside = matches!((home, folder), (Some(h), Some(f)) if f.starts_with(&h));
        inside && path.extension().is_some_and(|e| e == "pcm") && std::fs::symlink_metadata(path).is_err()
    }

    // ---- output --------------------------------------------------------------------------

    /// Moves to the right device if it is not the one in use. `force` also applies a new
    /// buffer size.
    fn check_output(&mut self, force: bool) {
        let target = if self.null { None } else { find(self.state.output.as_deref()).ok() };
        let next = target.as_ref().map(|t| (t.device.uid.clone(), t.sample_rate));
        if next == self.current && !force {
            return;
        }
        let Some(output) = self.output.take() else {
            return;
        };
        let mut renderer = output.stop();
        let rate = target.as_ref().map_or(renderer.sample_rate(), |t| t.sample_rate);
        if rate != renderer.sample_rate() {
            self.rebuild(&mut renderer, rate);
        }
        self.start_output(renderer, target);
        self.check_phones();
        self.check_mic();
        let info = self.info.clone();
        self.tell(&FromEngine::Output(info));
    }

    /// A new sample rate needs new filters everywhere, so this builds a new engine and restores
    /// it the same way as after a crash.
    fn rebuild(&mut self, renderer: &mut Renderer, rate: u32) {
        let last = self.last();
        self.cut_off = self.recorder.as_ref().map(|r| r.0.clone()).or(self.cut_off.take());
        self.stop_recording();
        // What the old engine did belongs in its log, and a replay counts its frames.
        self.collect_applied();
        // The grab memory holds the old rate and counts the old engine's frames: start it over,
        // so a grab never mixes rates and stays on the beat.
        self.write_tape();
        self.history.clear();
        self.heard = 0;
        let (engine, control) = Engine::new(rate);
        self.control = control;
        drop(renderer.replace_engine(engine));
        self.log.flush();
        let from = self.log.started_ms();
        self.log = LogWriter::start(&self.dir.join("sessions"), rate, KEEP_LOGS);
        // The set goes on in the new log; the set list puts the two together.
        if let Some(from_ms) = from {
            self.execute(Command::Mark { mark: tsjoen_core::Mark::Continues { from_ms } });
        }
        self.end_replay();
        let gap = host_time().saturating_sub(last.host_time) as f64 / ticks_per_second();
        for c in self.state.restore_commands(&last, gap.min(5.0)) {
            if !matches!(c, Command::Output { .. } | Command::Phones { .. }) {
                self.execute(c);
            }
        }
    }

    /// Starts, moves or stops the headphones on their own device. The master never notices.
    fn check_phones(&mut self) {
        let wanted = self.state.phones.clone().filter(|_| !self.null);
        let target = wanted
            .and_then(|uid| find(Some(&uid)).ok())
            // Missing, or the same device as the master: then there is nothing to connect.
            .filter(|t| !t.fallback && self.current.as_ref().is_none_or(|c| c.0 != t.device.uid));
        let next = target
            .as_ref()
            .map(|t| (t.device.uid.clone(), t.sample_rate, self.info.sample_rate, self.info.buffer_frames));
        if next == self.phones_for {
            return;
        }
        self.phones_link.set(None);
        self.phones = None;
        self.phones_for = None;
        self.info.phones.clear();
        if let Some(w) = &mut self.watcher {
            w.follow_phones(None);
        }
        if let Some(t) = target {
            let frames = set_buffer(&t, self.info.buffer_frames.max(128));
            let (tx, reader) =
                bridge(self.info.sample_rate, self.info.buffer_frames as usize, t.sample_rate, frames as usize);
            match PhonesOutput::start(&t, reader) {
                Ok(p) => {
                    if let Some(w) = &mut self.watcher {
                        w.follow_phones(Some(&t));
                    }
                    self.phones_link.set(Some(tx));
                    self.phones = Some(p);
                    self.phones_for = next;
                    self.info.phones = t.device.name;
                }
                Err(e) => self.tell(&FromEngine::Problem { message: format!("The headphones can't be used: {e}.") }),
            }
        }
        let info = self.info.clone();
        self.tell(&FromEngine::Output(info));
    }

    /// Reads the microphone while it is on, from the input that was chosen or the default one.
    /// The app switches its microphone button off on a problem that mentions the microphone.
    /// It is only opened while on, so macOS shows that it listens only then.
    fn check_mic(&mut self) {
        let target =
            if self.null || !self.state.mic.on { None } else { find_input(self.state.mic_input.as_deref()).ok() };
        let next = target.as_ref().map(|t| (t.device.uid.clone(), t.sample_rate, self.info.sample_rate));
        if next == self.mic_for {
            return;
        }
        self.mic_link.set(None);
        self.mic = None;
        self.mic_for = None;
        self.info.mic.clear();
        if let Some(w) = &mut self.watcher {
            w.follow_mic(None);
        }
        if let Some(t) = target {
            let frames = set_buffer(&t, 128);
            let (writer, reader) =
                bridge(t.sample_rate, frames as usize, self.info.sample_rate, self.info.buffer_frames as usize);
            match MicInput::start(&t, writer) {
                Ok(m) => {
                    if let Some(w) = &mut self.watcher {
                        w.follow_mic(Some(&t));
                    }
                    self.mic_link.set(Some(reader));
                    self.mic = Some(m);
                    self.mic_for = next;
                    self.info.mic = t.device.name;
                }
                Err(_) => self.tell(&FromEngine::Problem {
                    message: "The microphone can't be opened. Check System Settings › Privacy & Security › Microphone."
                        .into(),
                }),
            }
        } else if self.state.mic.on && !self.null {
            self.tell(&FromEngine::Problem {
                message: "There is no microphone. Connect one and switch the microphone on again.".into(),
            });
        }
        let info = self.info.clone();
        self.tell(&FromEngine::Output(info));
    }

    fn start_output(&mut self, renderer: Box<Renderer>, target: Option<Target>) {
        self.start_device(renderer, target);
        if let Some(old) = self.cut_off.take() {
            self.continue_recording(&old);
        }
    }

    fn start_device(&mut self, renderer: Box<Renderer>, target: Option<Target>) {
        // A device can take a while to start calling back, Bluetooth over a second.
        self.stall.started(Instant::now());
        let frames = self.state.buffer_frames;
        if let Some(w) = &mut self.watcher {
            w.follow(target.as_ref());
        }
        self.current = target.as_ref().map(|t| (t.device.uid.clone(), t.sample_rate));
        let renderer = match target {
            None => renderer,
            Some(t) => match DeviceOutput::start(&t, renderer, frames) {
                Ok(d) => {
                    self.info = OutputInfo {
                        name: t.device.name,
                        channels: t.device.channels,
                        sample_rate: t.sample_rate,
                        buffer_frames: d.buffer_frames,
                        fallback: t.fallback,
                        phones: self.info.phones.clone(),
                        mic: self.info.mic.clone(),
                    };
                    self.output = Some(Output::Device(d));
                    self.retry = Retry::new();
                    return;
                }
                Err((_, renderer)) => {
                    self.current = None;
                    self.retry.failed(Instant::now());
                    renderer
                }
            },
        };
        self.info = OutputInfo {
            sample_rate: renderer.sample_rate(),
            buffer_frames: frames,
            channels: 2,
            fallback: !self.null,
            ..OutputInfo::default()
        };
        self.output = Some(Output::Clock(ClockOutput::start(renderer, frames)));
    }

    // ---- recording -----------------------------------------------------------------------

    fn start_recording(&mut self, path: &Path) {
        // What came before the button was pressed only goes to the grab memory.
        self.write_tape();
        match WavWriter::create(path, self.info.sample_rate) {
            Ok(w) => {
                self.recorder = Some((path.to_path_buf(), w));
                self.shared.recorded.store(0, Ordering::Relaxed);
                self.shared.recording.store(true, Ordering::Release);
            }
            Err(e) => {
                self.tell(&FromEngine::RecordingFailed {
                    message: format!("The recording could not be started: {e}."),
                });
            }
        }
    }

    /// Goes on with the recording of `old` in a new file next to it.
    fn continue_recording(&mut self, old: &Path) {
        let path = next_part(old);
        if recording_allowed(&path) {
            self.start_recording(&path);
            if self.recorder.is_some() {
                self.tell(&FromEngine::RecordingContinues { path });
            }
        } else {
            self.tell(&FromEngine::RecordingFailed {
                message: "The recording stopped when the audio device changed, because its folder is gone. Choose \
                          another folder for recordings in Settings."
                    .into(),
            });
        }
    }

    /// Puts the last `beats` of the master on a sampler pad, cut on the beat. Returns its tempo
    /// in BPM, or what went wrong in words for the DJ.
    fn grab(&mut self, slot: u8, beats: f32, pcm: &Path) -> Result<f64, String> {
        let s = self.last();
        let Some(bpm) =
            s.decks.iter().find(|d| d.flags & flags::LEADER != 0 && d.flags & flags::PLAYING != 0).map(|d| d.bpm)
        else {
            return Err("Nothing plays in time, so there is no beat to grab.".into());
        };
        self.write_tape();
        let rate = f64::from(self.info.sample_rate.max(8000));
        let per_beat = rate * 60.0 / bpm.max(20.0);
        // Where the beat is at the newest frame kept, and the last beat before it.
        let beat = s.beat + (self.heard as f64 - s.frames as f64) / per_beat;
        let end = self.heard as f64 - beat.rem_euclid(1.0) * per_beat;
        let start = end - f64::from(beats.clamp(0.25, 16.0)) * per_beat;
        let oldest = self.heard - (self.history.len() / 2) as u64;
        if start < oldest as f64 || end <= start {
            return Err("That is longer ago than the sampler remembers.".into());
        }
        let (from, to) = ((start as u64 - oldest) as usize, (end as u64 - oldest) as usize);
        let samples: Vec<f32> = self.history.range(from * 2..to * 2).copied().collect();
        match PcmWriter::create(pcm, self.info.sample_rate, to - from) {
            Ok(mut w) => {
                w.write(&samples);
                w.finish();
            }
            Err(e) => return Err(format!("The grab could not be saved: {e}.")),
        }
        let sample = LoadSample { pcm: pcm.to_path_buf(), gain_db: 0.0, mode: SampleMode::Loop, bpm: Some(bpm) };
        let command = Command::SetSample { slot, sample: Some(Box::new(sample)) };
        self.state.apply(&command);
        self.execute(command);
        Ok(bpm)
    }

    fn stop_recording(&mut self) {
        if self.shared.recording.swap(false, Ordering::AcqRel) {
            self.write_tape();
        }
        self.shared.recorded.store(0, Ordering::Relaxed);
        self.recorder = None;
    }

    fn write_tape(&mut self) {
        let n = self.tape.slots();
        let Ok(chunk) = self.tape.read_chunk(n) else {
            return;
        };
        let (a, b) = chunk.as_slices();
        let keep = self.info.sample_rate.max(8000) as usize * 2 * HISTORY;
        self.history.extend(a.iter().chain(b));
        self.heard += (n / 2) as u64;
        let extra = self.history.len().saturating_sub(keep);
        self.history.drain(..extra);
        let Some((_, w)) = &mut self.recorder else {
            chunk.commit_all();
            return;
        };
        if let Err(e) = w.write(chunk.into_iter()) {
            self.shared.recording.store(false, Ordering::Release);
            self.shared.recorded.store(0, Ordering::Relaxed);
            self.recorder = None;
            self.tell(&FromEngine::RecordingFailed {
                message: format!("Recording stopped, the file could not be written: {e}."),
            });
        }
    }
}

/// Whether a recording may be written at `path`: a new `.wav` file in a folder that exists.
/// The engine does not know which folder the DJ chose for recordings, so it never makes a folder
/// and never writes over a file.
fn recording_allowed(path: &Path) -> bool {
    path.is_absolute()
        && path.extension().is_some_and(|e| e.eq_ignore_ascii_case("wav"))
        && path.parent().is_some_and(Path::is_dir)
        && std::fs::symlink_metadata(path).is_err()
}

/// "Set.wav" becomes "Set part 2.wav", "Set part 2.wav" becomes "Set part 3.wav", skipping names
/// in use. The app names the parts after an engine restart the same way.
fn next_part(path: &Path) -> PathBuf {
    let stem = path.file_stem().unwrap_or_default().to_string_lossy();
    let numbered = stem.rsplit_once(" part ").and_then(|(base, n)| {
        let digits = !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit());
        Some((base, n.parse::<u32>().ok().filter(|_| digits)?.saturating_add(1)))
    });
    let (base, mut part) = numbered.unwrap_or((&stem, 2));
    loop {
        let next = path.with_file_name(format!("{base} part {part}.wav"));
        if part == u32::MAX || std::fs::symlink_metadata(&next).is_err() {
            return next;
        }
        part += 1;
    }
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("host/tests.rs");
}
