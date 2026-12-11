//! Waveform overview data: three frequency bands at a fixed time resolution.
use tsjoen_dsp::eq::Splitter;

/// Time resolution of waveform data.
pub const BINS_PER_SECOND: u32 = 150;

/// One bin: peak of the low, mid and high band, and the overall RMS. Values are square-rooted
/// and scaled to 0–255, which keeps quiet detail visible.
pub type Bin = [u8; 4];

/// Computes waveform bins for a whole track.
pub fn waveform(samples: &[f32], sample_rate: u32) -> Vec<Bin> {
    let frames = samples.len() / 2;
    let per_bin = f64::from(sample_rate) / f64::from(BINS_PER_SECOND);
    let bins = (frames as f64 / per_bin).ceil() as usize;
    let mut split = Splitter::new(sample_rate as f32);
    let mut out = Vec::with_capacity(bins);
    let mut at = 0;
    for b in 0..bins {
        let end = (((b + 1) as f64 * per_bin) as usize).min(frames);
        let mut peak = [0.0f64; 3];
        let mut sum = 0.0;
        for f in samples[at * 2..end * 2].as_chunks::<2>().0 {
            let mono = f32::midpoint(f[0], f[1]);
            for (p, v) in peak.iter_mut().zip(split.tick(0, mono)) {
                *p = p.max(v.abs());
            }
            sum += f64::from(mono).powi(2);
        }
        let rms = (sum / (end - at).max(1) as f64).sqrt();
        let scale = |v: f64| (v.min(1.0).sqrt() * 255.0).round() as u8;
        // Highs carry little energy; lifting them makes hats visible next to kicks.
        out.push([scale(peak[0]), scale(peak[1] * 1.3), scale(peak[2] * 1.8), scale(rms)]);
        at = end;
    }
    out
}

/// Computes waveform bins of the separated parts of a track, at the same time resolution as
/// [`waveform`]: peak of the bass, of the rest of the music, of the drums and of the voice, square
/// rooted and scaled to 0–255. All inputs are interleaved stereo at `sample_rate` (Hz), in step
/// with `mix`; the rest is `mix` without the parts. Without `voice` it stays in the rest.
pub fn stem_waveform(mix: &[f32], voice: Option<&[f32]>, drums: &[f32], bass: &[f32], sample_rate: u32) -> Vec<Bin> {
    let frames = mix.len() / 2;
    let per_bin = f64::from(sample_rate) / f64::from(BINS_PER_SECOND);
    let bins = (frames as f64 / per_bin).ceil() as usize;
    let mono = |s: &[f32], f: usize| s.get(f * 2..f * 2 + 2).map_or(0.0, |p| f32::midpoint(p[0], p[1]));
    let mut out = Vec::with_capacity(bins);
    let mut at = 0;
    for b in 0..bins {
        let end = (((b + 1) as f64 * per_bin) as usize).min(frames);
        let mut peak = [0.0f32; 4];
        for f in at..end {
            let (d, s, v) = (mono(drums, f), mono(bass, f), voice.map_or(0.0, |v| mono(v, f)));
            let rest = mono(mix, f) - d - s - v;
            for (p, x) in peak.iter_mut().zip([s, rest, d, v]) {
                *p = p.max(if x.is_finite() { x.abs() } else { 0.0 });
            }
        }
        let scale = |v: f32| (v.min(1.0).sqrt() * 255.0).round() as u8;
        out.push(peak.map(scale));
        at = end;
    }
    out
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("waveform/tests.rs");
}
