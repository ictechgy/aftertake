//! Compiles the player's time stretch (native/player_stretch.cpp over Signalsmith Stretch) into the library.
//!
//! The Signalsmith headers are the engine's vendored copies (MIT): one copy in the repo, used by both.

use std::path::PathBuf;

fn main() {
    let here = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap());
    let shim = here.join("native").join("player_stretch.cpp");
    let headers = here.join("..").join("..").join("engine").join("src").join("aftertake_engine").join("_native");
    println!("cargo:rerun-if-changed={}", shim.display());
    for h in ["signalsmith-stretch/signalsmith-stretch.h", "signalsmith-linear/stft.h", "signalsmith-linear/fft.h", "signalsmith-linear/linear.h"] {
        println!("cargo:rerun-if-changed={}", headers.join(h).display());
    }
    assert!(
        headers.join("signalsmith-stretch").join("signalsmith-stretch.h").is_file(),
        "the Signalsmith headers are not at {}: the core is built from inside the AfterTake repo",
        headers.display()
    );

    let mut build = cc::Build::new();
    build
        .cpp(true)
        .std("c++17")
        .file(&shim)
        .include(&headers)
        // DSP inner loops: optimised in debug builds too, or a test of half-speed playback takes minutes
        .opt_level(2)
        .warnings(false);
    let host = std::env::var("HOST").unwrap_or_default();
    let target = std::env::var("TARGET").unwrap_or_default();
    // `cargo check --target x86_64-pc-windows-msvc` on a Mac has no MSVC (nor its C++ headers) to compile
    // with, and needs none: nothing is linked. There the compiler's own complaints are kept out of cargo's
    // output and one line says what happened; a real cross build then fails at the link, with the missing
    // `at_player_stretch_*` symbols named.
    let cross = host != target;
    build.cargo_warnings(!cross);
    if let Err(e) = build.try_compile("aftertake_player_stretch") {
        if cross {
            let why = e.to_string();
            let why = why.split(':').next().unwrap_or("no C++ compiler for that target");
            println!("cargo:warning=native/player_stretch.cpp is not compiled for {target} on {host} ({why}): fine for `cargo check`, not for a build");
        } else {
            panic!("cannot compile native/player_stretch.cpp: {e}");
        }
    }
}
