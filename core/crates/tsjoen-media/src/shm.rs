//! Memory-mapped access to working files. The only `unsafe` code in this crate.
// Mappings start on a page boundary, so casts to larger types are aligned.
#![allow(clippy::cast_ptr_alignment)]
use crate::MediaError;
use memmap2::{MmapMut, MmapRaw};
use std::{
    fs::{File, OpenOptions},
    path::Path,
    sync::atomic::{AtomicU64, Ordering},
};

const MAGIC: u64 = 0x3130_4D43_504A_4E00; // "\0NJPCM01"
/// Audio starts on a page boundary (Apple Silicon pages are 16 KiB).
const HEADER: usize = 16_384;

/// Header words, all little-endian `u64`.
const W_MAGIC: usize = 0;
const W_RATE: usize = 1;
const W_FRAMES: usize = 2;
const W_READY: usize = 3;

/// How often the system refused to lock audio into memory, in this process.
static NOT_LOCKED: AtomicU64 = AtomicU64::new(0);

/// How many times the system refused to lock newly decoded audio into memory since the process
/// started. Each refusal means a track plays from pages that can, under memory pressure, be
/// read from disk again on the audio thread, so the sound may break up.
pub fn times_not_locked() -> u64 {
    NOT_LOCKED.load(Ordering::Relaxed)
}

/// Longest working file, in seconds: eight hours. A file that announces more is damaged or made
/// to do harm; decoding stops there.
pub const MAX_SECONDS: u64 = 8 * 3600;

/// Most frames a working file at `sample_rate` (Hz) can hold.
pub fn max_frames(sample_rate: u32) -> usize {
    (u64::from(sample_rate.clamp(8000, 384_000)) * MAX_SECONDS) as usize
}

/// Bytes of a working file with `frames` frames, if that fits in a file at all.
fn file_len(frames: usize) -> Option<u64> {
    let bytes = frames.checked_mul(8)?.checked_add(HEADER)?;
    u64::try_from(bytes).ok()
}

/// Creates a working file and fills it front to back.
pub struct PcmWriter {
    file: File,
    map: MmapMut,
    frames: usize,
    written: usize,
}

impl PcmWriter {
    /// `frames` is the announced length, at most [`max_frames`]; the file is sized up front and
    /// starts out silent (it takes no room on disk until it is written).
    pub fn create(path: &Path, sample_rate: u32, frames: usize) -> Result<Self, MediaError> {
        let frames = frames.min(max_frames(sample_rate));
        let len = file_len(frames).ok_or(MediaError::BadFile)?;
        // Always a new file: shortening one that the engine still reads would crash it. The engine
        // keeps its hold on the old file after this.
        match std::fs::remove_file(path) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e.into()),
            _ => {}
        }
        let file = OpenOptions::new().read(true).write(true).create_new(true).open(path)?;
        file.set_len(len)?;
        // SAFETY: the file belongs to Tsjoen DJ; readers only look at the ready part.
        let mut map = unsafe { MmapMut::map_mut(&file)? };
        for (word, value) in [(W_RATE, u64::from(sample_rate)), (W_FRAMES, frames as u64), (W_MAGIC, MAGIC)] {
            map[word * 8..word * 8 + 8].copy_from_slice(&value.to_le_bytes());
        }
        Ok(Self { file, map, frames, written: 0 })
    }

    /// The length the file was made for, in frames (the announced length, capped).
    pub fn frames(&self) -> usize {
        self.frames
    }

    /// Appends interleaved stereo frames. Anything past the announced length is dropped.
    pub fn write(&mut self, samples: &[f32]) {
        let n = (samples.len() / 2).min(self.frames - self.written);
        let at = HEADER + self.written * 8;
        for (dst, src) in self.map[at..at + n * 8].as_chunks_mut::<4>().0.iter_mut().zip(samples) {
            dst.copy_from_slice(&src.to_le_bytes());
        }
        self.written += n;
        self.publish(self.written);
    }

    /// Marks the file complete with the frames that were written, which may be fewer than
    /// announced, and gives the rest of the file back.
    pub fn finish(self) {
        // Readers that opened the file already never look past what is written, so shortening
        // it cannot hurt them.
        self.header(W_FRAMES).store(self.written as u64, Ordering::Release);
        self.publish(self.written);
        let Self { file, map, written, .. } = self;
        drop(map);
        if let Some(len) = file_len(written) {
            let _ = file.set_len(len);
        }
    }

    fn header(&self, word: usize) -> &AtomicU64 {
        // SAFETY: the word is aligned and inside the mapping, and only ever accessed atomically
        // once the file is shared.
        unsafe { &*self.map.as_ptr().cast::<AtomicU64>().add(word) }
    }

    fn publish(&self, frames: usize) {
        self.header(W_READY).store(frames as u64, Ordering::Release);
    }
}

/// Read side. Dropping it unmaps memory, so drop it off the audio thread.
pub struct PcmReader {
    map: MmapRaw,
    sample_rate: u32,
    frames: usize,
    /// Frames that are written and locked into memory, so reading them cannot block.
    locked: AtomicU64,
}

impl PcmReader {
    pub fn open(path: &Path) -> Result<Self, MediaError> {
        let file = OpenOptions::new().read(true).write(true).open(path)?;
        let len = file.metadata()?.len() as usize;
        if len < HEADER {
            return Err(MediaError::BadFile);
        }
        let map = MmapRaw::map_raw(&file)?;
        let mut reader = Self { map, sample_rate: 0, frames: 0, locked: AtomicU64::new(0) };
        let word = |i| reader.word(i).load(Ordering::Acquire);
        let (magic, rate, frames) = (word(W_MAGIC), word(W_RATE), word(W_FRAMES) as usize);
        // A file that is being finished may still be longer than its final length.
        if magic != MAGIC || !(8000..=384_000).contains(&rate) || file_len(frames).is_none_or(|n| n > len as u64) {
            return Err(MediaError::BadFile);
        }
        reader.sample_rate = rate as u32;
        reader.frames = frames;
        Ok(reader)
    }

    fn word(&self, i: usize) -> &AtomicU64 {
        // SAFETY: the header is larger than any index used and page-aligned; the writer
        // updates it atomically.
        unsafe { &*self.map.as_ptr().cast::<AtomicU64>().add(i) }
    }

    pub fn sample_rate(&self) -> u32 {
        self.sample_rate
    }

    /// Full length in frames, including what is not decoded yet. It can only become shorter,
    /// when the decoder finds less than the file announced. Real-time safe.
    pub fn frames(&self) -> usize {
        (self.word(W_FRAMES).load(Ordering::Acquire) as usize).min(self.frames)
    }

    /// Frames the worker has written.
    pub fn written(&self) -> usize {
        (self.word(W_READY).load(Ordering::Acquire) as usize).min(self.frames())
    }

    /// Locks newly written audio into memory. Call from a non-real-time thread until it
    /// returns true (everything is locked).
    pub fn lock_ready(&self) -> bool {
        let done = self.locked.load(Ordering::Acquire) as usize;
        let ready = self.written();
        if ready > done {
            let from = HEADER + done * 8;
            let len = (ready - done) * 8;
            // SAFETY: the range lies inside the mapping.
            unsafe {
                let start = self.map.as_ptr().add(from);
                // If the system refuses to wire the memory, touching every page is the next
                // best thing: it is resident now and will normally stay so.
                if libc::mlock(start.cast(), len) != 0 {
                    NOT_LOCKED.fetch_add(1, Ordering::Relaxed);
                    for offset in (0..len).step_by(4096) {
                        std::ptr::read_volatile(start.add(offset));
                    }
                }
            }
            self.locked.store(ready as u64, Ordering::Release);
        }
        ready == self.frames()
    }

    /// Makes everything written so far playable without locking it into memory. For offline
    /// rendering, where waiting for the disk does no harm; never for a file the audio thread plays.
    pub fn use_unlocked(&self) {
        self.locked.store(self.written() as u64, Ordering::Release);
    }

    /// The whole file as interleaved stereo once it is complete, without locking it into memory.
    /// Not for the audio thread.
    pub fn complete(&self) -> Option<&[f32]> {
        let frames = self.frames();
        // SAFETY: as in `samples`, and everything is written.
        (self.written() == frames)
            .then(|| unsafe { std::slice::from_raw_parts(self.map.as_ptr().add(HEADER).cast(), frames * 2) })
    }

    /// The playable part as interleaved stereo. Safe on the audio thread.
    pub fn samples(&self) -> &[f32] {
        let frames = self.locked.load(Ordering::Acquire) as usize;
        // SAFETY: the range is mapped, aligned and fully written; the writer never touches
        // published frames again.
        unsafe { std::slice::from_raw_parts(self.map.as_ptr().add(HEADER).cast(), frames * 2) }
    }
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("shm/tests.rs");
}
