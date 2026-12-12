//! The session log: every command with the output frame at which it took effect. Because the
//! engine is deterministic, this is enough to render the set again.
//!
//! Format: the line `tsjoen-log 1 <sample rate>`, then length-prefixed postcard records of
//! `(frame, Command)`. The file is named after the moment the engine started, in Unix
//! milliseconds.
use crate::{Result, SessionError};
use std::{
    collections::{HashMap, VecDeque},
    fs::File,
    io::{BufWriter, Write},
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};
use tsjoen_core::{Command, Mark};
use tsjoen_engine::QUANTUM;

const MAGIC: &str = "tsjoen-log 1 ";

/// One command and the output frame at which it took effect.
#[derive(Debug, Clone, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct Entry {
    /// Output frames since the engine started.
    pub frame: u64,
    pub command: Command,
}

/// A whole log.
#[derive(Debug, Clone, PartialEq)]
pub struct Log {
    /// Output sample rate in Hz.
    pub sample_rate: u32,
    /// When the engine started, Unix milliseconds; 0 if unknown.
    pub started_ms: u64,
    pub entries: Vec<Entry>,
}

impl Log {
    /// Reads a log. A log that was cut off, because the engine was killed, is read up to the cut.
    pub fn read(path: &Path) -> Result<Self> {
        let bytes = std::fs::read(path)?;
        let started_ms = path.file_stem().and_then(|s| s.to_str()?.parse().ok()).unwrap_or(0);
        Self::parse(&bytes, started_ms)
    }

    pub fn parse(bytes: &[u8], started_ms: u64) -> Result<Self> {
        let end = bytes.iter().position(|b| *b == b'\n').ok_or(SessionError::NotALog)?;
        let header = std::str::from_utf8(&bytes[..end]).map_err(|_| SessionError::NotALog)?;
        // Logs from before the app had its current name start with that name instead.
        let rest = header.split_once("-log 1 ").filter(|(name, _)| !name.is_empty() && name.len() < 20).map(|(_, r)| r);
        let sample_rate = rest.and_then(|r| r.trim().parse().ok()).ok_or(SessionError::NotALog)?;
        let mut entries = vec![];
        let mut rest = &bytes[end + 1..];
        while let Some((len, body)) = rest.split_first_chunk::<4>() {
            let len = u32::from_le_bytes(*len) as usize;
            let Some(record) = body.get(..len) else { break };
            // An unknown command, from a newer version, ends what can be understood.
            let Ok((frame, command)) = postcard::from_bytes::<(u64, Command)>(record) else { break };
            entries.push(Entry { frame, command });
            rest = &body[len..];
        }
        Ok(Self { sample_rate, started_ms, entries })
    }

    /// Writes a complete log, for example an edited set.
    pub fn write(&self, path: &Path) -> Result<()> {
        let mut f = BufWriter::new(File::create(path)?);
        f.write_all(self.to_bytes().as_slice())?;
        f.flush()?;
        Ok(())
    }

    pub fn to_bytes(&self) -> Vec<u8> {
        let mut out = format!("{MAGIC}{}\n", self.sample_rate).into_bytes();
        for e in &self.entries {
            push(&mut out, e.frame, &e.command);
        }
        out
    }

    /// Length in output frames, up to the last command.
    pub fn frames(&self) -> u64 {
        self.entries.last().map_or(0, |e| e.frame)
    }

    /// When the log goes on with the set of another one, that log's `started_ms`.
    pub fn continues(&self) -> Option<u64> {
        match self.entries.first()?.command {
            Command::Mark { mark: Mark::Continues { from_ms } } => Some(from_ms),
            _ => None,
        }
    }

    /// Reads a whole set: this log and, from the same folder, the logs that go on with it after
    /// the engine moved to another sample rate, as one log at this log's rate.
    pub fn read_set(path: &Path) -> Result<Self> {
        let mut set = Self::read(path)?;
        let Some(dir) = path.parent() else { return Ok(set) };
        let mut last_ms = set.started_ms;
        loop {
            let mut later: Vec<(u64, PathBuf)> = std::fs::read_dir(dir)?
                .filter_map(|e| Some(e.ok()?.path()))
                .filter(|p| p.extension().is_some_and(|x| x == "tsjlog"))
                .filter_map(|p| Some((p.file_stem()?.to_str()?.parse().ok()?, p)))
                .filter(|(ms, _)| *ms > last_ms)
                .collect();
            later.sort();
            let Some(next) =
                later.into_iter().find_map(|(_, p)| Self::read(&p).ok().filter(|l| l.continues() == Some(last_ms)))
            else {
                return Ok(set);
            };
            last_ms = next.started_ms;
            set.append(&next);
        }
    }

    /// Adds a log that goes on with this set, converting its frames to this log's rate and
    /// placing it by the time it started. Frames stay on quantum boundaries.
    fn append(&mut self, next: &Self) {
        let q = QUANTUM as u64;
        let rate = f64::from(self.sample_rate.max(1));
        let ratio = rate / f64::from(next.sample_rate.max(1));
        let since = next.started_ms.saturating_sub(self.started_ms) as f64 / 1000.0;
        let offset = ((since * rate) as u64).max(self.frames()).div_ceil(q) * q;
        for e in next.entries.iter().skip(1) {
            let frame = offset + ((e.frame as f64 * ratio / q as f64).round() as u64) * q;
            self.entries.push(Entry { frame, command: e.command.clone() });
        }
    }
}

fn push(out: &mut Vec<u8>, frame: u64, command: &Command) {
    if let Ok(body) = postcard::to_stdvec(&(frame, command)) {
        out.extend((body.len() as u32).to_le_bytes());
        out.extend(body);
    }
}

/// Removes all but the newest `keep` sets in `dir`. A set is its first log and the logs that
/// continue it; they go or stay together. Sets that were edited (a `.tsjset` next to the first
/// log) always stay and do not count. A continuation whose first log is already gone, from
/// before sets were kept together, counts as a set of its own.
fn prune(dir: &Path, keep: usize) -> std::io::Result<()> {
    let mut logs: Vec<(u64, PathBuf)> = std::fs::read_dir(dir)?
        .filter_map(|e| Some(e.ok()?.path()))
        .filter(|p| p.extension().is_some_and(|x| x == "tsjlog"))
        .filter_map(|p| Some((p.file_stem()?.to_str()?.parse().ok()?, p)))
        .collect();
    logs.sort();
    // Sets in order of their first log, each with its files; `head` finds a log's set.
    let mut sets: Vec<(PathBuf, Vec<PathBuf>)> = vec![];
    let mut head: HashMap<u64, usize> = HashMap::new();
    for (ms, path) in logs {
        let set = continues(&path).and_then(|from| head.get(&from).copied()).unwrap_or_else(|| {
            sets.push((path.clone(), vec![]));
            sets.len() - 1
        });
        sets[set].1.push(path);
        head.insert(ms, set);
    }
    let unprotected = sets.iter().rev().filter(|(first, _)| !first.with_extension("tsjset").exists());
    for (_, files) in unprotected.skip(keep) {
        for f in files {
            let _ = std::fs::remove_file(f);
        }
    }
    Ok(())
}

/// The `started_ms` of the log that the log at `path` continues, reading only its first entry.
pub fn continues(path: &Path) -> Option<u64> {
    let mut head = vec![0; 4096];
    let n = std::io::Read::read(&mut File::open(path).ok()?, &mut head).ok()?;
    head.truncate(n);
    Log::parse(&head, 0).ok()?.continues()
}

/// Writes the log of a running engine. A disk problem only costs the log, never the music.
pub struct LogWriter {
    file: Option<BufWriter<File>>,
    path: Option<PathBuf>,
    /// Commands sent to the engine and not confirmed yet: sequence number, whether it was
    /// scheduled for a frame, and the command.
    waiting: VecDeque<(u64, bool, Command)>,
}

/// Commands that can wait for confirmation at once; far more than a replay keeps in flight.
const MAX_WAITING: usize = 1 << 16;

impl LogWriter {
    /// Starts a new log in `dir` and keeps the newest `keep` logs.
    pub fn start(dir: &Path, sample_rate: u32, keep: usize) -> Self {
        let ms = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_millis();
        let path = dir.join(format!("{ms}.tsjlog"));
        let open = || -> std::io::Result<BufWriter<File>> {
            std::fs::create_dir_all(dir)?;
            prune(dir, keep.saturating_sub(1))?;
            let mut f = BufWriter::new(File::create(&path)?);
            writeln!(f, "{MAGIC}{sample_rate}")?;
            Ok(f)
        };
        let file = open().ok();
        Self { path: file.as_ref().map(|_| path), file, waiting: VecDeque::new() }
    }

    /// The file being written, if it could be opened.
    pub fn path(&self) -> Option<&Path> {
        self.path.as_deref()
    }

    /// When the engine started this log, Unix milliseconds, as in its file name.
    pub fn started_ms(&self) -> Option<u64> {
        self.path.as_deref()?.file_stem()?.to_str()?.parse().ok()
    }

    /// Remembers a command until the engine confirms it with its sequence number.
    pub fn sent(&mut self, seq: u64, command: Command) {
        self.wait(seq, false, command);
    }

    /// Like `sent`, for a command scheduled at a later frame. Scheduled commands take effect in
    /// their own order, after commands that were sent later but take effect at once.
    pub fn scheduled(&mut self, seq: u64, command: Command) {
        self.wait(seq, true, command);
    }

    fn wait(&mut self, seq: u64, scheduled: bool, command: Command) {
        if self.waiting.len() >= MAX_WAITING {
            self.waiting.pop_front();
        }
        self.waiting.push_back((seq, scheduled, command));
    }

    /// Scheduled commands that were called off will never be confirmed.
    pub fn cancel_scheduled(&mut self) {
        self.waiting.retain(|(_, scheduled, _)| !scheduled);
    }

    /// The engine applied command `seq` at output frame `frame`. Returns that command.
    pub fn applied(&mut self, seq: u64, frame: u64) -> Option<Command> {
        let i = self.waiting.iter().position(|(s, ..)| *s == seq)?;
        let (_, scheduled, command) = self.waiting.remove(i)?;
        // Of the same kind, the engine takes commands in order: earlier ones it never confirmed
        // were lost.
        self.waiting.retain(|(s, kind, _)| *kind != scheduled || *s > seq);
        if let Some(f) = &mut self.file {
            let mut record = vec![];
            push(&mut record, frame, &command);
            if f.write_all(&record).is_err() {
                self.file = None;
            }
        }
        Some(command)
    }

    pub fn flush(&mut self) {
        if let Some(f) = &mut self.file {
            let _ = f.flush();
        }
    }
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("log/tests.rs");
}
