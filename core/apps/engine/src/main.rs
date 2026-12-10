//! The engine process. It owns the audio device and keeps playing whatever happens to the app.
//!
//! Usage: `tsjoen-engine --dir <folder> [--null]`. The folder holds the socket, the snapshot
//! and the session logs. `--null` plays to nothing, in real time, for tests.
mod ffi;
mod host;

use anyhow::{Context, bail};
use std::{
    os::unix::net::{UnixListener, UnixStream},
    path::PathBuf,
};

fn main() -> anyhow::Result<()> {
    let mut dir = None;
    let mut null = false;
    let mut args = std::env::args().skip(1);
    while let Some(a) = args.next() {
        match a.as_str() {
            "--dir" => dir = args.next().map(PathBuf::from),
            "--null" => null = true,
            _ => bail!("unknown option {a}"),
        }
    }
    let dir = dir.context("--dir is required")?;
    std::fs::create_dir_all(&dir)?;
    let socket = dir.join("engine.sock");
    if UnixStream::connect(&socket).is_ok() {
        bail!("an engine is already running in {}", dir.display());
    }
    let _ = std::fs::remove_file(&socket);
    let listener = UnixListener::bind(&socket).context("could not open the engine socket")?;
    ffi::catch_terminate();
    host::Host::new(&dir, null)?.run(listener);
    let _ = std::fs::remove_file(&socket);
    Ok(())
}
