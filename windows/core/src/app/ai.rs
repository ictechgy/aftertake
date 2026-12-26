//! What the song screen says to and takes from an AI (`AppModel.swift`: `asking Claude`, `AI marks`, the MCP
//! state): the request sentence to paste, AI marks coming in from `ai_marks.json` (taken with a receipt, or
//! refused with one) and taken back, and `mcp_seen.json`, what the MCP server last saw.
//!
//! `mcp_seen.json` names projects by their folder name composed (NFC), as the engine writes it: a Mac hands
//! out decomposed names, and the two forms are different keys to everything but macOS's file system. Both the
//! file's keys and the name looked up are composed here.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;

use serde::Deserialize;

use super::marks::{blank_mark, is_same_spot};
use super::undo::Step;
use super::{Deck, SongApp};
use crate::files::nfc;
use crate::model::text::{self, fmt, Arg, Text};
use crate::model::{iso, AIMark, AIMarksFile, Mark, MarkKind, MelodyTrack};

/// Seen within this long, the MCP server counts as connected.
pub const MCP_CONNECTED_SECONDS: i64 = 1800;

/// What `mcp_seen.json` says about the AI's side.
#[derive(Debug, Clone, PartialEq)]
pub enum McpStatus {
    NotConnected,
    Connected { last_seen: String, profile: Option<String> },
    SeenBefore { last_seen: String, profile: Option<String> },
}

impl McpStatus {
    pub fn raw(&self) -> &'static str {
        match self {
            McpStatus::NotConnected => "not_connected",
            McpStatus::Connected { .. } => "connected",
            McpStatus::SeenBefore { .. } => "seen_before",
        }
    }
}

#[derive(Debug, Deserialize)]
struct McpStateFile {
    #[serde(default)]
    last_seen: Option<String>,
    #[serde(default)]
    profile: Option<String>,
    #[serde(default)]
    project_requests_seen: Option<BTreeMap<String, String>>,
}

/// `mcp_seen.json` read at `path` (the engine's `_mcp_state_path`, `Host::mcp_seen_path` here) as of `now_ms`:
/// the status, and each project's last read of the requests (ms since 1970, keys composed).
pub fn read_mcp_seen(path: &Path, now_ms: i64) -> (McpStatus, BTreeMap<String, i64>) {
    let state: Option<McpStateFile> = std::fs::read(path).ok().and_then(|b| serde_json::from_slice(&b).ok());
    let Some(state) = state else { return (McpStatus::NotConnected, BTreeMap::new()) };
    let Some((seen, at)) = state.last_seen.as_deref().and_then(|s| iso::parse(s).map(|t| (s.to_string(), t))) else {
        return (McpStatus::NotConnected, BTreeMap::new());
    };
    let status = if now_ms - at <= MCP_CONNECTED_SECONDS * 1000 {
        McpStatus::Connected { last_seen: seen, profile: state.profile }
    } else {
        McpStatus::SeenBefore { last_seen: seen, profile: state.profile }
    };
    let mut map = BTreeMap::new();
    for (slug, ts) in state.project_requests_seen.unwrap_or_default() {
        if let Some(t) = iso::parse(&ts) {
            // two spellings of one name: the later read counts
            let e = map.entry(nfc(&slug)).or_insert(t);
            *e = (*e).max(t);
        }
    }
    (status, map)
}

impl SongApp {
    // MARK: asking an AI

    /// The same request as a sentence to paste into an AI (`AppModel.requestText`).
    pub fn request_text(&self, id: &str) -> Option<Text> {
        let m = self.mark(id)?;
        let range = if m.is_point() { fmt::time(m.start, false) } else { format!("{}–{}", fmt::time(m.start, false), fmt::time(m.end, false)) };
        let title = self.meta.as_ref().map(|m| m.title.clone()).unwrap_or_default();
        let plain = |s: String| Arg::Text(Text::plain(s));
        let mut parts = vec![
            Text::with("AfterTake 「%@」의 %lld번 마커를 수정해 줘.\n", vec![plain(title), Arg::Int(self.number_of_mark(m) as i64)]),
            Text::with("위치: %@ (%@)\n", vec![Arg::Text(self.describe(m)), plain(range)]),
            Text::with("유형: %@, 강도: %@\n", vec![Arg::Text(text::mark_kind_label(m.kind)), Arg::Text(text::mark_amount_label(m.amount))]),
        ];
        if !m.note.is_empty() {
            parts.push(Text::with("메모: %@\n", vec![plain(m.note.clone())]));
        }
        if let (Some(p), Some(part)) = (m.pitch, m.pitch_part.as_deref()) {
            let name = self
                .melody
                .as_ref()
                .and_then(|x| x.track(part))
                .map(|t| text::part_name(&t.part, &t.name))
                .or_else(|| self.stems.as_ref().and_then(|s| s.parts.iter().find(|x| x.part == part)).map(|x| text::part_name(&x.part, &x.name)))
                .unwrap_or_else(|| text::part_name(part, part));
            parts.push(Text::with("음: %@의 %@ 한 음\n", vec![Arg::Text(name), plain(MelodyTrack::note_name(p))]));
        }
        if let Some((lo, hi)) = m.band() {
            parts.push(Text::with("주파수: %@ (이 대역만 수정해 줘. extract_region의 band_path, add_candidate의 band_only)\n", vec![plain(fmt::band(lo, hi))]));
        }
        match m.harmonics.as_deref() {
            Some("partials") => parts.push(Text::key("배음 제한: 배음만 (그 음의 배음만 고쳐 줘. render_chain은 마커의 배음 제한을 따라요)\n")),
            Some("gaps") => parts.push(Text::key("배음 제한: 배음 사이 (음의 배음은 두고 그 사이만 고쳐 줘. render_chain은 마커의 배음 제한을 따라요)\n")),
            _ => {}
        }
        let project = self.root.as_ref().map(|r| r.to_string_lossy().into_owned()).or_else(|| self.meta.as_ref().map(|m| m.slug.clone())).unwrap_or_default();
        parts.push(Text::with("aftertake MCP에서 프로젝트 %@의 마커 %@를 읽고, 멜로디는 그대로 둔 채 ", vec![plain(project), plain(m.id.clone())]));
        parts.push(Text::key("수정본을 add_candidate로 넣어 줘."));
        Some(Text::Concat(parts))
    }

    /// The request was copied (the shell put `request_text` on the clipboard).
    pub fn request_copied(&mut self) {
        self.say_key("요청문 복사됨. AI에 붙여 넣으세요");
    }

    // MARK: what the MCP server has seen

    /// Takes in `mcp_seen.json` (`path`), as of `now_ms`. Returns the status.
    pub fn refresh_mcp(&mut self, path: &Path, now_ms: i64) -> McpStatus {
        let (status, seen) = read_mcp_seen(path, now_ms);
        self.mcp_requests_seen = seen;
        status
    }

    /// This project's name as `mcp_seen.json` keys it (composed).
    pub fn mcp_project_key(&self) -> Option<String> {
        let slug = self.meta.as_ref().map(|m| m.slug.clone()).filter(|s| !s.is_empty()).or_else(|| self.root.as_ref().and_then(|r| r.file_name()).map(|n| n.to_string_lossy().into_owned()))?;
        Some(nfc(&slug))
    }

    /// The AI read the requests after this marker was asked about (its row says 확인함).
    pub fn mark_request_seen_by_ai(&self, m: &Mark) -> bool {
        let Some(asked) = m.requested.as_deref().and_then(iso::parse) else { return false };
        let Some(key) = self.mcp_project_key() else { return false };
        self.mcp_requests_seen.get(&key).is_some_and(|seen| *seen >= asked)
    }

    // MARK: AI marks

    /// ai_marks.json (the engine's add_marks): each entry not handled yet becomes a mark with the same id (so
    /// fixes the AI already made on it join it), or gets a receipt saying why not: the id of the mark already on
    /// that spot, or "" when it is not a valid mark. Marks and receipts are written together. Nothing else moves:
    /// the open marker, the loop, the cursor and the sound stay. One Ctrl+Z takes the batch back.
    pub(crate) fn reload_ai_marks(&mut self) {
        let Some(f) = self.files.as_mut() else { return };
        f.changed("ai_marks.json");
        // receipts could not be saved (marks.json does not read, or just broke): the entries wait for it to read again
        if self.marks_unreadable || self.marks_broke_unseen() {
            self.ai_marks_waiting = true;
            return;
        }
        self.ai_marks_waiting = false;
        let Some(entries) = self.files.as_ref().and_then(|f| f.read::<AIMarksFile>("ai_marks.json")).map(|a| a.marks) else { return };
        let now = iso::now();
        let mut made: Vec<Mark> = Vec::new();
        let mut receipts = 0;
        for e in entries.iter().filter(|e| !e.id.is_empty()) {
            if self.taken_ai_marks.contains_key(&e.id) || self.marks.iter().any(|m| m.id == e.id) {
                continue;
            }
            receipts += 1;
            let Some(m) = self.ai_mark(e, &now) else {
                self.taken_ai_marks.insert(e.id.clone(), String::new());
                continue;
            };
            if let Some(same) = self.duplicate_of(&m).map(|s| s.id.clone()) {
                self.taken_ai_marks.insert(e.id.clone(), same);
                continue;
            }
            let at = self.marks.iter().position(|x| x.start > m.start).unwrap_or(self.marks.len());
            self.marks.insert(at, m.clone());
            self.taken_ai_marks.insert(e.id.clone(), m.id.clone());
            made.push(m);
        }
        if receipts == 0 {
            return;
        }
        self.marks_dirty = true;
        self.write_marks();
        self.after_marks_changed();
        if made.is_empty() {
            return;
        }
        let post_counts = super::marks::id_counts(&self.marks);
        let snapshots: Vec<(Mark, u64)> = made
            .into_iter()
            .filter(|m| {
                post_counts.get(m.id.as_str()) == Some(&1)
                    && self.marks.iter().any(|cur| super::marks::same_mark_content(cur, m))
            })
            .map(|m| {
                let epoch = self.mark_external_epoch(&m.id);
                (m, epoch)
            })
            .collect();
        if snapshots.is_empty() {
            return;
        }
        let count = snapshots.len();
        self.undo.register("AI 마커 추가", Step::RemoveAIMarks { snapshots });
        // Ctrl+Z now takes this batch back first: the delete panel stops saying Ctrl+Z brings its marker back
        if let Some(d) = self.deleted_mark.as_mut() {
            d.command_z = false;
        }
        self.say(Text::with("AI가 마커 %lld개를 추가했어요", vec![Arg::Int(count as i64)]));
    }

    /// An entry as a mark, checked as the engine checks it (add_marks): times within the song, a band (both
    /// edges, whole Hz, 20 Hz to Nyquist) only on a range, a stem only one a fix can be made on, a known kind, no
    /// picked note. Otherwise the defaults of M.
    fn ai_mark(&self, e: &AIMark, now: &str) -> Option<Mark> {
        let kind = MarkKind::from_raw(e.kind.as_deref().unwrap_or("other"))?;
        if e.pitch.is_some() || e.pitch_part.is_some() {
            return None;
        }
        let end = e.end.unwrap_or(e.start);
        if !e.start.is_finite() || !end.is_finite() || e.start < 0.0 || e.start > end || end > self.duration() {
            return None;
        }
        let mut m = blank_mark(&e.id, e.start, end, kind);
        m.note = e.note.clone().unwrap_or_default();
        m.anchor = self.anchor_for(e.start);
        m.created = e.created.clone().filter(|c| iso::parse(c).is_some()).unwrap_or_else(|| now.to_string());
        m.updated = now.to_string();
        match (e.fmin, e.fmax) {
            (None, None) => {}
            (Some(lo), Some(hi)) => {
                let (a, b) = (lo.round(), hi.round());
                let nyquist = self.meta.as_ref().map_or(0.0, |m| m.sample_rate as f64) / 2.0;
                if m.is_point() || !(20.0 <= a && a < b && b <= nyquist) {
                    return None;
                }
                m.fmin = Some(a);
                m.fmax = Some(b);
            }
            _ => return None,
        }
        if let Some(s) = &e.stem {
            if !self.fixable_stems().contains(s) {
                return None;
            }
            m.stem = Some(s.clone());
        }
        m.source = Some("ai".into());
        Some(m)
    }

    /// A mark already on the spot (M's rule): start and end each within 10 ms, the same band and stem, no note.
    fn same_spot(&self, m: &Mark) -> Option<&Mark> {
        let band = |x: &Mark| x.fmin.zip(x.fmax).map(|(lo, hi)| (lo.round(), hi.round()));
        self.marks.iter().find(|x| (x.start - m.start).abs() < 0.01 && (x.end - m.end).abs() < 0.01 && x.pitch.is_none() && x.pitch_part.is_none() && band(x) == band(m) && x.stem == m.stem)
    }

    /// The mark an AI mark joins as a duplicate: the one already on its spot, unless fixes were made on the AI
    /// mark itself (on its id while it was pending).
    fn duplicate_of(&self, m: &Mark) -> Option<&Mark> {
        if self.candidates.iter().any(|c| c.mark_id.as_deref() == Some(m.id.as_str())) {
            return None;
        }
        self.same_spot(m)
    }

    /// The receipts for AI marks (AI mark id -> the mark it became or joined, "" when refused).
    pub fn taken_ai_marks(&self) -> &BTreeMap<String, String> {
        &self.taken_ai_marks
    }

    /// AI marks taken back (explicit 숨기기): they go if unique on disk, their receipts stay, so ai_marks.json
    /// never brings them back.
    pub fn remove_ai_marks(&mut self, ids: &BTreeSet<String>, deck: &mut dyn Deck) {
        self.reconcile_marks_from_disk();
        let counts = super::marks::id_counts(&self.marks);
        let gone: Vec<Mark> = self
            .marks
            .iter()
            .filter(|m| ids.contains(&m.id) && counts.get(m.id.as_str()) == Some(&1))
            .cloned()
            .collect();
        if gone.is_empty() {
            self.push_mark_to_deck(deck);
            self.apply_band(deck);
            return;
        }
        self.finish_remove_ai_marks(gone, deck);
    }

    /// AI import undo: removes only unique marks whose content and external epoch still match the imported snapshot.
    pub(crate) fn remove_ai_marks_checked(&mut self, snapshots: &[(Mark, u64)], deck: &mut dyn Deck) {
        self.reconcile_marks_from_disk();
        let counts = super::marks::id_counts(&self.marks);
        let gone: Vec<Mark> = self
            .marks
            .iter()
            .filter(|m| {
                counts.get(m.id.as_str()) == Some(&1)
                    && snapshots.iter().any(|(snap, exp_epoch)| {
                        snap.id == m.id
                            && self.mark_external_epoch(&m.id) == *exp_epoch
                            && super::marks::same_mark_content(snap, m)
                    })
            })
            .cloned()
            .collect();
        if gone.is_empty() {
            self.push_mark_to_deck(deck);
            self.apply_band(deck);
            return;
        }
        self.finish_remove_ai_marks(gone, deck);
    }

    fn finish_remove_ai_marks(&mut self, gone: Vec<Mark>, deck: &mut dyn Deck) {
        let remove_ids: BTreeSet<String> = gone.iter().map(|m| m.id.clone()).collect();
        let was_open_id = self.selected_mark_id.clone().filter(|id| remove_ids.contains(id));
        self.marks.retain(|m| !remove_ids.contains(&m.id));
        self.save_marks();
        self.after_marks_changed();
        let actual_gone: Vec<Mark> = gone
            .into_iter()
            .filter(|m| !self.marks.iter().any(|cur| cur.id == m.id))
            .collect();
        if actual_gone.is_empty() {
            self.push_mark_to_deck(deck);
            self.apply_band(deck);
            return;
        }
        let actual_ids: BTreeSet<String> = actual_gone.iter().map(|m| m.id.clone()).collect();
        let actual_open = was_open_id.filter(|id| actual_ids.contains(id));
        self.cleanup_deleted_playback(&actual_ids, actual_open.as_deref(), deck);
        self.undo.register("AI 마커 추가", Step::PutBackAIMarks { marks: actual_gone });
    }

    /// Its redo: the same marks back, as they were. One whose spot was marked meanwhile joins that mark instead.
    pub(crate) fn put_back_ai_marks(&mut self, back: Vec<Mark>, deck: &mut dyn Deck) {
        self.reconcile_marks_from_disk();
        let mut attempted: Vec<Mark> = Vec::new();
        let mut receipts_changed = false;
        for m in back {
            if self.marks.iter().any(|x| x.id == m.id) {
                continue;
            }
            if let Some(same) = self.duplicate_of(&m).map(|s| s.id.clone()) {
                if self.taken_ai_marks.get(&m.id).map(String::as_str) != Some(same.as_str()) {
                    self.taken_ai_marks.insert(m.id.clone(), same);
                    receipts_changed = true;
                }
                continue;
            }
            let at = self.marks.iter().position(|x| x.start > m.start).unwrap_or(self.marks.len());
            attempted.push(m.clone());
            self.marks.insert(at, m);
        }
        if !attempted.is_empty() || receipts_changed {
            self.save_marks();
            self.after_marks_changed();
        }
        self.push_mark_to_deck(deck);
        self.apply_band(deck);
        let post_counts = super::marks::id_counts(&self.marks);
        let snapshots: Vec<(Mark, u64)> = attempted
            .into_iter()
            .filter(|m| {
                post_counts.get(m.id.as_str()) == Some(&1)
                    && self.marks.iter().any(|cur| super::marks::same_mark_content(cur, m))
            })
            .map(|m| {
                let epoch = self.mark_external_epoch(&m.id);
                (m, epoch)
            })
            .collect();
        if !snapshots.is_empty() {
            self.undo.register("AI 마커 추가", Step::RemoveAIMarks { snapshots });
        }
    }

    /// AI marks (by `source: "ai"`) on the list now.
    pub fn ai_mark_ids(&self) -> Vec<String> {
        self.marks.iter().filter(|m| m.source.as_deref() == Some("ai")).map(|m| m.id.clone()).collect()
    }

    /// Whether two marks stand on one spot (M's rule).
    pub fn same_spot_as(a: &Mark, b: &Mark) -> bool {
        is_same_spot(a, b)
    }
}
