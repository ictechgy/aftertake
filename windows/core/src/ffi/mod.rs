//! The C ABI of `aftertake_core.dll` (`include/aftertake_core.h`), which the WinUI 3 app calls through
//! `windows/WinUI/Core/NativeCore.cs`.
//!
//! The rules of the boundary:
//!
//! - **No panic crosses it.** Every function runs inside `catch_unwind`; a panic comes back as the error
//!   code `internal` and the handle stays usable.
//! - **No callbacks.** The caller asks (`command`), reads numbers (`transport_snapshot`, at its frame rate)
//!   and drains what happened meanwhile (`poll_events`). The core never calls into the caller, so there is
//!   no thread of ours inside UI code and no delegate to keep alive.
//! - **Strings are UTF-8, NUL-terminated.** One the core returns is the caller's to give back with
//!   `aftertake_core_free_string`, and only with that.
//! - **Errors are `CoreError::code()` plus a message**: in a reply as `{"ok":false,"error":{"code","message"}}`,
//!   and after a function that returns a number, from `aftertake_core_last_error` on the same thread.
//! - **A handle may be used from several threads at once** (the UI thread polling, a worker sending
//!   commands). It must not be used after `aftertake_core_destroy`.

pub mod core;
pub mod song;

use std::cell::RefCell;
use std::ffi::{c_char, CStr, CString};
use std::panic::{catch_unwind, AssertUnwindSafe};

use serde_json::Value;

use self::core::{failure, Core};
use crate::analysis::PixelOrder;
use crate::error::CoreError;

/// Changes when a function's signature or `AfterTakeTransportSnapshot`'s layout does. The app checks it
/// before anything else and refuses a DLL of another version.
pub const ABI_VERSION: u32 = 1;

/// `pixel_format` of `aftertake_core_copy_spectrogram_tile`: red, green, blue, alpha.
pub const PIXEL_RGBA8: i32 = 0;
/// Blue, green, red, alpha: `DirectXPixelFormat.B8G8R8A8UIntNormalized`, what a Win2D `CanvasBitmap` takes.
pub const PIXEL_BGRA8: i32 = 1;

/// The handle a caller holds: opaque on its side.
pub struct AfterTakeCoreHandle {
    core: Core,
}

/// What the UI reads every frame (60 Hz): the transport's numbers, with no JSON and no allocation.
///
/// The layout is fixed (`#[repr(C)]`, 96 bytes): the header's struct and `NativeCore.TransportSnapshot`
/// mirror it field for field, and `aftertake_core_transport_snapshot_size` lets the app check that they do.
#[repr(C)]
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct AfterTakeTransportSnapshot {
    /// counts the snapshots taken of this handle: one that did not move was not refreshed
    pub snapshot_seq: u64,
    /// seconds: the cursor (while playing, what is leaving the speakers now)
    pub time: f64,
    pub duration: f64,
    /// the range that repeats, in seconds (both 0 while nothing repeats)
    pub loop_start: f64,
    pub loop_end: f64,
    /// playback speed, 0.25 to 1
    pub speed: f64,
    /// the meter, 0 to 1 over −48 to 0 dBFS (0 while stopped)
    pub level_l: f64,
    pub level_r: f64,
    /// seconds between a buffer being filled and its sound, the playhead offset included
    pub output_latency: f64,
    /// bit `slot` set: that slot has audio
    pub loaded_slots_mask: u32,
    pub active_slot: i32,
    pub playing: u8,
    /// 차이 듣기: what the active slot's version took out is heard
    pub hearing_removed: u8,
    pub looping: u8,
    pub loudness_match: u8,
    /// 0: no project is open, and every other field but `snapshot_seq` is 0
    pub project_open: u8,
    pub reserved: [u8; 3],
    /// the song's sample rate (Hz)
    pub sample_rate: u32,
    /// how many times the output device changed under the stream
    pub device_changes: u32,
}

thread_local! {
    static LAST_ERROR: RefCell<Option<(String, String)>> = const { RefCell::new(None) };
}

fn set_last_error(e: &CoreError) {
    LAST_ERROR.with(|slot| *slot.borrow_mut() = Some((e.code().to_string(), e.to_string())));
}

fn clear_last_error() {
    LAST_ERROR.with(|slot| *slot.borrow_mut() = None);
}

fn panic_error(payload: Box<dyn std::any::Any + Send>) -> CoreError {
    let said = payload.downcast_ref::<&str>().map(|s| s.to_string()).or_else(|| payload.downcast_ref::<String>().cloned()).unwrap_or_else(|| "a panic".to_string());
    CoreError::Internal { message: said }
}

/// A string for the caller to own. Text with a NUL in it (none of ours has) loses the NUL.
fn give(text: String) -> *mut c_char {
    match CString::new(text) {
        Ok(s) => s.into_raw(),
        Err(e) => {
            let mut bytes = e.into_vec();
            bytes.retain(|b| *b != 0);
            CString::new(bytes).map(CString::into_raw).unwrap_or(std::ptr::null_mut())
        }
    }
}

fn give_json(value: &Value) -> *mut c_char {
    give(value.to_string())
}

/// The caller's string, or why it cannot be read.
///
/// # Safety
/// `text` is null or points at a NUL-terminated string that stays valid for the call.
unsafe fn take<'a>(text: *const c_char, what: &str) -> Result<&'a str, CoreError> {
    if text.is_null() {
        return Err(CoreError::InvalidArgument { message: format!("{what} is null") });
    }
    CStr::from_ptr(text).to_str().map_err(|_| CoreError::InvalidArgument { message: format!("{what} is not UTF-8") })
}

/// # Safety
/// `handle` is null or came from `aftertake_core_create` and has not been destroyed.
unsafe fn core_of<'a>(handle: *const AfterTakeCoreHandle) -> Result<&'a Core, CoreError> {
    handle.as_ref().map(|h| &h.core).ok_or_else(|| CoreError::InvalidArgument { message: "the handle is null".into() })
}

/// Runs `body` with no panic getting out; an error (or a panic) becomes the thread's last error and `bad`.
fn guarded<T>(bad: T, body: impl FnOnce() -> Result<T, CoreError>) -> T {
    match catch_unwind(AssertUnwindSafe(body)) {
        Ok(Ok(v)) => {
            clear_last_error();
            v
        }
        Ok(Err(e)) => {
            set_last_error(&e);
            bad
        }
        Err(payload) => {
            set_last_error(&panic_error(payload));
            bad
        }
    }
}

/// The ABI this library speaks ([`ABI_VERSION`]).
#[no_mangle]
pub extern "C" fn aftertake_core_abi_version() -> u32 {
    ABI_VERSION
}

/// `sizeof(AfterTakeTransportSnapshot)` as this library was built: the caller's struct must be as long.
#[no_mangle]
pub extern "C" fn aftertake_core_transport_snapshot_size() -> u32 {
    std::mem::size_of::<AfterTakeTransportSnapshot>() as u32
}

/// Makes a handle. `config_json` is null, empty or a JSON object (see `ffi::core::Config`). On failure it
/// returns null and, when `err_out` is not null, puts an error (`{"code","message"}`, a string to free)
/// there; on success `*err_out` is set to null.
///
/// # Safety
/// `config_json` is null or a NUL-terminated string; `err_out` is null or points at a writable pointer.
#[no_mangle]
pub unsafe extern "C" fn aftertake_core_create(config_json: *const c_char, err_out: *mut *mut c_char) -> *mut AfterTakeCoreHandle {
    if !err_out.is_null() {
        *err_out = std::ptr::null_mut();
    }
    let made = catch_unwind(AssertUnwindSafe(|| {
        let config = if config_json.is_null() { "" } else { take(config_json, "config_json")? };
        Core::new(config)
    }));
    let error = match made {
        Ok(Ok(core)) => {
            clear_last_error();
            return Box::into_raw(Box::new(AfterTakeCoreHandle { core }));
        }
        Ok(Err(e)) => e,
        Err(payload) => panic_error(payload),
    };
    set_last_error(&error);
    if !err_out.is_null() {
        *err_out = give_json(&failure(&error)["error"]);
    }
    std::ptr::null_mut()
}

/// Ends a handle: playback stops, engine commands still running are stopped, the project is closed. Null
/// is fine. The handle must not be used again.
///
/// # Safety
/// `handle` is null or came from `aftertake_core_create` and has not been destroyed; no other thread is
/// inside a call with it.
#[no_mangle]
pub unsafe extern "C" fn aftertake_core_destroy(handle: *mut AfterTakeCoreHandle) {
    if handle.is_null() {
        return;
    }
    let owned = Box::from_raw(handle);
    // a panic while it is taken apart must not cross the boundary either
    let _ = catch_unwind(AssertUnwindSafe(move || drop(owned)));
}

/// One command (`{"type":"Seek","time":12.5}`); the reply is a JSON object with `"ok"`, a string to free.
/// Never null but when memory runs out.
///
/// # Safety
/// `handle` as for every call; `cmd_json` is null or a NUL-terminated string.
#[no_mangle]
pub unsafe extern "C" fn aftertake_core_command(handle: *mut AfterTakeCoreHandle, cmd_json: *const c_char) -> *mut c_char {
    let reply = catch_unwind(AssertUnwindSafe(|| -> Result<Value, CoreError> {
        let core = core_of(handle)?;
        Ok(core.command(take(cmd_json, "cmd_json")?))
    }));
    let value = match reply {
        Ok(Ok(v)) => v,
        Ok(Err(e)) => failure(&e),
        Err(payload) => failure(&panic_error(payload)),
    };
    give_json(&value)
}

/// Fills `out` with the transport as it is now. Returns 0, or -1 (a null argument; `out` is then untouched).
/// Cheap enough for every frame: no JSON, no allocation on the caller's side, one short lock.
///
/// # Safety
/// `handle` as for every call; `out` is null or points at a writable `AfterTakeTransportSnapshot`.
#[no_mangle]
pub unsafe extern "C" fn aftertake_core_transport_snapshot(handle: *const AfterTakeCoreHandle, out: *mut AfterTakeTransportSnapshot) -> i32 {
    guarded(-1, || {
        let core = core_of(handle)?;
        if out.is_null() {
            return Err(CoreError::InvalidArgument { message: "out is null".into() });
        }
        let s = core.snapshot();
        *out = AfterTakeTransportSnapshot {
            snapshot_seq: s.seq,
            time: s.time,
            duration: s.duration,
            loop_start: s.loop_start,
            loop_end: s.loop_end,
            speed: s.speed,
            level_l: s.level_l,
            level_r: s.level_r,
            output_latency: s.output_latency,
            loaded_slots_mask: s.loaded_slots_mask,
            active_slot: s.active_slot,
            playing: u8::from(s.playing),
            hearing_removed: u8::from(s.hearing_removed),
            looping: u8::from(s.looping),
            loudness_match: u8::from(s.loudness_match),
            project_open: u8::from(s.project_open),
            reserved: [0; 3],
            sample_rate: s.sample_rate,
            device_changes: s.device_changes,
        };
        Ok(0)
    })
}

/// What happened since the last call, oldest first: a JSON array (`[]` when nothing did), a string to free.
/// `files_changed` (project files another process wrote), `engine_progress` and `engine_done` (a
/// `RunEngine` job), `playing_changed` (the song ran to its end).
///
/// # Safety
/// `handle` as for every call.
#[no_mangle]
pub unsafe extern "C" fn aftertake_core_poll_events(handle: *mut AfterTakeCoreHandle) -> *mut c_char {
    let events = catch_unwind(AssertUnwindSafe(|| core_of(handle).map(|core| core.poll_events())));
    match events {
        Ok(Ok(list)) => {
            clear_last_error();
            give_json(&Value::Array(list))
        }
        Ok(Err(e)) => {
            set_last_error(&e);
            give("[]".to_string())
        }
        Err(payload) => {
            set_last_error(&panic_error(payload));
            give("[]".to_string())
        }
    }
}

/// Copies `count` blocks of a slot's waveform peaks, from block `first`, into `out_min` and `out_max`
/// (each `count` floats; either may be null). The peaks are the ones `ComputePeaks` made for that slot.
/// Returns how many blocks were copied (fewer at the end, 0 past it), or -1.
///
/// # Safety
/// `handle` as for every call; `out_min` and `out_max` are null or point at `count` writable floats.
#[no_mangle]
pub unsafe extern "C" fn aftertake_core_copy_peaks(handle: *const AfterTakeCoreHandle, slot: u32, first: u64, count: u32, out_min: *mut f32, out_max: *mut f32) -> i32 {
    guarded(-1, || {
        let peaks = core_of(handle)?.peaks(slot as usize)?;
        let first = usize::try_from(first).unwrap_or(usize::MAX).min(peaks.mins.len());
        let n = (count as usize).min(peaks.mins.len() - first).min(i32::MAX as usize);
        if !out_min.is_null() {
            std::ptr::copy_nonoverlapping(peaks.mins[first..].as_ptr(), out_min, n);
        }
        if !out_max.is_null() {
            std::ptr::copy_nonoverlapping(peaks.maxs[first..].as_ptr(), out_max, n);
        }
        Ok(n as i32)
    })
}

/// Copies one tile of a slot's spectrogram as opaque pixels, 4 bytes each, row by row from the top (the
/// highest frequency), in the light ramp or (`dark` not 0) the dark one, as [`PIXEL_RGBA8`] or
/// [`PIXEL_BGRA8`]. The spectrogram is the one `ComputeSpectrogram` made for that slot.
///
/// Returns the bytes the tile takes (`width * height * 4`) and sets `out_width` and `out_height` (either may
/// be null). The pixels are written only when `out` is not null and `capacity` is at least that many bytes:
/// call it once with a null `out` to size the buffer. -1 on an error.
///
/// # Safety
/// `handle` as for every call; `out` is null or points at `capacity` writable bytes; `out_width` and
/// `out_height` are null or point at a writable `u32`.
#[no_mangle]
pub unsafe extern "C" fn aftertake_core_copy_spectrogram_tile(
    handle: *const AfterTakeCoreHandle,
    slot: u32,
    tile: u32,
    pixel_format: i32,
    dark: i32,
    out: *mut u8,
    capacity: usize,
    out_width: *mut u32,
    out_height: *mut u32,
) -> i32 {
    guarded(-1, || {
        let order = match pixel_format {
            PIXEL_RGBA8 => PixelOrder::Rgba,
            PIXEL_BGRA8 => PixelOrder::Bgra,
            other => return Err(CoreError::InvalidArgument { message: format!("pixel format {other} (0 = RGBA8, 1 = BGRA8)") }),
        };
        let core = core_of(handle)?;
        let view = core.spectrogram_tile(slot as usize, tile as usize)?;
        let bytes = view.width.checked_mul(view.rows).and_then(|n| n.checked_mul(4))
            .and_then(|n| i32::try_from(n).ok())
            .ok_or_else(|| CoreError::Internal { message: "a tile of more than 2 GB".into() })?;
        if !out_width.is_null() { *out_width = view.width as u32; }
        if !out_height.is_null() { *out_height = view.rows as u32; }
        if !out.is_null() && capacity >= bytes as usize {
            // SAFETY: the pinned view yields exactly width * rows pixels and out has room
            // for all of them. The caller may supply uninitialized bytes.
            for (i, pixel) in view.pixels(dark != 0, order).enumerate() {
                out.cast::<[u8; 4]>().add(i).write(pixel);
            }
        }
        Ok(bytes)
    })
}

/// Why the last call on this thread that returns a number gave -1 (or `create` gave null):
/// `{"code","message"}`, a string to free; null when that call went well.
#[no_mangle]
pub extern "C" fn aftertake_core_last_error() -> *mut c_char {
    let last = catch_unwind(|| LAST_ERROR.with(|slot| slot.borrow().clone()));
    match last {
        Ok(Some((code, message))) => give_json(&serde_json::json!({"code": code, "message": message})),
        _ => std::ptr::null_mut(),
    }
}

/// Gives back a string the core returned. Null is fine; any other pointer must be one of ours, once.
///
/// # Safety
/// `text` is null or a string returned by this library that has not been freed.
#[no_mangle]
pub unsafe extern "C" fn aftertake_core_free_string(text: *mut c_char) {
    if !text.is_null() {
        let _ = catch_unwind(AssertUnwindSafe(|| drop(CString::from_raw(text))));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::mem::{align_of, offset_of, size_of};

    /// The layout the header and `NativeCore.cs` are written against, offset by offset.
    #[test]
    fn the_snapshots_layout_is_the_headers() {
        type S = AfterTakeTransportSnapshot;
        assert_eq!((size_of::<S>(), align_of::<S>()), (96, 8));
        let offsets = [
            offset_of!(S, snapshot_seq),
            offset_of!(S, time),
            offset_of!(S, duration),
            offset_of!(S, loop_start),
            offset_of!(S, loop_end),
            offset_of!(S, speed),
            offset_of!(S, level_l),
            offset_of!(S, level_r),
            offset_of!(S, output_latency),
            offset_of!(S, loaded_slots_mask),
            offset_of!(S, active_slot),
            offset_of!(S, playing),
            offset_of!(S, hearing_removed),
            offset_of!(S, looping),
            offset_of!(S, loudness_match),
            offset_of!(S, project_open),
            offset_of!(S, reserved),
            offset_of!(S, sample_rate),
            offset_of!(S, device_changes),
        ];
        assert_eq!(offsets, [0, 8, 16, 24, 32, 40, 48, 56, 64, 72, 76, 80, 81, 82, 83, 84, 85, 88, 92]);
        assert_eq!(aftertake_core_transport_snapshot_size(), 96);
    }

    #[test]
    fn a_panic_stops_at_the_boundary_and_is_the_error_internal() {
        let out = guarded(-1, || -> Result<i32, CoreError> { panic!("a fault of ours") });
        assert_eq!(out, -1);
        let said = aftertake_core_last_error();
        assert!(!said.is_null());
        // SAFETY: a string this library just returned, freed once below
        let text = unsafe { CStr::from_ptr(said) }.to_str().unwrap().to_string();
        unsafe { aftertake_core_free_string(said) };
        let error: Value = serde_json::from_str(&text).unwrap();
        assert_eq!(error["code"], "internal");
        assert!(error["message"].as_str().unwrap().contains("a fault of ours"));
        // and a call that goes well clears it
        assert_eq!(guarded(-1, || Ok(7)), 7);
        assert!(aftertake_core_last_error().is_null());
    }

    /// The header and the C# binding say the same thing as this file: every exported function is declared in
    /// both, the struct has the same fields in the same order, and the constants agree.
    #[test]
    fn the_header_and_the_csharp_binding_declare_what_is_exported() {
        let here = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
        let source = std::fs::read_to_string(here.join("src/ffi/mod.rs")).unwrap();
        let header = std::fs::read_to_string(here.join("include/aftertake_core.h")).unwrap();
        let csharp = std::fs::read_to_string(here.join("../WinUI/Core/NativeCore.cs")).unwrap();

        let exported: Vec<&str> = source
            .lines()
            .filter_map(|l| l.trim_start().strip_prefix("pub unsafe extern \"C\" fn ").or_else(|| l.trim_start().strip_prefix("pub extern \"C\" fn ")))
            .map(|rest| rest.split('(').next().unwrap())
            .collect();
        assert_eq!(exported.len(), 11, "{exported:?}");
        for name in &exported {
            assert!(header.contains(&format!("{name}(")), "{name} is not in aftertake_core.h");
            assert!(csharp.contains(&format!(" {name}(")), "{name} is not in NativeCore.cs");
        }

        let fields = ["snapshot_seq", "time", "duration", "loop_start", "loop_end", "speed", "level_l", "level_r", "output_latency", "loaded_slots_mask", "active_slot", "playing", "hearing_removed", "looping", "loudness_match", "project_open", "reserved", "sample_rate", "device_changes"];
        let order = |text: &str, names: &[String]| -> Vec<usize> { names.iter().map(|n| text.find(n.as_str()).unwrap_or_else(|| panic!("{n} is missing"))).collect() };
        let c_struct = &header[header.find("typedef struct AfterTakeTransportSnapshot").unwrap()..];
        let in_c = order(c_struct, &fields.iter().map(|f| format!(" {f}")).collect::<Vec<_>>());
        assert!(in_c.windows(2).all(|w| w[0] < w[1]), "the header's struct is in another order");
        let cs_struct = &csharp[csharp.find("public unsafe struct TransportSnapshot").unwrap()..];
        let pascal = |f: &str| f.split('_').map(|p| p[..1].to_uppercase() + &p[1..]).collect::<String>();
        let in_cs = order(cs_struct, &fields.iter().map(|f| if *f == "reserved" { " Reserved[3];".to_string() } else { format!(" {};", pascal(f)) }).collect::<Vec<_>>());
        assert!(in_cs.windows(2).all(|w| w[0] < w[1]), "NativeCore.TransportSnapshot is in another order");

        assert!(header.contains(&format!("#define AFTERTAKE_CORE_ABI_VERSION {ABI_VERSION}u")));
        assert!(csharp.contains(&format!("public const uint AbiVersion = {ABI_VERSION};")));
        assert!(header.contains("_Static_assert(sizeof(AfterTakeTransportSnapshot) == 96") || header.contains("static_assert(sizeof(AfterTakeTransportSnapshot) == 96"));
        assert!(csharp.contains("public const int TransportSnapshotSize = 96;"));
        assert!(header.contains(&format!("#define AFTERTAKE_PIXEL_RGBA8 {PIXEL_RGBA8}")) && header.contains(&format!("#define AFTERTAKE_PIXEL_BGRA8 {PIXEL_BGRA8}")));
    }
}
