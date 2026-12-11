//! Time-stretching and pitch-shifting via Signalsmith Stretch (MIT, vendored C++).

/// The C++ stretcher behind a safe handle. All `unsafe` code of this crate is here.
mod ffi {
    use std::ffi::{c_int, c_void};
    unsafe extern "C" {
        fn tsj_stretch_new(sample_rate: f32) -> *mut c_void;
        fn tsj_stretch_free(p: *mut c_void);
        fn tsj_stretch_reset(p: *mut c_void);
        fn tsj_stretch_input_latency(p: *const c_void) -> c_int;
        fn tsj_stretch_output_latency(p: *const c_void) -> c_int;
        fn tsj_stretch_preroll(p: *const c_void) -> c_int;
        fn tsj_stretch_transpose(p: *mut c_void, semitones: f32, tonality_limit: f32);
        fn tsj_stretch_seek(p: *mut c_void, input: *const f32, frames: c_int, rate: f64);
        fn tsj_stretch_process(
            p: *mut c_void,
            input: *const f32,
            in_frames: c_int,
            output: *mut f32,
            out_frames: c_int,
        );
    }

    /// Stereo frames in an interleaved slice, as the C++ side counts them. Never more than the
    /// slice holds, so it can't read or write past it.
    fn frames(samples: &[f32]) -> c_int {
        c_int::try_from(samples.len() / 2).unwrap_or(c_int::MAX)
    }

    /// One C++ stretcher, owned.
    pub(super) struct Raw(*mut c_void);

    // SAFETY: the C++ object has no thread affinity and is only used through `&mut self`.
    unsafe impl Send for Raw {}

    impl Raw {
        pub(super) fn new(sample_rate: f32) -> Self {
            // SAFETY: plain constructor call; the pointer is owned by this struct.
            Self(unsafe { tsj_stretch_new(sample_rate) })
        }

        pub(super) fn input_latency(&self) -> usize {
            // SAFETY: the pointer is valid for the life of `self`.
            usize::try_from(unsafe { tsj_stretch_input_latency(self.0) }).unwrap_or(0)
        }

        pub(super) fn output_latency(&self) -> usize {
            // SAFETY: as above.
            usize::try_from(unsafe { tsj_stretch_output_latency(self.0) }).unwrap_or(0)
        }

        pub(super) fn preroll(&self) -> usize {
            // SAFETY: as above.
            usize::try_from(unsafe { tsj_stretch_preroll(self.0) }).unwrap_or(0)
        }

        pub(super) fn transpose(&mut self, semitones: f32, tonality_limit: f32) {
            // SAFETY: as above.
            unsafe { tsj_stretch_transpose(self.0, semitones, tonality_limit) }
        }

        pub(super) fn seek(&mut self, history: &[f32], rate: f64) {
            // SAFETY: as above; the frame count is at most what the slice holds.
            unsafe {
                tsj_stretch_reset(self.0);
                tsj_stretch_seek(self.0, history.as_ptr(), frames(history), rate);
            }
        }

        pub(super) fn process(&mut self, input: &[f32], output: &mut [f32]) {
            // SAFETY: as above; both frame counts are at most what their slices hold.
            unsafe { tsj_stretch_process(self.0, input.as_ptr(), frames(input), output.as_mut_ptr(), frames(output)) }
        }
    }

    impl Drop for Raw {
        fn drop(&mut self) {
            // SAFETY: created by `tsj_stretch_new` and freed once.
            unsafe { tsj_stretch_free(self.0) }
        }
    }
}

/// Stereo stretcher. All buffers are interleaved stereo; all lengths are frames at the output
/// sample rate.
pub struct Stretch {
    raw: ffi::Raw,
    /// Output sample rate in Hz.
    sample_rate: f32,
}

impl Stretch {
    /// A stretcher for audio at `sample_rate` Hz.
    pub fn new(sample_rate: f32) -> Self {
        Self { raw: ffi::Raw::new(sample_rate), sample_rate }
    }

    /// Delay of the input side, in frames.
    pub fn input_latency(&self) -> usize {
        self.raw.input_latency()
    }

    /// Delay of the output side, in frames.
    pub fn output_latency(&self) -> usize {
        self.raw.output_latency()
    }

    /// Frames of history `seek` wants.
    pub fn preroll(&self) -> usize {
        self.raw.preroll()
    }

    /// Shifts the pitch by `semitones` (0 keeps it).
    pub fn set_semitones(&mut self, semitones: f32) {
        // Above 8 kHz the spectrum shifts instead of scaling, which keeps hi-hats natural.
        self.raw.transpose(semitones, 8000.0 / self.sample_rate);
    }

    /// Clears the stream and primes it with `history`, the input (interleaved stereo) that came
    /// before the next `process`. `rate` is the speed that follows, 1.0 being normal.
    pub fn seek(&mut self, history: &[f32], rate: f64) {
        self.raw.seek(history, rate);
    }

    /// Consumes all of `input` and fills all of `output`. Their length ratio is the speed.
    pub fn process(&mut self, input: &[f32], output: &mut [f32]) {
        self.raw.process(input, output);
    }
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("stretch/tests.rs");
}
