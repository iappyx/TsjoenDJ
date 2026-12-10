//! Audio output: Core Audio devices, and a device-free clock for tests and emergencies.
pub mod bridge;
pub mod ffi;
mod render;

pub use render::{MicLink, PhonesLink, Renderer, Shared};
use std::{
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    thread::JoinHandle,
    time::{Duration, Instant},
};
use tsjoen_ipc::Device;

#[derive(Debug, thiserror::Error)]
pub enum AudioError {
    #[error("the audio device is not available")]
    NoDevice,
    #[error("the audio device refused to start (Core Audio error {0})")]
    Os(i32),
}

/// Something about the devices changed; look again.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DevicesChanged;

/// A running output. Dropping it stops the audio.
pub enum Output {
    Device(ffi::DeviceOutput),
    Clock(ClockOutput),
}

impl Output {
    /// Stops and hands the renderer back.
    pub fn stop(self) -> Box<Renderer> {
        match self {
            Self::Device(d) => d.stop(),
            Self::Clock(c) => c.stop(),
        }
    }
}

/// Renders in real time without any device, so the set goes on while there is no output.
pub struct ClockOutput {
    stop: Arc<AtomicBool>,
    thread: Option<JoinHandle<Box<Renderer>>>,
}

impl ClockOutput {
    /// `buffer_frames` is the amount rendered per wake-up.
    pub fn start(mut renderer: Box<Renderer>, buffer_frames: u32) -> Self {
        let stop = Arc::new(AtomicBool::new(false));
        let flag = stop.clone();
        let thread = std::thread::spawn(move || {
            let rate = f64::from(renderer.sample_rate());
            let n = buffer_frames.clamp(16, 4096) as usize;
            let mut sink = vec![0.0f32; n * 2];
            let start = Instant::now();
            let mut done = 0u64;
            while !flag.load(Ordering::Acquire) {
                renderer.render(n, ffi::host_time());
                renderer.write_interleaved(&mut sink, 2, 0);
                done += n as u64;
                let due = start + Duration::from_secs_f64(done as f64 / rate);
                std::thread::sleep(due.saturating_duration_since(Instant::now()));
            }
            renderer
        });
        Self { stop, thread: Some(thread) }
    }

    fn stop(mut self) -> Box<Renderer> {
        self.stop.store(true, Ordering::Release);
        // The thread cannot panic by the real-time rules; if it did, there is no engine left
        // to return and the supervisor has to restart the process.
        self.thread.take().and_then(|t| t.join().ok()).unwrap_or_else(|| std::process::abort())
    }
}

/// All devices that can play or record audio.
pub fn devices() -> Vec<Device> {
    ffi::all_devices().into_iter().map(|(_, d)| d).collect()
}
