//! The spectrogram's colours: quiet is close to the lane behind it; loud runs violet → magenta → amber, so
//! a thin tone or a hiss stands out. One ramp for the light look, one for the dark (`Spectrogram.defaultStops`).

/// sRGB stops of the dark ramp, quiet to loud.
pub const STOPS_DARK: [[u8; 3]; 7] = [
    [0x1B, 0x17, 0x30], [0x2B, 0x1F, 0x4D], [0x48, 0x24, 0x6B], [0x7A, 0x2B, 0x74], [0xB5, 0x44, 0x6A],
    [0xE8, 0x79, 0x5A], [0xF7, 0xC5, 0x6B],
];

/// sRGB stops of the light ramp, quiet to loud.
pub const STOPS_LIGHT: [[u8; 3]; 7] = [
    [0xF4, 0xF1, 0xFA], [0xE0, 0xD6, 0xF2], [0xC7, 0xB2, 0xE6], [0xB0, 0x86, 0xCF], [0xC2, 0x60, 0x9C],
    [0xE0, 0x70, 0x4F], [0xE9, 0xA9, 0x3A],
];

pub const fn stops(dark: bool) -> &'static [[u8; 3]; 7] {
    if dark { &STOPS_DARK } else { &STOPS_LIGHT }
}

/// The byte order of a pixel. Win2D's `CanvasBitmap.CreateFromBytes` takes either
/// (`R8G8B8A8UIntNormalized`, `B8G8R8A8UIntNormalized`); BGRA is the one every Direct2D device supports.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PixelOrder {
    Rgba,
    Bgra,
}

/// The colour of each of the 256 levels, as sRGB.
///
/// Quiet parts are kept quiet by a curve on the level; less so on the light ramp, where a faint high band
/// would vanish into the paper.
pub fn ramp(dark: bool) -> [[u8; 3]; 256] {
    let stops = stops(dark);
    let mut table = [[0u8; 3]; 256];
    for (i, entry) in table.iter_mut().enumerate() {
        let t = (i as f64 / 255.0).powf(if dark { 1.7 } else { 1.15 }) * (stops.len() - 1) as f64;
        let k = (t as usize).min(stops.len() - 2);
        let f = t - k as f64;
        for c in 0..3 {
            let (a, b) = (f64::from(stops[k][c]), f64::from(stops[k + 1][c]));
            entry[c] = (a + (b - a) * f).round().clamp(0.0, 255.0) as u8;
        }
    }
    table
}

/// Levels as opaque pixels, four bytes each.
pub fn colorize(levels: &[u8], dark: bool, order: PixelOrder) -> Vec<u8> {
    let table = ramp(dark);
    let mut out = Vec::with_capacity(levels.len() * 4);
    for level in levels {
        let [r, g, b] = table[*level as usize];
        match order {
            PixelOrder::Rgba => out.extend_from_slice(&[r, g, b, 255]),
            PixelOrder::Bgra => out.extend_from_slice(&[b, g, r, 255]),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::super::{golden, unhex};
    use super::*;

    #[test]
    fn the_stops_are_the_mac_apps() {
        // read from the Swift source itself, so a change there fails here
        let src = std::fs::read_to_string(
            std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../app/Sources/AfterTakeCore/Audio/Analysis.swift")).unwrap();
        let body = &src[src.find("func defaultStops(dark: Bool)").expect("defaultStops in Analysis.swift")..];
        let body = &body[..body.find("public func image").unwrap()];
        let mut bytes: Vec<u8> = Vec::new();
        let mut rest = body;
        while let Some(at) = rest.find("0x") {
            bytes.push(u8::from_str_radix(&rest[at + 2..at + 4], 16).unwrap());
            rest = &rest[at + 4..];
        }
        let flat = |s: &[[u8; 3]; 7]| s.iter().flatten().copied().collect::<Vec<u8>>();
        assert_eq!(bytes.len(), 42);
        assert_eq!(bytes[..21], flat(&STOPS_DARK));              // `dark ? [...]` comes first
        assert_eq!(bytes[21..], flat(&STOPS_LIGHT));
    }

    #[test]
    fn the_ramp_runs_from_the_first_stop_to_the_last() {
        for dark in [true, false] {
            let (table, stops) = (ramp(dark), stops(dark));
            assert_eq!(table[0], stops[0]);
            assert_eq!(table[255], stops[6]);
        }
        // by hand: dark, level 128 → (128/255)^1.7·6 = 1.859…, between stops 1 and 2
        let t = (128.0f64 / 255.0).powf(1.7) * 6.0;
        assert!((t - 1.8591).abs() < 1e-3, "{t}");
        let f = t - 1.0;
        let want = [0x2B as f64 + (0x48 - 0x2B) as f64 * f, 0x1F as f64 + (0x24 - 0x1F) as f64 * f, 0x4D as f64 + (0x6B - 0x4D) as f64 * f];
        assert_eq!(ramp(true)[128], [want[0].round() as u8, want[1].round() as u8, want[2].round() as u8]);
        assert_eq!(ramp(true)[128], [68, 35, 103]);
        // light, level 128 → (128/255)^1.15·6 = 2.716…, between stops 2 and 3
        assert_eq!(ramp(false)[128], [183, 146, 214]);
        // a quiet level: the dark ramp is still inside its first step (0.57), the light one past it (1.22)
        assert_eq!((ramp(true)[64], ramp(false)[64]), ([36, 28, 65], [218, 206, 239]));
    }

    #[test]
    fn the_mac_app_draws_the_same_colours() {
        let g = &golden()["ramp"];
        for (dark, key) in [(true, "dark"), (false, "light")] {
            let want = unhex(g[key].as_str().unwrap());
            let got: Vec<u8> = ramp(dark).iter().flatten().copied().collect();
            assert_eq!(got, want, "{key}");
        }
    }

    #[test]
    fn pixels_are_opaque_in_either_order() {
        let levels = [0u8, 128, 255];
        let rgba = colorize(&levels, true, PixelOrder::Rgba);
        let bgra = colorize(&levels, true, PixelOrder::Bgra);
        assert_eq!(rgba, [0x1B, 0x17, 0x30, 255, 68, 35, 103, 255, 0xF7, 0xC5, 0x6B, 255]);
        assert_eq!(bgra, [0x30, 0x17, 0x1B, 255, 103, 35, 68, 255, 0x6B, 0xC5, 0xF7, 255]);
        assert_eq!(colorize(&[255], false, PixelOrder::Rgba), [0xE9, 0xA9, 0x3A, 255]);
    }
}
