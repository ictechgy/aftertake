//! `RenderTests.swift`, test for test: offline checks of the render loop: sample-locked sources, click-free
//! switches, seamless loops.
//!
//! Each test has its Swift name in snake_case (`testSwitchIsSampleLockedAndCrossfaded` is
//! `switch_is_sample_locked_and_crossfaded`), the same audio, the same steps and the same numbers.

use super::pcm::Pcm;
use super::player::Player;
use super::render::*;
use crate::files::atomic::testdir::TestDir;

/// A sound with the same samples on both sides, at 48 kHz.
fn pcm(values: &[f32]) -> Option<Pcm> {
    Some(Pcm::from_samples(2, 48000.0, values.iter().flat_map(|v| [*v, *v]).collect()).unwrap())
}

fn flat(v: f32, n: usize) -> Option<Pcm> {
    pcm(&vec![v; n])
}

/// The left side of `n` frames rendered.
fn render(st: &RenderState, n: usize) -> Vec<f32> {
    let (mut l, mut r) = (vec![0.0f32; n], vec![0.0f32; n]);
    st.render(&mut l, Some(&mut r));
    l
}

fn steps(out: &[f32]) -> Vec<f32> {
    out.windows(2).map(|w| (w[1] - w[0]).abs()).collect()
}

fn max(v: &[f32]) -> f32 {
    v.iter().copied().fold(f32::NEG_INFINITY, f32::max)
}

fn min(v: &[f32]) -> f32 {
    v.iter().copied().fold(f32::INFINITY, f32::min)
}

fn max_abs(v: &[f32]) -> f32 {
    v.iter().map(|x| x.abs()).fold(0.0, f32::max)
}

fn rises(v: &[f32]) -> bool {
    v.windows(2).all(|w| w[1] >= w[0] - 1e-7)
}

fn falls(v: &[f32]) -> bool {
    v.windows(2).all(|w| w[1] <= w[0] + 1e-7)
}

fn lp(lo: i64, hi: i64) -> Option<LoopRange> {
    Some(LoopRange::new(lo, hi))
}

fn sine(hz: f64, n: usize) -> Vec<f32> {
    (0..n).map(|i| (i as f64 * 2.0 * std::f64::consts::PI * hz / 48000.0).sin() as f32).collect()
}

/// `XCTAssertEqual(a, b, accuracy:)`.
macro_rules! near {
    ($a:expr, $b:expr, $acc:expr) => {{
        let (a, b, acc) = ($a as f64, $b as f64, $acc as f64);
        assert!((a - b).abs() <= acc, "{} is not within {} of {}", a, acc, b);
    }};
    ($a:expr, $b:expr, $acc:expr, $($why:tt)+) => {{
        let (a, b, acc) = ($a as f64, $b as f64, $acc as f64);
        assert!((a - b).abs() <= acc, "{}: {} is not within {} of {}", format!($($why)+), a, acc, b);
    }};
}

#[test]
fn stems_mix_again_once_the_fade_from_the_difference_is_over() {
    let st = RenderState::new();
    let n = 4800;
    st.with(|s| {
        s.sources[0] = flat(0.5, n); // original
        s.sources[1] = flat(0.2, n); // a fix
        s.stems[0] = flat(0.1, n); // one stem
        s.recompute_length();
        s.fade_frames = 240;
        s.playing = true;
        s.active = removed(1); // hearing what the fix took out
    });
    let _ = render(&st, 480);
    // a solo from there: back to the original, which then plays only that stem
    st.with(|s| {
        s.previous = s.active;
        s.active = 0;
        s.fade_left = s.fade_frames;
        s.base_target = 0.0;
        s.coef_target[0] = 1.0;
    });
    let _ = render(&st, 480); // the crossfade itself stays plain
    let out = render(&st, 960);
    near!(*out.last().unwrap(), 0.1, 1e-4); // then only the stem, not the whole original
}

#[test]
fn the_fourteenth_stem_other_mixes_like_the_rest() {
    // engine stems.py has 14 parts: Suno's twelve, the 2-track instrumental and a local split's "other"
    assert_eq!(STEM_COUNT, 14);
    let st = RenderState::new();
    let n = 4800;
    st.with(|s| {
        assert_eq!(s.stems.len(), 14);
        assert_eq!(s.coef.len(), 14);
        s.sources[0] = flat(0.5, n); // original
        s.stems[0] = flat(0.3, n); // vocals
        s.stems[13] = flat(0.1, n); // other, the 14th
        s.recompute_length();
        let mut coefs = [0.0f32; STEM_COUNT];
        coefs[13] = 1.0;
        s.set_stem_mix(0.0, &coefs); // solo "other", set while stopped: at once
        assert_eq!(s.coef[13], 1.0);
        s.playing = true;
    });
    let solo = render(&st, 960);
    near!(*solo.last().unwrap(), 0.1, 1e-4); // only the 14th stem, not the song or the vocal
    st.with(|s| {
        let mut coefs = [0.0f32; STEM_COUNT];
        coefs[0] = 1.0;
        coefs[13] = 1.0;
        s.set_stem_mix(0.0, &coefs); // vocals + other: they add up, gliding there
    });
    let both = render(&st, 2400);
    near!(*both.last().unwrap(), 0.4, 1e-4);
}

#[test]
fn switch_is_sample_locked_and_crossfaded() {
    let st = RenderState::new();
    let ramp: Vec<f32> = (0..48000).map(|i| i as f32 / 48000.0).collect(); // original: rising ramp
    st.with(|s| {
        s.sources[0] = pcm(&ramp);
        s.sources[1] = pcm(&ramp.iter().map(|v| v + 0.5).collect::<Vec<_>>()); // candidate: same ramp, +0.5
        s.recompute_length();
        s.fade_frames = 240;
        s.playing = true;
        s.position = 1000;
    });
    let a = render(&st, 100);
    near!(a[0], ramp[1000], 1e-6);
    st.with(|s| {
        s.previous = 0;
        s.active = 1;
        s.fade_left = s.fade_frames;
    });
    let b = render(&st, 400);
    // position kept running: frame 1100 onwards, blending from original to candidate over 240 frames
    near!(b[0], ramp[1100], 0.01);
    near!(b[399], ramp[1499] + 0.5, 1e-6);
    assert!(max(&steps(&b)) < 0.5 / 240.0 + 1e-3, "no step larger than the crossfade slope");
}

#[test]
fn loop_wraps_and_seam_is_smooth() {
    let st = RenderState::new();
    let sine = sine(100.0, 48000);
    st.with(|s| {
        s.sources[0] = pcm(&sine);
        s.recompute_length();
        s.fade_frames = 240;
        s.loop_ = lp(4800, 9600 + 37); // not a whole number of periods
        s.position = 4800;
        s.playing = true;
    });
    let out = render(&st, 4837 * 2 + 100);
    assert!(st.with(|s| s.playing));
    let max_slope = (2.0 * std::f64::consts::PI * 100.0 / 48000.0) as f32; // largest natural step of the sine
    assert!(max(&steps(&out)) < max_slope * 3.0, "loop seam has no click");
    near!(out[4837], sine[4800 + 240], 1e-6); // resumed after the crossfaded loop head
}

#[test]
fn stops_at_end_and_shorter_source_is_silent_past_its_end() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.25, 100);
        s.sources[2] = flat(0.5, 150); // a longer ending
        s.recompute_length();
        s.active = 0;
        s.previous = 0;
        s.playing = true;
    });
    let out = render(&st, 160);
    assert_eq!(out[99], 0.25);
    assert_eq!(out[120], 0.0); // original ended, still playing to the longest source
    assert_eq!(out[155], 0.0); // past every source: stopped
    assert!(!st.with(|s| s.playing));
}

#[test]
fn heard_wraps_short_loops_and_loop_at_zero_does_not_fade_to_silence() {
    // a 100-frame loop, far shorter than the latency
    let mut s = S { loop_: lp(1000, 1100), position: 1010, ..S::default() };
    assert_eq!(s.heard(250), 1060); // 1010 - 250 = 760 -> wraps to 1060
    s.loop_ = None;
    s.position = 100;
    assert_eq!(s.heard(250), 0);

    let st = RenderState::new();
    st.with(|x| {
        x.sources[0] = flat(0.5, 48000);
        x.recompute_length();
        x.fade_frames = 240;
        x.loop_ = lp(0, 4800); // loop from the very start: no audio before it to blend
        x.position = 4800 - 300;
        x.playing = true;
    });
    let out = render(&st, 600);
    near!(min(&out), 0.5, 1e-6, "no dip toward silence at the seam");
}

#[test]
fn the_finished_song_slot_is_not_a_difference_tap() {
    assert_eq!(MASTER_SLOT, 11);
    const { assert!(MASTER_SLOT < SLOT_COUNT) };
    assert_eq!(removed(0), SLOT_COUNT, "difference taps start after every slot");
    assert_ne!(removed(1), MASTER_SLOT);
}

#[test]
fn removed_tap_plays_original_minus_candidate_ungained() {
    let st = RenderState::new();
    let ramp: Vec<f32> = (0..4800).map(|i| i as f32 / 4800.0).collect();
    st.with(|s| {
        s.sources[0] = pcm(&ramp);
        s.sources[2] = pcm(&ramp.iter().map(|v| v * 0.75).collect::<Vec<_>>()); // the fix kept 3/4 of the signal
        s.gains[2] = 4.0; // loudness match must not touch what was removed
        s.recompute_length();
        s.playing = true;
        s.position = 1000;
        assert!(!s.has(removed(0)), "the original has nothing removed");
        assert!(!s.has(removed(3)), "an empty slot has nothing removed");
        assert!(s.has(removed(2)));
        s.active = removed(2);
        s.previous = s.active;
    });
    let out = render(&st, 10);
    near!(out[0], ramp[1000] * 0.25, 1e-6);
    near!(out[9], ramp[1009] * 0.25, 1e-6);
}

#[test]
fn a_codec_versions_difference_is_taken_from_the_finished_song() {
    assert_eq!(CODEC_SLOTS, 12..=14);
    assert_eq!(reference_of(13), MASTER_SLOT);
    assert_eq!(reference_of(2), 0);
    let st = RenderState::new();
    let n = 4800;
    st.with(|s| {
        s.sources[0] = flat(0.9, n); // original
        s.sources[MASTER_SLOT] = flat(0.5, n);
        s.sources[13] = flat(0.3, n); // a codec version of the 완성본
        s.gains[13] = 2.0;
        s.gains[MASTER_SLOT] = 2.0; // natural level, as for any difference
        s.recompute_length();
        s.playing = true;
        assert!(s.has(removed(13)));
        s.active = removed(13);
        s.previous = s.active;
    });
    near!(render(&st, 4)[0], 0.2, 1e-6, "완성본 − codec, not original − codec");
    let gone = st.with(|s| {
        let gone = s.sources[MASTER_SLOT].take();
        assert!(!s.has(removed(13)), "no 완성본, nothing to take it from");
        gone
    });
    drop(gone);
    // the 완성본 gone while its difference plays (being replaced): silence, not the codec version upside down
    near!(render(&st, 4)[0], 0.0, 1e-6);
}

#[test]
fn replacing_audio_under_an_outgoing_fade_ends_the_fade() {
    let st = RenderState::new();
    let n = 4800;
    st.with(|s| {
        s.sources[MASTER_SLOT] = flat(0.5, n);
        s.sources[13] = flat(0.49, n); // the difference: +0.01
        s.recompute_length();
        s.fade_frames = 240;
        s.previous = removed(13);
        s.active = MASTER_SLOT;
        s.fade_left = s.fade_frames; // paused mid-switch
        assert!(uses(s.previous, 13) && uses(s.previous, MASTER_SLOT));
        let mut new = flat(-0.1, n); // a new preview's audio comes in
        s.replace_source(13, &mut new);
        assert_eq!(s.fade_left, 0, "the old pair's difference is not read against the new audio");
        s.playing = true;
    });
    near!(render(&st, 4)[0], 0.5, 1e-6); // straight to the 완성본, no +0.6
}

#[test]
fn a_raw_float_file_is_mapped_with_its_overs_intact() {
    let dir = TestDir::new("codec-f32");
    let url = dir.path().join("codec.f32");
    let samples: [f32; 6] = [0.25, -0.25, 1.5, -1.25, 0.0, 0.0];
    std::fs::write(&url, samples.iter().flat_map(|v| v.to_le_bytes()).collect::<Vec<u8>>()).unwrap();
    let p = Pcm::map(&url, 2, 48000.0).unwrap();
    assert_eq!(p.frames(), 3);
    assert_eq!(p.sample(1, 0), 1.5); // past full scale, as decoded
    assert_eq!(p.sample(1, 1), -1.25);
    drop(p);
    std::fs::write(&url, [0u8; 12]).unwrap(); // a frame and half of the next: cut short
    assert!(Pcm::map(&url, 2, 48000.0).is_err());
    std::fs::write(&url, []).unwrap();
    assert!(Pcm::map(&url, 2, 48000.0).is_err());
}

#[test]
fn clearing_the_candidate_under_a_removed_tap_fades_in_instead_of_jumping() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.8, 4800);
        s.sources[3] = flat(0.8 * 0.9, 4800); // removed sound: 0.08
        s.recompute_length();
        s.fade_frames = 240;
        s.playing = true;
        s.position = 100;
        s.active = removed(3);
        s.previous = s.active;
    });
    let mut out = render(&st, 4);
    near!(out[0], 0.08, 1e-5);
    st.with(|s| {
        // AppModel.clearSlot: back to original, slot gone
        s.switch_to(0);
        let mut none: Option<Pcm> = None;
        s.replace_source(3, &mut none); // as Player.setSource(3, nil) does
        assert!(s.tailing(), "what was heard of it fades out");
    });
    out.extend(render(&st, 600));
    assert!(out[4] < 0.09, "it goes on from the removed sound, not the full original");
    assert!(max(&steps(&out)) < 0.8 * 1.5 / 480.0 + 1e-3, "nor a cut to silence");
    near!(*out.last().unwrap(), 0.8, 1e-6);
}

// MARK: nothing starts or stops dead (a jump mid-sound is a click)

#[test]
fn play_rises_from_silence_instead_of_starting_at_full_level() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.5, 48000);
        s.recompute_length();
        s.ramp_frames = 480;
        s.position = 10000; // mid-sound, where a dead start clicks
        s.start();
    });
    let out = render(&st, 600);
    assert!(out[0] < 0.01, "starts near silence, not with a jump to 0.5");
    near!(out[480], 0.5, 1e-6);
    assert!(rises(&out), "rises without a dip");
    assert!(max(&steps(&out)) < 0.5 * 1.5 / 480.0 + 1e-4, "no step steeper than the rise");
    near!(out[240], 0.25, 1e-4, "smoothstep: halfway up the rise is half the level");
    st.with(|s| s.start()); // play again while playing: no dip
    near!(render(&st, 4)[0], 0.5, 1e-6);
}

#[test]
fn pause_fades_out_from_where_it_was_and_keeps_the_listeners_place() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.5, 48000);
        s.recompute_length();
        s.ramp_frames = 480;
        s.position = 1000;
        s.playing = true;
    });
    let _ = render(&st, 100);
    st.with(|s| s.pause(30));
    assert!(!st.with(|s| s.playing));
    assert_eq!(st.with(|s| s.position), 1070, "resumes where the listener was");
    let out = render(&st, 600);
    near!(out[0], 0.5, 0.01, "goes on from the level it had");
    near!(out[479], 0.0, 1e-3);
    assert_eq!(out[599], 0.0);
    assert!(falls(&out), "falls without a bump");
    assert_eq!(st.with(|s| s.position), 1070, "the fade does not move the paused place");
}

#[test]
fn a_jump_while_playing_crosses_over_without_a_step() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = pcm(&(0..48000).map(|i| if i < 20000 { 0.2 } else { 0.8 }).collect::<Vec<f32>>());
        s.recompute_length();
        s.ramp_frames = 480;
        s.position = 1000;
        s.playing = true;
    });
    let _ = render(&st, 100);
    st.with(|s| s.jump(30000));
    let out = render(&st, 600);
    near!(out[0], 0.2, 0.01, "begins at the old place's level");
    near!(out[480], 0.8, 1e-6);
    assert!(rises(&out));
    assert!(max(&steps(&out)) < 0.6 * 1.5 / 480.0 + 1e-4);
    assert_eq!(st.with(|s| s.position), 30600);
}

#[test]
fn a_jump_while_paused_plays_nothing() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.5, 48000);
        s.recompute_length();
        s.position = 1000;
        s.jump(5000);
    });
    assert_eq!(max(&render(&st, 100)), 0.0);
    assert_eq!(st.with(|s| s.position), 5000);
}

#[test]
fn every_source_fades_out_over_its_last_frames() {
    // a fix shorter than the song that stops mid-sound
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.5, 2000);
        s.sources[1] = flat(0.5, 1000);
        s.recompute_length();
        s.end_frames = 100;
        s.active = 1;
        s.previous = 1;
        s.position = 800;
        s.playing = true;
    });
    let out = render(&st, 400);
    near!(out[99], 0.5, 1e-6); // frame 899: before the last 100
    assert!(out[199] < 0.01); // frame 999, its last: near silence
    assert_eq!(out[250], 0.0); // past it
    assert!(falls(&out[99..=199]));
    assert!(max(&steps(&out[99..=200])) < 0.5 * 1.5 / 100.0 + 1e-4);
    // and the song's own end: faded, then stopped
    let end = RenderState::new();
    end.with(|s| {
        s.sources[0] = flat(0.5, 1000);
        s.recompute_length();
        s.end_frames = 100;
        s.position = 850;
        s.playing = true;
    });
    let tail = render(&end, 300);
    near!(tail[49], 0.5, 1e-6);
    assert!(tail[149] < 0.01);
    assert_eq!(tail[200], 0.0);
    assert!(!end.with(|s| s.playing));
}

#[test]
fn loop_seam_crosses_over_its_own_length() {
    let st = RenderState::new();
    let sine = sine(100.0, 48000);
    st.with(|s| {
        s.sources[0] = pcm(&sine);
        s.recompute_length();
        s.fade_frames = 240;
        s.seam_frames = 480;
        s.loop_ = lp(4800, 9637);
        s.position = 4800;
        s.playing = true;
    });
    let out = render(&st, 4837 + 10);
    near!(out[4837], sine[4800 + 480], 1e-6); // resumed after the 480-frame head
    let max_slope = (2.0 * std::f64::consts::PI * 100.0 / 48000.0) as f32;
    assert!(max(&steps(&out)) < max_slope * 3.0, "the seam has no click");
}

#[test]
fn jumps_faster_than_the_fade_stay_continuous() {
    // dragging the play position: a second jump while the first one's old place is still fading out
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = pcm(&(0..48000).map(|i| if i < 20000 { 0.2 } else if i < 40000 { 0.8 } else { 0.5 }).collect::<Vec<f32>>());
        s.recompute_length();
        s.ramp_frames = 480;
        s.position = 1000;
        s.playing = true;
    });
    let mut out = render(&st, 100);
    st.with(|s| s.jump(30000));
    out.extend(render(&st, 200)); // the first fade not halfway done
    st.with(|s| s.jump(45000));
    out.extend(render(&st, 700));
    assert!(max(&steps(&out)) < 0.01, "no step at either jump: the earlier fade goes on");
    near!(*out.last().unwrap(), 0.5, 1e-6);
}

#[test]
fn a_pause_during_the_rise_stays_continuous() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.5, 48000);
        s.recompute_length();
        s.ramp_frames = 480;
        s.position = 1000;
        s.start();
    });
    let mut out = render(&st, 200); // part way up
    st.with(|s| s.pause(0));
    out.extend(render(&st, 600));
    assert!(max(&steps(&out)) < 0.5 * 1.5 / 480.0 + 1e-4);
    assert_eq!(*out.last().unwrap(), 0.0);
}

#[test]
fn jumps_before_any_audio_keep_the_fade_that_is_heard() {
    // three jumps between two render calls: the first one's fade is what sounds, the later ones add nothing
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.5, 48000);
        s.recompute_length();
        s.ramp_frames = 480;
        s.position = 1000;
        s.playing = true;
    });
    let mut out = render(&st, 100);
    st.with(|s| {
        s.jump(5000);
        s.jump(9000);
        s.jump(13000);
    });
    out.extend(render(&st, 600));
    assert!(max(&steps(&out)) < 0.5 * 1.5 / 480.0 + 1e-4, "never drops toward silence");
    near!(min(&out), 0.5, 1e-4);
    assert_eq!(st.with(|s| s.position), 13600);
}

#[test]
fn a_pause_during_a_switch_fades_out_the_mix_that_was_heard() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.2, 48000);
        s.sources[1] = flat(0.8, 48000);
        s.recompute_length();
        s.fade_frames = 240;
        s.ramp_frames = 480;
        s.position = 1000;
        s.playing = true;
    });
    let mut out = render(&st, 100);
    st.with(|s| {
        // A/B: from 0.2 to 0.8
        s.previous = 0;
        s.active = 1;
        s.fade_left = s.fade_frames;
    });
    out.extend(render(&st, 60)); // a quarter of the way
    st.with(|s| s.pause(0));
    out.extend(render(&st, 600));
    assert!(max(&steps(&out)) < 0.01, "the fade goes on from the blend, not from the new side alone");
    assert_eq!(*out.last().unwrap(), 0.0);
}

#[test]
fn a_pause_at_the_loop_seam_fades_out_the_seam_that_was_heard() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = pcm(&(0..20000).map(|i| if i < 5000 { 0.2 } else { 0.8 }).collect::<Vec<f32>>());
        s.recompute_length();
        s.seam_frames = 480;
        s.ramp_frames = 480;
        s.loop_ = lp(1000, 9000); // head at 0.2, end at 0.8
        s.position = 8800; // inside the seam
        s.playing = true;
    });
    let mut out = render(&st, 100);
    st.with(|s| s.pause(0));
    out.extend(render(&st, 600));
    assert!(max(&steps(&out)) < 0.01, "the fade goes on across the seam and the wrap");
    assert_eq!(*out.last().unwrap(), 0.0);
}

#[test]
fn a_short_loop_still_gets_a_seam() {
    // 30 ms at 48 kHz: shorter than four 10 ms seams, so the seam is a quarter of it, not none
    let st = RenderState::new();
    let ramp: Vec<f32> = (0..48000).map(|i| i as f32 / 48000.0).collect();
    st.with(|s| {
        s.sources[0] = pcm(&ramp);
        s.recompute_length();
        s.seam_frames = 480;
        s.loop_ = lp(10000, 11440);
        s.position = 10000;
        s.playing = true;
    });
    let out = render(&st, 1440 * 3);
    assert!(max(&steps(&out)) < 0.001, "a 0.03 jump at every wrap without a seam");
}

#[test]
fn a_loop_running_to_the_sources_end_keeps_its_level() {
    // the seam fades the loop's end out; the end taper must not fade it a second time
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.5, 9600);
        s.recompute_length();
        s.seam_frames = 480;
        s.end_frames = 480;
        s.loop_ = lp(4800, 9600);
        s.position = 9000;
        s.playing = true;
    });
    let out = render(&st, 1200);
    near!(min(&out), 0.5, 1e-5, "no dip at the seam");
}

#[test]
fn a_difference_is_raw_where_both_sides_have_audio() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.5, 2000); // the original
        s.sources[1] = flat(0.5, 1500); // a fix that stops earlier, same samples
        s.recompute_length();
        s.end_frames = 100;
        s.active = removed(1);
        s.previous = s.active;
        s.position = 1300;
        s.playing = true;
    });
    let out = render(&st, 400);
    assert_eq!(max_abs(&out[0..=199]), 0.0, "no difference where the samples are the same");
    assert!(out[200] < 0.01); // past the fix's end the rest rises in
    near!(out[300], 0.5, 1e-6);
    assert!(max(&steps(&out)) < 0.5 * 1.5 / 100.0 + 1e-4);
}

#[test]
fn the_place_played_is_the_jump_target_until_the_latency_passes() {
    // a jump to the start of a loop that starts at 0 (처음으로 while looping) must not read as a wrap
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.5, 48000);
        s.recompute_length();
        s.loop_ = lp(0, 4800);
        s.position = 3000;
        s.playing = true;
        s.jump(0);
        assert_eq!(s.heard(600), 0);
    });
    let _ = render(&st, 100);
    assert_eq!(st.with(|s| s.heard(600)), 0, "still what came before the jump: shown at the target");
    let _ = render(&st, 600);
    assert_eq!(st.with(|s| s.heard(600)), 100);
}

#[test]
fn a_restart_after_a_device_change_rises_again_with_nothing_left_over() {
    let st = RenderState::new();
    let gone = st.with(|s| {
        s.sources[0] = flat(0.5, 48000);
        s.recompute_length();
        s.ramp_frames = 480;
        s.position = 1000;
        s.playing = true;
        s.jump(2000); // a tail running
        let gone = s.rearm_after_restart();
        assert!(!s.tailing());
        gone
    });
    drop(gone);
    assert!(render(&st, 4)[0] < 0.01, "rises from silence");
}

#[test]
fn a_loop_set_behind_the_playhead_fades_out_what_played() {
    // as Player.setLoop does it: the jump into the loop first, then the loop
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = pcm(&(0..20000).map(|i| if i < 5000 { 0.2 } else { 0.8 }).collect::<Vec<f32>>());
        s.recompute_length();
        s.ramp_frames = 480;
        s.seam_frames = 480;
        s.position = 9000; // in the 0.8 part, past the loop to come
        s.playing = true;
    });
    let mut out = render(&st, 100);
    st.with(|s| s.change_loop(lp(1000, 4000), 0));
    out.extend(render(&st, 600));
    assert!(max(&steps(&out)) < 0.01, "the old place fades out as it played, not round the new loop");
    near!(*out.last().unwrap(), 0.2, 1e-6);
}

#[test]
fn a_difference_that_is_not_silent_fades_out_where_the_shorter_side_ends() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.5, 2000); // the original
        s.sources[1] = flat(0.0, 1500); // a fix that took it all out, and stops earlier
        s.recompute_length();
        s.end_frames = 100;
        s.active = removed(1);
        s.previous = s.active;
        s.position = 1300;
        s.playing = true;
    });
    let out = render(&st, 400);
    near!(out[0], 0.5, 1e-6);
    assert!(out[199] < 0.01, "down to silence at the fix's last frame");
    near!(out[300], 0.5, 1e-6); // the original alone, risen in again
    assert!(max(&steps(&out)) < 0.5 * 1.5 / 100.0 + 1e-4);
    // both ending together: the difference fades out with them
    let both = RenderState::new();
    both.with(|s| {
        s.sources[0] = flat(0.5, 1500);
        s.sources[1] = flat(0.0, 1500);
        s.recompute_length();
        s.end_frames = 100;
        s.active = removed(1);
        s.previous = s.active;
        s.position = 1300;
        s.playing = true;
    });
    let tail = render(&both, 300);
    assert!(max(&steps(&tail)) < 0.5 * 1.5 / 100.0 + 1e-4);
    assert!(!both.with(|s| s.playing));
}

/// A flat 0.5 song playing from frame 1000, as the jump tests start.
fn playing_flat(n: usize) -> RenderState {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.5, n);
        s.recompute_length();
        s.ramp_frames = 480;
        s.position = 1000;
        s.playing = true;
    });
    st
}

#[test]
fn four_jumps_within_the_fade_keep_every_old_place_fading() {
    let st = playing_flat(48000);
    let mut out = render(&st, 100);
    for target in [8000, 16000, 24000, 32000] {
        st.with(|s| s.jump(target));
        out.extend(render(&st, 120));
    }
    out.extend(render(&st, 600));
    assert!(max(&steps(&out)) < 0.5 * 1.5 / 480.0 + 1e-3, "no tail still heard is dropped");
    near!(*out.last().unwrap(), 0.5, 1e-6);
}

#[test]
fn the_place_heard_on_a_loops_first_pass_counts_from_where_play_started() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.5, 48000);
        s.recompute_length();
        s.seam_frames = 480;
        s.loop_ = lp(0, 1440); // a 360-frame seam
        s.position = 0;
        s.start();
    });
    let _ = render(&st, 1600);
    assert_eq!(st.with(|s| s.heard(1600)), 0, "the start is what is due at the output");
    assert_eq!(st.with(|s| s.heard(100)), 420, "60 frames into the second pass, after the seam's head");
}

#[test]
fn a_device_change_while_paused_leaves_no_fade_for_the_next_play() {
    let st = playing_flat(48000);
    let _ = render(&st, 100);
    let gone = st.with(|s| {
        s.pause(0); // a fade starts, and the device changes now
        let gone = s.rearm_after_restart();
        assert!(!s.tailing());
        gone
    });
    drop(gone);
    assert_eq!(max(&render(&st, 100)), 0.0);
}

#[test]
fn a_seek_to_where_it_is_keeps_a_switch_fading() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.2, 48000);
        s.sources[1] = flat(0.8, 48000);
        s.recompute_length();
        s.fade_frames = 240;
        s.position = 1000;
        s.playing = true;
    });
    let mut out = render(&st, 100);
    st.with(|s| {
        s.previous = 0;
        s.active = 1;
        s.fade_left = s.fade_frames;
    });
    out.extend(render(&st, 60));
    st.with(|s| s.jump(s.position));
    out.extend(render(&st, 400));
    assert!(max(&steps(&out)) < 0.01, "the switch goes on fading");
    near!(*out.last().unwrap(), 0.8, 1e-6);
}

#[test]
fn clearing_a_loop_during_its_seam_crosses_over() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = pcm(&(0..20000).map(|i| if i < 5000 { 0.2 } else { 0.8 }).collect::<Vec<f32>>());
        s.recompute_length();
        s.ramp_frames = 480;
        s.seam_frames = 480;
        s.loop_ = lp(1000, 9000); // head at 0.2, end at 0.8
        s.position = 8700; // inside the seam
        s.playing = true;
    });
    let mut out = render(&st, 100);
    st.with(|s| s.change_loop(None, 0)); // as Player.setLoop(nil) does it
    out.extend(render(&st, 800));
    assert!(max(&steps(&out)) < 0.01, "no jump from the blended seam to the plain end");
    near!(*out.last().unwrap(), 0.8, 1e-6);
}

#[test]
fn clearing_a_loop_that_runs_to_the_end_does_not_drop_into_the_end_taper() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.8, 9600);
        s.recompute_length();
        s.ramp_frames = 480;
        s.seam_frames = 480;
        s.end_frames = 480;
        s.loop_ = lp(4800, 9600);
        s.position = 8900;
        s.playing = true;
    });
    let mut out = render(&st, 580); // 120 frames before the end, outside the seam's start
    st.with(|s| s.change_loop(None, 0));
    out.extend(render(&st, 200));
    assert!(max(&steps(&out)) < 0.8 * 1.5 / 480.0 * 2.0 + 1e-3, "it fades out, it does not drop");
}

#[test]
fn a_tail_keeps_its_sound_when_its_slot_is_emptied() {
    // a fix fading out after a jump while its key is refilled (another marker opened)
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.2, 48000);
        s.sources[1] = flat(0.8, 48000);
        s.recompute_length();
        s.ramp_frames = 480;
        s.active = 1;
        s.previous = 1;
        s.position = 1000;
        s.playing = true;
    });
    let mut out = render(&st, 100);
    let old = st.with(|s| {
        s.jump(5000);
        s.previous = 1;
        s.active = 0; // back to the original
        let mut none: Option<Pcm> = None;
        s.replace_source(1, &mut none); // the slot emptied
        s.gains[1] = 3.0; // and its gain changed
        none
    });
    drop(old);
    out.extend(render(&st, 600));
    near!(out[100], 0.8, 0.01, "the fade starts from what played");
    assert!(max(&steps(&out)) < 0.6 * 1.5 / 480.0 + 1e-3);
    near!(*out.last().unwrap(), 0.2, 1e-6);
}

#[test]
fn a_jump_to_the_loops_end_starts_after_its_head_and_is_counted_from_there() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.5, 48000);
        s.recompute_length();
        s.seam_frames = 480;
        s.loop_ = lp(1000, 9000);
        s.position = 3000;
        s.playing = true;
        s.jump(9000); // exactly the loop's end
    });
    let _ = render(&st, 1000);
    assert_eq!(st.with(|s| s.position), 1480 + 1000, "it played on after the loop's head");
    assert_eq!(st.with(|s| s.heard(300)), 1480 + 700);
}

#[test]
fn six_jumps_within_the_fade_keep_every_old_place_fading() {
    let st = playing_flat(48000);
    let mut out = render(&st, 100);
    for target in [6000, 12000, 18000, 24000, 30000] {
        st.with(|s| s.jump(target));
        out.extend(render(&st, 96));
    }
    out.extend(render(&st, 600));
    assert!(max(&steps(&out)) < 0.5 * 1.5 / 480.0 + 1e-3, "no tail still heard is cut off");
    near!(*out.last().unwrap(), 0.5, 1e-6);
}

#[test]
fn switching_to_a_later_loop_starts_there() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.5, 60000);
        s.recompute_length();
        s.seam_frames = 480;
        s.loop_ = lp(10000, 20000);
        s.position = 15000;
        s.playing = true;
        s.change_loop(lp(40000, 50000), 0);
        assert_eq!(s.position, 40000, "the new loop's start, not mapped into the old loop");
    });
}

#[test]
fn a_click_past_the_loop_then_clearing_it_keeps_the_clicked_place() {
    // as AppModel does it: the seek first, the loop cleared just after
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.5, 60000);
        s.recompute_length();
        s.seam_frames = 480;
        s.loop_ = lp(10000, 20000);
        s.position = 15000;
        s.playing = true;
        s.jump(30000);
    });
    let _ = render(&st, 256); // a render between the seek and the loop clear
    st.with(|s| s.change_loop(None, 240));
    let _ = render(&st, 244);
    assert_eq!(st.with(|s| s.position), 30500, "not wrapped into the old loop");
    assert_eq!(st.with(|s| s.heard(240)), 30260);
}

#[test]
fn a_loop_changed_where_playback_is_keeps_counting_from_the_listener() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.5, 60000);
        s.recompute_length();
        s.position = 20000;
        s.start();
    });
    let _ = render(&st, 3000);
    assert_eq!(st.with(|s| s.heard(600)), 22400);
    st.with(|s| s.change_loop(lp(15000, 30000), 600));
    assert_eq!(st.with(|s| s.heard(600)), 22400, "no jump ahead of the audio still queued");
    let _ = render(&st, 100);
    assert_eq!(st.with(|s| s.heard(600)), 22500);
}

#[test]
fn a_tail_keeps_the_stem_mix_it_had() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.6, 48000);
        s.stems[0] = flat(0.3, 48000);
        s.recompute_length();
        s.ramp_frames = 480;
        s.base = 0.0;
        s.base_target = 0.0;
        s.coef[0] = 1.0;
        s.coef_target[0] = 1.0; // that stem soloed
        s.position = 1000;
        s.playing = true;
    });
    let mut out = render(&st, 100);
    let old = st.with(|s| {
        s.pause(0);
        let old = s.stems[0].take(); // the stem reloads meanwhile
        s.coef[0] = 0.0;
        s.coef_target[0] = 0.0;
        s.base = 1.0;
        s.base_target = 1.0;
        old
    });
    drop(old);
    out.extend(render(&st, 600));
    near!(out[100], 0.3, 0.01, "the fade goes on from the stem that was heard");
    assert!(max(&steps(&out)) < 0.3 * 1.5 / 480.0 + 1e-3);
}

#[test]
fn a_tail_finishes_when_the_last_source_is_cleared() {
    let st = playing_flat(48000);
    let mut out = render(&st, 100);
    let old = st.with(|s| {
        s.pause(0);
        let mut none: Option<Pcm> = None;
        s.replace_source(0, &mut none); // nothing live left
        none
    });
    drop(old);
    out.extend(render(&st, 600));
    assert!(max(&steps(&out)) < 0.5 * 1.5 / 480.0 + 1e-3, "it fades out instead of stopping dead");
    assert!(!st.with(|s| s.tailing()));
}

#[test]
fn seven_jumps_within_the_fade_leave_no_audible_step() {
    let st = playing_flat(48000);
    let mut out = render(&st, 100);
    for target in (5000..=35000).step_by(5000) {
        st.with(|s| s.jump(target));
        out.extend(render(&st, 64));
    }
    out.extend(render(&st, 600));
    assert!(max(&steps(&out)) < 0.5 * 1.5 / 480.0 + 1e-3, "every old place still heard fades out");
    near!(*out.last().unwrap(), 0.5, 1e-6);
}

#[test]
fn clearing_a_loop_right_after_a_wrap_keeps_the_playhead_on_what_is_heard() {
    // the audio still queued went round the old loop: until it has played, the place heard is found the old way
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.5, 60000);
        s.recompute_length();
        s.seam_frames = 480;
        s.loop_ = lp(10000, 20000);
        s.position = 19000;
        s.start();
    });
    let _ = render(&st, 1600); // wrapped at 20000, on to 10480 + 600
    let wrapped_to = st.with(|s| s.position);
    assert_eq!(wrapped_to, 11080);
    st.with(|s| s.change_loop(None, 600));
    assert_eq!(st.with(|s| s.heard(600)), 10480, "still the old loop's head, as it was queued");
    let _ = render(&st, 600);
    assert_eq!(st.with(|s| s.heard(600)), wrapped_to, "then the frame where the loop was cleared");
    let _ = render(&st, 100);
    assert_eq!(st.with(|s| s.heard(600)), wrapped_to + 100);
}

#[test]
fn a_tails_stem_levels_are_its_own_copy() {
    // shared storage would make the render thread's next stem glide copy the live levels (an allocation there).
    // Here the levels are arrays inside the tail and inside the state: two places by construction, checked
    // all the same, and a change of the live ones does not reach the tail's
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.6, 48000);
        s.stems[0] = flat(0.3, 48000);
        s.recompute_length();
        s.base = 0.5;
        s.base_target = 0.0;
        s.coef[0] = 0.5;
        s.coef_target[0] = 1.0; // a solo gliding in
        s.position = 1000;
        s.playing = true;
        s.pause(0);
        let live = s.coef.as_ptr();
        let kept = s.tails.iter().find(|t| t.left > 0).unwrap().stem_coef.as_ptr();
        assert_ne!(live, kept);
        s.coef[0] = 0.9;
        assert_eq!(s.tails.iter().find(|t| t.left > 0).unwrap().stem_coef[0], 0.5);
    });
}

#[test]
fn clearing_a_loop_right_after_a_seek_to_its_end_counts_from_what_was_rendered() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.5, 60000);
        s.recompute_length();
        s.seam_frames = 480;
        s.loop_ = lp(10000, 20000);
        s.position = 15000;
        s.playing = true;
        s.jump(20000); // the loop's end: playback goes on after its head
    });
    let _ = render(&st, 256);
    st.with(|s| s.change_loop(None, 600));
    let _ = render(&st, 600);
    assert_eq!(st.with(|s| s.heard(600)), 10736, "the frame rendered when the loop was cleared");
}

#[test]
fn a_level_change_on_the_slot_playing_glides() {
    // loudness match setting a new level while the fix plays: a step would click
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.25, 48000);
        s.sources[1] = flat(0.25, 48000);
        s.recompute_length();
        s.fade_frames = 240;
        s.active = 1;
        s.previous = 1;
        s.position = 1000;
        s.playing = true;
    });
    let mut out = render(&st, 100);
    st.with(|s| {
        // as Player.setGain does it for the slot playing
        s.level_from = s.gain_now[1];
        s.level_left = s.fade_frames;
        s.gains[1] = 2.0;
    });
    out.extend(render(&st, 600));
    assert!(max(&steps(&out)) < 0.25 / 240.0 + 1e-4, "it glides");
    near!(*out.last().unwrap(), 0.5, 1e-6);
}

#[test]
fn a_switch_keeps_the_level_the_outgoing_side_was_heard_at() {
    // ` from a loudness-matched fix: a new level set for it as it goes out must not step it
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.25, 48000);
        s.sources[1] = flat(0.25, 48000);
        s.recompute_length();
        s.fade_frames = 240;
        s.gains[1] = 2.0;
        s.gain_now[1] = 2.0;
        s.active = 1;
        s.previous = 1;
        s.position = 1000;
        s.playing = true;
    });
    let mut out = render(&st, 100);
    st.with(|s| {
        // as Player.setActive does
        s.prev_gain = s.gain_now[1];
        s.previous = 1;
        s.active = 0;
        s.fade_left = s.fade_frames;
        s.gains[1] = 0.5; // its level recomputed now
    });
    out.extend(render(&st, 400));
    assert!(max(&steps(&out)) < 0.25 / 240.0 * 1.5 + 1e-3, "the outgoing side keeps its level through the fade");
    near!(*out.last().unwrap(), 0.25, 1e-6);
}

#[test]
fn a_pause_during_a_level_glide_fades_from_the_level_heard() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.25, 48000);
        s.recompute_length();
        s.fade_frames = 240;
        s.ramp_frames = 480;
        s.position = 1000;
        s.playing = true;
    });
    let mut out = render(&st, 100);
    st.with(|s| {
        // as Player.setGain does
        s.level_from = 1.0;
        s.level_left = s.fade_frames;
        s.gains[0] = 4.0;
    });
    out.extend(render(&st, 60)); // part way up
    st.with(|s| s.pause(0));
    out.extend(render(&st, 600));
    assert!(max(&steps(&out)) < 0.02, "the fade starts from the level that was heard");
    assert_eq!(*out.last().unwrap(), 0.0);
}

/// The original (0.5), a fix (0.4: its difference is 0.1) and one stem (0.1), playing from frame 1000.
fn original_fix_and_stem() -> RenderState {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.5, 48000); // original
        s.sources[1] = flat(0.4, 48000); // a fix: difference 0.1
        s.stems[0] = flat(0.1, 48000);
        s.recompute_length();
        s.fade_frames = 240;
        s.position = 1000;
        s.playing = true;
    });
    st
}

#[test]
fn r_from_a_soloed_stem_crosses_from_what_was_heard() {
    let st = original_fix_and_stem();
    st.with(|s| {
        // the stem soloed on the original
        s.base = 0.0;
        s.base_target = 0.0;
        s.coef[0] = 1.0;
        s.coef_target[0] = 1.0;
    });
    let mut out = render(&st, 100);
    near!(*out.last().unwrap(), 0.1, 1e-6);
    st.with(|s| s.switch_to(removed(1))); // R
    out.extend(render(&st, 400));
    assert!(max(&steps(&out)) < 0.01, "no burst of the whole original");
}

#[test]
fn new_audio_for_the_fix_playing_comes_in_under_the_old() {
    // a card fix made again while it loops
    let st = RenderState::new();
    st.with(|s| {
        s.sources[1] = flat(0.2, 48000);
        s.recompute_length();
        s.ramp_frames = 480;
        s.active = 1;
        s.previous = 1;
        s.position = 1000;
        s.playing = true;
    });
    let mut out = render(&st, 100);
    let old = st.with(|s| {
        let mut fresh = flat(0.8, 48000);
        s.replace_source(1, &mut fresh);
        fresh
    });
    drop(old);
    out.extend(render(&st, 600));
    assert!(max(&steps(&out)) < 0.6 * 1.5 / 480.0 + 1e-3, "no cut to the new audio");
    near!(*out.last().unwrap(), 0.8, 1e-6);
}

#[test]
fn quick_loop_edits_keep_the_playhead_on_what_is_heard() {
    // a marker's edge dragged while it loops: several loop changes within the output latency
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.5, 60000);
        s.recompute_length();
        s.seam_frames = 480;
        s.loop_ = lp(10000, 20000);
        s.position = 19000;
        s.start();
    });
    let _ = render(&st, 700); // 19000..19699
    st.with(|s| s.change_loop(lp(10000, 19800), 600));
    let _ = render(&st, 50);
    st.with(|s| s.change_loop(lp(10000, 19750), 600));
    assert_eq!(st.with(|s| s.heard(600)), 19150, "the audio still queued, found the old way");
    let _ = render(&st, 10);
    assert_eq!(st.with(|s| s.heard(600)), 19160);
}

#[test]
fn play_pressed_before_any_audio_waits_for_it() {
    let st = RenderState::new();
    st.with(|s| s.start());
    let _ = render(&st, 100);
    assert!(st.with(|s| s.playing), "the press is kept");
    st.with(|s| {
        let mut a = flat(0.5, 48000);
        s.replace_source(0, &mut a);
    });
    assert!(*render(&st, 600).last().unwrap() > 0.49);
}

#[test]
fn a_fix_moving_to_its_number_key_keeps_its_level_and_glides() {
    // a fix playing from the spare slot moves to its key as its marker opens; its level there is worked out again
    let st = RenderState::new();
    st.with(|s| {
        s.sources[SPARE_SLOT] = flat(0.25, 48000);
        s.sources[3] = s.sources[SPARE_SLOT].clone();
        s.recompute_length();
        s.fade_frames = 240;
        s.gains[SPARE_SLOT] = 2.0;
        s.gain_now[SPARE_SLOT] = 2.0;
        s.gains[3] = 0.5;
        s.active = SPARE_SLOT;
        s.previous = s.active;
        s.position = 1000;
        s.playing = true;
    });
    let mut out = render(&st, 100);
    st.with(|s| s.move_active(3));
    out.extend(render(&st, 400));
    assert!(max(&steps(&out)) < 0.25 * 1.5 / 240.0 * 1.5 + 1e-3, "from the level heard, gliding");
    near!(*out.last().unwrap(), 0.125, 1e-6);
}

#[test]
fn two_switches_before_any_is_heard_are_one() {
    // opening a marker can switch from the old fix to the original and on to the chosen fix in one action
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.2, 48000);
        s.sources[1] = flat(0.8, 48000);
        s.sources[2] = flat(0.5, 48000);
        s.recompute_length();
        s.fade_frames = 240;
        s.active = 1;
        s.previous = 1;
        s.position = 1000;
        s.playing = true;
    });
    let mut out = render(&st, 100);
    st.with(|s| {
        s.switch_to(0);
        s.switch_to(2);
    });
    out.extend(render(&st, 400));
    assert!(min(&out) >= 0.5 - 1e-6, "no dip toward the original in between");
    near!(*out.last().unwrap(), 0.5, 1e-6);
}

#[test]
fn r_from_a_solo_keeps_the_stem_mix_going_out_while_the_solo_is_released() {
    let st = original_fix_and_stem();
    st.with(|s| {
        s.base = 0.0;
        s.base_target = 0.0;
        s.coef[0] = 1.0;
        s.coef_target[0] = 1.0;
    });
    let mut out = render(&st, 100);
    st.with(|s| {
        s.switch_to(removed(1)); // R
        s.base_target = 1.0;
        s.coef_target[0] = 0.0; // and the app releases the solo (hearAllStems)
    });
    out.extend(render(&st, 400));
    assert!(max(&out) < 0.1 + 1e-3, "no bump while the live mix glides back");
    near!(*out.last().unwrap(), 0.1, 1e-6);
}

#[test]
fn a_loop_edit_away_from_the_play_position_changes_nothing_heard() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.5, 60000);
        s.recompute_length();
        s.seam_frames = 480;
        s.end_frames = 480;
        s.loop_ = lp(10000, 40000);
        s.position = 15000;
        s.start();
    });
    let mut out = render(&st, 600);
    st.with(|s| {
        s.change_loop(lp(10000, 39000), 300); // the end dragged, far from the play position
        assert!(!s.tailing(), "no cross-over on the same audio");
    });
    out.extend(render(&st, 300));
    near!(min(&out[480..]), 0.5, 1e-6, "no dip");
}

#[test]
fn loop_edits_at_one_render_frame_are_one_stretch_and_heard_ones_go() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.5, 60000);
        s.recompute_length();
        s.loop_ = lp(10000, 40000);
        s.position = 15000;
        s.start();
    });
    let _ = render(&st, 100);
    st.with(|s| {
        let mut end = 39000;
        while end > 38000 {
            s.change_loop(lp(10000, end), 300);
            end -= 100;
        }
        assert_eq!(s.segments.len(), 2, "the first way and one stretch for the edits made at once");
    });
    let _ = render(&st, 1000);
    st.with(|s| {
        s.change_loop(lp(10000, 37000), 300);
        // the first way's audio has all been heard: it goes; the stretch still heard and the new one stay
        assert_eq!(s.segments.iter().map(|g| g.at).collect::<Vec<_>>(), [100, 1100]);
    });
}

#[test]
fn play_waits_for_the_tap_it_plays_even_when_another_file_is_in() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[MASTER_SLOT] = flat(0.3, 48000); // the 완성본 read first
        s.recompute_length();
        s.position = 2000;
        s.start();
    });
    let _ = render(&st, 500);
    assert_eq!(st.with(|s| s.position), 2000, "the clock does not run through silence");
    assert!(st.with(|s| s.playing));
    st.with(|s| {
        let mut a = flat(0.5, 48000);
        s.replace_source(0, &mut a);
    });
    assert!(*render(&st, 600).last().unwrap() > 0.49);
}

#[test]
fn leaving_r_for_another_spot_plays_no_burst_of_the_old_place() {
    // listenAt from R: the switch to the original and the seek in one action, before any render
    let st = RenderState::new();
    let song: Vec<f32> = (0..48000).map(|i| if i < 20000 { 0.8 } else { 0.0 }).collect();
    st.with(|s| {
        s.sources[0] = pcm(&song);
        s.sources[1] = pcm(&song); // a fix that changed nothing: R is silent
        s.recompute_length();
        s.fade_frames = 240;
        s.ramp_frames = 480;
        s.active = removed(1);
        s.previous = s.active;
        s.position = 1000;
        s.playing = true;
    });
    let mut out = render(&st, 100);
    st.with(|s| {
        s.switch_to(0);
        s.change_loop(lp(30000, 40000), 0); // as Player.seek(_:loop:) does
        if s.position == 30000 {
            s.anchor(30000)
        } else {
            s.jump(30000)
        }
    });
    out.extend(render(&st, 1000));
    assert!(max_abs(&out) < 1e-4, "the original at the old place never comes up");
}

#[test]
fn clearing_a_loop_when_a_wrap_is_due_crosses_over() {
    // a render ended on the loop's last seam frame: the next frame is the loop's head, not what follows the loop
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = pcm(&(0..48000).map(|i| if i < 15000 { 0.2 } else { 0.8 }).collect::<Vec<f32>>());
        s.recompute_length();
        s.ramp_frames = 480;
        s.seam_frames = 480;
        s.loop_ = lp(10000, 20000);
        s.position = 19000;
        s.playing = true;
    });
    let mut out = render(&st, 1000);
    assert_eq!(st.with(|s| s.position), 20000);
    st.with(|s| {
        s.change_loop(None, 0);
        assert!(s.tailing(), "the head that was due fades out");
    });
    out.extend(render(&st, 600));
    assert!(max(&steps(&out)) < 0.6 * 1.5 / 480.0 + 1e-3);
    near!(*out.last().unwrap(), 0.8, 1e-6);
}

#[test]
fn play_pressed_while_loading_keeps_the_place_when_a_shorter_file_comes_first() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[MASTER_SLOT] = flat(0.3, 10000); // a shorter 완성본 read first
        s.recompute_length();
        s.position = 20000;
        s.start();
        assert_eq!(s.position, 20000, "the place asked for stays");
    });
    let _ = render(&st, 300);
    st.with(|s| {
        let mut a = pcm(&(0..48000).map(|i| i as f32 / 48000.0).collect::<Vec<f32>>());
        s.replace_source(0, &mut a);
    });
    let _ = render(&st, 100);
    assert_eq!(st.with(|s| s.position), 20100);
}

#[test]
fn r_chosen_while_paused_resumes_into_it_alone() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.8, 48000);
        s.sources[1] = flat(0.8, 48000); // R is silent
        s.recompute_length();
        s.fade_frames = 240;
        s.ramp_frames = 480;
        s.position = 1000;
        s.playing = true;
    });
    let _ = render(&st, 100);
    st.with(|s| s.pause(0));
    let _ = render(&st, 600); // the pause has faded out
    st.with(|s| {
        s.switch_to(removed(1));
        assert_eq!(s.fade_left, 0, "nothing heard: at once");
        s.start();
    });
    assert!(max_abs(&render(&st, 600)) < 1e-6, "no trace of the original");
}

#[test]
fn a_waiting_r_keeps_the_stem_mix_going_out_while_the_live_mix_returns() {
    let st = original_fix_and_stem();
    st.with(|s| {
        // the only stem muted: 0.4 heard
        s.coef[0] = -1.0;
        s.coef_target[0] = -1.0;
    });
    let mut out = render(&st, 100);
    near!(*out.last().unwrap(), 0.4, 1e-6);
    st.with(|s| {
        s.switch_to(removed(1)); // the fix loaded: R fires
        s.coef[0] = 0.0;
        s.coef_target[0] = 0.0; // and the live mix is back to normal
    });
    out.extend(render(&st, 400));
    assert!(max(&out) <= 0.4 + 1e-6, "the muted stem does not come back on the way out");
    near!(*out.last().unwrap(), 0.1, 1e-6);
}

#[test]
fn two_loop_edits_one_callback_apart_keep_the_level() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.5, 60000); // a held note: every place sounds the same
        s.recompute_length();
        s.ramp_frames = 480;
        s.seam_frames = 480;
        s.loop_ = lp(10000, 20000);
        s.position = 15000;
        s.start();
    });
    let _ = render(&st, 600);
    st.with(|s| s.change_loop(lp(30000, 40000), 0));
    let mut out = render(&st, 256);
    st.with(|s| s.change_loop(lp(45000, 55000), 0));
    out.extend(render(&st, 1000));
    near!(min(&out), 0.5, 1e-5, "no dip where the fades overlap");
    near!(max(&out), 0.5, 1e-5);
}

#[test]
fn a_jump_during_the_play_rise_does_not_step_up() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.5, 60000);
        s.recompute_length();
        s.ramp_frames = 480;
        s.position = 1000;
        s.start();
    });
    let mut out = render(&st, 120);
    st.with(|s| s.jump(30000));
    out.extend(render(&st, 600));
    assert!(max(&steps(&out)) < 0.5 * 1.5 / 480.0 + 1e-3, "it keeps rising as it was");
    assert!(max(&out) <= 0.5 + 1e-6);
}

#[test]
fn a_pause_during_a_jump_fades_everything_out_and_play_rises_under_it() {
    let st = playing_flat(60000);
    let mut out = render(&st, 100);
    st.with(|s| s.jump(30000));
    out.extend(render(&st, 200));
    st.with(|s| s.pause(0));
    out.extend(render(&st, 100));
    st.with(|s| s.start());
    out.extend(render(&st, 700));
    assert!(max(&steps(&out)) < 0.5 * 2.0 / 480.0 + 1e-3);
    assert!(max(&out) <= 0.5 + 1e-6);
    near!(*out.last().unwrap(), 0.5, 1e-6);
}

#[test]
fn the_slot_playing_emptied_fades_out() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[1] = flat(0.6, 48000);
        s.recompute_length();
        s.ramp_frames = 480;
        s.active = 1;
        s.previous = 1;
        s.position = 1000;
        s.playing = true;
    });
    let mut out = render(&st, 100);
    let old = st.with(|s| {
        let mut none: Option<Pcm> = None;
        s.replace_source(1, &mut none);
        none
    });
    drop(old);
    out.extend(render(&st, 600));
    assert!(max(&steps(&out)) < 0.6 * 1.5 / 480.0 + 1e-3, "no cut");
    assert_eq!(*out.last().unwrap(), 0.0);
}

/// `song` as the original and as a fix that changed nothing (so R is silent), R heard from `position`.
fn hearing_a_silent_difference(song: &[f32], position: i64) -> RenderState {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = pcm(song);
        s.sources[1] = pcm(song); // R is silent
        s.recompute_length();
        s.fade_frames = 240;
        s.ramp_frames = 480;
        s.active = removed(1);
        s.previous = s.active;
        s.position = position;
        s.playing = true;
    });
    st
}

#[test]
fn leaving_r_with_a_render_between_the_move_and_the_switch_plays_no_burst() {
    // as listenAt and selectMark do it now: the move first, then the switch, with a render in between
    let song: Vec<f32> = (0..48000).map(|i| if i < 20000 { 0.8 } else { 0.0 }).collect();
    let st = hearing_a_silent_difference(&song, 1000);
    let mut out = render(&st, 100);
    st.with(|s| {
        s.change_loop(lp(30000, 40000), 0);
        if s.position == 30000 {
            s.anchor(30000)
        } else {
            s.jump(30000)
        }
    });
    out.extend(render(&st, 256));
    st.with(|s| s.switch_to(0));
    out.extend(render(&st, 1000));
    assert!(max_abs(&out) < 1e-4, "the original at the old place never comes up");
}

#[test]
fn play_at_the_end_while_loading_starts_from_the_top_when_the_audio_comes() {
    let st = RenderState::new();
    st.with(|s| {
        s.position = 48000; // the cursor at the end of a song still loading
        s.start();
    });
    let _ = render(&st, 100);
    st.with(|s| {
        let mut a = flat(0.5, 48000);
        s.replace_source(0, &mut a);
        assert_eq!(s.position, 0, "from the top, as a press with the song in would");
    });
    let out = render(&st, 600);
    assert!(st.with(|s| s.playing), "one press is enough");
    assert!(*out.last().unwrap() > 0.49);
}

#[test]
fn the_stem_mix_glides_back_while_r_is_heard() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.5, 48000);
        s.sources[1] = flat(0.4, 48000);
        s.stems[0] = flat(0.1, 48000);
        s.recompute_length();
        s.fade_frames = 240;
        s.base = 0.0;
        s.coef[0] = 1.0; // an old solo, released: its targets are back to normal
        s.active = removed(1);
        s.previous = s.active;
        s.position = 1000;
        s.playing = true;
    });
    let _ = render(&st, 300);
    st.with(|s| {
        assert_eq!(s.base, 1.0, "the live mix reached its targets while R played");
        assert_eq!(s.coef[0], 0.0);
    });
    let mut out = render(&st, 10);
    st.with(|s| s.switch_to(0)); // R off: the original, with no trace of the old solo
    out.extend(render(&st, 400));
    assert!(max(&out) <= 0.5 + 1e-6);
    near!(*out.last().unwrap(), 0.5, 1e-6);
    assert!(max(&steps(&out)) < 0.4 * 1.5 / 240.0 + 1e-3);
}

#[test]
fn a_stem_mix_changed_while_stopped_is_at_once() {
    let st = RenderState::new();
    st.with(|s| {
        s.set_stem_mix(0.0, &[1.0]);
        assert_eq!(s.base, 0.0);
        assert_eq!(s.coef[0], 1.0);
        s.playing = true;
        s.set_stem_mix(1.0, &[]);
        assert_eq!(s.base, 0.0, "playing, it glides");
        assert_eq!(s.base_target, 1.0);
    });
}

#[test]
fn opening_a_louder_marker_from_a_loudness_matched_fix_has_no_spike() {
    // as Player.seek(_:loop:tap:) does it: the switch, the loop and the move under one lock. The fix left keeps its
    // level at the old place only: at the new place its +12 dB would pass full scale
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = pcm(&(0..48000).map(|i| if i < 20000 { 0.1 } else { 0.5 }).collect::<Vec<f32>>());
        s.sources[1] = pcm(&(0..48000).map(|i| if i < 20000 { 0.025 } else { 0.5 }).collect::<Vec<f32>>()); // a quiet fix
        s.recompute_length();
        s.fade_frames = 240;
        s.ramp_frames = 480;
        s.gains[1] = 4.0;
        s.gain_now[1] = 4.0; // matched: 0.1 heard
        s.active = 1;
        s.previous = 1;
        s.position = 1000;
        s.playing = true;
    });
    let mut out = render(&st, 100);
    near!(*out.last().unwrap(), 0.1, 1e-6);
    st.with(|s| {
        s.switch_to(0);
        s.change_loop(lp(30000, 40000), 0);
        if s.position == 30000 {
            s.anchor(30000)
        } else {
            s.jump(30000)
        }
    });
    out.extend(render(&st, 1000));
    assert!(max(&out) <= 0.5 + 1e-6, "no burst of the fix at its old level");
    near!(*out.last().unwrap(), 0.5, 1e-6);
}

#[test]
fn play_at_the_end_of_the_tap_heard_starts_from_the_top_even_with_a_longer_file_in() {
    let st = RenderState::new();
    st.with(|s| {
        s.sources[0] = flat(0.5, 48000);
        s.sources[1] = flat(0.5, 60000); // a longer fix loaded too
        s.recompute_length();
        s.position = 48000; // the original's end
        s.start();
        assert_eq!(s.position, 0, "not silence until the longer fix ends");
    });
}

#[test]
fn a_stem_solo_while_play_waits_is_in_place_for_the_first_frame() {
    let st = RenderState::new();
    st.with(|s| {
        s.stems[0] = flat(0.1, 48000);
        s.start(); // the original still loading
        s.set_stem_mix(0.0, &[1.0]);
        assert_eq!(s.base, 0.0, "nothing heard yet: at once");
        assert_eq!(s.coef[0], 1.0);
        let mut a = flat(0.5, 48000);
        s.replace_source(0, &mut a);
    });
    let out = render(&st, 600);
    assert!(max(&out) <= 0.1 + 1e-6, "only the stem, never the full mix");
}

#[test]
fn a_time_shown_as_seconds_comes_back_as_the_same_frame() {
    // the cursor holds seconds: the end of a 6,144,064-frame song must come back as that frame
    let p = Player::new(48000.0, 2);
    for n in [6_144_064, 48000, 1, 9_999_999] {
        let t = n as f64 / 48000.0;
        p.seek(t);
        assert_eq!(p.current_time(), t, "frame {n}");
    }
}

#[test]
fn a_move_just_before_the_new_loops_seam_leaves_the_tail_on_the_old_loop() {
    // as Player.seek(_:loop:) does it: a preview loop clicked while playback is just before that loop's seam. The
    // tail of what played must not run into the new loop's seam: it would play its head again, a doubled transient
    let st = RenderState::new();
    let mut song = vec![0.0f32; 60000];
    song[10300] = 1.0; // a transient in the new loop's head
    st.with(|s| {
        s.sources[0] = pcm(&song);
        s.recompute_length();
        s.ramp_frames = 480;
        s.seam_frames = 480;
        s.position = 20000 - 480 - 50; // 50 frames before the new loop's seam
        s.playing = true;
    });
    let _ = render(&st, 10);
    st.with(|s| s.move_to(10000, lp(10000, 20000), 0));
    let out = render(&st, 1000);
    assert_eq!(out.iter().filter(|v| v.abs() > 0.05).count(), 1, "the transient once, from the new place only");
}

#[test]
fn a_move_and_switch_take_the_levels_worked_out_for_the_new_place() {
    // a codec spot clicked with loudness match on, in a louder section: as Player.seek(_:loop:tap:gains:) does it
    let st = RenderState::new();
    let song: Vec<f32> = (0..60000).map(|i| if i < 20000 { 0.1 } else { 0.5 }).collect();
    st.with(|s| {
        s.sources[MASTER_SLOT] = pcm(&song);
        s.sources[13] = pcm(&song);
        s.recompute_length();
        s.fade_frames = 240;
        s.ramp_frames = 480;
        s.gains[MASTER_SLOT] = 2.0;
        s.gain_now[MASTER_SLOT] = 2.0; // matched for the quiet section
        s.gains[13] = 2.0;
        s.gain_now[13] = 2.0;
        s.active = MASTER_SLOT;
        s.previous = s.active;
        s.position = 1000;
        s.playing = true;
    });
    let mut out = render(&st, 100);
    near!(*out.last().unwrap(), 0.2, 1e-6);
    st.with(|s| {
        s.switch_to(13);
        let before = s.position;
        s.move_to(30000, lp(30000, 40000), 0);
        let mut g = [1.0f32; SLOT_COUNT];
        g[MASTER_SLOT] = 0.5;
        g[13] = 0.5; // matched for the loud section
        s.install_gains(&g, s.position != before);
    });
    out.extend(render(&st, 1000));
    assert!(max(&out) <= 0.25 + 1e-6, "no surge at the quiet section's level");
    near!(*out.last().unwrap(), 0.25, 1e-6);
}

#[test]
fn back_at_an_open_marker_the_move_is_judged_where_the_player_renders() {
    // as Player.setActive(_:loop:) does it: the render head has just passed the marker (the cursor shown lags it)
    let song: Vec<f32> = (0..48000).map(|i| if i >= 20000 { 0.8 } else { 0.0 }).collect();
    let st = hearing_a_silent_difference(&song, 19900);
    let mut out = render(&st, 200); // now at 20100, past the marker's end
    st.with(|s| {
        s.switch_to(0);
        s.change_loop(lp(10000, 20000), 0);
        assert_eq!(s.position, 10000, "back at the marker's start");
    });
    out.extend(render(&st, 1000));
    assert!(max_abs(&out) < 1e-4, "the original past the marker never comes up");
}

#[test]
fn back_at_a_marker_too_short_to_loop_still_moves_there() {
    // as Player.returnTo does it: a 10 ms marker (no loop for it), the playhead elsewhere, the original row clicked
    let song: Vec<f32> = (0..48000).map(|i| if i >= 20000 { 0.8 } else { 0.0 }).collect();
    let st = hearing_a_silent_difference(&song, 30000);
    let mut out = render(&st, 100);
    st.with(|s| {
        s.switch_to(0);
        s.return_to(10000, 10480, None, 0);
        assert_eq!(s.position, 10000, "at the marker, not the place clicked");
    });
    out.extend(render(&st, 1000));
    assert!(max_abs(&out) < 1e-4, "the original at the place left never comes up");
}

#[test]
fn a_move_with_no_switch_takes_the_levels_for_the_new_place() {
    // opening a marker while a loudness-matched 완성본 stays on: the move and the levels in one step
    let st = RenderState::new();
    let song: Vec<f32> = (0..60000).map(|i| if i < 20000 { 0.1 } else { 0.5 }).collect();
    st.with(|s| {
        s.sources[MASTER_SLOT] = pcm(&song);
        s.recompute_length();
        s.ramp_frames = 480;
        s.gains[MASTER_SLOT] = 2.0;
        s.gain_now[MASTER_SLOT] = 2.0;
        s.active = MASTER_SLOT;
        s.previous = s.active;
        s.position = 1000;
        s.playing = true;
    });
    let mut out = render(&st, 100);
    st.with(|s| {
        let before = s.position;
        s.move_to(30000, lp(30000, 40000), 0);
        let mut g = [1.0f32; SLOT_COUNT];
        g[MASTER_SLOT] = 0.5;
        s.install_gains(&g, s.position != before);
    });
    out.extend(render(&st, 1000));
    assert!(max(&out) <= 0.25 + 1e-6, "no surge at the old section's level");
    near!(*out.last().unwrap(), 0.25, 1e-6);
}
