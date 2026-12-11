//! The snapshot in shared memory: one writer (the audio thread), any number of readers.
//!
//! A sequence lock: the writer makes the counter odd, copies, and makes it even again. Readers
//! retry when they saw a change. The writer never waits. All data moves through atomics.
use memmap2::MmapRaw;
use std::{
    fs::{OpenOptions, Permissions},
    io,
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
    sync::atomic::{AtomicU64, Ordering, fence},
};
use tsjoen_core::{Snapshot, snapshot::WORDS};

const SIZE: usize = (WORDS + 1) * 8;

pub struct SharedSnapshot {
    map: MmapRaw,
}

impl SharedSnapshot {
    /// The snapshot file in the engine's folder. It is named after the protocol, so an engine of
    /// another version, with another layout, never maps the same file.
    pub fn path_in(dir: &Path) -> PathBuf {
        dir.join(format!("snapshot-{}.bin", crate::PROTOCOL))
    }

    /// Opens the file, creating it if needed, readable for this user only. A symbolic link is
    /// refused. An existing snapshot is kept, because it is what a crashed engine is restored
    /// from.
    pub fn open(path: &Path) -> io::Result<Self> {
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
            .open(path)?;
        file.set_permissions(Permissions::from_mode(0o600))?;
        if file.metadata()?.len() != SIZE as u64 {
            file.set_len(0)?;
            file.set_len(SIZE as u64)?;
        }
        Ok(Self { map: MmapRaw::map_raw(&file)? })
    }

    fn words(&self) -> &[AtomicU64] {
        // SAFETY: the mapping is page-aligned and holds SIZE bytes, and every process only
        // touches it through atomics.
        unsafe { std::slice::from_raw_parts(self.map.as_ptr().cast(), WORDS + 1) }
    }

    /// Publishes a snapshot. Real-time safe. There must be only one writer.
    pub fn write(&self, snapshot: &Snapshot) {
        // SAFETY: `Snapshot` is `repr(C)` and consists of 8-byte fields without padding.
        let data: &[u64; WORDS] = unsafe { &*std::ptr::from_ref(snapshot).cast() };
        let w = self.words();
        // A writer that died halfway left an odd number; `| 1` recovers from that.
        let seq = w[0].load(Ordering::Relaxed) | 1;
        w[0].store(seq, Ordering::Relaxed);
        fence(Ordering::Release);
        for (to, from) in w[1..].iter().zip(data) {
            to.store(*from, Ordering::Relaxed);
        }
        w[0].store(seq.wrapping_add(1), Ordering::Release);
    }

    /// Latest snapshot. Returns `None` in the unlikely case that the writer kept interfering
    /// or died while writing.
    pub fn read(&self) -> Option<Snapshot> {
        let w = self.words();
        for _ in 0..64 {
            let before = w[0].load(Ordering::Acquire);
            if before % 2 == 1 {
                std::hint::spin_loop();
                continue;
            }
            let mut data = [0u64; WORDS];
            for (to, from) in data.iter_mut().zip(&w[1..]) {
                *to = from.load(Ordering::Relaxed);
            }
            fence(Ordering::Acquire);
            if w[0].load(Ordering::Relaxed) == before {
                // SAFETY: same size, and every bit pattern is valid for integers and floats.
                return Some(unsafe { std::mem::transmute::<[u64; WORDS], Snapshot>(data) });
            }
        }
        None
    }
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("shm/tests.rs");
}
