//! Carries the headphone signal to a second device.
//!
//! Two devices never run at exactly the same speed. Both report precise timestamps with every
//! block, so the reader knows at any moment how far it is behind the source, and plays very
//! slightly faster or slower to keep that distance. The fill level of the buffer would not do:
//! it only changes in whole blocks.
use rtrb::{Consumer, Producer, RingBuffer};
use std::sync::{
    Arc,
    atomic::{AtomicU64, Ordering, fence},
};
use tsjoen_dsp::{Frame, sinc::Sinc};

/// Frames the interpolator needs on each side.
const EDGE: usize = 16;
/// Largest speed correction. Real devices differ by less than a tenth of this.
const LIMIT: f64 = 0.002;
/// How quickly the distance is corrected, in Hz. Slow, so it cannot be heard.
const BANDWIDTH: f64 = 0.1;

/// How far the source is: frames written, and the device time (seconds) at which the last of
/// them plays. A sequence lock with one writer.
#[derive(Default)]
struct Progress {
    seq: AtomicU64,
    frames: AtomicU64,
    time: AtomicU64,
}

impl Progress {
    fn store(&self, frames: u64, time: f64) {
        let seq = self.seq.load(Ordering::Relaxed) | 1;
        self.seq.store(seq, Ordering::Relaxed);
        fence(Ordering::Release);
        self.frames.store(frames, Ordering::Relaxed);
        self.time.store(time.to_bits(), Ordering::Relaxed);
        self.seq.store(seq.wrapping_add(1), Ordering::Release);
    }

    fn load(&self) -> Option<(f64, f64)> {
        for _ in 0..16 {
            let before = self.seq.load(Ordering::Acquire);
            let (f, t) = (self.frames.load(Ordering::Relaxed), self.time.load(Ordering::Relaxed));
            fence(Ordering::Acquire);
            if before.is_multiple_of(2) && before > 0 && self.seq.load(Ordering::Relaxed) == before {
                return Some((f as f64, f64::from_bits(t)));
            }
        }
        None
    }
}

/// Real-time side of the master device.
pub struct BridgeWriter {
    ring: Producer<Frame>,
    progress: Arc<Progress>,
    written: u64,
}

impl BridgeWriter {
    /// Adds one block. `ends_at` is the device time in seconds at which its last frame plays.
    /// Real-time safe.
    pub fn write(&mut self, frames: impl ExactSizeIterator<Item = Frame>, ends_at: f64) {
        let n = frames.len();
        if let Ok(chunk) = self.ring.write_chunk_uninit(n) {
            chunk.fill_from_iter(frames);
            self.written += n as u64;
            self.progress.store(self.written, ends_at);
        }
    }
}

/// Real-time side of the second device.
pub struct BridgeReader {
    ring: Consumer<Frame>,
    progress: Arc<Progress>,
    sinc: Sinc,
    /// Interleaved frames taken from the ring.
    buffer: Vec<f32>,
    frames: usize,
    /// Read position within `buffer`.
    at: f64,
    from_rate: f64,
    /// Source frames per output frame when both clocks are perfect.
    nominal: f64,
    /// Frames to collect before starting.
    reserve: f64,
    /// Distance to the source to hold, in source frames, set when playback starts.
    distance: f64,
    integral: f64,
    out_rate: f64,
    running: bool,
    consumed: f64,
}

/// Connects a source at `from_rate` (Hz), written in blocks of `from_block` frames, to a device
/// at `to_rate` that reads `to_block` frames at a time.
pub fn bridge(from_rate: u32, from_block: usize, to_rate: u32, to_block: usize) -> (BridgeWriter, BridgeReader) {
    let nominal = f64::from(from_rate) / f64::from(to_rate);
    // Two blocks of the source, one of the reader, and room for a late callback.
    let reserve = from_block as f64 * 2.0 + to_block as f64 * nominal + f64::from(from_rate) * 0.002 + EDGE as f64;
    let room = (reserve * 4.0) as usize + 8192;
    let (tx, ring) = RingBuffer::new(room);
    let progress = Arc::new(Progress::default());
    let reader = BridgeReader {
        ring,
        progress: progress.clone(),
        sinc: Sinc::new(),
        buffer: vec![0.0; room * 2],
        frames: EDGE,
        at: EDGE as f64,
        from_rate: f64::from(from_rate),
        nominal,
        reserve,
        distance: 0.0,
        integral: 0.0,
        out_rate: f64::from(to_rate),
        running: false,
        consumed: 0.0,
    };
    (BridgeWriter { ring: tx, progress, written: 0 }, reader)
}

impl BridgeReader {
    /// Source frames played so far, for tests.
    pub fn consumed(&self) -> f64 {
        self.consumed
    }

    fn take(&mut self) {
        let room = self.buffer.len() / 2 - self.frames;
        let n = self.ring.slots().min(room);
        if let Ok(chunk) = self.ring.read_chunk(n) {
            let (a, b) = chunk.as_slices();
            for part in [a, b] {
                let to = self.frames * 2;
                self.buffer[to..to + part.len() * 2].copy_from_slice(part.as_flattened());
                self.frames += part.len();
            }
            chunk.commit_all();
        }
    }

    /// Seconds between a frame arriving at the source and the moment the output it is read
    /// into is heard; 0 until it runs. Real-time safe.
    pub fn delay(&self) -> f64 {
        if self.running { self.distance / self.from_rate } else { 0.0 }
    }

    /// Fills `out`, whose first frame plays at device time `starts_at` (seconds). Silence until
    /// enough is buffered. Real-time safe.
    pub fn read(&mut self, out: &mut [Frame], starts_at: f64) {
        self.take();
        let mut fill = self.frames as f64 - self.at;
        if fill > self.reserve * 3.0 {
            // Far too much, after a pause of this device: skip ahead and start again.
            let skip = fill - self.reserve;
            self.at += skip;
            self.consumed += skip;
            fill = self.reserve;
            self.running = false;
        }
        let behind =
            self.progress.load().map(|(frames, time)| frames + (starts_at - time) * self.from_rate - self.consumed);
        let Some(behind) = behind.filter(|_| self.running || fill >= self.reserve) else {
            out.fill([0.0; 2]);
            return;
        };
        if !self.running {
            self.running = true;
            self.distance = behind;
        }
        let seconds = out.len() as f64 / self.out_rate;
        let error = behind - self.distance;
        let gain = std::f64::consts::TAU * BANDWIDTH / self.from_rate;
        self.integral += error * gain * gain * self.from_rate * 0.25 * seconds;
        self.integral = self.integral.clamp(-LIMIT, LIMIT);
        let speed = self.nominal * (1.0 + (error * gain + self.integral).clamp(-LIMIT, LIMIT));
        if fill < speed * out.len() as f64 + EDGE as f64 {
            // Ran dry. Start over with a full buffer instead of crackling.
            self.running = false;
            out.fill([0.0; 2]);
            return;
        }
        let source = &self.buffer[..self.frames * 2];
        for o in out.iter_mut() {
            *o = self.sinc.read(source, self.at, speed);
            self.at += speed;
        }
        self.consumed += speed * out.len() as f64;
        // Keep only what the interpolator still needs.
        let done = (self.at as usize).saturating_sub(EDGE).min(self.frames);
        self.buffer.copy_within(done * 2..self.frames * 2, 0);
        self.frames -= done;
        self.at -= done as f64;
    }
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("bridge/tests.rs");
}
