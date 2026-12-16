//! Shared types for every Tsjoen DJ process: units, beatgrids, keys, commands and snapshots.
pub mod beatgrid;
pub mod command;
pub mod key;
pub mod snapshot;

pub use beatgrid::{Anchor, Beatgrid};
pub use command::{
    Command, DeckId, FX_SLOTS, FX_UNITS, FxSlot, LAYERS, LoadLayer, LoadSample, LoadTrack, Mark, MicSettings,
    MixerState, Motion, OUTPUT_PAIRS, Queued, Route, SampleMode, StackAction, Stem, SyncMode,
};
pub use key::{Key, Mode};
pub use snapshot::{DeckSnapshot, Snapshot};

/// Number of decks the engine always has. The interface may show fewer.
pub const DECKS: usize = 4;
/// Tempo in BPM at which a track without a beat grid counts its beats, for loops and jumps.
pub const BPM_WITHOUT_GRID: f64 = 120.0;
/// Sampler pads.
pub const SAMPLES: usize = 16;
/// Hot cues stored per track.
pub const HOT_CUES: usize = 8;

/// Converts decibels to a linear gain factor.
pub fn db_to_gain(db: f32) -> f32 {
    10f32.powf(db / 20.0)
}

/// Converts a linear gain factor to decibels. Silence maps to -120 dB.
pub fn gain_to_db(gain: f32) -> f32 {
    20.0 * gain.max(1e-6).log10()
}
