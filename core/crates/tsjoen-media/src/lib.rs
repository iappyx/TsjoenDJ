//! Working files: decoded audio on disk, shared between the worker that writes it and the
//! engine that plays it while it is still growing.
//!
//! Layout: one 16 KiB header page, then interleaved stereo `f32` at the native sample rate.
pub mod shm;

pub use shm::{PcmReader, PcmWriter, times_not_locked};

#[derive(Debug, thiserror::Error)]
pub enum MediaError {
    #[error("could not open the audio working file: {0}")]
    Io(#[from] std::io::Error),
    #[error("the audio working file is damaged or from another version; load the track again")]
    BadFile,
}
