//! Playing a set again on the live engine from any moment: the commands that bring the engine to
//! that moment, and the commands that follow it.
use crate::{Entry, Sources, Trace, Version, edit::snap};
use tsjoen_core::{Command, DECKS, MixerState};

/// What the engine needs to replay a set from some moment.
#[derive(Debug, Clone, PartialEq)]
pub struct Cue {
    /// Output frame of the set where the replay starts, in the set's own rate.
    pub frame: u64,
    /// To send at once: tracks, settings and positions.
    pub setup: Vec<Command>,
    /// To schedule, with frames counted from `frame`.
    pub rest: Vec<Entry>,
}

/// Leaves the listener's own setup alone: headphones and devices are not part of the set.
fn replayed(c: &Command) -> bool {
    !matches!(
        c,
        Command::Pfl { .. }
            | Command::CueMix { .. }
            | Command::HeadphoneLevel { .. }
            | Command::SplitCue { .. }
            | Command::Output { .. }
            | Command::Phones { .. }
            | Command::Record { .. }
            | Command::Mic { .. }
            | Command::MicInput { .. }
            | Command::Grab { .. }
            | Command::Shutdown
    )
}

/// Points a command at today's working files. `None` when it can't be done without them.
fn with_sources(c: &Command, sources: &Sources) -> Option<Command> {
    Some(match c {
        Command::Load { deck, track } => {
            let Some(pcm) = sources.tracks.get(&track.track_id) else {
                // Not the track before it once more.
                return Some(Command::Eject { deck: *deck });
            };
            let mut track = track.clone();
            track.pcm.clone_from(pcm);
            Command::Load { deck: *deck, track }
        }
        Command::SetVocals { deck, track_id, .. } => {
            Command::SetVocals { deck: *deck, track_id: *track_id, pcm: sources.vocals.get(track_id)?.clone() }
        }
        Command::SetStem { deck, track_id, stem, .. } => Command::SetStem {
            deck: *deck,
            track_id: *track_id,
            stem: *stem,
            pcm: sources.stem(*stem, *track_id)?.clone(),
        },
        // Sounds replaced on a pad since that night are gone; the pad keeps what is on it now.
        Command::SetSample { sample: Some(s), .. } if !s.pcm.exists() => return None,
        c => c.clone(),
    })
}

/// Prepares a replay from `frame` (output frames of the set). It starts at the trace point at or
/// before `frame`, where the positions of all decks are known exactly.
pub fn cue(version: &Version, trace: &Trace, frame: u64, sources: &Sources) -> Cue {
    let point = trace.points.iter().rev().find(|p| p.frame <= frame).copied();
    let start = point.map_or(0, |p| p.frame);
    let mut state = MixerState::default();
    for (_, e) in version.entries.iter().take_while(|(_, e)| e.frame < start) {
        state.apply(&e.command);
    }
    // Tracks that are not there now play as empty decks.
    for d in &mut state.decks {
        if d.track.as_ref().is_some_and(|t| !sources.tracks.contains_key(&t.track_id)) {
            d.track = None;
        }
        let id = d.track.as_ref().map(|t| t.track_id);
        if id.is_none_or(|id| !sources.vocals.contains_key(&id)) {
            d.vocals = None;
        }
        if id.is_none_or(|id| !sources.drums.contains_key(&id)) {
            d.drums = None;
        }
        if id.is_none_or(|id| !sources.bass.contains_key(&id)) {
            d.bass = None;
        }
    }
    let mut setup = vec![Command::StopSamples];
    for (i, d) in state.decks.iter().enumerate() {
        if d.track.is_none() {
            setup.push(Command::Eject { deck: i as u8 });
        }
    }
    setup.extend(state.to_commands().iter().filter(|c| replayed(c)).filter_map(|c| with_sources(c, sources)));
    if let Some(p) = point {
        for (i, d) in p.decks.iter().enumerate().take(DECKS) {
            let loaded = state.decks[i].track.as_ref().is_some_and(|t| t.track_id == d.track_id);
            if loaded {
                setup.push(Command::Restore {
                    deck: i as u8,
                    position: d.position,
                    cue_point: d.cue_point,
                    looped: (d.loop_end > d.loop_start).then_some((d.loop_start, d.loop_end)),
                    playing: d.playing(),
                });
            }
        }
    }
    let rest = version
        .entries
        .iter()
        .filter(|(_, e)| e.frame >= start && replayed(&e.command))
        .filter_map(|(_, e)| Some(Entry { frame: e.frame - start, command: with_sources(&e.command, sources)? }))
        .collect();
    Cue { frame: start, setup, rest }
}

/// Frames of a set at its own rate as frames of an engine running at another rate, on quanta.
pub fn convert(frames: u64, from_rate: u32, to_rate: u32) -> u64 {
    if from_rate == to_rate || from_rate == 0 {
        return frames;
    }
    snap((frames as f64 * f64::from(to_rate) / f64::from(from_rate)) as i64)
}

#[cfg(all(test, tsjoen_tests))]
mod tests {
    include!("replay/tests.rs");
}
