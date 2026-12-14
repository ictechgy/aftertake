//! The audio thread allocates nothing and frees nothing.
//!
//! A heap call on the audio thread can wait on a lock some other thread holds for as long as it likes: a
//! dropout. So this test binary counts every call into the allocator made while a render runs, and expects
//! none: not in `RenderState::render` with everything going on at once (a switch fading, tails fading,
//! a loop seam, stems gliding, a difference tap, a source ending), and not in the player's whole chain
//! (speed, band filter, sample-rate converter) as a device's callback drives it.
//!
//! What it cannot see: the time stretch is C++ (Signalsmith) and allocates with the C++ runtime, not through
//! Rust's allocator. It sizes its buffers when it is made and is run once through there
//! (`native/player_stretch.cpp`), which is the same promise, kept by construction rather than counted here.

use std::alloc::{GlobalAlloc, Layout, System};
use std::cell::Cell;
use std::sync::atomic::{AtomicUsize, Ordering};

use aftertake_core::audio::{removed, LoopRange, OutputFormat, OutputKind, Pcm, Player, RenderState, MASTER_SLOT, STEM_COUNT};

struct Counting;

static CALLS: AtomicUsize = AtomicUsize::new(0);

thread_local! {
    /// Whether this thread's heap calls are counted (const: reading it allocates nothing itself).
    static COUNTED: Cell<bool> = const { Cell::new(false) };
}

fn note() {
    if COUNTED.try_with(|c| c.get()).unwrap_or(false) {
        CALLS.fetch_add(1, Ordering::SeqCst);
    }
}

// SAFETY: every call goes on to the system allocator unchanged; this only counts.
unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        note();
        System.alloc(layout)
    }
    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        note();
        System.alloc_zeroed(layout)
    }
    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        note();
        System.dealloc(ptr, layout)
    }
    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        note();
        System.realloc(ptr, layout, new_size)
    }
}

#[global_allocator]
static ALLOCATOR: Counting = Counting;

/// How many times `body` called the allocator (allocations, frees and resizes), on this thread.
fn heap_calls(body: impl FnOnce()) -> usize {
    let before = CALLS.load(Ordering::SeqCst);
    COUNTED.with(|c| c.set(true));
    body();
    COUNTED.with(|c| c.set(false));
    CALLS.load(Ordering::SeqCst) - before
}

fn sound(level: f32, frames: usize) -> Option<Pcm> {
    Some(Pcm::from_samples(2, 48000.0, (0..frames * 2).map(|i| level * ((i / 2) as f32 * 0.01).sin()).collect()).unwrap())
}

#[test]
fn the_counter_sees_an_allocation() {
    let calls = heap_calls(|| drop(std::hint::black_box(vec![0u8; 64])));
    assert!(calls >= 2, "an allocation and its free: {calls}");
}

#[test]
fn render_makes_0_allocations_with_everything_going_on() {
    let st = RenderState::new();
    let n = 48000;
    st.with(|s| {
        s.sources[0] = sound(0.5, n);
        s.sources[1] = sound(0.4, n);
        s.sources[2] = sound(0.3, n - 20000); // one that ends early
        s.sources[MASTER_SLOT] = sound(0.45, n);
        s.sources[13] = sound(0.44, n);
        for i in 0..STEM_COUNT {
            s.stems[i] = sound(0.03, n);
        }
        s.recompute_length();
        s.fade_frames = 240;
        s.ramp_frames = 480;
        s.seam_frames = 480;
        s.end_frames = 480;
        s.position = 1000;
        s.start();
    });
    let (mut l, mut r) = (vec![0.0f32; 512], vec![0.0f32; 512]);
    let mut total = 0;
    let mut render = |frames: usize, total: &mut usize| {
        *total += heap_calls(|| st.render(&mut l[..frames], Some(&mut r[..frames])));
    };

    // the rise after play
    render(512, &mut total);
    // a stem solo gliding in, then a switch fading, a jump (a tail with its own stem mix), a level glide
    st.with(|s| s.set_stem_mix(0.0, &[1.0, 0.0, 1.0]));
    render(100, &mut total);
    st.with(|s| s.switch_to(1));
    render(100, &mut total);
    st.with(|s| s.jump(9000));
    st.with(|s| s.install_gains(&[1.0, 2.0], false));
    render(300, &mut total);
    // every tail slot in use, and one pushed out
    for k in 0..12 {
        st.with(|s| s.jump(2000 + k * 1500));
        render(40, &mut total);
    }
    assert!(st.with(|s| s.tails.iter().filter(|t| t.left > 0).count()) >= 6);
    // a loop, round its seam twice, while the tails finish (they keep their audio: nothing is freed here)
    st.with(|s| s.change_loop(Some(LoopRange::new(20000, 21500)), 256));
    for _ in 0..8 {
        render(512, &mut total);
    }
    assert!(st.with(|s| !s.tailing()));
    // a difference tap, a codec difference, back; then 이 구간 반복 off, the short source's end and the song's
    st.with(|s| s.switch_to(removed(1)));
    render(512, &mut total);
    st.with(|s| s.switch_to(removed(13)));
    render(512, &mut total);
    st.with(|s| s.switch_to(2));
    st.with(|s| s.move_to(27500, None, 256));
    for _ in 0..3 {
        render(512, &mut total); // across frame 28000, where slot 2 ends
    }
    st.with(|s| s.switch_to(0));
    st.with(|s| s.jump(47500));
    render(512, &mut total);
    render(512, &mut total); // past the end: it stops
    assert!(!st.with(|s| s.playing));
    // a pause's tail alone, and silence
    st.with(|s| {
        s.jump(1000);
        s.start();
    });
    render(512, &mut total);
    st.with(|s| s.pause(256));
    render(512, &mut total);
    render(512, &mut total);

    assert_eq!(total, 0, "allocator calls on the render thread");
    // the audio the tails held is released here, by the control side
    let done = st.with(|s| s.take_finished_tails());
    assert!(!done.is_empty());
}

#[test]
fn the_players_whole_chain_makes_0_allocations_in_a_device_callback() {
    // a 44.1 kHz song on a 48 kHz device: mixer, band filter and converter (and the stretch at half speed)
    let rate = 44100.0;
    let song = Pcm::from_samples(2, rate, (0..88200 * 2).map(|i| 0.4 * ((i / 2) as f32 * 0.02).sin()).collect()).unwrap();
    let fix = Pcm::from_samples(2, rate, (0..88200 * 2).map(|i| 0.3 * ((i / 2) as f32 * 0.02).sin()).collect()).unwrap();
    let p = Player::with_output(rate, 2, OutputKind::Headless(OutputFormat { sample_rate: 48000.0, channels: 2 }));
    p.set_source(0, Some(song));
    p.set_source(1, Some(fix));
    p.play();
    let mut buffer = vec![0.0f32; 1024 * 2];
    let mut total = 0;
    let mut callback = |total: &mut usize| *total += heap_calls(|| assert!(p.pump_into(&mut buffer)));

    callback(&mut total);
    p.set_band(Some((300.0, 3000.0)));
    callback(&mut total);
    assert!(p.set_active(1));
    callback(&mut total);
    p.set_loop(Some((0.2, 0.3)));
    for _ in 0..6 {
        callback(&mut total);
    }
    let rust_only = total;
    // slower, at the same pitch: the Rust side of the stretch call (its buffers were made with the chain)
    p.set_rate(0.5);
    for _ in 0..6 {
        callback(&mut total);
    }
    p.set_rate(1.0);
    p.set_band(None);
    callback(&mut total);
    assert_eq!((rust_only, total), (0, 0), "allocator calls in the device callback");
    assert!(buffer.iter().any(|v| v.abs() > 0.01), "and it did play");
}
