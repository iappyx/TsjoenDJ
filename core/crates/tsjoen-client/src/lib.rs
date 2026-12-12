//! The app's side of the engine: starts it, talks to it, and brings it back after a crash.
use std::{
    collections::VecDeque,
    io,
    os::unix::{net::UnixStream, process::CommandExt},
    path::{Path, PathBuf},
    process::{Child, Stdio},
    sync::{
        Arc, Mutex, MutexGuard, PoisonError,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};
use tsjoen_audio_io::ffi::{host_time, ticks_per_second};
use tsjoen_core::{Command, MixerState, Snapshot};
use tsjoen_ipc::{
    Device, FromEngine, OutputInfo, PROTOCOL, ToEngine, read_message, shm::SharedSnapshot, write_message,
};

#[derive(Debug, Clone)]
pub enum Event {
    /// Connected. `restored` is true after an engine crash, and the state is what is playing now.
    Connected {
        state: Box<MixerState>,
        restored: bool,
    },
    /// The connection is gone; the client is already working on it.
    Lost,
    Output(OutputInfo),
    Devices(Vec<Device>),
    Problem(String),
    /// A replay starts at this output frame of the engine.
    Replaying(u64),
    /// Commands of a replay took effect; the state already includes them.
    Replayed(Vec<Command>),
    /// What the DJ played during a take, with the engine frame of each command.
    Take(Vec<(u64, Command)>),
    /// The answer to a grab onto sampler pad `slot`, saved as `pcm`: a loop at `bpm`, or
    /// `None` when it failed (a `Problem` says why).
    Grabbed {
        slot: u8,
        pcm: PathBuf,
        bpm: Option<f64>,
    },
    /// The recording goes on in this new file, because the output moved to another sample rate.
    RecordingContinues(PathBuf),
    /// The engine stopped a replay or a take by itself.
    ReplayStopped,
}

pub struct Client {
    engine: PathBuf,
    dir: PathBuf,
    null: bool,
    stream: Mutex<Option<UnixStream>>,
    state: Mutex<MixerState>,
    /// Presses (play, cue, hot cue…) made while the engine was being restarted, with when.
    pressed: Mutex<VecDeque<(Instant, Command)>>,
    snapshot: SharedSnapshot,
    closing: AtomicBool,
}

/// An engine that is gone again this soon after connecting did not really start.
const QUICK_DEATH: Duration = Duration::from_secs(5);
/// After this many engines in a row that died quickly, the decks are restored empty: a track
/// or a position may be what makes the engine fail.
const SAFE_AFTER: u32 = 3;
/// Presses kept while the engine is away, and for how long they still make sense.
const MAX_PRESSED: usize = 32;
const PRESSED_FOR: Duration = Duration::from_secs(2);

/// Commands that act once instead of setting something the state remembers. Pressed while the
/// engine is away, they are sent once it is back, so the press is not lost.
fn is_press(c: &Command) -> bool {
    matches!(
        c,
        Command::Play { .. }
            | Command::Cue { .. }
            | Command::Seek { .. }
            | Command::BeatJump { .. }
            | Command::HotCue { .. }
            | Command::Loop { .. }
            | Command::LoopScale { .. }
            | Command::LoopRoll { .. }
            | Command::Slice { .. }
            | Command::Move { .. }
            | Command::Sample { .. }
            | Command::StopSamples
    )
}

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Client {
    /// Connects to a running engine or starts one, and keeps doing so until `close` or `quit`.
    /// `on_event` runs on a background thread.
    pub fn start(
        engine: &Path,
        dir: &Path,
        null: bool,
        on_event: impl Fn(Event) + Send + 'static,
    ) -> io::Result<Arc<Self>> {
        std::fs::create_dir_all(dir)?;
        let client = Arc::new(Self {
            engine: engine.to_path_buf(),
            dir: dir.to_path_buf(),
            null,
            stream: Mutex::new(None),
            state: Mutex::new(MixerState::default()),
            pressed: Mutex::new(VecDeque::new()),
            snapshot: SharedSnapshot::open(&SharedSnapshot::path_in(dir))?,
            closing: AtomicBool::new(false),
        });
        let c = client.clone();
        std::thread::spawn(move || c.supervise(&on_event));
        Ok(client)
    }

    /// Sends a command. While the engine is being restarted, settings are remembered and
    /// applied as soon as it is back, and presses of the last two seconds are sent then.
    pub fn send(&self, command: Command) {
        let mut state = lock(&self.state);
        state.apply(&command);
        // The state lock is held while writing, so a restore never misses a command.
        match &mut *lock(&self.stream) {
            Some(s) => {
                let _ = write_message(s, &ToEngine::Do(command));
            }
            None if is_press(&command) => {
                let mut pressed = lock(&self.pressed);
                if pressed.len() >= MAX_PRESSED {
                    pressed.pop_front();
                }
                pressed.push_back((Instant::now(), command));
            }
            None => {}
        }
        drop(state);
    }

    /// Replays a set; see `ToEngine::Replay`. The setup counts as sent.
    pub fn replay(&self, setup: Vec<Command>, entries: Vec<(u64, Command)>, lead_ms: u32) {
        let mut state = lock(&self.state);
        for c in &setup {
            state.apply(c);
        }
        if let Some(s) = &mut *lock(&self.stream) {
            let _ = write_message(s, &ToEngine::Replay { setup, entries, lead_ms });
        }
        drop(state);
    }

    /// Stops a replay; with `take`, the engine keeps what is played next until `end_take`.
    pub fn stop_replay(&self, take: bool) {
        if let Some(s) = &mut *lock(&self.stream) {
            let _ = write_message(s, &ToEngine::StopReplay { take });
        }
    }

    pub fn end_take(&self) {
        if let Some(s) = &mut *lock(&self.stream) {
            let _ = write_message(s, &ToEngine::EndTake);
        }
    }

    pub fn state(&self) -> MixerState {
        lock(&self.state).clone()
    }

    /// Latest engine state. Cheap enough to call every frame.
    pub fn snapshot(&self) -> Option<Snapshot> {
        self.snapshot.read()
    }

    /// Disconnects but leaves the engine playing.
    pub fn close(&self) {
        self.closing.store(true, Ordering::Release);
        if let Some(s) = lock(&self.stream).take() {
            let _ = s.shutdown(std::net::Shutdown::Both);
        }
    }

    /// Stops the engine and disconnects.
    pub fn quit(&self) {
        self.closing.store(true, Ordering::Release);
        self.send(Command::Shutdown);
    }

    fn supervise(&self, on_event: &dyn Fn(Event)) {
        let mut child: Option<Child> = None;
        let mut known = false;
        let mut failures = 0u32;
        // Engines in a row that died during or right after their start.
        let mut quick = 0u32;
        let does_not_start = "The audio engine does not start. Reinstalling Tsjoen DJ usually fixes this.";
        while !self.closing.load(Ordering::Acquire) {
            if quick > 1 {
                // A single crash is restored at once; an engine that keeps failing is not
                // restarted in a tight loop.
                std::thread::sleep(Duration::from_millis(250 * u64::from(quick.min(12) - 1)));
            }
            // Read this before a new engine overwrites it.
            let last = self.snapshot.read().unwrap_or_default();
            let Ok((mut reader, started)) = self.connect(&mut child) else {
                failures += 1;
                if failures == 3 {
                    on_event(Event::Problem(does_not_start.into()));
                }
                std::thread::sleep(Duration::from_millis(200 * u64::from(failures.min(10))));
                continue;
            };
            failures = 0;
            let connected_at = Instant::now();
            let Some((restored, output, devices)) = self.greet(&mut reader, &last, known, quick >= SAFE_AFTER) else {
                // A connection to an engine that was still going away is not counted.
                quick += u32::from(started);
                continue;
            };
            if quick == SAFE_AFTER {
                on_event(Event::Problem(does_not_start.into()));
            }
            known = true;
            on_event(Event::Connected { state: Box::new(self.state()), restored });
            on_event(Event::Output(output));
            on_event(Event::Devices(devices));
            while let Ok(m) = read_message::<FromEngine>(&mut reader) {
                match m {
                    FromEngine::Hello { .. } => {}
                    FromEngine::Output(o) => on_event(Event::Output(o)),
                    FromEngine::Devices(d) => on_event(Event::Devices(d)),
                    FromEngine::Replaying { base } => on_event(Event::Replaying(base)),
                    FromEngine::Replayed(commands) => {
                        let mut state = lock(&self.state);
                        for c in &commands {
                            state.apply(c);
                        }
                        drop(state);
                        on_event(Event::Replayed(commands));
                    }
                    FromEngine::RecordingContinues { path } => on_event(Event::RecordingContinues(path)),
                    FromEngine::ReplayStopped => on_event(Event::ReplayStopped),
                    FromEngine::Take(entries) => on_event(Event::Take(entries)),
                    FromEngine::Grabbed { slot, pcm, bpm } => on_event(Event::Grabbed { slot, pcm, bpm }),
                    FromEngine::Replaced => {
                        // Another window of the app took over the engine; taking it back would
                        // start a tug of war.
                        self.closing.store(true, Ordering::Release);
                        on_event(Event::Problem(
                            "Another Tsjoen DJ took over the audio engine. Quit this one and use that one.".into(),
                        ));
                    }
                    FromEngine::LoadFailed { message, .. }
                    | FromEngine::RecordingFailed { message }
                    | FromEngine::Problem { message } => {
                        on_event(Event::Problem(message));
                    }
                }
            }
            lock(&self.stream).take();
            quick = if connected_at.elapsed() < QUICK_DEATH { quick + 1 } else { 0 };
            if !self.closing.load(Ordering::Acquire) {
                on_event(Event::Lost);
            }
        }
        if let Some(mut c) = child {
            // Collects the exit status if the engine stopped; does not wait for it otherwise.
            let _ = c.try_wait();
        }
    }

    /// Connects to the engine, starting one if none answers. Also says whether it started one.
    fn connect(&self, child: &mut Option<Child>) -> io::Result<(UnixStream, bool)> {
        let socket = self.dir.join("engine.sock");
        if let Ok(s) = UnixStream::connect(&socket) {
            return Ok((s, false));
        }
        if let Some(mut c) = child.take() {
            let _ = c.kill();
            let _ = c.wait();
        }
        let mut cmd = std::process::Command::new(&self.engine);
        cmd.arg("--dir").arg(&self.dir).stdin(Stdio::null()).stdout(Stdio::null()).process_group(0);
        if self.null {
            cmd.arg("--null");
        }
        *child = Some(cmd.spawn()?);
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            match UnixStream::connect(&socket) {
                Ok(s) => return Ok((s, true)),
                Err(e) if Instant::now() > deadline => return Err(e),
                Err(_) => std::thread::sleep(Duration::from_millis(2)),
            }
        }
    }

    /// Exchanges greetings and settles who knows best: a running engine after an app restart,
    /// or this client after an engine restart. `safe` restores the decks empty, for an engine
    /// that kept failing.
    fn greet(
        &self,
        reader: &mut UnixStream,
        last: &Snapshot,
        known: bool,
        safe: bool,
    ) -> Option<(bool, OutputInfo, Vec<Device>)> {
        let mut writer = reader.try_clone().ok()?;
        write_message(&mut writer, &ToEngine::Hello { protocol: PROTOCOL }).ok()?;
        let hello = read_message::<FromEngine>(reader);
        let Ok(FromEngine::Hello { protocol: PROTOCOL, state: theirs, output, devices }) = hello else {
            // Another version of Tsjoen DJ is still running its engine. Replace it.
            let _ = write_message(&mut writer, &ToEngine::Do(Command::Shutdown));
            std::thread::sleep(Duration::from_millis(100));
            return None;
        };
        let mut state = lock(&self.state);
        let fresh = *theirs == MixerState::default();
        let restored = known && fresh;
        if restored && safe {
            for deck in &mut state.decks {
                deck.track = None;
                deck.vocals = None;
            }
        }
        if restored {
            let gap = host_time().saturating_sub(last.host_time) as f64 / ticks_per_second();
            for c in state.restore_commands(last, gap.min(10.0)) {
                write_message(&mut writer, &ToEngine::Do(c)).ok()?;
            }
        } else if fresh {
            // First start: pass on whatever was set while the engine was starting.
            for c in state.to_commands() {
                write_message(&mut writer, &ToEngine::Do(c)).ok()?;
            }
        } else {
            *state = *theirs;
        }
        // Presses made while the engine was away, if they are recent enough to still mean it.
        for (at, c) in std::mem::take(&mut *lock(&self.pressed)) {
            if at.elapsed() < PRESSED_FOR && !safe {
                write_message(&mut writer, &ToEngine::Do(c)).ok()?;
            }
        }
        *lock(&self.stream) = Some(writer);
        Some((restored, output, devices))
    }
}
