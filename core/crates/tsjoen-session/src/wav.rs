//! Records 24-bit stereo WAV. The header is kept up to date, so a crash costs nothing that was
//! already written.
use std::{
    fs::File,
    io::{self, Seek, SeekFrom, Write},
    path::Path,
};

/// A 24-bit stereo WAV file being written.
pub struct WavWriter {
    file: File,
    sample_rate: u32,
    bytes: u64,
    scratch: Vec<u8>,
}

impl WavWriter {
    /// Creates a new file; an existing file is never overwritten.
    pub fn create(path: &Path, sample_rate: u32) -> io::Result<Self> {
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir)?;
        }
        let file = File::options().write(true).create_new(true).open(path)?;
        let mut w = Self { file, sample_rate, bytes: 0, scratch: vec![] };
        w.header()?;
        Ok(w)
    }

    fn header(&mut self) -> io::Result<()> {
        // WAV sizes are 32-bit. Past 4 GB (about 4 hours) players read to the end of the file.
        let data = u32::try_from(self.bytes).unwrap_or(u32::MAX - 64);
        let rate = self.sample_rate;
        let mut h = Vec::with_capacity(44);
        h.extend(b"RIFF");
        h.extend((data + 36).to_le_bytes());
        h.extend(b"WAVEfmt ");
        h.extend(16u32.to_le_bytes());
        h.extend([1, 0, 2, 0]);
        h.extend(rate.to_le_bytes());
        h.extend((rate * 6).to_le_bytes());
        h.extend([6, 0, 24, 0]);
        h.extend(b"data");
        h.extend(data.to_le_bytes());
        self.file.seek(SeekFrom::Start(0))?;
        self.file.write_all(&h)?;
        self.file.seek(SeekFrom::End(0))?;
        Ok(())
    }

    /// Appends interleaved stereo samples.
    pub fn write(&mut self, samples: impl Iterator<Item = f32>) -> io::Result<()> {
        self.scratch.clear();
        for s in samples {
            let v = (s.clamp(-1.0, 1.0) * 8_388_607.0).round() as i32;
            self.scratch.extend(&v.to_le_bytes()[..3]);
        }
        if self.scratch.is_empty() {
            return Ok(());
        }
        self.file.write_all(&self.scratch)?;
        self.bytes += self.scratch.len() as u64;
        self.header()
    }
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("wav/tests.rs");
}
