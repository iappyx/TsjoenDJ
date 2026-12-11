//! The sounds that come with the sampler, synthesised on the spot.
use crate::{CoreError, demo::wav};
use std::{f32::consts::TAU, path::Path};

const SR: f32 = 44_100.0;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BuiltInSound {
    pub name: String,
    pub file: String,
}

/// Renders `seconds` of sound; `f` gets the time and a noise sample.
fn render(seconds: f32, mut f: impl FnMut(f32, f32) -> [f32; 2]) -> Vec<f32> {
    let mut n = 0x9E37_79B9u32;
    let count = (seconds * SR) as usize;
    let mut out: Vec<f32> = (0..count)
        .flat_map(|i| {
            n ^= n << 13;
            n ^= n >> 17;
            n ^= n << 5;
            // The last 5 ms fade, so no sound ends in a click.
            let end = ((count - i) as f32 / 220.0).min(1.0);
            f(i as f32 / SR, n as f32 / u32::MAX as f32 * 2.0 - 1.0).map(|v| v * end)
        })
        .collect();
    let peak = out.iter().fold(1e-6f32, |m, v| m.max(v.abs()));
    for v in &mut out {
        *v *= 0.8 / peak;
    }
    out
}

fn saw(phase: f32) -> f32 {
    (1..9).map(|h| (TAU * phase * h as f32).sin() / h as f32).sum()
}

fn air_horn() -> Vec<f32> {
    render(1.9, |t, n| {
        // Three short blasts and a long one.
        let on = [(0.0, 0.13), (0.2, 0.13), (0.4, 0.13), (0.6, 1.25)];
        let env: f32 =
            on.iter().map(|(a, d)| ((t - a) * 90.0).clamp(0.0, 1.0) * ((a + d - t) * 30.0).clamp(0.0, 1.0)).sum();
        let fall = 1.0 - 0.06 * (t - 1.3).max(0.0);
        let v: f32 = [466.0, 554.0, 698.0].iter().map(|f| saw(f * fall * t)).sum();
        let v = (v * 1.4 + n * 0.12).tanh() * env;
        [v, v]
    })
}

fn siren() -> Vec<f32> {
    let mut phase = 0.0;
    render(3.0, |t, _| {
        phase += (620.0 + 420.0 * (TAU * 0.67 * t - 1.57).sin()) / SR;
        let v = (TAU * phase).sin() + 0.3 * (TAU * phase * 2.0).sin();
        let v = (v * 1.5).tanh() * (t * 20.0).min(1.0) * ((3.0 - t) * 3.0).min(1.0);
        [v, v]
    })
}

fn laser() -> Vec<f32> {
    let mut phase = 0.0;
    render(0.5, |t, _| {
        phase += (180.0 + 4200.0 * (-t * 14.0).exp()) / SR;
        let v = saw(phase) * (-t * 7.0).exp();
        [v, v * 0.8]
    })
}

fn clap() -> Vec<f32> {
    let mut band = [0.0f32; 2];
    render(0.5, |t, n| {
        let f = 2.0 * (std::f32::consts::PI * 1300.0 / SR).sin();
        band[0] += f * band[1];
        band[1] += f * (n - band[0] - 0.6 * band[1]);
        let hits: f32 = [0.0, 0.011, 0.023].iter().map(|a| if t >= *a { (-(t - a) * 160.0).exp() } else { 0.0 }).sum();
        let v = band[1] * (hits + if t > 0.023 { 0.7 * (-(t - 0.023) * 13.0).exp() } else { 0.0 });
        [v, v]
    })
}

fn impact() -> Vec<f32> {
    let mut low = [0.0f32; 2];
    render(3.5, |t, n| {
        let phase = 34.0 * t + 6.0 * (1.0 - (-t * 18.0).exp());
        let boom = (TAU * phase).sin() * (-t * 1.6).exp();
        let dark = 0.02 + 0.25 * (-t * 5.0).exp();
        low[0] += (n - low[0]) * dark;
        low[1] += (n * (TAU * 3.0 * t).cos() - low[1]) * dark;
        let wash = (-t * 1.1).exp() * 1.1;
        [(boom * 1.6 + low[0] * wash).tanh(), (boom * 1.6 + low[1] * wash).tanh()]
    })
}

fn rise() -> Vec<f32> {
    let (mut band, mut phase) = ([0.0f32; 2], 0.0);
    render(4.0, |t, n| {
        let p = t / 4.0;
        let f = 2.0 * (std::f32::consts::PI * (200.0 * 40f32.powf(p)) / SR).sin();
        band[0] += f * band[1];
        band[1] += f * (n - band[0] - 0.3 * band[1]);
        phase += 110.0 * 4f32.powf(p) / SR;
        let v = (band[1] * 0.8 + saw(phase) * 0.25) * p * p;
        let pan = (TAU * 2.0 * t * (1.0 + p)).sin() * 0.3;
        [v * (1.0 - pan), v * (1.0 + pan)]
    })
}

fn snare_roll() -> Vec<f32> {
    let mut age = 9.0f32;
    let mut next = 0.0;
    render(3.87, |t, n| {
        // Two bars at 124 BPM, from eighths to thirty-seconds.
        if t >= next {
            age = 0.0;
            next += 60.0
                / 124.0
                / if t < 1.93 {
                    2.0
                } else if t < 2.9 {
                    4.0
                } else {
                    8.0
                };
        }
        age += 1.0 / SR;
        let v = (n * (-age * 26.0).exp() + 0.8 * (TAU * 205.0 * age).sin() * (-age * 32.0).exp())
            * (0.35 + 0.65 * t / 3.87);
        [v, v]
    })
}

fn bird() -> Vec<f32> {
    let mut phase = 0.0;
    render(2.4, |t, n| {
        // The churring of a nightjar: thirty notes a second, in two pitches.
        let high = (t * 1.3).fract() < 0.65;
        phase += if high { 1900.0 } else { 1650.0 } / SR;
        let pulse = (0.5 - 0.5 * (TAU * if high { 34.0 } else { 28.0 } * t).cos()).powi(2);
        let v = ((TAU * phase).sin() + 0.35 * (TAU * 2.0 * phase).sin() + n * 0.05) * pulse;
        let v = v * (t * 4.0).min(1.0) * ((2.4 - t) * 3.0).min(1.0);
        [v, v * 0.85]
    })
}

type Make = fn() -> Vec<f32>;
const SOUNDS: [(&str, Make); 8] = [
    ("Air Horn", air_horn),
    ("Siren", siren),
    ("Laser", laser),
    ("Clap", clap),
    ("Impact", impact),
    ("Rise", rise),
    ("Snare Roll", snare_roll),
    ("Nightjar", bird),
];

/// Writes the built-in sounds into a folder, skipping the ones that are there already.
#[uniffi::export]
pub fn write_sounds(folder: &str) -> Result<Vec<BuiltInSound>, CoreError> {
    std::fs::create_dir_all(folder).map_err(CoreError::new)?;
    SOUNDS
        .iter()
        .map(|(name, make)| {
            let path = Path::new(folder).join(format!("{name}.wav"));
            if !path.exists() {
                std::fs::write(&path, wav(&make())).map_err(CoreError::new)?;
            }
            Ok(BuiltInSound { name: (*name).into(), file: path.to_string_lossy().into_owned() })
        })
        .collect()
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("sounds/tests.rs");
}
