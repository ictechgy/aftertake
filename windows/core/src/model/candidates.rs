//! candidates.json (the engine's): the fixed versions, their checks and their numbers.

use std::collections::BTreeMap;

use serde::{Deserialize, Deserializer, Serialize};
use serde_json::Value;

use super::lenient::{lenient, lenient_f64, opt_int, LenientInt};
use super::song::{ChainCard, MarkAmount};
use super::Extra;

/// Engine seam hints. An absent list predates this check, an empty one means no hints.
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
pub struct Seam {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub at: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub db: Option<f64>,
    #[serde(flatten)]
    pub extra: Extra,
}

/// One fixed version (수정본).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Candidate {
    pub id: String,
    /// The old project-wide key (1-9), written by engines before fix numbers per marker. Read only to number
    /// the fixes that have no `number` yet (see [`CandidatesFile::numbers`]).
    #[serde(default, skip_serializing_if = "LenientInt::is_none")]
    pub slot: LenientInt,
    pub label: String,
    pub file: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mark_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub base: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub region: Option<Vec<f64>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub changed: Option<Vec<Vec<f64>>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub created: Option<String>,
    /// One recipe made at three strengths shares a group; strength is "soft" | "normal" | "hard".
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub group: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub strength: Option<String>,
    /// The engine's check that the notes stayed the same where the sound changed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub melody: Option<MelodyCheck>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub seams: Option<Vec<Seam>>,
    /// Set when only this frequency band (Hz) was changed (made with band_only).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub band: Option<Vec<f64>>,
    /// Made from processing cards: `cards` true for the user's own (one per mark, replaced on each change),
    /// false for an AI's draft that can be opened as cards.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub chain: Option<Vec<ChainCard>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cards: Option<bool>,
    /// Made on one instrument's stem: which, how much of the song there it is, and a warning when too little.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stem: Option<StemFit>,
    /// 기준만큼 줄이기 with 다른 반복: the repetition it was compared with.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub donor: Option<DonorUse>,
    /// The mark's 배음 제한 the effects were made with.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub harmonics: Option<String>,
    /// 고정음 제거: the tones it cut and the ones it left.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tones: Option<ToneReport>,
    /// Notes this fix moved on purpose (the 음정/박자 card).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub intended: Option<Vec<IntendedPitch>>,
    /// Its fix number, counted from 1 within its marker (fixes without a marker count on their own); given by
    /// the engine, never changed or reused. A "3" or a 2.5 reads as none, not as a broken file.
    #[serde(default, skip_serializing_if = "LenientInt::is_none")]
    pub number: LenientInt,
    /// A card render (`cards-<mark>`): the mark it was made from (start, end, band, stem, 배음 제한 and the
    /// chain asked for; engine `chain.rendered_mark_of`). Kept as written; read with [`Candidate::stale_reasons`].
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rendered_mark: Option<Value>,
    #[serde(flatten)]
    pub extra: Extra,
}

/// A mark start or end moved more than this (seconds) since its card fix was made is a new place
/// (engine `master.SPAN_TOL`).
pub const STALE_SPAN_TOL: f64 = 0.01;
/// The app stores a band in whole Hz (engine `master.BAND_TOL`).
pub const STALE_BAND_TOL: f64 = 0.5;
/// The engine rounds a region to 1 ms and its composite window reaches this far past it (`master.EDGE`).
pub const REGION_EDGE: f64 = 0.005;

/// The mark as it is now, for [`Candidate::stale_reasons`]: `chain` is the one it renders with now (its own,
/// or its defaults).
pub struct MarkNow<'a> {
    pub start: f64,
    pub end: f64,
    pub fmin: Option<f64>,
    pub fmax: Option<f64>,
    pub stem: Option<&'a str>,
    pub harmonics: Option<&'a str>,
    pub chain: &'a [ChainCard],
}

/// One active card of a chain with the settings that change the sound (engine `master.chain_signature`).
#[derive(Debug, Clone, PartialEq)]
struct CardSignature {
    kind: String,
    amount: f64,
    reference: Option<String>,
    offset: Option<f64>,
    cents: Option<f64>,
    shift_ms: Option<f64>,
    formant: Option<bool>,
}

fn round_to(v: f64, places: f64) -> f64 {
    (v * places).round() / places
}

/// What a chain does: its active cards, sorted by kind. Off cards, a strength of 0 and missing cards do
/// nothing, so chains that differ only there match.
fn chain_signature(chain: &[ChainCard]) -> Vec<CardSignature> {
    let mut out: Vec<CardSignature> = chain
        .iter()
        .filter(|c| c.is_active())
        .map(|c| {
            let mut s = CardSignature { kind: c.kind.clone(), amount: round_to(c.amount, 1000.0), reference: None, offset: None, cents: None, shift_ms: None, formant: None };
            if c.kind == "attenuate" {
                let r = c.reference.clone().filter(|r| !r.is_empty()).unwrap_or_else(|| "near".to_string());
                if r == "repeat" {
                    s.offset = c.offset.map(|o| round_to(o, 1000.0));
                }
                s.reference = Some(r);
            }
            if c.kind == "pitch" {
                s.cents = Some(round_to(c.cents.unwrap_or(0.0), 100.0));
                s.shift_ms = Some(round_to(c.shift_ms.unwrap_or(0.0), 100.0));
                s.formant = Some(c.formant.unwrap_or(true));
            }
            s
        })
        .collect();
    out.sort_by(|a, b| a.kind.cmp(&b.kind));
    out
}

fn harmonics_mode(v: Option<&str>) -> Option<&str> {
    v.filter(|h| *h == "partials" || *h == "gaps")
}

fn band_differs(a: Option<f64>, b: Option<f64>) -> bool {
    match (a, b) {
        (None, None) => false,
        (Some(x), Some(y)) => (x - y).abs() > STALE_BAND_TOL,
        _ => true,
    }
}

impl Candidate {
    /// Why this card fix no longer matches its mark (engine `master.stale_reasons`, Mac
    /// `RenderedMark.staleReasons`): "span", "band", "stem", "harmonics", "chain" from `rendered_mark`; for an
    /// older fix without one, "outside" when the mark reaches past the stretch that was rendered (`region`, the
    /// mark plus the engine's padding). Empty when it still matches.
    pub fn stale_reasons(&self, now: &MarkNow) -> Vec<&'static str> {
        let mut out = Vec::new();
        if let Some(Value::Object(rm)) = &self.rendered_mark {
            let num = |k: &str| rm.get(k).and_then(Value::as_f64);
            match (num("start"), num("end")) {
                (Some(s), Some(e)) if (s - now.start).abs() <= STALE_SPAN_TOL && (e - now.end).abs() <= STALE_SPAN_TOL => {}
                _ => out.push("span"),
            }
            if band_differs(num("fmin"), now.fmin) || band_differs(num("fmax"), now.fmax) {
                out.push("band");
            }
            let stem = rm.get("stem").and_then(Value::as_str).filter(|s| !s.is_empty());
            if stem != now.stem.filter(|s| !s.is_empty()) {
                out.push("stem");
            }
            if harmonics_mode(rm.get("harmonics").and_then(Value::as_str)) != harmonics_mode(now.harmonics) {
                out.push("harmonics");
            }
            if let Some(chain) = rm.get("chain") {
                let made: Vec<ChainCard> = serde_json::from_value(chain.clone()).unwrap_or_default();
                if chain_signature(&made) != chain_signature(now.chain) {
                    out.push("chain");
                }
            }
            return out;
        }
        if let Some(r) = self.region.as_ref().filter(|r| r.len() == 2) {
            let tol = STALE_SPAN_TOL + REGION_EDGE;
            if now.start < r[0] - tol || now.end > r[1] + tol {
                out.push("outside");
            }
        }
        out
    }

    /// The stored number when the engine counts it as one (a whole number from 1): a 0 or a negative one is
    /// no number, and the fix is numbered as if it had none.
    pub fn stored_number(&self) -> Option<i64> {
        self.number.get().filter(|n| *n >= 1)
    }

    pub fn strength_level(&self) -> Option<MarkAmount> {
        self.strength.as_deref().and_then(MarkAmount::from_raw)
    }

    /// Notes changed somewhere (false when kept or not checked).
    pub fn melody_changed(&self) -> bool {
        self.melody.as_ref().and_then(|m| m.kept) == Some(false)
    }

    /// Where a pitched sound was taken out without the notes moving.
    pub fn sound_removed(&self) -> Vec<(f64, f64)> {
        let removed = self.melody.as_ref().and_then(|m| m.removed.as_ref());
        removed.into_iter().flatten().filter(|r| r.len() == 2).map(|r| (r[0], r[1])).collect()
    }
}

/// A note a fix moved on purpose (`intended`): song seconds, and the move asked for.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct IntendedPitch {
    pub start: f64,
    pub end: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cents: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub shift_ms: Option<f64>,
    #[serde(flatten)]
    pub extra: Extra,
}

/// What a 기준만큼 줄이기 (다른 반복) fix was compared with.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DonorUse {
    pub offset: f64,
    pub start: f64,
    pub end: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub score: Option<f64>,
    /// true when the engine picked it (the card had no offset)
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auto: Option<bool>,
    #[serde(default, deserialize_with = "opt_int", skip_serializing_if = "Option::is_none")]
    pub line: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub section: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub flags: Option<Vec<String>>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ToneLeft {
    pub hz: f64,
    /// "partial": it may be a partial of the sung note; "unknown": no sung pitch to tell
    pub why: String,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ToneReport {
    pub cut: Vec<f64>,
    pub left: Vec<ToneLeft>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
pub struct MelodyCheck {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kept: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub similarity: Option<f64>,
    /// Where notes moved or a sound was added.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub differs: Option<Vec<Vec<f64>>>,
    /// Where a pitched sound was taken out and nothing new came in; does not make `kept` false.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub removed: Option<Vec<Vec<f64>>>,
    /// 음정/박자: how the intended move came out (one note), or each note's (several).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pitch_fix: Option<PitchFix>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pitch_fixes: Option<Vec<PitchFix>>,
    #[serde(flatten)]
    pub extra: Extra,
}

/// What the melody check measured for a note moved on purpose. Every field is read leniently. The engine
/// writes `expected_cents`, `expected_shift_ms` and `within_tol`; older files say `asked_cents`, `shift_ms`
/// and `kept`, which are read when the new name is missing and written back under the new name.
#[derive(Debug, Clone, PartialEq, Default, Serialize)]
pub struct PitchFix {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub start: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub end: Option<f64>,
    #[serde(rename = "expected_cents", skip_serializing_if = "Option::is_none")]
    pub asked_cents: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub measured_cents: Option<f64>,
    #[serde(rename = "expected_shift_ms", skip_serializing_if = "Option::is_none")]
    pub shift_ms: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub measured_shift_ms: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub orig_left_db: Option<f64>,
    #[serde(rename = "within_tol", skip_serializing_if = "Option::is_none")]
    pub kept: Option<bool>,
    #[serde(flatten)]
    pub extra: Extra,
}

impl<'de> Deserialize<'de> for PitchFix {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Raw {
            #[serde(default, deserialize_with = "lenient_f64")]
            start: Option<f64>,
            #[serde(default, deserialize_with = "lenient_f64")]
            end: Option<f64>,
            #[serde(default, deserialize_with = "lenient_f64")]
            expected_cents: Option<f64>,
            #[serde(default, deserialize_with = "lenient_f64")]
            asked_cents: Option<f64>,
            #[serde(default, deserialize_with = "lenient_f64")]
            measured_cents: Option<f64>,
            #[serde(default, deserialize_with = "lenient_f64")]
            expected_shift_ms: Option<f64>,
            #[serde(default, deserialize_with = "lenient_f64")]
            shift_ms: Option<f64>,
            #[serde(default, deserialize_with = "lenient_f64")]
            measured_shift_ms: Option<f64>,
            #[serde(default, deserialize_with = "lenient_f64")]
            orig_left_db: Option<f64>,
            #[serde(default, deserialize_with = "lenient")]
            within_tol: Option<bool>,
            #[serde(default, deserialize_with = "lenient")]
            kept: Option<bool>,
            #[serde(flatten)]
            extra: Extra,
        }
        let r = Raw::deserialize(d)?;
        Ok(PitchFix {
            start: r.start,
            end: r.end,
            asked_cents: r.expected_cents.or(r.asked_cents),
            measured_cents: r.measured_cents,
            shift_ms: r.expected_shift_ms.or(r.shift_ms),
            measured_shift_ms: r.measured_shift_ms,
            orig_left_db: r.orig_left_db,
            kept: r.within_tol.or(r.kept),
            extra: r.extra,
        })
    }
}

/// How well an instrument's stem stands for the song where a fix was made on it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct StemFit {
    pub part: String,
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mag_r: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ok: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub warn: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub why: Option<String>,
    /// The stem a note was moved on could take the move (음정/박자).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pitch_ok: Option<bool>,
    /// silent | differs | close: `why` in the app's language.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub why_key: Option<String>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CandidatesFile {
    pub candidates: Vec<Candidate>,
    /// The highest fix number ever given per marker ("" for fixes without one), engine-owned. An older engine
    /// may drop it; then the group's highest stored number stands in. One odd value reads as none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub numbering: Option<BTreeMap<String, LenientInt>>,
    #[serde(flatten)]
    pub extra: Extra,
}

impl CandidatesFile {
    /// Every candidate's fix number, by id: its stored `number`, else the engine's backfill rule (the shared
    /// cases are engine/tests/fixtures/numbering_cases.json). Per marker (`mark_id`; none is the group ""),
    /// the fixes without a number, in order of their old `slot` (1-9; anything else goes last) and then their
    /// place in the list, continue after the group's highest stored number or its `numbering`, whichever is
    /// larger. Only numbers from 1 count, stored or high-water.
    pub fn numbers(&self) -> BTreeMap<String, i64> {
        let mut top: BTreeMap<String, i64> = BTreeMap::new();
        for (group, n) in self.numbering.iter().flatten() {
            if let Some(n) = n.get().filter(|n| *n >= 1) {
                top.insert(group.clone(), n);
            }
        }
        let mut out = BTreeMap::new();
        let mut waiting: BTreeMap<String, Vec<(i64, usize, &str)>> = BTreeMap::new();
        for (i, c) in self.candidates.iter().enumerate() {
            let group = c.mark_id.clone().unwrap_or_default();
            if let Some(n) = c.stored_number() {
                out.insert(c.id.clone(), n);
                let t = top.entry(group).or_insert(0);
                *t = (*t).max(n);
            } else {
                let order = c.slot.get().filter(|s| (1..=9).contains(s)).unwrap_or(i64::MAX);
                waiting.entry(group).or_default().push((order, i, c.id.as_str()));
            }
        }
        for (group, mut list) in waiting {
            let mut n = top.get(&group).copied().unwrap_or(0);
            list.sort();
            for (_, _, id) in list {
                if n == i64::MAX {
                    break; // past the largest integer no number is left: none, as the engine gives none
                }
                n += 1;
                out.insert(id.to_string(), n);
            }
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};
    use std::path::Path;

    fn file(v: Value) -> CandidatesFile {
        serde_json::from_value(v).unwrap()
    }

    fn fix(id: &str, extra: Value) -> Value {
        let mut c = json!({"id": id, "label": id, "file": format!("candidates/{id}.wav")});
        c.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
        c
    }

    #[test]
    fn numbers_follow_the_engines_shared_cases() {
        // the same file the engine's test_numbering.py and the Mac's NumberingTests.swift read
        let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../engine/tests/fixtures/numbering_cases.json");
        let golden: Value = serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
        let cases = golden["cases"].as_array().unwrap();
        assert!(cases.len() >= 5);
        for case in cases {
            let name = case["name"].as_str().unwrap_or("?");
            // as the engine wrote them (odd slots and missing keys included), with the label and file every
            // entry has
            let rows: Vec<Value> = case["candidates"].as_array().unwrap().iter().map(|c| {
                let id = c["id"].as_str().unwrap();
                let mut row = fix(id, json!({}));
                row.as_object_mut().unwrap().extend(c.as_object().unwrap().clone());
                row
            }).collect();
            let mut doc = json!({"candidates": rows});
            if let Some(numbering) = case.get("numbering") {
                doc["numbering"] = numbering.clone();
            }
            let f: CandidatesFile = serde_json::from_value(doc).unwrap_or_else(|e| panic!("{name}: {e}"));
            let got = serde_json::to_value(f.numbers()).unwrap();
            assert!(super::super::same_json(&got, &case["expected"]), "{name}: {got} vs {}", case["expected"]);
        }
    }

    #[test]
    fn a_fix_without_a_number_continues_after_the_highest_one() {
        let f = file(json!({"numbering": {"m1": 5.0, "m2": "9", "": 0}, "candidates": [
            fix("a", json!({"mark_id": "m1", "number": 2})), fix("b", json!({"mark_id": "m1"})),
            fix("c", json!({"mark_id": "m1", "slot": 3})), fix("d", json!({"mark_id": "m1", "slot": 1.0})),
            fix("e", json!({"mark_id": "m2", "number": 0})), fix("f", json!({"number": "3"})),
            fix("g", json!({"slot": 12}))]}));
        let n = f.numbers();
        // m1: high-water 5; d (slot 1) then c (slot 3) then b (no slot)
        assert_eq!((n["a"], n["d"], n["c"], n["b"]), (2, 6, 7, 8));
        assert_eq!(n["e"], 1);                         // "9" is no high-water mark, 0 is no number
        assert_eq!((n["f"], n["g"]), (1, 2));          // no marker: their own group, in list order
        assert_eq!(f.candidates[5].stored_number(), None);
    }

    #[test]
    fn no_number_is_left_past_the_largest_integer() {
        let f = file(json!({"candidates": [fix("a", json!({"number": i64::MAX})), fix("b", json!({}))]}));
        let n = f.numbers();
        assert_eq!(n.get("a"), Some(&i64::MAX));
        assert_eq!(n.get("b"), None);
    }

    #[test]
    fn a_pitch_fix_reads_old_names_and_writes_the_new_ones() {
        let old: PitchFix = serde_json::from_value(json!({"start": 1, "end": 2, "asked_cents": -38, "shift_ms": 20,
                                                          "kept": true, "measured_cents": "?", "note": "x"})).unwrap();
        assert_eq!((old.asked_cents, old.shift_ms, old.kept, old.measured_cents), (Some(-38.0), Some(20.0), Some(true), None));
        assert_eq!(serde_json::to_value(&old).unwrap(), json!({"start": 1.0, "end": 2.0, "expected_cents": -38.0,
                                                                "expected_shift_ms": 20.0, "within_tol": true, "note": "x"}));
        let both: PitchFix = serde_json::from_value(json!({"expected_cents": 10, "asked_cents": 99, "within_tol": false,
                                                           "kept": true})).unwrap();
        assert_eq!((both.asked_cents, both.kept), (Some(10.0), Some(false)));
    }

    #[test]
    fn a_candidate_tells_what_changed() {
        let c: Candidate = serde_json::from_value(fix("a", json!({"strength": "hard", "melody": {"kept": false,
            "removed": [[1.0, 2.0], [3.0], [4.0, 5.0]]}}))).unwrap();
        assert!(c.melody_changed());
        assert_eq!(c.sound_removed(), [(1.0, 2.0), (4.0, 5.0)]);
        assert_eq!(c.strength_level(), Some(MarkAmount::Hard));
        let plain: Candidate = serde_json::from_value(fix("b", json!({"strength": "max", "melody": null}))).unwrap();
        assert!(!plain.melody_changed() && plain.sound_removed().is_empty() && plain.strength_level().is_none());
    }
}
