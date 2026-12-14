//! Timestamps as the apps and the engine write them: local time with milliseconds and the offset,
//! `2026-11-12T10:00:00.123+09:00` (Swift `ISO`, engine `now_iso`). Milliseconds, so a request and a fix made
//! in the same second still order correctly.

use std::time::{SystemTime, UNIX_EPOCH};

/// Days from 1970-01-01 to a civil date (proleptic Gregorian; Howard Hinnant's `days_from_civil`).
fn days_from_civil(y: i64, m: i64, d: i64) -> i64 {
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y.rem_euclid(400);
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

/// The civil date of a day count (`civil_from_days`).
fn civil_from_days(z: i64) -> (i64, i64, i64) {
    let z = z + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    (yoe + era * 400 + i64::from(m <= 2), m, d)
}

/// A moment (milliseconds since 1970 UTC) written with the given offset from UTC in seconds.
pub fn format(epoch_ms: i64, offset_seconds: i32) -> String {
    let local = epoch_ms + i64::from(offset_seconds) * 1000;
    let (secs, ms) = (local.div_euclid(1000), local.rem_euclid(1000));
    let (days, tod) = (secs.div_euclid(86_400), secs.rem_euclid(86_400));
    let (y, m, d) = civil_from_days(days);
    let sign = if offset_seconds < 0 { '-' } else { '+' };
    let off = offset_seconds.unsigned_abs();
    format!(
        "{y:04}-{m:02}-{d:02}T{:02}:{:02}:{:02}.{ms:03}{sign}{:02}:{:02}",
        tod / 3600,
        tod % 3600 / 60,
        tod % 60,
        off / 3600,
        off % 3600 / 60
    )
}

/// Now, in this machine's time zone.
pub fn now() -> String {
    let ms = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0);
    format(ms, local_offset_seconds(ms / 1000))
}

/// Parses a timestamp with or without milliseconds, with `Z`, `+09:00` or the older engine's `+0900`.
/// Milliseconds since 1970 UTC; None when it is not one of these.
pub fn parse(s: &str) -> Option<i64> {
    let b = s.as_bytes();
    if b.len() < 20 || b[4] != b'-' || b[7] != b'-' || (b[10] != b'T' && b[10] != b't') || b[13] != b':' || b[16] != b':' {
        return None;
    }
    let num = |a: usize, z: usize| -> Option<i64> {
        let t = s.get(a..z)?;
        t.bytes().all(|c| c.is_ascii_digit()).then(|| t.parse().ok()).flatten()
    };
    let (y, mo, d, h, mi, sec) = (num(0, 4)?, num(5, 7)?, num(8, 10)?, num(11, 13)?, num(14, 16)?, num(17, 19)?);
    if !(1..=12).contains(&mo) || !(1..=31).contains(&d) || h > 23 || mi > 59 || sec > 60 {
        return None;
    }
    let mut at = 19;
    let mut ms = 0i64;
    if b[at] == b'.' || b[at] == b',' {
        let start = at + 1;
        let mut end = start;
        while end < b.len() && b[end].is_ascii_digit() {
            end += 1;
        }
        if end == start {
            return None;
        }
        let digits = &s[start..end.min(start + 3)];
        ms = digits.parse::<i64>().ok()? * [100, 10, 1][digits.len() - 1];
        at = end;
    }
    let zone = s.get(at..)?;
    let offset = if zone == "Z" || zone == "z" {
        0
    } else {
        let sign = match zone.as_bytes().first()? {
            b'+' => 1,
            b'-' => -1,
            _ => return None,
        };
        let rest = &zone[1..];
        let (hh, mm) = match rest.len() {
            5 if rest.as_bytes()[2] == b':' => (&rest[..2], &rest[3..]),
            4 => (&rest[..2], &rest[2..]),
            2 => (rest, "00"),
            _ => return None,
        };
        if !hh.bytes().chain(mm.bytes()).all(|c| c.is_ascii_digit()) {
            return None;
        }
        sign * (hh.parse::<i64>().ok()? * 3600 + mm.parse::<i64>().ok()? * 60)
    };
    let secs = days_from_civil(y, mo, d) * 86_400 + h * 3600 + mi * 60 + sec - offset;
    Some(secs * 1000 + ms)
}

/// This machine's offset from UTC at a moment (seconds since 1970), in seconds east of UTC.
#[cfg(unix)]
pub fn local_offset_seconds(epoch_seconds: i64) -> i32 {
    let t = epoch_seconds as libc::time_t;
    // SAFETY: localtime_r writes only into `tm`, which lives on this stack; `t` is a valid pointer.
    unsafe {
        let mut tm: libc::tm = std::mem::zeroed();
        if libc::localtime_r(&t, &mut tm).is_null() {
            return 0;
        }
        tm.tm_gmtoff as i32
    }
}

/// This machine's offset from UTC now. Windows answers for the present moment only, which is what `now`
/// asks; a past moment across a daylight-saving change would need the zone's history.
#[cfg(windows)]
pub fn local_offset_seconds(_epoch_seconds: i64) -> i32 {
    use windows_sys::Win32::System::Time::{GetTimeZoneInformation, TIME_ZONE_INFORMATION};
    const TIME_ZONE_ID_STANDARD: u32 = 1;
    const TIME_ZONE_ID_DAYLIGHT: u32 = 2;
    const TIME_ZONE_ID_INVALID: u32 = 0xFFFF_FFFF;
    // SAFETY: GetTimeZoneInformation fills the struct we own; a zeroed TIME_ZONE_INFORMATION is valid.
    unsafe {
        let mut tz: TIME_ZONE_INFORMATION = std::mem::zeroed();
        let id = GetTimeZoneInformation(&mut tz);
        if id == TIME_ZONE_ID_INVALID {
            return 0;
        }
        let extra = match id {
            TIME_ZONE_ID_DAYLIGHT => tz.DaylightBias,
            TIME_ZONE_ID_STANDARD => tz.StandardBias,
            _ => 0,
        };
        -(tz.Bias + extra) * 60 // Bias is minutes west of UTC
    }
}

#[cfg(not(any(unix, windows)))]
pub fn local_offset_seconds(_epoch_seconds: i64) -> i32 {
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_moment_is_written_with_milliseconds_and_the_offset() {
        assert_eq!(format(0, 0), "1970-01-01T00:00:00.000+00:00");
        assert_eq!(format(1_796_088_674_765, 9 * 3600), "2026-12-01T10:31:14.765+09:00");
        assert_eq!(format(1_796_088_674_765, -(3 * 3600 + 30 * 60)), "2026-11-30T22:01:14.765-03:30");
        assert_eq!(format(-1, 0), "1969-12-31T23:59:59.999+00:00");
        assert_eq!(format(951_782_400_000, 0), "2000-02-29T00:00:00.000+00:00");   // a leap day
    }

    #[test]
    fn every_spelling_in_the_files_parses_to_the_same_moment() {
        let want = 1_796_088_674_000;
        for s in ["2026-12-01T10:31:14+09:00", "2026-12-01T10:31:14.000+09:00", "2026-12-01T10:31:14+0900",
                  "2026-12-01T01:31:14Z", "2026-12-01T01:31:14.0Z", "2026-11-30T20:31:14-05:00"] {
            assert_eq!(parse(s), Some(want), "{s}");
        }
        assert_eq!(parse("2026-12-01T10:31:14.765+09:00"), Some(want + 765));
        assert_eq!(parse("2026-12-01T10:31:14.7654321+09:00"), Some(want + 765));
        assert_eq!(parse("2026-12-01T10:31:14.7+09:00"), Some(want + 700));
        for bad in ["", "2026-12-01", "2026-12-01T10:31:14", "2026-13-01T10:31:14Z", "2026-12-01 10:31:14Z",
                    "2026-12-01T10:31:14.+09:00", "2026-12-01T10:31:14+9", "2026-12-01T25:31:14Z", "어제"] {
            assert_eq!(parse(bad), None, "{bad}");
        }
    }

    #[test]
    fn now_reads_back_within_a_second() {
        let text = now();
        let ms = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_millis() as i64;
        let back = parse(&text).unwrap_or_else(|| panic!("{text}"));
        assert!((back - ms).abs() < 1000, "{text}");
        assert_eq!(text.len(), 29);
        // two stamps a moment apart order as text when the offset is the same (what the engine relies on)
        assert!(format(1000, 3600) < format(1001, 3600));
    }

    #[test]
    fn dates_go_both_ways() {
        for days in [-719_468, -1, 0, 1, 59, 60, 365, 11_016, 20_788, 2_932_896] {
            let (y, m, d) = civil_from_days(days);
            assert_eq!(days_from_civil(y, m, d), days, "{y}-{m}-{d}");
        }
        assert_eq!(civil_from_days(20_788), (2026, 12, 1));
    }
}
