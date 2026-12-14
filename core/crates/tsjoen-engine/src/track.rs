//! A loaded track, prepared off the audio thread.
use std::sync::Arc;
use tsjoen_core::{Beatgrid, HOT_CUES, LoadTrack, Stem};
use tsjoen_dsp::{Frame, finite, sinc::Sinc};
use tsjoen_media::{MediaError, PcmReader};

/// Where the samples live. Shared, so a non-real-time thread can lock pages while playing.
#[derive(Clone)]
pub enum Audio {
    File(Arc<PcmReader>),
    Memory { samples: Arc<[f32]>, sample_rate: u32 },
}

impl Audio {
    /// The part that can be played now, interleaved stereo.
    #[inline]
    pub fn samples(&self) -> &[f32] {
        match self {
            Self::File(f) => f.samples(),
            Self::Memory { samples, .. } => samples,
        }
    }

    /// Full length in source samples (frames).
    pub fn frames(&self) -> usize {
        match self {
            Self::File(f) => f.frames(),
            Self::Memory { samples, .. } => samples.len() / 2,
        }
    }

    /// Sample rate of the source in Hz.
    pub fn sample_rate(&self) -> f64 {
        match self {
            Self::File(f) => f64::from(f.sample_rate()),
            Self::Memory { sample_rate, .. } => f64::from(*sample_rate),
        }
    }
}

pub struct Track {
    pub id: i64,
    pub audio: Audio,
    /// The separated voice, sample for sample in step with `audio`.
    pub vocals: Option<Audio>,
    /// The separated drums and bass, in step with `audio` like the voice.
    pub drums: Option<Audio>,
    pub bass: Option<Audio>,
    pub grid: Option<Box<Beatgrid>>,
    pub auto_gain_db: f32,
    /// Source samples.
    pub hot_cues: [Option<f64>; HOT_CUES],
    /// Beats of the loop each hot cue starts, if it starts one.
    pub hot_loops: [Option<f64>; HOT_CUES],
    /// Where the deck parks after loading, source samples.
    pub start: f64,
}

impl Track {
    /// One frame at `pos` (source samples) with the music, the voice, the drums and the bass at
    /// their own levels. The music is what remains of the track without the separated parts, so
    /// all at 1.0 is exactly the track. Until the voice is separated at `pos` the track plays
    /// whole, whatever music and voice are set to; drums or bass that are not separated yet stay
    /// in the music. A damaged sample (not a finite number) reads as silence. Real-time safe.
    #[inline]
    pub fn read(&self, sinc: &Sinc, pos: f64, step: f64, stems: [f32; 4]) -> Frame {
        let x = finite(sinc.read(self.audio.samples(), pos, step));
        if stems == [1.0; 4] {
            return x;
        }
        let [mut music, mut voice, drums, bass] = stems;
        let vocals = Self::part(self.vocals.as_ref(), pos);
        if vocals.is_none() {
            (music, voice) = (1.0, 1.0);
        }
        let mut out = x.map(|s| s * music);
        for (samples, level) in [
            (vocals, voice),
            (Self::part(self.drums.as_ref(), pos), drums),
            (Self::part(self.bass.as_ref(), pos), bass),
        ] {
            if let Some(samples) = samples.filter(|_| level != music) {
                let p = finite(sinc.read(samples, pos, step));
                out = [0, 1].map(|c| out[c] + p[c] * (level - music));
            }
        }
        out
    }

    /// The samples of a separated part, if it reaches beyond `pos` (source samples).
    #[inline]
    fn part(audio: Option<&Audio>, pos: f64) -> Option<&[f32]> {
        audio.map(Audio::samples).filter(|s| Self::reaches(s, pos))
    }

    /// Whether a separated part has been written up to beyond `pos`, in source samples.
    fn reaches(samples: &[f32], pos: f64) -> bool {
        pos + 32.0 < (samples.len() / 2) as f64
    }

    /// Whether the voice is separated at `pos`, in source samples.
    pub fn has_vocals(&self, pos: f64) -> bool {
        self.vocals.as_ref().is_some_and(|v| Self::reaches(v.samples(), pos))
    }

    /// Whether the drums and the bass are both separated at `pos`, in source samples.
    pub fn has_drums_bass(&self, pos: f64) -> bool {
        [&self.drums, &self.bass].iter().all(|p| p.as_ref().is_some_and(|a| Self::reaches(a.samples(), pos)))
    }

    /// Where a separated part goes.
    pub fn stem_mut(&mut self, stem: Stem) -> &mut Option<Audio> {
        match stem {
            Stem::Drums => &mut self.drums,
            Stem::Bass => &mut self.bass,
        }
    }

    /// Opens the working file and locks what is decoded so far. Not for the audio thread.
    pub fn open(load: &LoadTrack) -> Result<Self, MediaError> {
        let file = PcmReader::open(&load.pcm)?;
        file.lock_ready();
        Ok(Self::new(load, Audio::File(Arc::new(file))))
    }

    /// A track from the load command and its audio, with no separated voice yet. Clones the grid,
    /// so not for the audio thread.
    pub fn new(load: &LoadTrack, audio: Audio) -> Self {
        Self {
            id: load.track_id,
            audio,
            vocals: None,
            drums: None,
            bass: None,
            grid: load.grid.clone().map(Box::new),
            auto_gain_db: load.auto_gain_db,
            hot_cues: load.hot_cues,
            hot_loops: load.hot_loops,
            start: load.start,
        }
    }
}
