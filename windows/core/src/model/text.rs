//! Words, without a language.
//!
//! The Mac app says things with `String(localized:)`; this core has no catalogue. So every text the model
//! knows how to say is given as a [`Text`]: the catalogue key (the Korean sentence in
//! `app/Localizable.xcstrings`, e.g. `"「%@」 음정이 조금 낮음"`) and its arguments. The UI looks the key up
//! in its own resources (WinUI: the `.resw` that `scripts/export-winui-strings.py` makes from the same
//! catalogue) and fills the arguments in. [`Text::korean`] says it in the source language, which is also what
//! the engine writes into the files.
//!
//! A test reads the catalogue and fails when a key named here is not in it.

use super::candidates::{Candidate, StemFit};
use super::checkup::{Finding, FindingMsg};
use super::song::{swift_round, CardKind, ChainCard, MarkAmount, MarkKind};

/// One argument of a text.
#[derive(Debug, Clone, PartialEq)]
pub enum Arg {
    /// `%@`: a text, itself possibly to be translated first
    Text(Text),
    /// `%lld`
    Int(i64),
    /// `%.2f` and the like
    Float(f64),
}

/// Something to show a person.
#[derive(Debug, Clone, PartialEq)]
pub enum Text {
    /// As it is: a lyric, a file name, the engine's own words for something this build has no key for.
    Plain(String),
    /// A catalogue entry. `default` is its Korean when the key is a symbol (`part.guitar` is "기타").
    Key { key: &'static str, default: Option<&'static str>, args: Vec<Arg> },
    /// Several, one after another.
    Concat(Vec<Text>),
}

impl Text {
    pub fn plain(s: impl Into<String>) -> Text {
        Text::Plain(s.into())
    }

    pub fn key(key: &'static str) -> Text {
        Text::Key { key, default: None, args: Vec::new() }
    }

    pub fn with(key: &'static str, args: Vec<Arg>) -> Text {
        Text::Key { key, default: None, args }
    }

    /// Says it. `lookup` gives the pattern for a key in the wanted language (printf style, as the catalogue
    /// holds it: `%@`, `%lld`, `%1$@`, `%.1f`, `%%`); None falls back to the Korean.
    pub fn render(&self, lookup: &dyn Fn(&str) -> Option<String>) -> String {
        match self {
            Text::Plain(s) => s.clone(),
            Text::Concat(parts) => parts.iter().map(|p| p.render(lookup)).collect(),
            Text::Key { key, default, args } => {
                let pattern = lookup(key).unwrap_or_else(|| default.unwrap_or(key).to_string());
                fill(&pattern, args, lookup)
            }
        }
    }

    /// In Korean, the catalogue's source language.
    pub fn korean(&self) -> String {
        self.render(&|_| None)
    }

    /// Every catalogue key in it.
    pub fn keys(&self) -> Vec<&'static str> {
        let mut out = Vec::new();
        self.collect(&mut out);
        out
    }

    fn collect(&self, out: &mut Vec<&'static str>) {
        match self {
            Text::Plain(_) => {}
            Text::Concat(parts) => parts.iter().for_each(|p| p.collect(out)),
            Text::Key { key, args, .. } => {
                out.push(key);
                for a in args {
                    if let Arg::Text(t) = a {
                        t.collect(out);
                    }
                }
            }
        }
    }
}

/// Fills a printf-style pattern. A placeholder may name its argument (`%2$@`); the others take them in order.
fn fill(pattern: &str, args: &[Arg], lookup: &dyn Fn(&str) -> Option<String>) -> String {
    let chars: Vec<char> = pattern.chars().collect();
    let mut out = String::new();
    let (mut i, mut next) = (0, 0);
    while i < chars.len() {
        if chars[i] != '%' {
            out.push(chars[i]);
            i += 1;
            continue;
        }
        if chars.get(i + 1) == Some(&'%') {
            out.push('%');
            i += 2;
            continue;
        }
        let start = i;
        i += 1;
        let digits_from = i;
        while i < chars.len() && chars[i].is_ascii_digit() {
            i += 1;
        }
        let mut position = None;
        if i > digits_from && chars.get(i) == Some(&'$') {
            position = chars[digits_from..i].iter().collect::<String>().parse::<usize>().ok();
            i += 1;
        } else {
            i = digits_from;
        }
        let mut plus = false;
        while i < chars.len() && "-+ #0".contains(chars[i]) {
            plus |= chars[i] == '+';
            i += 1;
        }
        while i < chars.len() && chars[i].is_ascii_digit() {
            i += 1;
        }
        let mut precision = None;
        if chars.get(i) == Some(&'.') {
            let from = i + 1;
            i = from;
            while i < chars.len() && chars[i].is_ascii_digit() {
                i += 1;
            }
            precision = chars[from..i].iter().collect::<String>().parse::<usize>().ok();
        }
        while i < chars.len() && "lh".contains(chars[i]) {
            i += 1;
        }
        let conv = chars.get(i).copied();
        if !matches!(conv, Some('@' | 'd' | 'f' | 'u')) {
            out.extend(&chars[start..i.min(chars.len())]); // not a placeholder: as written
            continue;
        }
        i += 1;
        let index = position.map(|p| p.saturating_sub(1)).unwrap_or_else(|| {
            next += 1;
            next - 1
        });
        match args.get(index) {
            Some(Arg::Text(t)) => out.push_str(&t.render(lookup)),
            Some(Arg::Int(n)) if plus => out.push_str(&format!("{n:+}")),
            Some(Arg::Int(n)) => out.push_str(&n.to_string()),
            Some(Arg::Float(v)) => {
                let p = precision.unwrap_or(6);
                out.push_str(&if plus { format!("{v:+.p$}") } else { format!("{v:.p$}") });
            }
            None => out.extend(&chars[start..i]),
        }
    }
    out
}

fn t(s: &str) -> Arg {
    Arg::Text(Text::plain(s))
}

pub fn mark_kind_label(kind: MarkKind) -> Text {
    match kind {
        MarkKind::Noise => Text::key("잡음"),
        MarkKind::Beat => Text::key("박자"),
        MarkKind::Melody => Text::key("멜로디"),
        MarkKind::Ending => Text::key("엔딩"),
        MarkKind::Other => Text::Key { key: "mark.kind.other", default: Some("그 외"), args: vec![] },
    }
}

pub fn mark_amount_label(amount: MarkAmount) -> Text {
    Text::key(match amount {
        MarkAmount::Soft => "약하게",
        MarkAmount::Normal => "보통",
        MarkAmount::Hard => "세게",
    })
}

pub fn card_label(kind: CardKind) -> Text {
    Text::key(match kind {
        CardKind::Declick => "톡 튀는 잡음 제거",
        CardKind::Tonal => "삐·윙 소리 제거",
        CardKind::Attenuate => "기준만큼 줄이기",
        CardKind::Denoise => "배경 잡음 제거",
        CardKind::Deess => "치찰음 다듬기",
        CardKind::Deshimmer => "쇳소리 제거",
        CardKind::Eq => "음색 밝기 조절 (EQ)",
        CardKind::Dyneq => "날카로운 고음 진정",
        CardKind::Warmth => "목소리 온기",
        CardKind::Pitch => "음정/박자",
    })
}

/// What a card is for; three of them say it differently when the marker has a frequency band.
pub fn card_hint(kind: CardKind, band: bool) -> Text {
    Text::key(match (kind, band) {
        (CardKind::Declick, _) => "툭 튀는 클릭·팝 소리",
        (CardKind::Tonal, _) => "높이가 일정한 삐·윙·휘파람 소리",
        (CardKind::Attenuate, _) => "주변이나 다른 소절보다 튀는 만큼만",
        (CardKind::Denoise, _) => "쉬— 하고 깔린 바람·배경 잡음",
        (CardKind::Deess, _) => "ㅅ·ㅈ·ㅊ 발음이 귀를 찌를 때 부드럽게",
        (CardKind::Deshimmer, true) => "마커 대역의 날카로운 금속성 울림",
        (CardKind::Deshimmer, false) => "고음의 차가운 기계음·금속성 울림",
        (CardKind::Eq, true) => "고른 주파수 높이의 소리를 낮춰요",
        (CardKind::Eq, false) => "너무 날카로운 고음을 부드럽게 낮춰요",
        (CardKind::Dyneq, true) => "마커 대역에서 세게 튀는 순간만 부드럽게",
        (CardKind::Dyneq, false) => "세게 부를 때만 쏘는 소리·웅웅거림 진정",
        (CardKind::Warmth, _) => "차가운 AI 느낌을 덜고 따뜻한 숨결·입체감 더하기",
        (CardKind::Pitch, _) => "보컬의 한 음 높이와 타이밍 조정",
    })
}

/// An instrument part's name in the app's language (the engine writes Korean into `name`).
pub fn part_name(id: &str, fallback: &str) -> Text {
    let key = match id {
        "vocals" => "보컬",
        "backing_vocals" => "코러스",
        "instrumental" => "반주",
        "drums" => "드럼",
        "bass" => "베이스",
        "guitar" => return Text::Key { key: "part.guitar", default: Some("기타"), args: vec![] },
        "keyboard" => "건반",
        "percussion" => "타악기",
        "strings" => "현악",
        "synth" => "신스",
        "fx" => "효과음",
        "brass" => "금관",
        "woodwinds" => "목관",
        "other" => "기타 음원",
        _ => return Text::plain(fallback),
    };
    Text::key(key)
}

/// The importer's section names ("1절", "후렴", …); a name of the song's own passes through.
pub fn section_name(s: &str) -> Text {
    if let Some(n) = s.strip_suffix('절').and_then(swift_int) {
        return Text::with("%lld절", vec![Arg::Int(n)]);
    }
    for known in ["절", "후렴", "마지막 후렴", "프리코러스", "후렴 뒤", "브릿지", "전주", "후주", "간주"] {
        if s == known {
            return Text::key(known);
        }
    }
    Text::plain(s)
}

/// Swift's `Int("…")`: digits with an optional sign, nothing else.
fn swift_int(s: &str) -> Option<i64> {
    let digits = s.strip_prefix(['+', '-']).unwrap_or(s);
    (!digits.is_empty() && digits.bytes().all(|b| b.is_ascii_digit())).then(|| s.parse().ok()).flatten()
}

/// 곡 점검's checks (checkup.json `checks[].check`).
pub fn check_name(id: &str, fallback: &str) -> Text {
    Text::key(match id {
        "sibilance" => "치찰음",
        "resonance" => "공진음",
        "level" => "구간 음량",
        "stereo" => "저음 위상",
        "clipping" => "클리핑",
        "top" => "고음역",
        "ending" => "엔딩",
        "pitch" => "음정",
        _ => return Text::plain(fallback),
    })
}

/// Why a stem fix may miss, in the app's language.
pub fn stem_why(fit: &StemFit) -> Option<Text> {
    Some(Text::key(match fit.why_key.as_deref() {
        Some("silent") => "이 구간에는 이 스템 소리가 거의 없어 여기서 수정할 수 없어요",
        Some("differs") => "이 구간에서는 이 스템이 원곡과 달라 스템에서만 수정하면 어긋나요. 곡 전체에서 수정해 주세요",
        Some("close") => "이 구간에서는 이 스템이 원곡과 조금 달라요. 차이 듣기로 모음이 남는지 확인해 보세요",
        _ => return fit.why.as_deref().map(Text::plain),
    }))
}

/// A fix's label: the engine's own defaults are known; an AI's label is as written.
pub fn candidate_label(c: &Candidate) -> Text {
    match c.label.as_str() {
        "카드로 고친 소리" | "이펙트 수정본" => Text::key("이펙트 수정본"),
        "AI 초안" | "AI 수정본" => Text::key("AI 수정본"),
        other => Text::plain(other),
    }
}

fn percent(amount: f64) -> String {
    format!(" {}", swift_round(amount * 100.0))
}

/// A fix's note: a card fix is described from its cards (the engine writes Korean), anything else as written.
pub fn candidate_note(c: &Candidate) -> Option<Text> {
    let Some(chain) = &c.chain else {
        return c.note.as_deref().map(Text::plain);
    };
    let mut on: Vec<Text> = Vec::new();
    for card in chain.iter().filter(|card| card.on) {
        let Some(kind) = CardKind::from_raw(&card.kind) else { continue };
        let mut parts = vec![card_label(kind)];
        if kind == CardKind::Pitch {
            // "음정/박자 -38¢ +20ms 75": the move, then its strength
            if let Some(cents) = card.cents.filter(|v| v.abs() > 1e-6) {
                parts.push(Text::plain(format!(" {}", ChainCard::cents_text(cents))));
            }
            if let Some(ms) = card.shift_ms.filter(|v| v.abs() > 1e-6) {
                parts.push(Text::plain(format!(" {}", ChainCard::shift_text(ms))));
            }
        } else if kind == CardKind::Attenuate && card.reference.as_deref() == Some("repeat") {
            parts.push(Text::key("(다른 반복)"));
        }
        parts.push(Text::plain(percent(card.amount)));
        on.push(Text::Concat(parts));
    }
    let cards = if on.is_empty() {
        Text::key("모두 끔")
    } else {
        let mut joined = Vec::new();
        for (i, card) in on.into_iter().enumerate() {
            if i > 0 {
                joined.push(Text::plain(" · "));
            }
            joined.push(card);
        }
        Text::Concat(joined)
    };
    Some(match &c.stem {
        Some(stem) => Text::with("%@에만: %@", vec![Arg::Text(part_name(&stem.part, &stem.name)), Arg::Text(cards)]),
        None => cards,
    })
}

/// 곡 점검 findings in the app's language, from the engine's key and arguments (checkup.py): (title, detail).
/// Lyrics and the song's own section names pass through; section names the importer made are translated.
/// None for a key this build does not know: the engine's own Korean is shown then.
pub fn finding_text(m: &FindingMsg) -> Option<(Text, Text)> {
    let text = |k: &str| t(m.text(k).unwrap_or(""));
    let int = |k: &str| Arg::Int(m.int(k));
    let fixed = |k: &str, digits: usize| Arg::Text(Text::plain(m.fixed(k, digits)));
    let section = |k: &str| Arg::Text(section_name(m.text(k).unwrap_or("")));
    Some(match m.key.as_str() {
        "sibilance" => (
            Text::with("「%@」의 '%@' 치찰음이 강함", vec![text("word"), text("syllable")]),
            Text::with("이 곡의 다른 ㅅ·ㅈ·ㅊ보다 %llddB 큼", vec![int("db")]),
        ),
        "level.louder" => (
            Text::with("%@ 구간이 다른 %@보다 큼", vec![section("section"), section("kind")]),
            Text::with("같은 %@끼리 비교하면 %@dB 큼", vec![section("kind"), fixed("db", 1)]),
        ),
        "level.quieter" => (
            Text::with("%@ 구간이 다른 %@보다 작음", vec![section("section"), section("kind")]),
            Text::with("같은 %@끼리 비교하면 %@dB 작음", vec![section("kind"), fixed("db", 1)]),
        ),
        "stereo" => (
            Text::key("저음이 좌우에서 상쇄되는 것 같음"),
            Text::with("%@초 동안 베이스가 얇게 들릴 수 있어요 (모노로 들으면 더 심함)", vec![fixed("seconds", 1)]),
        ),
        "clipping.song" => (
            Text::with("클리핑 %lld군데", vec![int("count")]),
            Text::key("곡 전체가 강하게 압축돼 있어 처리로 복구하기 어려워요"),
        ),
        "clipping" => (Text::key("클리핑 의심"), Text::with("찌그러진 곳 %lld군데", vec![int("count")])),
        "resonance" => (
            Text::with("%@kHz 공진음 의심", vec![fixed("khz", 1)]),
            Text::with("10초 구간 %lld곳에서 같은 주파수로 울려요", vec![int("blocks")]),
        ),
        "top" => (
            Text::with("%lldkHz 이상 고음이 거의 없음", vec![int("khz")]),
            Text::key("잘라낸 듯 막혀 있어 처리로 복구하기 어려워요. 다른 테이크나 원본 파일을 확인해 보세요"),
        ),
        "ending.word" => (
            Text::key("마지막 가사가 중간에 끊긴 것 같음"),
            Text::with("「%@」 부분이 곡 끝까지 이어져요", vec![text("word")]),
        ),
        "ending.abrupt" => (Text::key("소리가 남은 채 갑자기 끝나는 것 같음"), Text::key("의도한 엔딩이면 그대로 두세요")),
        "pitch.low" | "pitch.high" => {
            let low = m.key == "pitch.low";
            let title = match (m.text("word"), low) {
                (Some(word), true) => Text::with("「%@」 음정이 조금 낮음", vec![t(word)]),
                (Some(word), false) => Text::with("「%@」 음정이 조금 높음", vec![t(word)]),
                (None, true) => Text::key("음정이 조금 낮음"),
                (None, false) => Text::key("음정이 조금 높음"),
            };
            let mut detail = vec![Text::with(
                if low { "%@보다 %lld센트 낮음 (반음 = 100센트)" } else { "%@보다 %lld센트 높음 (반음 = 100센트)" },
                vec![text("note"), int("cents")],
            )];
            let tuning = m.int("tuning");
            if tuning > 0 {
                detail.push(Text::with(". 곡 전체가 %lld센트 높게 불려 그만큼 보정해서 쟀어요", vec![Arg::Int(tuning)]));
            }
            if tuning < 0 {
                detail.push(Text::with(". 곡 전체가 %lld센트 낮게 불려 그만큼 보정해서 쟀어요", vec![Arg::Int(-tuning)]));
            }
            (title, if detail.len() == 1 { detail.remove(0) } else { Text::Concat(detail) })
        }
        _ => return None,
    })
}

pub fn finding_title(f: &Finding) -> Text {
    f.msg.as_ref().and_then(finding_text).map(|(title, _)| title).unwrap_or_else(|| Text::plain(&f.title))
}

pub fn finding_detail(f: &Finding) -> Text {
    let Some((_, detail)) = f.msg.as_ref().and_then(finding_text) else {
        return Text::plain(&f.detail);
    };
    // the engine's own detail already says it; the app's words need the note
    if f.from_mix == Some(true) {
        Text::Concat(vec![detail, Text::key(" (믹스에서 추정 — 스템을 나누면 더 정확해요)")])
    } else {
        detail
    }
}

/// "2.00초": a length in seconds.
pub fn seconds(d: f64) -> Text {
    Text::with("%.2f초", vec![Arg::Float(d)])
}

/// Numbers every language shows the same way (Swift `Fmt`).
pub mod fmt {
    /// "1:02.5", or "1:02.500" with `ms`.
    pub fn time(t: f64, ms: bool) -> String {
        let t = t.max(0.0);
        let m = (t / 60.0) as i64;
        let s = t - (m * 60) as f64;
        if ms {
            format!("{m}:{s:06.3}")
        } else {
            format!("{m}:{s:04.1}")
        }
    }

    /// "2.1–6.0kHz", "300Hz–1.2kHz".
    pub fn band(low: f64, high: f64) -> String {
        let f = |hz: f64, unit: bool| {
            if hz >= 1000.0 {
                format!("{:.1}{}", hz / 1000.0, if unit { "kHz" } else { "" })
            } else {
                format!("{}Hz", hz.round() as i64)
            }
        };
        format!("{}–{}", f(low, low < 1000.0), f(high, true))
    }

    /// "0:30.25": hundredths, for range edges.
    pub fn cs(t: f64) -> String {
        let t = t.max(0.0);
        let m = (t / 60.0) as i64;
        format!("{m}:{:05.2}", t - (m * 60) as f64)
    }

    /// "0.5×".
    pub fn speed(r: f32) -> String {
        if r == 1.0 {
            "1×".to_string()
        } else {
            format!("{}×", (f64::from(r) * 1e5).round() / 1e5)
        }
    }

    /// m:ss, for the ruler and anything shown to a person at song scale.
    pub fn clock(t: f64) -> String {
        let t = t.max(0.0) as i64;
        format!("{}:{:02}", t / 60, t % 60)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};
    use std::collections::BTreeSet;
    use std::path::Path;

    fn msg(v: Value) -> FindingMsg {
        serde_json::from_value(v).unwrap()
    }

    const FINDING_KEYS: [&str; 12] = ["sibilance", "level.louder", "level.quieter", "stereo", "clipping", "clipping.song",
                                      "resonance", "top", "ending.word", "ending.abrupt", "pitch.low", "pitch.high"];

    fn every_text() -> Vec<Text> {
        let mut all: Vec<Text> = Vec::new();
        all.extend(MarkKind::ALL.map(mark_kind_label));
        all.extend(MarkAmount::ALL.map(mark_amount_label));
        for k in CardKind::ALL {
            all.extend([card_label(k), card_hint(k, true), card_hint(k, false)]);
        }
        for p in ["vocals", "backing_vocals", "instrumental", "drums", "bass", "guitar", "keyboard", "percussion",
                  "strings", "synth", "fx", "brass", "woodwinds", "other"] {
            all.push(part_name(p, "?"));
        }
        for s in ["2절", "절", "후렴", "마지막 후렴", "프리코러스", "후렴 뒤", "브릿지", "전주", "후주", "간주"] {
            all.push(section_name(s));
        }
        for c in ["sibilance", "resonance", "level", "stereo", "clipping", "top", "ending", "pitch"] {
            all.push(check_name(c, "?"));
        }
        for key in FINDING_KEYS {
            for args in [json!({}), json!({"word": "가", "tuning": 5}), json!({"tuning": -5})] {
                let (title, detail) = finding_text(&msg(json!({"key": key, "args": args}))).unwrap();
                all.extend([title, detail]);
            }
        }
        for why in ["silent", "differs", "close"] {
            let fit: StemFit = serde_json::from_value(json!({"part": "vocals", "name": "보컬", "why_key": why})).unwrap();
            all.push(stem_why(&fit).unwrap());
        }
        let c: Candidate = serde_json::from_value(json!({"id": "a", "label": "AI 초안", "file": "f", "stem": {"part": "vocals", "name": "보컬"},
            "chain": [{"kind": "attenuate", "on": true, "amount": 0.5, "ref": "repeat"}]})).unwrap();
        all.extend([candidate_label(&c), candidate_note(&c).unwrap()]);
        let mut none = c.clone();
        none.label = "카드로 고친 소리".into();
        none.chain = Some(vec![]);
        all.extend([candidate_label(&none), candidate_note(&none).unwrap(), seconds(2.0)]);
        let f: Finding = serde_json::from_value(json!({"id": "p", "check": "pitch", "scope": "place", "kind": "melody", "title": "t",
            "detail": "d", "from_mix": true, "msg": {"key": "pitch.high", "args": {}}})).unwrap();
        all.push(finding_detail(&f));
        all
    }

    #[test]
    fn every_key_named_here_is_in_the_mac_apps_catalogue() {
        let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../app/Localizable.xcstrings");
        let catalogue: Value = serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
        let strings = catalogue["strings"].as_object().unwrap();
        let keys: BTreeSet<&str> = every_text().iter().flat_map(|t| t.keys()).collect();
        assert!(keys.len() > 90, "{}", keys.len());
        for key in keys {
            let entry = strings.get(key).unwrap_or_else(|| panic!("not in Localizable.xcstrings: {key:?}"));
            assert_ne!(entry["extractionState"], json!("stale"), "{key}");
        }
        // a symbolic key's Korean here is the catalogue's
        for (key, korean) in [("mark.kind.other", "그 외"), ("part.guitar", "기타")] {
            assert_eq!(strings[key]["localizations"]["ko"]["stringUnit"]["value"], json!(korean));
        }
    }

    #[test]
    fn a_finding_is_said_in_korean_as_the_engine_says_it() {
        let say = |key: &str, args: Value| {
            let (title, detail) = finding_text(&msg(json!({"key": key, "args": args}))).unwrap();
            (title.korean(), detail.korean())
        };
        assert_eq!(say("sibilance", json!({"word": "숫자를", "syllable": "수", "db": 8})),
                   ("「숫자를」의 '수' 치찰음이 강함".into(), "이 곡의 다른 ㅅ·ㅈ·ㅊ보다 8dB 큼".into()));
        assert_eq!(say("resonance", json!({"khz": 2.4, "blocks": 3})),
                   ("2.4kHz 공진음 의심".into(), "10초 구간 3곳에서 같은 주파수로 울려요".into()));
        assert_eq!(say("top", json!({"khz": 16})).0, "16kHz 이상 고음이 거의 없음");
        assert_eq!(say("level.louder", json!({"section": "2절", "kind": "절", "db": 3.25})),
                   ("2절 구간이 다른 절보다 큼".into(), "같은 절끼리 비교하면 3.2dB 큼".into()));
        assert_eq!(say("pitch.low", json!({"word": "처음부터", "note": "D4", "cents": 38, "tuning": -6})),
                   ("「처음부터」 음정이 조금 낮음".into(),
                    "D4보다 38센트 낮음 (반음 = 100센트). 곡 전체가 6센트 낮게 불려 그만큼 보정해서 쟀어요".into()));
        assert_eq!(say("pitch.high", json!({"word": null, "note": "E4", "cents": 22, "tuning": 0})),
                   ("음정이 조금 높음".into(), "E4보다 22센트 높음 (반음 = 100센트)".into()));
        assert!(finding_text(&FindingMsg::new("something.new")).is_none());
    }

    #[test]
    fn another_language_reorders_the_arguments() {
        let (title, _) = finding_text(&msg(json!({"key": "level.louder", "args": {"section": "2절", "kind": "후렴", "db": 1}}))).unwrap();
        let english = |key: &str| match key {
            "%@ 구간이 다른 %@보다 큼" => Some("The other %2$@ is quieter than %1$@ (100%%)".to_string()),
            "%lld절" => Some("Verse %lld".to_string()),
            "후렴" => Some("chorus".to_string()),
            _ => None,
        };
        assert_eq!(title.render(&english), "The other chorus is quieter than Verse 2 (100%)");
        assert_eq!(seconds(2.0).korean(), "2.00초");
        assert_eq!(Text::with("%+.2f / %lld%% / %@ / %5$@", vec![Arg::Float(1.5), Arg::Int(3)]).korean(), "+1.50 / 3% / %@ / %5$@");
    }

    #[test]
    fn names_fall_back_to_what_the_file_says() {
        assert_eq!(part_name("guitar", "?").korean(), "기타");
        assert_eq!(part_name("other", "?").korean(), "기타 음원");
        assert_eq!(part_name("theremin", "테레민").korean(), "테레민");
        assert_eq!(section_name("2절").korean(), "2절");
        assert_eq!(section_name("[Rap]"), Text::plain("[Rap]"));
        assert_eq!(section_name("이 절"), Text::plain("이 절"));
        assert_eq!(check_name("pitch", "?").korean(), "음정");
        assert_eq!(check_name("tempo", "템포").korean(), "템포");
        assert_eq!(mark_kind_label(MarkKind::Other).korean(), "그 외");
    }

    #[test]
    fn a_card_fix_is_described_from_its_cards() {
        let c: Candidate = serde_json::from_value(json!({"id": "a", "label": "카드로 고친 소리", "file": "f", "note": "엔진의 글",
            "chain": [{"kind": "declick", "on": false, "amount": 0.5}, {"kind": "tonal", "on": true, "amount": 0.6},
                      {"kind": "attenuate", "on": true, "amount": 0.5, "ref": "repeat", "offset": 78.5},
                      {"kind": "sparkle", "on": true, "amount": 1.0},
                      {"kind": "pitch", "on": true, "amount": 0.75, "cents": -38.0, "shift_ms": 20.0}]})).unwrap();
        assert_eq!(candidate_note(&c).unwrap().korean(), "삐·윙 소리 제거 60 · 기준만큼 줄이기(다른 반복) 50 · 음정/박자 -38¢ +20ms 75");
        assert_eq!(candidate_label(&c).korean(), "이펙트 수정본");
        let mut on_stem = c.clone();
        on_stem.stem = Some(serde_json::from_value(json!({"part": "vocals", "name": "보컬"})).unwrap());
        on_stem.chain = Some(vec![]);
        assert_eq!(candidate_note(&on_stem).unwrap().korean(), "보컬에만: 모두 끔");
        let mut ai = c.clone();
        ai.chain = None;
        ai.label = "보컬만 살짝".into();
        assert_eq!((candidate_note(&ai).unwrap().korean(), candidate_label(&ai).korean()), ("엔진의 글".into(), "보컬만 살짝".into()));
    }

    #[test]
    fn numbers_are_shown_as_on_the_mac() {
        assert_eq!((fmt::time(62.5, false), fmt::time(62.5, true), fmt::time(-3.0, false)), ("1:02.5".into(), "1:02.500".into(), "0:00.0".into()));
        assert_eq!((fmt::cs(30.25), fmt::cs(125.0)), ("0:30.25".into(), "2:05.00".into()));
        assert_eq!((fmt::clock(0.0), fmt::clock(187.52), fmt::clock(3600.0)), ("0:00".into(), "3:07".into(), "60:00".into()));
        assert_eq!((fmt::band(2100.0, 6000.0), fmt::band(300.0, 1200.0), fmt::band(180.4, 320.6)),
                   ("2.1–6.0kHz".into(), "300Hz–1.2kHz".into(), "180Hz–321Hz".into()));
        assert_eq!((fmt::speed(1.0), fmt::speed(0.5), fmt::speed(0.75), fmt::speed(1.25)),
                   ("1×".into(), "0.5×".into(), "0.75×".into(), "1.25×".into()));
    }
}
