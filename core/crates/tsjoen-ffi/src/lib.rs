//! Everything Swift can call. Objects and records go through `UniFFI`; per-frame data through the
//! small C interface in `ffi`.
mod analyze;
mod demo;
mod ffi;
mod library;
mod player;
mod session;
mod sounds;
/// Stack.
mod stack;

pub use analyze::*;
pub use demo::*;
pub use library::*;
pub use player::*;
pub use session::*;
pub use sounds::*;
pub use stack::*; // Stack.

uniffi::setup_scaffolding!();

#[derive(Debug, thiserror::Error, uniffi::Error)]
#[uniffi(flat_error)]
pub enum CoreError {
    #[error("{0}")]
    Message(String),
}

impl CoreError {
    fn new(e: impl std::fmt::Display) -> Self {
        Self::Message(e.to_string())
    }
}
