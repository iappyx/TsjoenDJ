//! The real-time engine: decks, mixer, sync.
//!
//! `Engine::process` runs on the audio thread and follows strict rules: no
//! allocation, no locks, no I/O, no panics. Everything else goes through `Control`.
mod deck;
mod engine;
mod mic;
mod sampler;
mod track;

pub use engine::{Applied, Control, Engine, OutputFrame, QUANTUM, SendError};
pub use sampler::Sample;
pub use track::{Audio, Track};
