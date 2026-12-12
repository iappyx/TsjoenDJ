//! Changes to a set. The log of the night is never touched: a version is the original with a
//! list of edits applied, so the original is always one step away and every edit can be undone.
use crate::{Entry, Log, Result, SessionError};
use serde::{Deserialize, Serialize};
use std::path::Path;
use tsjoen_engine::QUANTUM;

/// Identifies a command across edits: its place in the original log, or a number above those
/// for commands that edits added.
pub type Id = u32;

/// One change.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub enum Edit {
    /// Leaves commands out.
    Remove(Vec<Id>),
    /// Adds commands; they take effect after commands at the same frame.
    Insert(Vec<Entry>),
    /// Moves commands in time by output frames.
    Move { ids: Vec<Id>, by: i64 },
    /// Puts other commands in place of everything from `from` up to `to`, in output frames.
    Replace { from: u64, to: u64, with: Vec<Entry> },
    /// Takes out the time from `from` to `to` and everything in it; later commands come earlier.
    Cut { from: u64, to: u64 },
    /// Takes out the time from `from` to `to`, such as a silence; what was done in it is done at
    /// once, at `from`.
    Squeeze { from: u64, to: u64 },
}

/// An edit with the words that describe it, for the undo menu.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Step {
    pub label: String,
    pub edit: Edit,
}

/// The edits of a set, with undo and redo.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct Edits {
    steps: Vec<Step>,
    /// Steps in force; the rest can be redone.
    done: usize,
}

const MAGIC: &[u8] = b"tsjoen-edits 1\n";

impl Edits {
    pub fn read(path: &Path) -> Result<Self> {
        match std::fs::read(path) {
            Ok(bytes) => {
                let body = bytes.strip_prefix(MAGIC).ok_or(SessionError::NotALog)?;
                let mut edits: Self = postcard::from_bytes(body).map_err(|_| SessionError::NotALog)?;
                // A damaged file must not claim more steps than it has.
                edits.done = edits.done.min(edits.steps.len());
                Ok(edits)
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Self::default()),
            Err(e) => Err(e.into()),
        }
    }

    pub fn write(&self, path: &Path) -> Result<()> {
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir)?;
        }
        let mut bytes = MAGIC.to_vec();
        bytes.extend(postcard::to_stdvec(self).map_err(|_| SessionError::NotALog)?);
        // Written next to it first, so a crash never leaves half a file.
        let part = path.with_extension("part");
        std::fs::write(&part, bytes)?;
        std::fs::rename(part, path)?;
        Ok(())
    }

    pub fn push(&mut self, label: impl Into<String>, edit: Edit) {
        self.steps.truncate(self.done);
        self.steps.push(Step { label: label.into(), edit });
        self.done += 1;
    }

    /// Takes back the last edit and returns its label.
    pub fn undo(&mut self) -> Option<&str> {
        self.done = self.done.checked_sub(1)?;
        Some(&self.steps[self.done].label)
    }

    pub fn redo(&mut self) -> Option<&str> {
        let step = self.steps.get(self.done)?;
        self.done += 1;
        Some(&step.label)
    }

    /// Labels of what undo and redo would do.
    pub fn next_undo(&self) -> Option<&str> {
        self.done.checked_sub(1).map(|i| self.steps[i].label.as_str())
    }

    pub fn next_redo(&self) -> Option<&str> {
        self.steps.get(self.done).map(|s| s.label.as_str())
    }

    /// Edits in force, oldest first.
    pub fn done(&self) -> &[Step] {
        &self.steps[..self.done]
    }

    pub fn is_empty(&self) -> bool {
        self.done == 0
    }

    /// The set with these edits.
    pub fn apply(&self, original: &Log) -> Version {
        let mut v = Version::original(original);
        for step in self.done() {
            v.apply(&step.edit);
        }
        v
    }
}

/// A set as it is after some edits.
#[derive(Debug, Clone, PartialEq)]
pub struct Version {
    pub sample_rate: u32,
    pub started_ms: u64,
    /// In the order the engine takes them.
    pub entries: Vec<(Id, Entry)>,
    next_id: Id,
}

impl Version {
    pub fn original(log: &Log) -> Self {
        Self {
            sample_rate: log.sample_rate,
            started_ms: log.started_ms,
            entries: log.entries.iter().cloned().enumerate().map(|(i, e)| (i as Id, e)).collect(),
            next_id: log.entries.len() as Id,
        }
    }

    pub fn apply(&mut self, edit: &Edit) {
        match edit {
            Edit::Remove(ids) => self.entries.retain(|(id, _)| !ids.contains(id)),
            Edit::Insert(new) => self.add(new),
            Edit::Move { ids, by } => {
                for (id, e) in &mut self.entries {
                    if ids.contains(id) {
                        e.frame = snap(e.frame as i64 + by);
                    }
                }
                self.sort();
            }
            Edit::Replace { from, to, with } => {
                let (from, to) = (snap(*from as i64), snap(*to as i64));
                self.entries.retain(|(_, e)| e.frame < from || e.frame >= to);
                self.add(with);
            }
            Edit::Cut { from, to } => {
                let (from, to) = (snap(*from as i64), snap(*to as i64));
                let len = to.saturating_sub(from);
                self.entries.retain(|(_, e)| e.frame < from || e.frame >= to);
                for (_, e) in &mut self.entries {
                    if e.frame >= to {
                        e.frame -= len;
                    }
                }
            }
            Edit::Squeeze { from, to } => {
                let (from, to) = (snap(*from as i64), snap(*to as i64));
                for (_, e) in &mut self.entries {
                    e.frame = if e.frame >= to { e.frame - to.saturating_sub(from) } else { e.frame.min(from) };
                }
            }
        }
    }

    fn add(&mut self, new: &[Entry]) {
        for e in new {
            let e = Entry { frame: snap(e.frame as i64), command: e.command.clone() };
            self.entries.push((self.next_id, e));
            self.next_id += 1;
        }
        self.sort();
    }

    /// Keeps commands in time order; at the same frame, older ids first.
    fn sort(&mut self) {
        self.entries.sort_by_key(|(id, e)| (e.frame, *id));
    }

    pub fn to_log(&self) -> Log {
        Log {
            sample_rate: self.sample_rate,
            started_ms: self.started_ms,
            entries: self.entries.iter().map(|(_, e)| e.clone()).collect(),
        }
    }
}

/// Commands take effect at the start of a quantum.
pub fn snap(frame: i64) -> u64 {
    let q = QUANTUM as i64;
    ((frame.max(0) + q / 2) / q * q) as u64
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("edit/tests.rs");
}
