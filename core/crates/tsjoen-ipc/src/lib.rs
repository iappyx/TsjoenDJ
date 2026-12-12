//! How the app and the engine talk: length-prefixed `postcard` messages over a Unix socket,
//! and a snapshot in shared memory.
pub mod shm;

use serde::{Deserialize, Serialize, de::DeserializeOwned};
use std::io::{Read, Write};
use tsjoen_core::{Command, MixerState};

/// Bumped when messages or the snapshot change. A mismatch means the running engine belongs to
/// another version of the app.
pub const PROTOCOL: u32 = 12;
/// No message is anywhere near this large; anything bigger is garbage.
const MAX_MESSAGE: usize = 64 << 20;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub enum ToEngine {
    /// Asks for a `Hello` with the full state.
    Hello {
        protocol: u32,
    },
    Do(Command),
    /// Plays a set again: `setup` at once, then each `(frame, command)` that many output frames
    /// after a start the engine picks, about `lead_ms` from now. Replaces a replay in progress.
    Replay {
        setup: Vec<Command>,
        entries: Vec<(u64, Command)>,
        lead_ms: u32,
    },
    /// Stops a replay; with `take`, everything applied from now on is kept for `EndTake`.
    StopReplay {
        take: bool,
    },
    /// Hands over what was played since `StopReplay { take: true }`.
    EndTake,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub enum FromEngine {
    Hello {
        protocol: u32,
        state: Box<MixerState>,
        output: OutputInfo,
        devices: Vec<Device>,
    },
    /// The output changed, because the user asked or because a device came or went.
    Output(OutputInfo),
    Devices(Vec<Device>),
    LoadFailed {
        deck: u8,
        message: String,
    },
    Problem {
        message: String,
    },
    RecordingFailed {
        message: String,
    },
    /// The replay starts at this output frame of the engine.
    Replaying {
        base: u64,
    },
    /// Commands of the replay that just took effect, to show them.
    Replayed(Vec<Command>),
    /// What the DJ played during a take, with the output frame each took effect.
    Take(Vec<(u64, Command)>),
    /// The answer to a grab onto pad `slot`, saved as `pcm`: on the pad now as a loop at `bpm`,
    /// or `None` when it failed (a `Problem` says why).
    Grabbed {
        slot: u8,
        pcm: std::path::PathBuf,
        bpm: Option<f64>,
    },
    /// Another app connected and took over; this connection ends now. Don't reconnect.
    Replaced,
    /// The output moved to another sample rate, so the recording goes on in this new file.
    RecordingContinues {
        path: std::path::PathBuf,
    },
    /// The engine stopped a replay or a take by itself.
    ReplayStopped,
}

/// An output device as Core Audio knows it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Device {
    pub uid: String,
    pub name: String,
    /// Output channels; 0 for a device that only records.
    pub channels: u32,
    /// Input channels; 0 for a device that only plays.
    pub inputs: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct OutputInfo {
    /// Empty when no device is available and the engine runs on its own clock.
    pub name: String,
    pub channels: u32,
    pub sample_rate: u32,
    pub buffer_frames: u32,
    /// True when the chosen device is missing and this is a stand-in.
    pub fallback: bool,
    /// Name of the second device that plays the headphones; empty when there is none.
    pub phones: String,
    /// Name of the device the microphone comes from; empty while it is off.
    pub mic: String,
}

#[derive(Debug, thiserror::Error)]
pub enum IpcError {
    #[error("the connection was closed: {0}")]
    Io(#[from] std::io::Error),
    #[error("a message could not be understood: {0}")]
    Format(#[from] postcard::Error),
    #[error("a message is too large")]
    TooLarge,
}

pub fn write_message<T: Serialize>(to: &mut impl Write, message: &T) -> Result<(), IpcError> {
    let body = postcard::to_stdvec(message)?;
    if body.len() > MAX_MESSAGE {
        return Err(IpcError::TooLarge);
    }
    let mut packet = (body.len() as u32).to_le_bytes().to_vec();
    packet.extend(body);
    to.write_all(&packet)?;
    Ok(())
}

pub fn read_message<T: DeserializeOwned>(from: &mut impl Read) -> Result<T, IpcError> {
    let mut len = [0; 4];
    from.read_exact(&mut len)?;
    let len = u32::from_le_bytes(len) as usize;
    if len > MAX_MESSAGE {
        return Err(IpcError::TooLarge);
    }
    let mut body = vec![0; len];
    from.read_exact(&mut body)?;
    Ok(postcard::from_bytes(&body)?)
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("tests.rs");
}
