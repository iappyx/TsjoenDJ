//! What happens inside the audio callback, whatever the device.
use crate::bridge::{BridgeReader, BridgeWriter};
use rtrb::{Consumer, Producer, RingBuffer};
use std::sync::{
    Arc,
    atomic::{AtomicBool, AtomicU64, Ordering},
};
use tsjoen_core::Route;
use tsjoen_engine::{Engine, OutputFrame, TAPS};
use tsjoen_ipc::shm::SharedSnapshot;

/// Largest device buffer, in frames.
pub const MAX_FRAMES: usize = 4096;

/// State the callback shares with the rest of the process.
#[derive(Default)]
pub struct Shared {
    pub xruns: AtomicU64,
    pub recording: AtomicBool,
    pub recorded: AtomicU64,
}

/// Connects a second device to a running renderer without stopping the music.
pub struct PhonesLink {
    next: Producer<Option<BridgeWriter>>,
    old: Consumer<BridgeWriter>,
}

impl PhonesLink {
    /// Sends the headphone signal to `to` from now on, or nowhere.
    pub fn set(&mut self, to: Option<BridgeWriter>) {
        self.collect();
        let _ = self.next.push(to);
    }

    /// Frees connections that are no longer used.
    pub fn collect(&mut self) {
        while self.old.pop().is_ok() {}
    }
}

/// Connects a microphone to a running renderer without stopping the music.
pub struct MicLink {
    next: Producer<Option<BridgeReader>>,
    old: Consumer<BridgeReader>,
}

impl MicLink {
    /// Takes the microphone from `from` from now on, or from nowhere.
    pub fn set(&mut self, from: Option<BridgeReader>) {
        self.collect();
        let _ = self.next.push(from);
    }

    /// Frees connections that are no longer used.
    pub fn collect(&mut self) {
        while self.old.pop().is_ok() {}
    }
}

/// Renders the engine, publishes the snapshot and feeds the recorder. Real-time safe.
pub struct Renderer {
    engine: Engine,
    snapshot: SharedSnapshot,
    recorder: Producer<f32>,
    shared: Arc<Shared>,
    phones: Option<BridgeWriter>,
    phones_next: Consumer<Option<BridgeWriter>>,
    phones_old: Producer<BridgeWriter>,
    mic: Option<BridgeReader>,
    mic_next: Consumer<Option<BridgeReader>>,
    mic_old: Producer<BridgeReader>,
    mic_buffer: Box<[[f32; 2]]>,
    buffer: Box<[OutputFrame]>,
    /// The decks and the extras of the same frames, while outputs play them on their own.
    taps: Box<[[[f32; 2]; TAPS]]>,
    frames: usize,
    load: f64,
    ticks_per_second: f64,
}

impl Renderer {
    /// `recorder` receives the master as interleaved stereo, all the time; `shared.recording`
    /// says whether it is being written to a file.
    pub fn new(
        engine: Engine,
        snapshot: SharedSnapshot,
        recorder: Producer<f32>,
        shared: Arc<Shared>,
    ) -> (Self, PhonesLink, MicLink) {
        let (next, phones_next) = RingBuffer::new(8);
        let (phones_old, old) = RingBuffer::new(16);
        let (mic_next_tx, mic_next) = RingBuffer::new(8);
        let (mic_old, mic_old_rx) = RingBuffer::new(16);
        let renderer = Self {
            phones: None,
            phones_next,
            phones_old,
            mic: None,
            mic_next,
            mic_old,
            mic_buffer: vec![[0.0; 2]; MAX_FRAMES].into_boxed_slice(),
            engine,
            snapshot,
            recorder,
            shared,
            buffer: vec![[0.0; 4]; MAX_FRAMES].into_boxed_slice(),
            taps: vec![[[0.0; 2]; TAPS]; MAX_FRAMES].into_boxed_slice(),
            frames: 0,
            load: 0.0,
            ticks_per_second: crate::ffi::ticks_per_second(),
        };
        (renderer, PhonesLink { next, old }, MicLink { next: mic_next_tx, old: mic_old_rx })
    }

    pub fn sample_rate(&self) -> u32 {
        self.engine.sample_rate()
    }

    /// Swaps the engine, for a new sample rate. Returns the old one. Not for the audio thread.
    pub fn replace_engine(&mut self, engine: Engine) -> Engine {
        std::mem::replace(&mut self.engine, engine)
    }

    /// Renders `frames`. `heard_at` is the host time at which the first frame is heard.
    pub fn render(&mut self, frames: usize, heard_at: u64) {
        let started = crate::ffi::host_time();
        self.frames = frames.min(MAX_FRAMES);
        while let Ok(next) = self.mic_next.pop() {
            if let Some(old) = std::mem::replace(&mut self.mic, next)
                && let Err(rtrb::PushError::Full(old)) = self.mic_old.push(old)
            {
                std::mem::forget(old);
            }
        }
        let out = &mut self.buffer[..self.frames];
        if let Some(mic) = &mut self.mic {
            let input = &mut self.mic_buffer[..self.frames];
            mic.read(input, heard_at as f64 / self.ticks_per_second);
            self.engine.set_input_delay(mic.delay());
            self.engine.push_input(input);
        }
        if self.engine.uses_taps() {
            self.engine.process_with_taps(out, &mut self.taps[..self.frames]);
        } else {
            self.engine.process(out);
        }

        while let Ok(next) = self.phones_next.pop() {
            if let Some(old) = std::mem::replace(&mut self.phones, next)
                && let Err(rtrb::PushError::Full(old)) = self.phones_old.push(old)
            {
                std::mem::forget(old);
            }
        }
        if let Some(phones) = &mut self.phones {
            let length = self.frames as f64 / f64::from(self.engine.sample_rate());
            let ends_at = heard_at as f64 / self.ticks_per_second + length;
            phones.write(out.iter().map(|f| [f[2], f[3]]), ends_at);
        }

        // Always, so the last seconds can be grabbed for the sampler; written to a file only
        // while recording.
        if let Ok(chunk) = self.recorder.write_chunk_uninit(self.frames * 2) {
            chunk.fill_from_iter(out.iter().flat_map(|f| [f[0], f[1]]));
            if self.shared.recording.load(Ordering::Acquire) {
                self.shared.recorded.fetch_add(self.frames as u64, Ordering::Relaxed);
            }
        } else if self.shared.recording.load(Ordering::Acquire) {
            self.shared.xruns.fetch_add(1, Ordering::Relaxed);
        }

        let seconds = self.frames as f64 / f64::from(self.engine.sample_rate());
        let used = (crate::ffi::host_time() - started) as f64 / self.ticks_per_second;
        let load = used / seconds.max(1e-9);
        self.load = load.max(self.load * 0.98);
        let mut s = self.engine.snapshot();
        s.host_time = heard_at + (seconds * self.ticks_per_second) as u64;
        s.load = self.load;
        s.xruns = self.shared.xruns.load(Ordering::Relaxed);
        s.recorded = self.shared.recorded.load(Ordering::Relaxed);
        self.snapshot.write(&s);
    }

    /// Copies the rendered block into one interleaved device buffer. `first` is the number of
    /// this buffer's first channel within the device.
    pub fn write_interleaved(&self, out: &mut [f32], channels: usize, first: usize) {
        self.write(out, channels, first, channels);
    }

    pub(crate) fn write(&self, out: &mut [f32], channels: usize, first: usize, device_channels: usize) {
        // A device of one pair, such as the one the music moved to when the other went away,
        // gets the mix: never a single deck for the audience.
        if *self.engine.routes() != Route::USUAL && device_channels >= 4 {
            return self.write_routed(out, channels, first);
        }
        let headphones_only = self.engine.split_cue() && device_channels < 4 && self.phones.is_none();
        let frames = &self.buffer[..self.frames];
        for (o, f) in out.chunks_exact_mut(channels.max(1)).zip(frames) {
            for (i, v) in o.iter_mut().enumerate() {
                *v = match first + i {
                    0 if device_channels == 1 => f32::midpoint(f[0], f[1]),
                    c @ 0..2 if headphones_only => f[2 + c],
                    c @ 0..4 => f[c],
                    _ => 0.0,
                };
            }
        }
    }

    /// Each pair of device outputs plays what its route says: for a mixer outside the app.
    fn write_routed(&self, out: &mut [f32], channels: usize, first: usize) {
        let routes = self.engine.routes();
        let frames = self.buffer[..self.frames].iter().zip(&self.taps[..self.frames]);
        for (o, (f, t)) in out.chunks_exact_mut(channels.max(1)).zip(frames) {
            for (i, v) in o.iter_mut().enumerate() {
                let c = first + i;
                let side = c % 2;
                *v = match routes.get(c / 2).copied().unwrap_or_default() {
                    Route::Off => 0.0,
                    Route::Mix => f[side],
                    Route::Phones => f[2 + side],
                    Route::Deck(d) => t.get(usize::from(d)).map_or(0.0, |x| x[side]),
                    Route::Extras => t[TAPS - 1][side],
                };
            }
        }
    }
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("render/tests.rs");
}
