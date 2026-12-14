//! Every crate this workspace pulls in may be used in a free app and a closed one alike: MIT, Apache-2.0 or
//! as permissive. No copyleft (GPL, LGPL, MPL), and no UI toolkit: the core must stay loadable by any UI.
//! Microsoft's Win32 binding crates are allowed with no UI part of them turned on.
//!
//! Asked of cargo itself (`cargo metadata`), so a new dependency, direct or not, is checked the day it
//! appears in `Cargo.lock`. Run with `--nocapture` to print the list.

use std::path::Path;
use std::process::Command;

use serde_json::Value;

/// Licences that ask for no more than keeping their notice.
const PERMISSIVE: [&str; 10] = ["MIT", "Apache-2.0", "Unicode-3.0", "Unicode-DFS-2016", "Zlib", "BSD-2-Clause", "BSD-3-Clause",
                                "ISC", "0BSD", "Unlicense"];

/// Whether an SPDX expression can be met with permissive licences only: of every part joined by AND, at
/// least one choice (OR) must be permissive. `Apache-2.0 WITH LLVM-exception` counts as Apache-2.0.
fn permissive(expression: &str) -> bool {
    !expression.trim().is_empty()
        && expression.split(" AND ").all(|part| {
            part.trim().trim_matches(['(', ')']).replace('/', " OR ").split(" OR ").any(|choice| {
                let name = choice.trim().trim_matches(['(', ')']).split(" WITH ").next().unwrap_or("").trim();
                PERMISSIVE.contains(&name)
            })
        })
}

/// Crates that would tie the core to one UI.
const UI_TOOLKITS: [&str; 12] = ["tauri", "wry", "tao", "webview2", "webview2-com", "winui", "windows-app-sdk", "winit", "egui",
                                 "iced", "slint", "gtk"];

/// Parts of Microsoft's `windows` binding crate that draw or host a UI. The crate itself is only declarations
/// (MIT OR Apache-2.0) and every API family in it is a feature that is off until asked for: the audio
/// backend (`cpal`, WASAPI) asks for audio, COM and the device property store. What is refused is a feature
/// that would bring a UI in: the WinRT `UI.*` namespaces (XAML, Composition), windows and controls, drawing,
/// WebView.
const UI_FEATURES: [&str; 9] = ["UI", "ApplicationModel", "Graphics", "Web", "Win32_UI_WindowsAndMessaging", "Win32_UI_Controls",
                               "Win32_UI_Input", "Win32_Graphics", "Win32_Web"];

/// Whether a feature of the `windows` crate is one of [`UI_FEATURES`] or below one (`UI_Xaml_Controls`).
fn is_ui_feature(feature: &str) -> bool {
    UI_FEATURES.iter().any(|ui| feature == *ui || feature.strip_prefix(ui).is_some_and(|rest| rest.starts_with('_')))
}

#[test]
fn the_ui_rule_tells_audio_bindings_from_ui_bindings() {
    for fine in ["Win32", "Win32_Media_Audio", "Win32_System_Com", "Win32_UI", "Win32_UI_Shell", "Win32_UI_Shell_PropertiesSystem", "std", "default"] {
        assert!(!is_ui_feature(fine), "{fine}");
    }
    for ui in ["UI", "UI_Xaml", "UI_Xaml_Controls", "UI_Composition", "Win32_UI_WindowsAndMessaging", "Win32_UI_Controls", "Win32_UI_Input_KeyboardAndMouse",
               "Win32_Graphics_Direct2D", "Graphics_Canvas", "Web_UI", "ApplicationModel_Core"] {
        assert!(is_ui_feature(ui), "{ui}");
    }
}

#[test]
fn the_licence_rule_reads_spdx() {
    for ok in ["MIT", "MIT OR Apache-2.0", "Apache-2.0 OR MIT", "(MIT OR Apache-2.0) AND Unicode-3.0", "Zlib OR Apache-2.0 OR MIT",
               "MIT/Apache-2.0", "Apache-2.0 WITH LLVM-exception OR Apache-2.0 OR MIT", "MPL-2.0 OR MIT", "Unlicense OR MIT"] {
        assert!(permissive(ok), "{ok}");
    }
    for bad in ["", "GPL-3.0", "LGPL-2.1-or-later", "MPL-2.0", "MIT AND GPL-2.0", "(MIT OR Apache-2.0) AND MPL-2.0", "Proprietary"] {
        assert!(!permissive(bad), "{bad}");
    }
}

#[test]
fn every_crate_is_permissively_licensed_and_none_is_a_ui_toolkit() {
    let manifest = Path::new(env!("CARGO_MANIFEST_DIR")).join("..").join("Cargo.toml");
    let out = Command::new(env!("CARGO"))
        .args(["metadata", "--format-version", "1", "--locked", "--manifest-path"])
        .arg(&manifest)
        .output()
        .expect("cargo metadata");
    assert!(out.status.success(), "cargo metadata: {}", String::from_utf8_lossy(&out.stderr));
    let meta: Value = serde_json::from_slice(&out.stdout).unwrap();
    let packages = meta["packages"].as_array().unwrap();
    assert!(packages.len() >= 5);

    let mut rows: Vec<(String, String, String)> = Vec::new();
    for p in packages {
        let (name, version) = (p["name"].as_str().unwrap(), p["version"].as_str().unwrap());
        let license = p["license"].as_str().unwrap_or("");
        assert!(permissive(license), "{name} {version} is licensed {license:?}: not on the permissive list");
        assert!(!UI_TOOLKITS.contains(&name), "{name} is a UI toolkit: the core must not depend on one");
        rows.push((name.to_string(), version.to_string(), license.to_string()));
    }
    // `windows` and `windows-sys` are the big binding crates; what matters is which parts are turned on
    let mut checked = 0;
    for node in meta["resolve"]["nodes"].as_array().unwrap() {
        let id = node["id"].as_str().unwrap();
        let package = packages.iter().find(|p| p["id"] == id).unwrap();
        let name = package["name"].as_str().unwrap();
        if name != "windows" && name != "windows-sys" {
            continue;
        }
        checked += 1;
        for feature in node["features"].as_array().unwrap() {
            let feature = feature.as_str().unwrap();
            assert!(!is_ui_feature(feature), "{name} {} has the UI feature {feature} turned on: the core must not depend on a UI", package["version"].as_str().unwrap());
        }
    }
    assert!(checked >= 2, "windows-sys (the core's own Win32 calls) and windows (the audio backend's) are both in the lock");
    rows.sort();
    for (name, version, license) in &rows {
        println!("{name} {version}: {license}");
    }
    // the workspace's own crate says its licence too
    assert!(rows.iter().any(|(name, _, license)| name == "aftertake-core" && license == "MIT"));
}
