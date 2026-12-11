//! Demo tracks, synthesised on the spot: a way to try Tsjoen DJ without music files, with known
//! tempo, key and structure for tests.
use crate::CoreError;
use std::{f32::consts::TAU, path::Path};

const SR: f32 = 44_100.0;

#[derive(Debug, Clone, uniffi::Record)]
pub struct DemoTrack {
    pub file: String,
    pub title: String,
    pub bpm: f64,
    pub key_code: String,
}

struct Song {
    title: &'static str,
    bpm: f32,
    key_code: &'static str,
    /// Four chords as semitones from A, one per bar.
    chords: [[i32; 4]; 4],
    lead: [i32; 16],
    seed: u32,
    /// Off-beat bass when true, rolling sixteenths otherwise.
    offbeat: bool,
}

const SONGS: [Song; 4] = [
    Song {
        title: "Dusk Signal",
        bpm: 122.0,
        key_code: "8A",
        chords: [[0, 3, 7, 10], [-4, 0, 3, 7], [3, 7, 10, 14], [-2, 2, 5, 9]],
        lead: [12, 0, 15, 0, 19, 0, 15, 12, 0, 22, 0, 19, 0, 15, 14, 0],
        seed: 7,
        offbeat: true,
    },
    Song {
        title: "Night Flight",
        bpm: 124.0,
        key_code: "9A",
        chords: [[7, 10, 14, 17], [3, 7, 10, 14], [-2, 2, 5, 9], [5, 9, 12, 14]],
        lead: [19, 22, 0, 26, 0, 22, 19, 0, 17, 0, 19, 0, 14, 0, 17, 0],
        seed: 21,
        offbeat: false,
    },
    Song {
        title: "Wingbeat",
        bpm: 126.5,
        key_code: "7A",
        chords: [[5, 8, 12, 15], [1, 5, 8, 12], [-4, 0, 3, 7], [3, 7, 10, 14]],
        lead: [17, 0, 0, 20, 0, 0, 24, 0, 22, 0, 0, 20, 0, 0, 15, 0],
        seed: 42,
        offbeat: true,
    },
    Song {
        title: "Low Moon",
        bpm: 120.0,
        key_code: "8B",
        chords: [[3, 7, 10, 14], [0, 3, 7, 10], [-4, 0, 3, 7], [-2, 2, 5, 9]],
        lead: [15, 0, 19, 0, 22, 0, 26, 0, 24, 0, 22, 0, 19, 0, 15, 0],
        seed: 63,
        offbeat: false,
    },
];

/// Bars per section and what plays: kick, hats, bass, pad, lead, noise sweep.
const PARTS: [(usize, [f32; 6]); 8] = [
    (16, [1.0, 0.6, 0.0, 0.0, 0.0, 0.0]),
    (16, [1.0, 1.0, 1.0, 0.35, 0.0, 0.0]),
    (16, [0.0, 0.0, 0.0, 1.0, 0.5, 0.0]),
    (8, [0.0, 0.5, 0.0, 1.0, 0.8, 1.0]),
    (32, [1.0, 1.0, 1.0, 0.8, 1.0, 0.0]),
    (16, [0.0, 0.4, 0.0, 1.0, 0.0, 1.0]),
    (24, [1.0, 1.0, 1.0, 0.8, 1.0, 0.0]),
    (16, [1.0, 0.7, 0.0, 0.0, 0.0, 0.0]),
];

fn note(semitones: i32) -> f32 {
    220.0 * 2f32.powf(semitones as f32 / 12.0)
}

/// Band-limited-enough saw: a few harmonics, darker with a lower `bright`.
fn saw(phase: f32, bright: f32) -> f32 {
    (1..=6).map(|h| (TAU * phase * h as f32).sin() / h as f32 * bright.powi(h - 1)).sum::<f32>() * 0.6
}

impl Song {
    fn render(&self) -> Vec<f32> {
        let beat = 60.0 / self.bpm * SR;
        let bars: usize = PARTS.iter().map(|p| p.0).sum();
        // A short silence first, as most files have.
        let lead_in = 0.12 * SR;
        let frames = (lead_in + bars as f32 * 4.0 * beat + SR * 2.0) as usize;
        let mut music = vec![[0.0f32; 2]; frames];
        let mut drums = vec![0.0f32; frames];
        let mut duck = vec![1.0f32; frames];
        let mut random = self.seed.wrapping_mul(2_654_435_761) | 1;
        let mut noise = move || {
            random ^= random << 13;
            random ^= random >> 17;
            random ^= random << 5;
            random as f32 / u32::MAX as f32 * 2.0 - 1.0
        };
        let mut bar = 0;
        for (length, mix) in PARTS {
            let [kick, hats, bass, pad, lead, sweep] = mix;
            for b in bar..bar + length {
                let at = |beats: f32| (lead_in + (b as f32 * 4.0 + beats) * beat) as usize;
                let chord = self.chords[b % 4];
                // Leave a gap before the next section, so changes breathe.
                let last = b + 1 == bar + length;
                for q in 0..4 {
                    if kick > 0.0 && !(last && q == 3) {
                        let start = at(q as f32);
                        for i in 0..(0.32 * SR) as usize {
                            let t = i as f32 / SR;
                            let phase = 47.0 * t + 5.0 * (1.0 - (-t * 38.0).exp());
                            let click = if i < 60 { noise() * 0.25 * (1.0 - i as f32 / 60.0) } else { 0.0 };
                            drums[start + i] += 0.72 * (-t * 11.0).exp() * (TAU * phase).sin() + click;
                        }
                        for i in 0..beat as usize {
                            if let Some(d) = duck.get_mut(start + i) {
                                *d = d.min(1.0 - 0.75 * (-(i as f32) / (beat * 0.3)).exp());
                            }
                        }
                    }
                    if kick > 0.0 && hats > 0.5 && q % 2 == 1 {
                        for i in 0..(0.18 * SR) as usize {
                            let t = i as f32 / SR;
                            drums[at(q as f32) + i] +=
                                noise() * 0.2 * (-t * 24.0).exp() + 0.12 * (-t * 30.0).exp() * (TAU * 190.0 * t).sin();
                        }
                    }
                    for s in 0..4 {
                        let level = hats * if s == 2 { 0.15 } else { 0.045 };
                        let decay = if s == 2 { 28.0 } else { 90.0 };
                        let mut held = 0.0;
                        for i in 0..(0.1 * SR) as usize {
                            let n = noise();
                            let high = n - held;
                            held = n;
                            drums[at(q as f32 + s as f32 / 4.0) + i] += high * level * (-(i as f32) / SR * decay).exp();
                        }
                    }
                }
                if bass > 0.0 {
                    let hz = note(chord[0] - 24);
                    for s in 0..16 {
                        if if self.offbeat { s % 4 == 2 || s == 15 } else { s % 4 != 0 } {
                            let len = beat * if self.offbeat { 0.42 } else { 0.22 };
                            for i in 0..len as usize {
                                let t = i as f32 / SR;
                                let env = (i as f32 / 120.0).min(1.0) * ((len - i as f32) / 400.0).min(1.0);
                                let v = 0.26 * bass * env * (saw(hz * t, 0.55) + 0.7 * (TAU * hz * t).sin());
                                let f = &mut music[at(s as f32 / 4.0) + i];
                                *f = [f[0] + v, f[1] + v];
                            }
                        }
                    }
                }
                if pad > 0.0 {
                    let len = 4.0 * beat;
                    for (v, semi) in chord.iter().enumerate() {
                        let hz = note(*semi);
                        for i in 0..len as usize {
                            let t = i as f32 / SR;
                            let env = (i as f32 / 3000.0).min(1.0) * ((len - i as f32) / 3000.0).min(1.0);
                            let open = 0.45 + 0.25 * (TAU * 0.07 * (t + b as f32)).sin();
                            let g = 0.05 * pad * env;
                            let wide = 0.0035 * if v % 2 == 0 { 1.0 } else { -1.0 };
                            let f = &mut music[at(0.0) + i];
                            f[0] += g * saw(hz * (1.0 + wide) * t, open);
                            f[1] += g * saw(hz * (1.0 - wide) * t + 0.3, open);
                        }
                    }
                }
                if lead > 0.0 {
                    for (s, semi) in self.lead.iter().enumerate().filter(|(_, n)| **n != 0) {
                        let hz = note(*semi);
                        // Each note with two echoes that move across the stereo image.
                        for echo in 0..3 {
                            let start = at(s as f32 / 4.0 + echo as f32 * 0.75);
                            let g = 0.085 * lead * 0.45f32.powi(echo);
                            let pan = [0.5, 0.15, 0.85][echo as usize];
                            for i in 0..(0.45 * SR) as usize {
                                let t = i as f32 / SR;
                                let v = g
                                    * (i as f32 / 60.0).min(1.0)
                                    * (-t * 8.0).exp()
                                    * ((TAU * hz * t).sin() + 0.4 * (TAU * hz * 2.0 * t).sin() * (-t * 14.0).exp());
                                if let Some(f) = music.get_mut(start + i) {
                                    f[0] += v * (1.0 - pan) * 1.6;
                                    f[1] += v * pan * 1.6;
                                }
                            }
                        }
                    }
                }
                if sweep > 0.0 && b + 8 >= bar + length {
                    let done = (b + 8 - bar - length) as f32 / 8.0;
                    let mut low = 0.0;
                    let len = 4.0 * beat;
                    for i in 0..len as usize {
                        let p = done + i as f32 / len / 8.0;
                        low += (noise() - low) * (0.03 + 0.6 * p);
                        let v = low * 0.12 * p * p;
                        let f = &mut music[at(0.0) + i];
                        *f = [f[0] + v, f[1] - v];
                    }
                }
            }
            bar += length;
        }
        music
            .iter()
            .zip(&drums)
            .zip(&duck)
            .flat_map(|((m, d), g)| [m[0] * g + d, m[1] * g + d].map(|v| (v * 1.25).tanh() * 0.88))
            .collect()
    }
}

pub(crate) fn wav(samples: &[f32]) -> Vec<u8> {
    let bytes = samples.len() as u32 * 2;
    let rate = SR as u32;
    let mut out = Vec::with_capacity(44 + bytes as usize);
    out.extend(b"RIFF");
    out.extend((bytes + 36).to_le_bytes());
    out.extend(b"WAVEfmt ");
    out.extend(16u32.to_le_bytes());
    out.extend([1, 0, 2, 0]);
    out.extend(rate.to_le_bytes());
    out.extend((rate * 4).to_le_bytes());
    out.extend([4, 0, 16, 0]);
    out.extend(b"data");
    out.extend(bytes.to_le_bytes());
    out.extend(samples.iter().flat_map(|s| ((s * 32_767.0) as i16).to_le_bytes()));
    out
}

/// Writes the demo tracks into a folder, skipping the ones that are there already.
#[uniffi::export]
pub fn write_demo_tracks(folder: &str) -> Result<Vec<DemoTrack>, CoreError> {
    std::fs::create_dir_all(folder).map_err(CoreError::new)?;
    std::thread::scope(|s| {
        let jobs: Vec<_> = SONGS
            .iter()
            .map(|song| {
                s.spawn(move || {
                    let path = Path::new(folder).join(format!("Tsjoen DJ - {}.wav", song.title));
                    if !path.exists() {
                        std::fs::write(&path, wav(&song.render())).map_err(CoreError::new)?;
                    }
                    Ok(DemoTrack {
                        file: path.to_string_lossy().into_owned(),
                        title: song.title.into(),
                        bpm: f64::from(song.bpm),
                        key_code: song.key_code.into(),
                    })
                })
            })
            .collect();
        jobs.into_iter()
            .map(|j| j.join().unwrap_or_else(|_| Err(CoreError::new("The demo tracks could not be made."))))
            .collect()
    })
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("demo/tests.rs");
}
