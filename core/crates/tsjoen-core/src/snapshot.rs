//! The engine state published to shared memory after every audio block.
//!
//! `repr(C)` with only 8-byte fields, so Swift can read it and it can be copied word by word.
use crate::DECKS;

/// State of one deck. Positions are in source samples.
#[repr(C)]
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct DeckSnapshot {
    /// Library id of the loaded track, 0 when empty.
    pub track_id: i64,
    /// Playhead at `Snapshot::host_time`, in source samples.
    pub position: f64,
    /// Length of the track, in source samples.
    pub length: f64,
    /// Sample rate of the track in Hz.
    pub sample_rate: f64,
    /// Source samples per second the playhead moves right now; 0 when stopped.
    pub velocity: f64,
    /// Current speed including sync, as a ratio: 1.0 is the original tempo.
    pub rate: f64,
    /// Tempo heard now in BPM, 0 without a grid.
    pub bpm: f64,
    /// Where Cue goes back to, in source samples.
    pub cue_point: f64,
    /// Start of the loop, in source samples.
    pub loop_start: f64,
    /// End of the loop, in source samples; 0 when no loop is active.
    pub loop_end: f64,
    /// Peak level after the fader, linear (1.0 is full scale).
    pub peak: f64,
    /// Peak level before the fader, linear (1.0 is full scale).
    pub pre_peak: f64,
    /// Low-frequency level, linear. Drives the light in the interface.
    pub bass: f64,
    /// Offset to the sync leader, in beats, -0.5 to 0.5.
    pub phase_error: f64,
    /// Bit 0 playing, 1 synced, 2 leader, 3 looping, 4 keylock, 5 loading, 6 slip is on, 7 the song
    /// runs on underneath right now, 8 the voice is separated here, 9 it stops by itself soon, 10 the drums and the bass are separated
    /// here. See `flags`.
    pub flags: u64,
}

/// Bits in `DeckSnapshot::flags`.
pub mod flags {
    pub const PLAYING: u64 = 1;
    pub const SYNCED: u64 = 1 << 1;
    pub const LEADER: u64 = 1 << 2;
    pub const LOOPING: u64 = 1 << 3;
    pub const KEYLOCK: u64 = 1 << 4;
    pub const LOADING: u64 = 1 << 5;
    pub const SLIP: u64 = 1 << 6;
    pub const GHOST: u64 = 1 << 7;
    /// The separated voice is there, at least at the playhead.
    pub const VOCALS: u64 = 1 << 8;
    /// Playing, but it stops by itself: a cue held down, a brake or a spin-back. Play keeps it going.
    pub const STOPS_SOON: u64 = 1 << 9;
    /// The separated drums and bass are there, at least at the playhead.
    pub const DRUMS_BASS: u64 = 1 << 10;
}

#[repr(C)]
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct Snapshot {
    /// `mach_absolute_time` at which the block that ends here is heard.
    pub host_time: u64,
    /// Output frames rendered since the engine started.
    pub frames: u64,
    /// Output sample rate in Hz.
    pub sample_rate: f64,
    /// Peak level of the master, left, linear (1.0 is full scale).
    pub master_left: f64,
    /// Peak level of the master, right, linear (1.0 is full scale).
    pub master_right: f64,
    /// Limiter gain reduction in dB, 0 or negative.
    pub limiter_db: f64,
    /// Share of the block time used for rendering, 0 to 1.
    pub load: f64,
    /// Blocks that came too late for the output (dropouts) since the engine started.
    pub xruns: u64,
    /// Output frames recorded so far, 0 when not recording.
    pub recorded: u64,
    /// Sampler pads that sound, one bit each.
    pub samples: u64,
    pub decks: [DeckSnapshot; DECKS],
    /// Level of the microphone after its gain, linear; 0 when it is off.
    pub mic_level: f64,
    /// How far talkover has pulled the music down, in dB, 0 or negative.
    pub talkover_db: f64,
    /// Musical time of the leading deck, in beats, at `frames`; runs on at its own pace when
    /// nothing leads.
    pub beat: f64,
    /// Stack: its clock in beats at `frames`. It follows the leading deck, and leads when no deck
    /// plays.
    pub stack_beat: f64,
    /// Stack: the beat on which its first bar starts; bars follow every 4 beats.
    pub stack_origin: f64,
    /// Stack: its tempo in BPM.
    pub stack_bpm: f64,
    /// Stack: layers that hold a loop or are catching one, one bit each.
    pub stack_layers: u64,
    /// Stack: layers heard right now, one bit each.
    pub stack_sounding: u64,
    /// Stack: loudest sample it played in the last block, linear.
    pub stack_peak: f64,
}

/// Size of a snapshot in 64-bit words.
pub const WORDS: usize = size_of::<Snapshot>() / 8;
