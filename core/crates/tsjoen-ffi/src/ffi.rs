//! C interface for hot data. See `include/tsjoen.h`.
use std::{
    ffi::{CStr, OsStr, c_char},
    os::unix::ffi::OsStrExt,
    path::Path,
    sync::{Arc, OnceLock},
};
use tsjoen_client::Client;
use tsjoen_core::Snapshot;
use tsjoen_media::{PcmReader, PcmWriter};

/// The engine connection of this process, for `tsj_snapshot`.
pub(crate) static CLIENT: OnceLock<Arc<Client>> = OnceLock::new();

#[unsafe(no_mangle)]
pub extern "C" fn tsj_snapshot_size() -> usize {
    size_of::<Snapshot>()
}

/// # Safety
/// `out` must point to writable memory for one snapshot.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tsj_snapshot(out: *mut Snapshot) -> bool {
    let Some(s) = CLIENT.get().and_then(|c| c.snapshot()) else {
        return false;
    };
    // SAFETY: promised by the caller.
    unsafe { out.write(s) };
    true
}

/// # Safety
/// `path` must be a NUL-terminated string; the other pointers must be writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tsj_pcm_open(path: *const c_char, sample_rate: *mut u32, frames: *mut u64) -> *mut PcmReader {
    // SAFETY: promised by the caller.
    let path = unsafe { CStr::from_ptr(path) };
    match PcmReader::open(Path::new(OsStr::from_bytes(path.to_bytes()))) {
        Ok(r) if r.complete().is_some() => {
            // SAFETY: promised by the caller.
            unsafe {
                sample_rate.write(r.sample_rate());
                frames.write(r.frames() as u64);
            }
            Box::into_raw(Box::new(r))
        }
        _ => std::ptr::null_mut(),
    }
}

/// # Safety
/// `reader` must come from `tsj_pcm_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tsj_pcm_samples(reader: *const PcmReader) -> *const f32 {
    // SAFETY: promised by the caller.
    unsafe { &*reader }.complete().map_or(std::ptr::null(), <[f32]>::as_ptr)
}

/// # Safety
/// `reader` must come from `tsj_pcm_open` and not be used afterwards.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tsj_pcm_close(reader: *mut PcmReader) {
    // SAFETY: promised by the caller.
    drop(unsafe { Box::from_raw(reader) });
}

/// # Safety
/// `path` must be a NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tsj_pcm_create(path: *const c_char, sample_rate: u32, frames: u64) -> *mut PcmWriter {
    // SAFETY: promised by the caller.
    let path = unsafe { CStr::from_ptr(path) };
    PcmWriter::create(Path::new(OsStr::from_bytes(path.to_bytes())), sample_rate, frames as usize)
        .map_or(std::ptr::null_mut(), |w| Box::into_raw(Box::new(w)))
}

/// # Safety
/// `writer` must come from `tsj_pcm_create`, and `samples` must hold `frames` stereo frames.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tsj_pcm_write(writer: *mut PcmWriter, samples: *const f32, frames: u64) -> bool {
    // SAFETY: promised by the caller.
    unsafe { (*writer).write(std::slice::from_raw_parts(samples, frames as usize * 2)) }
}

/// # Safety
/// `writer` must come from `tsj_pcm_create` and not be used afterwards.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tsj_pcm_finish(writer: *mut PcmWriter) -> bool {
    // SAFETY: promised by the caller.
    unsafe { Box::from_raw(writer) }.finish()
}
