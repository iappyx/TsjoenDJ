//! The filter knob of a channel, and what else it can do: noise, crush, space and dub echo. Turned
//! away from the middle, it brings in more of its effect; the middle leaves the sound alone.
use crate::{
    Frame,
    filter::KnobFilter,
    fx::{Beat, Kind, Settings, Slot},
};

/// What the filter knob of a channel does, by number as in commands.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ColorKind {
    Filter,
    /// Filtered noise over the music.
    Noise,
    /// Fewer bits and samples.
    Crush,
    /// Reverb, with the filter at half strength.
    Space,
    /// A long echo that keeps going, with the filter at half strength.
    DubEcho,
}

impl ColorKind {
    pub const ALL: [Self; 5] = [Self::Filter, Self::Noise, Self::Crush, Self::Space, Self::DubEcho];
}

pub struct ColorFx {
    kind: ColorKind,
    amount: f32,
    filter: KnobFilter,
    slot: Slot,
    noise: u32,
}

impl ColorFx {
    /// A filter knob in the middle, set to plain filtering. `sample_rate` is in Hz. Allocates the
    /// memory of its effect, so call it off the audio thread.
    pub fn new(sample_rate: f32) -> Self {
        Self {
            kind: ColorKind::Filter,
            amount: 0.0,
            filter: KnobFilter::new(sample_rate),
            slot: Slot::new(sample_rate),
            noise: 0x1234_5678,
        }
    }

    /// Chooses what the knob does, keeping where it is turned to.
    pub fn set_kind(&mut self, kind: ColorKind) {
        if kind != self.kind {
            self.kind = kind;
            self.set(self.amount);
        }
    }

    /// Forgets the signal in the filter, keeping the settings. An echo or reverb that still
    /// rings rings out; it heals by itself if it was ever poisoned.
    pub fn reset(&mut self) {
        self.filter.reset();
    }

    /// The knob: -1 to 1, 0 in the middle.
    pub fn set(&mut self, amount: f32) {
        if !amount.is_finite() {
            return;
        }
        self.amount = amount.clamp(-1.0, 1.0);
        let a = self.amount.abs();
        let effect = |kind, amount: f32, color, beats| Settings { kind, on: amount > 0.02, amount, color, beats };
        let (filter, slot) = match self.kind {
            ColorKind::Filter | ColorKind::Noise => (self.amount, None),
            ColorKind::Crush => (0.0, Some(effect(Kind::Crusher, a, a, 1.0))),
            ColorKind::Space => (self.amount * 0.5, Some(effect(Kind::Reverb, a * 0.9, 0.75, 1.0))),
            ColorKind::DubEcho => (self.amount * 0.5, Some(effect(Kind::Echo, a, 0.85, 0.75))),
        };
        self.filter.set(filter);
        self.slot.set(slot.unwrap_or(Settings { on: false, ..Settings::default() }));
    }

    /// One output frame through the knob's effect and then its filter. `beat` gives the musical
    /// time of this frame, in beats and output frames per beat.
    #[inline]
    pub fn tick(&mut self, x: Frame, beat: Beat) -> Frame {
        let x = match self.kind {
            ColorKind::Noise => {
                self.noise ^= self.noise << 13;
                self.noise ^= self.noise >> 17;
                self.noise ^= self.noise << 5;
                let n = (self.noise as f32 / u32::MAX as f32 * 2.0 - 1.0) * 0.15 * self.amount.abs();
                [x[0] + n, x[1] + n]
            }
            _ => x,
        };
        let y = self.slot.tick(x, beat);
        self.filter.tick(y)
    }
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("color/tests.rs");
}
