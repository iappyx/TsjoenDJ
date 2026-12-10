//! Sets as they were played: the log of every command, what it adds up to, edits, and rendering
//! the set again.
pub mod edit;
pub mod log;
pub mod render;
pub mod replay;
pub mod set;
pub mod story;
mod wav;

pub use edit::{Edit, Edits, Id, Version};
pub use log::{Entry, Log, LogWriter};
pub use render::{Point, Render, Sources, Trace};
pub use replay::{Cue, cue};
pub use set::{MixStep, SetFile};
pub use story::{Action, Issue, IssueKind, Kind, Names, Play, Story, TrackInfo, Transition};
pub use wav::WavWriter;

#[derive(Debug, thiserror::Error)]
pub enum SessionError {
    #[error("the set could not be read: {0}")]
    Io(#[from] std::io::Error),
    #[error("this is not a set log of Tsjoen DJ")]
    NotALog,
}

pub type Result<T> = std::result::Result<T, SessionError>;
