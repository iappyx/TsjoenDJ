//! Musical keys and the wheel of keys.
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum Mode {
    Major,
    Minor,
}

/// A key: tonic as pitch class (0 = C … 11 = B) plus mode.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Key {
    pub tonic: u8,
    pub mode: Mode,
}

const NAMES: [&str; 12] = ["C", "Db", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"];

impl Key {
    pub fn new(tonic: u8, mode: Mode) -> Self {
        Self { tonic: tonic % 12, mode }
    }

    /// Position on the wheel of keys, 1 to 12.
    pub fn wheel_number(self) -> u8 {
        // Each step around the wheel is a fifth (7 semitones). 8B is C major, 8A is A minor.
        let relative_major = match self.mode {
            Mode::Major => self.tonic,
            Mode::Minor => (self.tonic + 3) % 12,
        };
        (relative_major * 7 + 7) % 12 + 1
    }

    /// Key code such as `8A`.
    pub fn code(self) -> String {
        let letter = if self.mode == Mode::Minor { 'A' } else { 'B' };
        format!("{}{letter}", self.wheel_number())
    }

    /// Musical name such as `Am` or `F#`.
    pub fn name(self) -> String {
        let suffix = if self.mode == Mode::Minor { "m" } else { "" };
        format!("{}{suffix}", NAMES[self.tonic as usize % 12])
    }

    /// Parses a key code such as `8A` or `12b`.
    pub fn from_code(code: &str) -> Option<Self> {
        (0..24)
            .map(|i| Self::new(i % 12, if i < 12 { Mode::Major } else { Mode::Minor }))
            .find(|k| k.code().eq_ignore_ascii_case(code.trim()))
    }

    /// True when the two keys mix well: same, relative, or one step around the wheel.
    pub fn is_compatible(self, other: Self) -> bool {
        let d = (12 + self.wheel_number() - other.wheel_number()) % 12;
        d == 0 || (self.mode == other.mode && (d == 1 || d == 11))
    }
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("key/tests.rs");
}
