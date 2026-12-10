//! Signal processing building blocks. Everything here is safe to run on the audio thread:
//! buffers are allocated in `new`, never while processing.
pub mod color;
pub mod eq;
pub mod filter;
pub mod fx;
pub mod limiter;
pub mod sinc;
pub mod smooth;
pub mod stretch;

/// One stereo frame, left and right.
pub type Frame = [f32; 2];

/// Louder than any real signal can be (+80 dBFS); only damage gets here.
const ABSURD: f32 = 1e4;

/// Replaces samples that are not finite numbers, or absurdly loud, with silence. One damaged
/// sample in a file must never poison the state of a filter, which would silence it for good.
#[inline]
pub fn finite(x: Frame) -> Frame {
    x.map(|v| if v.abs() < ABSURD { v } else { 0.0 })
}
