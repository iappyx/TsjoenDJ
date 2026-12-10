//! Core Audio HAL, called directly. All `unsafe` code of this crate lives here.
use crate::{
    AudioError, DevicesChanged, Renderer, Shared,
    bridge::{BridgeReader, BridgeWriter},
    render::MAX_FRAMES,
};
use std::{
    ffi::c_void,
    ptr::{null, null_mut},
    sync::{Arc, atomic::Ordering, mpsc::Sender},
};
use tsjoen_ipc::Device;

type ObjectId = u32;
type Status = i32;

#[repr(C)]
#[derive(Clone, Copy)]
struct Address {
    selector: u32,
    scope: u32,
    element: u32,
}

#[repr(C)]
struct TimeStamp {
    sample_time: f64,
    host_time: u64,
    rate_scalar: f64,
    word_clock: u64,
    smpte: [u32; 6],
    flags: u32,
    reserved: u32,
}

#[repr(C)]
struct Buffer {
    channels: u32,
    bytes: u32,
    data: *mut c_void,
}

#[repr(C)]
struct BufferList {
    count: u32,
    buffers: [Buffer; 1],
}

type IoProc = unsafe extern "C" fn(
    ObjectId,
    *const TimeStamp,
    *const BufferList,
    *const TimeStamp,
    *mut BufferList,
    *const TimeStamp,
    *mut c_void,
) -> Status;
type Listener = unsafe extern "C" fn(ObjectId, u32, *const Address, *mut c_void) -> Status;
type IoProcId = *mut c_void;

#[link(name = "CoreAudio", kind = "framework")]
unsafe extern "C" {
    fn AudioObjectGetPropertyDataSize(
        o: ObjectId,
        a: *const Address,
        qs: u32,
        q: *const c_void,
        size: *mut u32,
    ) -> Status;
    fn AudioObjectGetPropertyData(
        o: ObjectId,
        a: *const Address,
        qs: u32,
        q: *const c_void,
        size: *mut u32,
        data: *mut c_void,
    ) -> Status;
    fn AudioObjectSetPropertyData(
        o: ObjectId,
        a: *const Address,
        qs: u32,
        q: *const c_void,
        size: u32,
        data: *const c_void,
    ) -> Status;
    fn AudioObjectAddPropertyListener(o: ObjectId, a: *const Address, l: Listener, client: *mut c_void) -> Status;
    fn AudioObjectRemovePropertyListener(o: ObjectId, a: *const Address, l: Listener, client: *mut c_void) -> Status;
    fn AudioDeviceCreateIOProcID(d: ObjectId, p: IoProc, client: *mut c_void, id: *mut IoProcId) -> Status;
    fn AudioDeviceDestroyIOProcID(d: ObjectId, id: IoProcId) -> Status;
    fn AudioDeviceStart(d: ObjectId, id: IoProcId) -> Status;
    fn AudioDeviceStop(d: ObjectId, id: IoProcId) -> Status;
}

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFStringGetCString(s: *const c_void, buf: *mut u8, size: isize, encoding: u32) -> u8;
    fn CFRelease(o: *const c_void);
}

unsafe extern "C" {
    fn mach_absolute_time() -> u64;
    fn mach_timebase_info(info: *mut [u32; 2]) -> i32;
}

const fn code(s: [u8; 4]) -> u32 {
    u32::from_be_bytes(s)
}

const SYSTEM: ObjectId = 1;
const GLOBAL: u32 = code(*b"glob");
const OUTPUT: u32 = code(*b"outp");
const INPUT: u32 = code(*b"inpt");

const fn global(selector: [u8; 4]) -> Address {
    Address { selector: code(selector), scope: GLOBAL, element: 0 }
}

const fn output(selector: [u8; 4]) -> Address {
    Address { selector: code(selector), scope: OUTPUT, element: 0 }
}

const DEVICES: Address = global(*b"dev#");
const DEFAULT_OUTPUT: Address = global(*b"dOut");
const DEFAULT_INPUT: Address = global(*b"dIn ");
const INPUT_STREAMS: Address = Address { selector: code(*b"slay"), scope: INPUT, element: 0 };
const UID: Address = global(*b"uid ");
const NAME: Address = global(*b"lnam");
const RATE: Address = global(*b"nsrt");
const ALIVE: Address = global(*b"livn");
const OVERLOAD: Address = global(*b"over");
const BUFFER_FRAMES: Address = global(*b"fsiz");
const STREAMS: Address = output(*b"slay");
const LATENCY: Address = output(*b"ltnc");
const SAFETY_OFFSET: Address = output(*b"saft");

/// Current host time in ticks. Reads a register; safe on the audio thread.
pub fn host_time() -> u64 {
    // SAFETY: no arguments, no side effects.
    unsafe { mach_absolute_time() }
}

pub fn ticks_per_second() -> f64 {
    let mut info = [1u32; 2];
    // SAFETY: the array matches the two 32-bit fields of the C struct.
    unsafe { mach_timebase_info(&raw mut info) };
    1e9 * f64::from(info[1]) / f64::from(info[0])
}

fn get<T: Copy + Default>(object: ObjectId, address: Address) -> Option<T> {
    let mut value = T::default();
    let mut size = size_of::<T>() as u32;
    // SAFETY: `value` has room for `size` bytes, and only plain numbers and pointers are read.
    let status = unsafe {
        AudioObjectGetPropertyData(object, &raw const address, 0, null(), &raw mut size, (&raw mut value).cast())
    };
    (status == 0 && size as usize == size_of::<T>()).then_some(value)
}

fn set<T: Copy>(object: ObjectId, address: Address, value: T) -> bool {
    // SAFETY: passes a valid pointer with its exact size.
    unsafe {
        AudioObjectSetPropertyData(
            object,
            &raw const address,
            0,
            null(),
            size_of::<T>() as u32,
            (&raw const value).cast(),
        ) == 0
    }
}

/// Reads a property of variable size as 64-bit words, which keeps pointers aligned.
fn get_bytes(object: ObjectId, address: Address) -> Option<(Vec<u64>, usize)> {
    let mut size = 0;
    // SAFETY: standard size query followed by a read into a buffer of that size.
    unsafe {
        if AudioObjectGetPropertyDataSize(object, &raw const address, 0, null(), &raw mut size) != 0 {
            return None;
        }
        let mut data = vec![0u64; (size as usize).div_ceil(8)];
        let status =
            AudioObjectGetPropertyData(object, &raw const address, 0, null(), &raw mut size, data.as_mut_ptr().cast());
        (status == 0).then_some((data, size as usize))
    }
}

fn get_string(object: ObjectId, address: Address) -> Option<String> {
    let s = get::<usize>(object, address)? as *const c_void;
    if s.is_null() {
        return None;
    }
    let mut buf = [0u8; 1024];
    // SAFETY: `s` is a CFString we own a reference to; the buffer size is passed along.
    let ok = unsafe {
        let ok = CFStringGetCString(s, buf.as_mut_ptr(), buf.len() as isize, 0x0800_0100);
        CFRelease(s);
        ok
    };
    let end = buf.iter().position(|b| *b == 0)?;
    (ok != 0).then(|| String::from_utf8_lossy(&buf[..end]).into_owned())
}

fn output_channels(device: ObjectId) -> u32 {
    channels(device, STREAMS)
}

fn channels(device: ObjectId, streams: Address) -> u32 {
    let Some((data, size)) = get_bytes(device, streams) else {
        return 0;
    };
    if size < 8 {
        return 0;
    }
    // SAFETY: Core Audio filled the buffer with a BufferList; `count` buffers follow, and the
    // bound below keeps reads inside the data.
    unsafe {
        let list = data.as_ptr().cast::<BufferList>();
        let first = (&raw const (*list).buffers).cast::<Buffer>();
        let fit = (size - 8) / size_of::<Buffer>();
        (0..((*list).count as usize).min(fit)).map(|i| (*first.add(i)).channels).sum()
    }
}

/// Every device, with what it can play and record.
pub(crate) fn all_devices() -> Vec<(ObjectId, Device)> {
    let Some((data, size)) = get_bytes(SYSTEM, DEVICES) else {
        return vec![];
    };
    let ids = data.iter().flat_map(|w| [*w as u32, (*w >> 32) as u32]).take(size / 4);
    ids.filter_map(|id| {
        let (channels, inputs) = (output_channels(id), channels(id, INPUT_STREAMS));
        (channels + inputs > 0).then_some(())?;
        Some((id, Device { uid: get_string(id, UID)?, name: get_string(id, NAME)?, channels, inputs }))
    })
    .collect()
}

pub(crate) fn output_devices() -> Vec<(ObjectId, Device)> {
    all_devices().into_iter().filter(|(_, d)| d.channels > 0).collect()
}

/// Finds the input with this UID, or the system's default input.
pub fn find_input(uid: Option<&str>) -> Result<Target, AudioError> {
    let all: Vec<_> = all_devices().into_iter().filter(|(_, d)| d.inputs > 0).collect();
    let wanted = uid.and_then(|u| all.iter().find(|(_, d)| d.uid == u));
    let default = || {
        let id = get::<ObjectId>(SYSTEM, DEFAULT_INPUT)?;
        all.iter().find(|(i, _)| *i == id)
    };
    let (id, device) = wanted.or_else(default).ok_or(AudioError::NoDevice)?.clone();
    let sample_rate = get::<f64>(id, RATE).filter(|r| *r >= 8000.0).ok_or(AudioError::NoDevice)? as u32;
    Ok(Target { id, device, sample_rate, fallback: uid.is_some() && wanted.is_none() })
}

/// A device that was found and can be started.
#[derive(Debug, Clone)]
pub struct Target {
    id: ObjectId,
    pub device: Device,
    pub sample_rate: u32,
    /// True when the wanted device was missing.
    pub fallback: bool,
}

/// Finds the device with this UID, or the system default.
pub fn find(uid: Option<&str>) -> Result<Target, AudioError> {
    let all = output_devices();
    let wanted = uid.and_then(|u| all.iter().find(|(_, d)| d.uid == u));
    let default = || {
        let id = get::<ObjectId>(SYSTEM, DEFAULT_OUTPUT)?;
        all.iter().find(|(i, _)| *i == id)
    };
    let (id, device) = wanted.or_else(default).ok_or(AudioError::NoDevice)?.clone();
    let sample_rate = get::<f64>(id, RATE).filter(|r| *r >= 8000.0).ok_or(AudioError::NoDevice)? as u32;
    Ok(Target { id, device, sample_rate, fallback: uid.is_some() && wanted.is_none() })
}

struct Callback {
    renderer: Box<Renderer>,
    channels: usize,
    /// Ticks between the buffer's timestamp and the sound leaving the device.
    latency: u64,
    /// Host ticks per frame at the device's rate.
    ticks_per_frame: f64,
}

/// Frames a buffer has room for, by its own size.
fn room(b: &Buffer) -> usize {
    b.bytes as usize / 4 / b.channels.max(1) as usize
}

/// Silences what a buffer holds past `frames` frames.
///
/// # Safety
/// `b.data` must be null or point to `b.bytes` writable bytes.
unsafe fn silence_after(b: &mut Buffer, frames: usize) {
    let floats = b.bytes as usize / 4;
    let used = frames.min(room(b)) * b.channels as usize;
    if !b.data.is_null() && floats > used {
        // SAFETY: promised by the caller; the range ends at the buffer's own size.
        unsafe { std::slice::from_raw_parts_mut(b.data.cast::<f32>(), floats)[used..].fill(0.0) };
    }
}

unsafe extern "C" fn io_proc(
    _: ObjectId,
    _: *const TimeStamp,
    _: *const BufferList,
    _: *const TimeStamp,
    out: *mut BufferList,
    at: *const TimeStamp,
    client: *mut c_void,
) -> Status {
    // SAFETY: `client` is the Callback that lives until after AudioDeviceDestroyIOProcID, and
    // Core Audio never runs the callback twice at once. The buffers are valid for this call, and
    // every slice made of one ends within that buffer's own `bytes`.
    unsafe {
        let cb = &mut *client.cast::<Callback>();
        let count = (*out).count as usize;
        let buffers = (&raw mut (*out).buffers).cast::<Buffer>();
        if count == 0 {
            return 0;
        }
        // The device's buffer, rendered in pieces the renderer can hold. Each buffer is written
        // only as far as its own size allows.
        let total = room(&*buffers);
        let mut done = 0;
        while done < total {
            let n = (total - done).min(MAX_FRAMES);
            let later = (done as f64 * cb.ticks_per_frame) as u64;
            cb.renderer.render(n, (*at).host_time + cb.latency + later);
            let mut first = 0;
            for i in 0..count {
                let b = &mut *buffers.add(i);
                let channels = b.channels as usize;
                let fits = room(b).saturating_sub(done).min(n);
                if !b.data.is_null() && channels > 0 && fits > 0 {
                    let data =
                        std::slice::from_raw_parts_mut(b.data.cast::<f32>().add(done * channels), fits * channels);
                    cb.renderer.write(data, channels, first, cb.channels);
                }
                first += channels;
            }
            done += n;
        }
        for i in 0..count {
            silence_after(&mut *buffers.add(i), total);
        }
    }
    0
}

/// A started device.
pub struct DeviceOutput {
    device: ObjectId,
    proc_id: IoProcId,
    callback: *mut Callback,
    pub buffer_frames: u32,
}

// SAFETY: the HAL may be called from any thread, and `callback` is only touched again after
// the IO proc is gone.
unsafe impl Send for DeviceOutput {}

impl DeviceOutput {
    /// Starts playing on `target`. The renderer must run at the device's sample rate. On
    /// failure the renderer comes back.
    pub fn start(
        target: &Target,
        renderer: Box<Renderer>,
        buffer_frames: u32,
    ) -> Result<Self, (AudioError, Box<Renderer>)> {
        let id = target.id;
        set(id, BUFFER_FRAMES, buffer_frames.clamp(32, MAX_FRAMES as u32));
        let buffer_frames = get::<u32>(id, BUFFER_FRAMES).unwrap_or(buffer_frames);
        let extra = get::<u32>(id, LATENCY).unwrap_or(0) + get::<u32>(id, SAFETY_OFFSET).unwrap_or(0);
        let latency = f64::from(extra) / f64::from(target.sample_rate) * ticks_per_second();
        let callback = Box::into_raw(Box::new(Callback {
            renderer,
            channels: target.device.channels as usize,
            latency: latency as u64,
            ticks_per_frame: ticks_per_second() / f64::from(target.sample_rate),
        }));
        let mut proc_id = null_mut();
        // SAFETY: `callback` stays allocated until the proc is destroyed, here or in `halt`.
        unsafe {
            let mut status = AudioDeviceCreateIOProcID(id, io_proc, callback.cast(), &raw mut proc_id);
            if status == 0 {
                status = AudioDeviceStart(id, proc_id);
                if status != 0 {
                    AudioDeviceDestroyIOProcID(id, proc_id);
                }
            }
            if status != 0 {
                return Err((AudioError::Os(status), Box::from_raw(callback).renderer));
            }
        }
        Ok(Self { device: id, proc_id, callback, buffer_frames })
    }

    fn halt(&mut self) -> Option<Box<Renderer>> {
        if self.callback.is_null() {
            return None;
        }
        // SAFETY: stopping and destroying from outside the callback waits for a running
        // callback to finish, after which nothing else refers to the pointer.
        unsafe {
            AudioDeviceStop(self.device, self.proc_id);
            AudioDeviceDestroyIOProcID(self.device, self.proc_id);
            let callback = std::mem::replace(&mut self.callback, null_mut());
            Some(Box::from_raw(callback).renderer)
        }
    }

    pub(crate) fn stop(mut self) -> Box<Renderer> {
        self.halt().unwrap_or_else(|| std::process::abort())
    }
}

impl Drop for DeviceOutput {
    fn drop(&mut self) {
        self.halt();
    }
}

struct PhonesCallback {
    reader: BridgeReader,
    scratch: Vec<[f32; 2]>,
    ticks_per_second: f64,
    sample_rate: f64,
}

unsafe extern "C" fn phones_proc(
    _: ObjectId,
    _: *const TimeStamp,
    _: *const BufferList,
    _: *const TimeStamp,
    out: *mut BufferList,
    at: *const TimeStamp,
    client: *mut c_void,
) -> Status {
    // SAFETY: as in `io_proc`, with a PhonesCallback as the client.
    unsafe {
        let cb = &mut *client.cast::<PhonesCallback>();
        let buffers = (&raw mut (*out).buffers).cast::<Buffer>();
        let count = (*out).count as usize;
        if count == 0 {
            return 0;
        }
        // As in `io_proc`: in pieces, each buffer only as far as its own size allows.
        let total = room(&*buffers);
        let start = (*at).host_time as f64 / cb.ticks_per_second;
        let mut done = 0;
        while done < total {
            let n = (total - done).min(MAX_FRAMES);
            cb.reader.read(&mut cb.scratch[..n], start + done as f64 / cb.sample_rate);
            let mut channel = 0;
            for i in 0..count {
                let b = &mut *buffers.add(i);
                let channels = b.channels as usize;
                let fits = room(b).saturating_sub(done).min(n);
                if !b.data.is_null() && channels > 0 && fits > 0 {
                    let data =
                        std::slice::from_raw_parts_mut(b.data.cast::<f32>().add(done * channels), fits * channels);
                    for (o, f) in data.chunks_exact_mut(channels).zip(&cb.scratch) {
                        for (c, v) in o.iter_mut().enumerate() {
                            *v = f.get(channel + c).copied().unwrap_or(0.0);
                        }
                    }
                }
                channel += channels;
            }
            done += n;
        }
        for i in 0..count {
            silence_after(&mut *buffers.add(i), total);
        }
    }
    0
}

/// The second device, for headphones.
pub struct PhonesOutput {
    device: ObjectId,
    proc_id: IoProcId,
    callback: *mut PhonesCallback,
}

// SAFETY: as for DeviceOutput.
unsafe impl Send for PhonesOutput {}

/// Asks a device for a buffer size and returns what it really uses.
pub fn set_buffer(target: &Target, frames: u32) -> u32 {
    set(target.id, BUFFER_FRAMES, frames.clamp(32, MAX_FRAMES as u32));
    get::<u32>(target.id, BUFFER_FRAMES).unwrap_or(frames)
}

impl PhonesOutput {
    pub fn start(target: &Target, reader: BridgeReader) -> Result<Self, AudioError> {
        let callback = Box::into_raw(Box::new(PhonesCallback {
            reader,
            scratch: vec![[0.0; 2]; MAX_FRAMES],
            ticks_per_second: ticks_per_second(),
            sample_rate: f64::from(target.sample_rate),
        }));
        let mut proc_id = null_mut();
        // SAFETY: `callback` stays allocated until the proc is destroyed, here or in `drop`.
        unsafe {
            let mut status = AudioDeviceCreateIOProcID(target.id, phones_proc, callback.cast(), &raw mut proc_id);
            if status == 0 {
                status = AudioDeviceStart(target.id, proc_id);
                if status != 0 {
                    AudioDeviceDestroyIOProcID(target.id, proc_id);
                }
            }
            if status != 0 {
                drop(Box::from_raw(callback));
                return Err(AudioError::Os(status));
            }
        }
        Ok(Self { device: target.id, proc_id, callback })
    }
}

impl Drop for PhonesOutput {
    fn drop(&mut self) {
        // SAFETY: after destroying the proc nothing else refers to the callback.
        unsafe {
            AudioDeviceStop(self.device, self.proc_id);
            AudioDeviceDestroyIOProcID(self.device, self.proc_id);
            drop(Box::from_raw(self.callback));
        }
    }
}

struct MicCallback {
    writer: BridgeWriter,
    scratch: Vec<[f32; 2]>,
    ticks_per_second: f64,
    sample_rate: f64,
}

unsafe extern "C" fn mic_proc(
    _: ObjectId,
    _: *const TimeStamp,
    input: *const BufferList,
    input_time: *const TimeStamp,
    _: *mut BufferList,
    _: *const TimeStamp,
    client: *mut c_void,
) -> Status {
    // SAFETY: as in `io_proc`, with a MicCallback as the client and the input buffers.
    unsafe {
        let cb = &mut *client.cast::<MicCallback>();
        if input.is_null() || (*input).count == 0 {
            return 0;
        }
        let b = &*(&raw const (*input).buffers).cast::<Buffer>();
        let channels = b.channels.max(1) as usize;
        let total = room(b);
        if b.data.is_null() || total == 0 {
            return 0;
        }
        let data = std::slice::from_raw_parts(b.data.cast::<f32>(), total * channels);
        let start = (*input_time).host_time as f64 / cb.ticks_per_second;
        let mut done = 0;
        // In pieces that fit the scratch buffer, so a large device buffer is read whole.
        for piece in data.chunks(MAX_FRAMES * channels) {
            let n = piece.len() / channels;
            for (o, f) in cb.scratch.iter_mut().zip(piece.chunks_exact(channels)) {
                *o = [f[0], f.get(1).copied().unwrap_or(f[0])];
            }
            done += n;
            cb.writer.write(cb.scratch[..n].iter().copied(), start + done as f64 / cb.sample_rate);
        }
    }
    0
}

/// A microphone that is being read.
pub struct MicInput {
    device: ObjectId,
    proc_id: IoProcId,
    callback: *mut MicCallback,
}

// SAFETY: as for DeviceOutput.
unsafe impl Send for MicInput {}

impl MicInput {
    pub fn start(target: &Target, writer: BridgeWriter) -> Result<Self, AudioError> {
        let callback = Box::into_raw(Box::new(MicCallback {
            writer,
            scratch: vec![[0.0; 2]; MAX_FRAMES],
            ticks_per_second: ticks_per_second(),
            sample_rate: f64::from(target.sample_rate),
        }));
        let mut proc_id = null_mut();
        // SAFETY: `callback` stays allocated until the proc is destroyed, here or in `drop`.
        unsafe {
            let mut status = AudioDeviceCreateIOProcID(target.id, mic_proc, callback.cast(), &raw mut proc_id);
            if status == 0 {
                status = AudioDeviceStart(target.id, proc_id);
                if status != 0 {
                    AudioDeviceDestroyIOProcID(target.id, proc_id);
                }
            }
            if status != 0 {
                drop(Box::from_raw(callback));
                return Err(AudioError::Os(status));
            }
        }
        Ok(Self { device: target.id, proc_id, callback })
    }
}

impl Drop for MicInput {
    fn drop(&mut self) {
        // SAFETY: after destroying the proc nothing else refers to the callback.
        unsafe {
            AudioDeviceStop(self.device, self.proc_id);
            AudioDeviceDestroyIOProcID(self.device, self.proc_id);
            drop(Box::from_raw(self.callback));
        }
    }
}

struct Watch {
    changed: Sender<DevicesChanged>,
    shared: Arc<Shared>,
}

unsafe extern "C" fn on_change(_: ObjectId, n: u32, addresses: *const Address, client: *mut c_void) -> Status {
    // SAFETY: `client` is a Watch that is never freed; `n` addresses are valid for this call.
    unsafe {
        let watch = &*client.cast::<Watch>();
        for i in 0..n as usize {
            if (*addresses.add(i)).selector == OVERLOAD.selector {
                watch.shared.xruns.fetch_add(1, Ordering::Relaxed);
            } else {
                let _ = watch.changed.send(DevicesChanged);
            }
        }
    }
    0
}

/// Reports device changes and counts dropouts.
pub struct Watcher {
    client: *mut Watch,
    /// The output, the headphones and the microphone.
    devices: [Option<ObjectId>; 3],
}

const PER_DEVICE: [Address; 3] = [ALIVE, RATE, OVERLOAD];
/// A second device only needs watching for going away and changing its rate.
const SECOND_DEVICE: [Address; 2] = [ALIVE, RATE];

impl Watcher {
    /// There is one watcher for the life of the process; its context is deliberately leaked,
    /// because Core Audio may still deliver a notification after a listener is removed.
    pub fn new(changed: Sender<DevicesChanged>, shared: Arc<Shared>) -> Self {
        let client = Box::into_raw(Box::new(Watch { changed, shared }));
        for a in [DEVICES, DEFAULT_OUTPUT, DEFAULT_INPUT] {
            // SAFETY: the client pointer stays valid forever.
            unsafe { AudioObjectAddPropertyListener(SYSTEM, &raw const a, on_change, client.cast()) };
        }
        Self { client, devices: [None; 3] }
    }

    /// Follows this output device from now on.
    pub fn follow(&mut self, target: Option<&Target>) {
        self.watch(0, target);
    }

    /// Follows the device of the headphones from now on, if they have their own.
    pub fn follow_phones(&mut self, target: Option<&Target>) {
        self.watch(1, target);
    }

    /// Follows the device of the microphone from now on, while it is open.
    pub fn follow_mic(&mut self, target: Option<&Target>) {
        self.watch(2, target);
    }

    fn addresses(slot: usize) -> &'static [Address] {
        if slot == 0 { &PER_DEVICE } else { &SECOND_DEVICE }
    }

    /// Whether another slot already listens to `address` of `device`. One device can be the
    /// output and the microphone at once, and a listener is registered only once.
    fn covered(&self, slot: usize, device: ObjectId, address: &Address) -> bool {
        (0..3).any(|j| {
            j != slot
                && self.devices[j] == Some(device)
                && Self::addresses(j).iter().any(|a| a.selector == address.selector)
        })
    }

    fn watch(&mut self, slot: usize, target: Option<&Target>) {
        let next = target.map(|t| t.id);
        let old = self.devices[slot];
        if next == old {
            return;
        }
        self.devices[slot] = None;
        for a in Self::addresses(slot) {
            // SAFETY: as above; removing from a vanished device just returns an error.
            unsafe {
                if let Some(old) = old.filter(|d| !self.covered(slot, *d, a)) {
                    AudioObjectRemovePropertyListener(old, a, on_change, self.client.cast());
                }
                if let Some(new) = next.filter(|d| !self.covered(slot, *d, a)) {
                    AudioObjectAddPropertyListener(new, a, on_change, self.client.cast());
                }
            }
        }
        self.devices[slot] = next;
    }
}
