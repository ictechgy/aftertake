//! Where the timeline's lanes are and what stretch of the song is in view: geometry with no drawing in it.
//!
//! `TimelineLayout` is the Mac app's (`TimelineView.swift`), number for number, so a marker's lanes stand at
//! the same heights in both apps; `Viewport` is its time axis (`viewStart`, `pps`, the zoom and scroll
//! rules). The WinUI timeline draws into the rectangles these give.

/// A rectangle, y down (the Mac timeline is a flipped view).
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl Rect {
    pub const ZERO: Rect = Rect { x: 0.0, y: 0.0, width: 0.0, height: 0.0 };

    pub const fn new(x: f64, y: f64, width: f64, height: f64) -> Rect {
        Rect { x, y, width, height }
    }

    pub fn min_y(&self) -> f64 {
        self.y
    }

    pub fn max_y(&self) -> f64 {
        self.y + self.height
    }

    pub fn is_zero(&self) -> bool {
        *self == Rect::ZERO
    }
}

/// The groups that fold, top to bottom as they stand at an open marker.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Group {
    Takes,
    Spectrum,
    Notes,
    Stems,
}

/// The workbench timeline's lanes, top to bottom, mirroring Mac's dual-stage `TimelineLayout`.
///
/// Top pane: 곡 전체 (whole-song overview, full-height while `detail_open == false`, compact `120pt` / floor
/// `84pt` while `detail_open == true`).
/// Bottom detail stage (when `detail_open == true`): pinned `ruler` (24pt) and `markers` (28pt), followed by
/// scrolling `sections`, `lyrics`, `wave`, the open marker's fixed versions (sticky `take_header_rect`, one
/// lane each, and 차이), the spectrogram, 음표, and the instruments.
#[derive(Debug, Clone, PartialEq)]
pub struct TimelineLayout {
    pub bounds: Rect,
    pub show_spectrum: bool,
    /// The instruments' rows (0: none, or folded: see `stems_folded`).
    pub stem_count: usize,
    /// The header column, left of the detail time area.
    pub gutter: f64,
    /// 음표: semitone rows in the piano-roll lane (0: lane hidden, or folded: see `notes_folded`).
    pub note_rows: usize,
    pub scroll_y: f64,
    /// The open marker's fixed versions that have a lane (0: none open, or it has none).
    pub take_count: usize,
    /// Two spectrograms: the original over the fixed version it is compared with.
    pub paired_spectrum: bool,
    /// Whether the bottom detail stage is open.
    pub detail_open: bool,
    /// 음표 has notes but shows no part: its header row alone.
    pub notes_folded: bool,
    /// The instruments are folded to their header row.
    pub stems_folded: bool,
    /// The song has section names / lyrics: without them 구간 / 가사 take no room.
    pub has_sections: bool,
    pub has_lyrics: bool,
    /// Optional user-dragged lane heights (Hybrid v3); `None` keeps the exact default layout formula.
    pub overview_override: Option<f64>,
    pub wave_override: Option<f64>,
    pub spectro_override: Option<f64>,
    pub stem_row_override: Option<f64>,
}

impl TimelineLayout {
    pub const GUTTER_PLAIN: f64 = 196.0;
    pub const GUTTER_STEMS: f64 = 196.0;
    // Resizable axis clamp bounds (separate from the 16 shared default layout constants).
    pub const GUTTER_MIN: f64 = 148.0;
    pub const GUTTER_MAX: f64 = 280.0;
    pub const INSPECTOR_MIN: f64 = 328.0;
    pub const INSPECTOR_MAX: f64 = 460.0;
    pub const INSPECTOR_DEFAULT: f64 = 364.0;
    pub const OVERVIEW_DRAG_MIN: f64 = 48.0;
    pub const OVERVIEW_DRAG_MAX: f64 = 220.0;
    pub const WAVE_DRAG_MIN: f64 = 64.0;
    pub const WAVE_DRAG_MAX: f64 = 300.0;
    pub const SPECTRO_DRAG_MIN: f64 = 90.0;
    pub const SPECTRO_DRAG_MAX: f64 = 380.0;
    pub const STEM_ROW_DRAG_MIN: f64 = 26.0;
    pub const STEM_ROW_DRAG_MAX: f64 = 84.0;
    /// A group's header row.
    pub const GROUP_HEADER: f64 = 28.0;
    pub const STEM_HEADER: f64 = Self::GROUP_HEADER;
    pub const OVERVIEW_IDEAL: f64 = 120.0;
    pub const OVERVIEW_MIN: f64 = 84.0;
    pub const DETAIL_MIN_ROOM: f64 = 364.0;
    pub const OVERVIEW: f64 = Self::OVERVIEW_IDEAL;
    pub const RULER: f64 = 24.0;
    pub const SECTIONS: f64 = 24.0;
    pub const MARKERS: f64 = 28.0;
    pub const LYRICS: f64 = 38.0;
    /// Pinned rows at the top of the detail stage (`ruler` + `markers`).
    pub const DETAIL_PINNED: f64 = Self::RULER + Self::MARKERS;
    /// Where the pinned area ends and scrolling begins on standard-height windows (`120 + 24 + 28`).
    pub const PINNED: f64 = Self::OVERVIEW_IDEAL + Self::DETAIL_PINNED;

    pub const WAVE_MAX: f64 = 260.0;
    pub const WAVE_WITH_SPECTRUM: f64 = 136.0;
    pub const WAVE_MIN: f64 = 96.0;
    pub const SPECTRO_MIN: f64 = 140.0;
    pub const SPECTRO_PAIR_MIN: f64 = 224.0;
    /// The spectrogram folded to its header row.
    pub const SPECTRO_FOLD: f64 = Self::GROUP_HEADER;
    pub const TAKE_HEADER: f64 = 36.0;
    pub const TAKE_ROW: f64 = 40.0;
    pub const DIFF_ROW: f64 = 48.0;

    /// A layout with nothing but the pinned lanes, 원본 and the spectrogram (open or folded): set the rest.
    pub fn new(bounds: Rect, show_spectrum: bool) -> TimelineLayout {
        TimelineLayout {
            bounds,
            show_spectrum,
            stem_count: 0,
            gutter: Self::GUTTER_PLAIN,
            note_rows: 0,
            scroll_y: 0.0,
            take_count: 0,
            paired_spectrum: false,
            detail_open: true,
            notes_folded: false,
            stems_folded: false,
            has_sections: true,
            has_lyrics: true,
            overview_override: None,
            wave_override: None,
            spectro_override: None,
            stem_row_override: None,
        }
    }

    fn row(&self, y: f64, height: f64) -> Rect {
        Rect::new(0.0, y, self.bounds.width, height)
    }

    pub fn overview_height(&self) -> f64 {
        if !self.detail_open {
            return self.bounds.height;
        }
        if let Some(o) = self.overview_override.filter(|v| v.is_finite()) {
            let max_fit = Self::OVERVIEW_DRAG_MIN.max(self.bounds.height - Self::DETAIL_MIN_ROOM);
            return o.clamp(Self::OVERVIEW_DRAG_MIN, Self::OVERVIEW_DRAG_MAX.min(max_fit));
        }
        Self::OVERVIEW_MIN.max(Self::OVERVIEW_IDEAL.min(self.bounds.height - Self::DETAIL_MIN_ROOM))
    }

    pub fn pinned_height(&self) -> f64 {
        if self.detail_open {
            self.overview_height() + Self::RULER + Self::MARKERS
        } else {
            self.bounds.height
        }
    }

    pub fn overview_lane(&self) -> Rect {
        self.row(0.0, self.overview_height())
    }

    pub fn ruler_lane(&self) -> Rect {
        if self.detail_open {
            self.row(self.overview_lane().max_y(), Self::RULER)
        } else {
            Rect::ZERO
        }
    }

    pub fn markers_lane(&self) -> Rect {
        if self.detail_open {
            self.row(self.ruler_lane().max_y(), Self::MARKERS)
        } else {
            Rect::ZERO
        }
    }

    fn sections_base(&self) -> Rect {
        if self.detail_open {
            self.row(self.pinned_height(), if self.has_sections { Self::SECTIONS } else { 0.0 })
        } else {
            Rect::ZERO
        }
    }

    fn lyrics_base(&self) -> Rect {
        if self.detail_open {
            self.row(self.sections_base().max_y(), if self.has_lyrics { Self::LYRICS } else { 0.0 })
        } else {
            Rect::ZERO
        }
    }

    /// Scrollable 구간 row right under pinned `markers_lane` (0 height while the song has no section names).
    pub fn sections_lane(&self) -> Rect {
        if !self.detail_open {
            return Rect::ZERO;
        }
        if self.has_sections {
            self.scrolled(self.sections_base())
        } else {
            self.row(self.pinned_height(), 0.0)
        }
    }

    /// Scrollable 가사 row right under `sections_lane` (0 height while the song has no lyrics).
    pub fn lyrics_lane(&self) -> Rect {
        if !self.detail_open {
            return Rect::ZERO;
        }
        if self.has_lyrics {
            self.scrolled(self.lyrics_base())
        } else {
            self.row(self.sections_lane().max_y(), 0.0)
        }
    }

    fn above_wave_height(&self) -> f64 {
        (if self.has_sections { Self::SECTIONS } else { 0.0 }) + (if self.has_lyrics { Self::LYRICS } else { 0.0 })
    }

    fn rest(&self) -> f64 {
        (self.bounds.height - self.pinned_height()).max(60.0)
    }

    fn default_stem_row(&self) -> f64 {
        if self.stem_count <= 2 {
            48.0
        } else if self.stem_count <= 4 {
            36.0
        } else {
            26.0
        }
    }

    /// 악기별 소리: one thin row per part (thinner when there are many), at least 26 points so the solo / mute
    /// buttons stay easy to hit.
    pub fn stem_row(&self) -> f64 {
        if let Some(o) = self.stem_row_override.filter(|v| v.is_finite()) {
            return o.clamp(Self::STEM_ROW_DRAG_MIN, Self::STEM_ROW_DRAG_MAX);
        }
        self.default_stem_row()
    }

    fn has_stems_block(&self) -> bool {
        self.detail_open && (self.stem_count > 0 || self.stems_folded)
    }

    fn default_stems_height(&self) -> f64 {
        if self.stem_count > 0 {
            self.stem_count as f64 * self.default_stem_row() + Self::STEM_HEADER
        } else if self.stems_folded {
            Self::GROUP_HEADER
        } else {
            0.0
        }
    }

    fn stems_height(&self) -> f64 {
        if self.stem_count > 0 {
            self.stem_count as f64 * self.stem_row() + Self::STEM_HEADER
        } else if self.stems_folded {
            Self::GROUP_HEADER
        } else {
            0.0
        }
    }

    /// 음표: one part's notes as a piano roll, about 8 points a semitone.
    pub fn show_notes(&self) -> bool {
        self.detail_open && self.note_rows > 0
    }

    pub fn notes_height(&self) -> f64 {
        (self.note_rows as f64 * 8.0 + 4.0).clamp(96.0, 240.0)
    }

    fn has_notes_block(&self) -> bool {
        self.detail_open && (self.show_notes() || self.notes_folded)
    }

    fn notes_space(&self) -> f64 {
        if self.show_notes() {
            self.notes_height()
        } else if self.notes_folded {
            Self::GROUP_HEADER
        } else {
            0.0
        }
    }

    fn takes_height(&self) -> f64 {
        if self.detail_open && self.take_count > 0 {
            Self::TAKE_HEADER + self.take_count as f64 * Self::TAKE_ROW + Self::DIFF_ROW
        } else {
            0.0
        }
    }

    fn default_spectro_need(&self) -> f64 {
        if !self.detail_open {
            return 0.0;
        }
        if self.show_spectrum {
            if self.paired_spectrum {
                Self::SPECTRO_PAIR_MIN
            } else {
                Self::SPECTRO_MIN
            }
        } else {
            Self::SPECTRO_FOLD
        }
    }

    pub fn spectro_drag_min_bound(&self) -> f64 {
        if self.paired_spectrum { 180.0 } else { Self::SPECTRO_DRAG_MIN }
    }

    pub fn spectro_drag_max_bound(&self) -> f64 {
        if !self.detail_open || !self.show_spectrum {
            return Self::SPECTRO_DRAG_MAX;
        }
        let y = self.spectro_top();
        let need = if self.paired_spectrum { Self::SPECTRO_PAIR_MIN } else { Self::SPECTRO_MIN };
        let mut below = 0.0;
        if self.spectro_first() && (self.has_notes_block() || self.has_stems_block()) {
            below = if self.show_notes() || self.stem_count > 0 { 34.0 } else { self.notes_space() + self.stems_height() };
        }
        let auto_height = need.max(self.bounds.height - y - below);
        Self::SPECTRO_DRAG_MAX.max(auto_height)
    }

    fn wave_base(&self) -> Rect {
        if !self.detail_open {
            return Rect::ZERO;
        }
        if let Some(o) = self.wave_override.filter(|v| v.is_finite()) {
            return self.row(self.lyrics_base().max_y(), o.clamp(Self::WAVE_DRAG_MIN, Self::WAVE_DRAG_MAX));
        }
        let ideal = if self.show_spectrum { Self::WAVE_WITH_SPECTRUM } else { Self::WAVE_MAX };
        // independent of downstream overrides so stem/spectro drags never move wave_base
        let below = if self.take_count > 0 { 0.0 } else { self.default_stems_height() + self.notes_space() };
        let h = (self.rest() - self.above_wave_height() - below - self.takes_height() - self.default_spectro_need())
            .min(ideal)
            .max(Self::WAVE_MIN);
        self.row(self.lyrics_base().max_y(), h)
    }

    fn takes_base(&self) -> Rect {
        if !self.detail_open || self.take_count == 0 {
            return Rect::ZERO;
        }
        self.row(self.wave_base().max_y(), self.takes_height())
    }

    /// With a marker's fixed versions open, the spectrogram comes right under 차이 (it is what they are
    /// compared on) and 음표 and the instruments follow below it; otherwise it is the last lane.
    fn spectro_first(&self) -> bool {
        self.detail_open && self.take_count > 0
    }

    fn spectro_top(&self) -> f64 {
        if self.spectro_first() {
            return self.takes_base().max_y();
        }
        if self.has_stems_block() {
            self.stems_block().max_y()
        } else if self.has_notes_block() {
            self.notes_block().max_y()
        } else {
            self.wave_base().max_y()
        }
    }

    fn spectro_base(&self) -> Rect {
        if !self.detail_open || !self.show_spectrum {
            return Rect::ZERO;
        }
        let y = self.spectro_top();
        let need = if self.paired_spectrum { Self::SPECTRO_PAIR_MIN } else { Self::SPECTRO_MIN };
        // open at a marker, it leaves a strip at the bottom so the lanes under it are seen to be there; when
        // those are only folded header rows, room for the rows themselves, so they are in view without scrolling
        let mut below = 0.0;
        if self.spectro_first() && (self.has_notes_block() || self.has_stems_block()) {
            below = if self.show_notes() || self.stem_count > 0 { 34.0 } else { self.notes_space() + self.stems_height() };
        }
        let auto_height = need.max(self.bounds.height - y - below);
        if let Some(o) = self.spectro_override.filter(|v| v.is_finite()) {
            let effective_max = Self::SPECTRO_DRAG_MAX.max(auto_height);
            return self.row(y, o.clamp(self.spectro_drag_min_bound(), effective_max));
        }
        self.row(y, auto_height)
    }

    fn fold_base(&self) -> Rect {
        if !self.detail_open || self.show_spectrum {
            return Rect::ZERO;
        }
        self.row(self.spectro_top(), Self::SPECTRO_FOLD)
    }

    fn after_spectro(&self) -> f64 {
        if !self.detail_open {
            return 0.0;
        }
        if self.show_spectrum {
            self.spectro_base().max_y()
        } else {
            self.fold_base().max_y()
        }
    }

    /// 음표, open or folded.
    fn notes_block(&self) -> Rect {
        if !self.has_notes_block() {
            return Rect::ZERO;
        }
        self.row(if self.spectro_first() { self.after_spectro() } else { self.wave_base().max_y() }, self.notes_space())
    }

    fn notes_base(&self) -> Rect {
        if self.show_notes() {
            self.notes_block()
        } else {
            Rect::ZERO
        }
    }

    /// The instruments with their header strip, or their folded row.
    fn stems_block(&self) -> Rect {
        if !self.has_stems_block() {
            return Rect::ZERO;
        }
        let top = if self.has_notes_block() {
            self.notes_block().max_y()
        } else if self.spectro_first() {
            self.after_spectro()
        } else {
            self.wave_base().max_y()
        };
        self.row(top, self.stems_height())
    }

    fn stems_base(&self) -> Rect {
        if !self.detail_open || self.stem_count == 0 {
            return Rect::ZERO;
        }
        let b = self.stems_block();
        Rect::new(0.0, b.min_y() + Self::STEM_HEADER, b.width, b.height - Self::STEM_HEADER)
    }

    pub fn diff_base_min_y(&self) -> f64 {
        let base = self.takes_base();
        if base.is_zero() {
            0.0
        } else {
            base.max_y() - Self::DIFF_ROW
        }
    }

    pub fn spectro_base_min_y(&self) -> f64 {
        self.spectro_base().min_y()
    }

    pub fn content_bottom(&self) -> f64 {
        if !self.detail_open {
            return 0.0;
        }
        if !self.spectro_first() {
            return self.after_spectro();
        }
        if self.has_stems_block() {
            self.stems_block().max_y()
        } else if self.has_notes_block() {
            self.notes_block().max_y()
        } else {
            self.after_spectro()
        }
    }

    pub fn max_scroll_y(&self) -> f64 {
        if self.detail_open {
            (self.content_bottom() - self.bounds.height).max(0.0)
        } else {
            0.0
        }
    }

    pub fn clamped_scroll_y(&self) -> f64 {
        self.scroll_y.max(0.0).min(self.max_scroll_y())
    }

    fn scrolled(&self, r: Rect) -> Rect {
        if r.is_zero() {
            Rect::ZERO
        } else {
            Rect::new(r.x, r.y - self.clamped_scroll_y(), r.width, r.height)
        }
    }

    pub fn wave(&self) -> Rect {
        self.scrolled(self.wave_base())
    }

    /// The fold row, the fixed versions' lanes and 차이, as one block.
    pub fn takes_lane(&self) -> Rect {
        self.scrolled(self.takes_base())
    }

    /// Sticky header for the open marker's takes + comparison bar: pins right below `pinned_height` while scrolled
    /// through the takes/diff/spectrogram group so A/B and R stay visible during Ctrl+2 band editing.
    pub fn take_header_rect(&self) -> Rect {
        if !self.detail_open || self.take_count == 0 {
            return Rect::ZERO;
        }
        let group_bottom = if self.show_spectrum { self.spectro().max_y() } else { self.diff_rect().max_y() };
        let y = (group_bottom - Self::TAKE_HEADER).min(self.pinned_height().max(self.takes_lane().y));
        self.row(y, Self::TAKE_HEADER)
    }

    pub fn is_take_header_stuck(&self) -> bool {
        self.detail_open && self.take_count > 0 && self.take_header_rect().y > self.takes_lane().y + 0.5
    }

    pub fn take_rect(&self, i: usize) -> Rect {
        self.row(self.takes_lane().min_y() + Self::TAKE_HEADER + i as f64 * Self::TAKE_ROW, Self::TAKE_ROW)
    }

    pub fn diff_rect(&self) -> Rect {
        if self.detail_open && self.take_count > 0 {
            self.row(self.takes_lane().max_y() - Self::DIFF_ROW, Self::DIFF_ROW)
        } else {
            Rect::ZERO
        }
    }

    pub fn notes_lane(&self) -> Rect {
        self.scrolled(self.notes_base())
    }

    /// 음표 folded to its header row (zero while a part is shown, or the song has no notes).
    pub fn notes_fold_lane(&self) -> Rect {
        if self.show_notes() || !self.notes_folded || !self.detail_open {
            Rect::ZERO
        } else {
            self.scrolled(self.notes_block())
        }
    }

    pub fn stems_lane(&self) -> Rect {
        self.scrolled(self.stems_base())
    }

    /// The strip over the stem rows (zero while they are folded or there are none).
    pub fn stems_header_rect(&self) -> Rect {
        if !self.detail_open || self.stem_count == 0 {
            return Rect::ZERO;
        }
        self.row(self.stems_lane().min_y() - Self::STEM_HEADER, Self::STEM_HEADER)
    }

    /// The instruments folded to their header row (zero while their rows are shown, or there are none).
    pub fn stems_fold_lane(&self) -> Rect {
        if self.stem_count > 0 || !self.stems_folded || !self.detail_open {
            Rect::ZERO
        } else {
            self.scrolled(self.stems_block())
        }
    }

    pub fn stem_rect(&self, i: usize) -> Rect {
        self.row(self.stems_lane().min_y() + i as f64 * self.stem_row(), self.stem_row())
    }

    /// The whole spectrogram area (zero while folded).
    pub fn spectro(&self) -> Rect {
        self.scrolled(self.spectro_base())
    }

    /// The spectrogram's lanes: one, or the original's over the compared fixed version's.
    pub fn spectro_lanes(&self) -> Vec<Rect> {
        let r = self.spectro();
        if r.is_zero() {
            return Vec::new();
        }
        if !self.paired_spectrum {
            return vec![r];
        }
        let h = (r.height / 2.0).floor();
        vec![Rect::new(0.0, r.min_y(), r.width, h), Rect::new(0.0, r.min_y() + h, r.width, r.height - h)]
    }

    /// The folded spectrogram's row (zero while it is shown).
    pub fn spectro_fold_lane(&self) -> Rect {
        self.scrolled(self.fold_base())
    }

    /// A group's header in the header column: its own row (the fixed versions' fold row, the strip over the
    /// stem rows, a folded group's row), or the top of an open spectrogram's or 음표's cell. Zero while the
    /// group is not there.
    pub fn header_rect(&self, g: Group) -> Rect {
        if !self.detail_open {
            return Rect::ZERO;
        }
        let (y, h) = match g {
            Group::Takes => {
                if self.take_count == 0 {
                    return Rect::ZERO;
                }
                (self.take_header_rect().min_y(), Self::TAKE_HEADER)
            }
            Group::Spectrum => {
                let fold = self.spectro_fold_lane();
                let top = match self.spectro_lanes().first() {
                    Some(lane) => lane.min_y(),
                    None if fold.is_zero() => return Rect::ZERO,
                    None => fold.min_y(),
                };
                (top, Self::GROUP_HEADER)
            }
            Group::Notes => {
                if !self.has_notes_block() {
                    return Rect::ZERO;
                }
                (if self.show_notes() { self.notes_lane().min_y() } else { self.notes_fold_lane().min_y() }, Self::GROUP_HEADER)
            }
            Group::Stems => {
                if !self.has_stems_block() {
                    return Rect::ZERO;
                }
                (if self.stem_count > 0 { self.stems_header_rect().min_y() } else { self.stems_fold_lane().min_y() }, Self::GROUP_HEADER)
            }
        };
        Rect::new(0.0, y, self.gutter, h)
    }

    /// Whether a group's header is a row of its own (the rest sit on the top of their lane's cell).
    pub fn header_is_row(&self, g: Group) -> bool {
        match g {
            Group::Takes | Group::Stems => true,
            Group::Spectrum => !self.show_spectrum,
            Group::Notes => !self.show_notes(),
        }
    }
}

/// What the zoom buttons and keys ask of the view (`AppModel.ZoomCommand`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ZoomCommand {
    Fit,
    ZoomIn,
    ZoomOut,
    /// The song's start in view, at the same zoom (처음으로).
    Start,
}

/// The timeline's time axis: which second is at the left edge of the time area, and how many points a
/// second takes.
#[derive(Debug, Clone, PartialEq)]
pub struct Viewport {
    pub view_start: f64,
    /// points per second
    pub pps: f64,
    width: f64,
    gutter: f64,
    right_margin: f64,
    duration: f64,
}

impl Viewport {
    /// 1 ms = 40 points.
    pub const MAX_PPS: f64 = 40_000.0;
    /// Margin on each side of the invariant whole-song overview (`EasyStage.margin`).
    pub const OVERVIEW_PAD: f64 = 36.0;
    /// 쉽게 다듬기 alias for `OVERVIEW_PAD`.
    pub const EASY_MARGIN: f64 = Self::OVERVIEW_PAD;
    /// One step of 확대 / 축소.
    pub const ZOOM_STEP: f64 = 1.6;

    /// A view `width` points wide showing the whole of a song `duration` seconds long.
    pub fn new(width: f64, duration: f64) -> Viewport {
        let mut v = Viewport { view_start: 0.0, pps: 1.0, width, gutter: TimelineLayout::GUTTER_PLAIN, right_margin: 0.0, duration: duration.max(0.1) };
        v.fit_all();
        v
    }

    /// The same for 쉽게 다듬기.
    pub fn easy(width: f64, duration: f64) -> Viewport {
        let mut v = Viewport { view_start: 0.0, pps: 1.0, width, gutter: Self::EASY_MARGIN, right_margin: Self::EASY_MARGIN, duration: duration.max(0.1) };
        v.fit_all();
        v
    }

    pub fn gutter(&self) -> f64 {
        self.gutter
    }

    pub fn duration(&self) -> f64 {
        self.duration
    }

    pub fn set_width(&mut self, width: f64) {
        self.width = width;
        self.clamp();
    }

    pub fn set_duration(&mut self, duration: f64) {
        self.duration = duration.max(0.1);
        self.clamp();
    }

    pub fn content_width(&self) -> f64 {
        (self.width - self.gutter - self.right_margin).max(100.0)
    }

    pub fn overview_left(&self, detail_open: bool) -> f64 {
        if detail_open {
            self.gutter
        } else {
            Self::OVERVIEW_PAD
        }
    }

    pub fn overview_width(&self) -> f64 {
        (self.width - Self::OVERVIEW_PAD * 2.0).max(1.0)
    }

    pub fn overview_width_for(&self, detail_open: bool) -> f64 {
        if detail_open {
            self.content_width()
        } else {
            self.overview_width()
        }
    }

    pub fn min_pps(&self) -> f64 {
        self.content_width() / self.duration
    }

    pub fn x(&self, t: f64) -> f64 {
        self.gutter + (t - self.view_start) * self.pps
    }

    pub fn t(&self, x: f64) -> f64 {
        self.view_start + (x - self.gutter) / self.pps
    }

    /// 곡 전체: the whole song across the overview span (closed: `OVERVIEW_PAD..w-OVERVIEW_PAD`).
    pub fn overview_x(&self, t: f64) -> f64 {
        Self::OVERVIEW_PAD + (t / self.duration.max(0.001)) * self.overview_width()
    }

    pub fn overview_x_for(&self, t: f64, detail_open: bool) -> f64 {
        self.overview_left(detail_open) + (t / self.duration.max(0.001)) * self.overview_width_for(detail_open)
    }

    pub fn overview_t(&self, px: f64) -> f64 {
        (((px - Self::OVERVIEW_PAD) / self.overview_width()) * self.duration).clamp(0.0, self.duration)
    }

    pub fn overview_t_for(&self, px: f64, detail_open: bool) -> f64 {
        (((px - self.overview_left(detail_open)) / self.overview_width_for(detail_open)) * self.duration).clamp(0.0, self.duration)
    }

    pub fn visible_seconds(&self) -> f64 {
        self.content_width() / self.pps
    }

    /// Words are drawn one by one once a typical word has room; otherwise whole lines.
    pub fn shows_words(&self) -> bool {
        self.pps >= 45.0
    }

    fn clamp(&mut self) {
        self.pps = self.pps.max(self.min_pps()).min(Self::MAX_PPS);
        let visible = self.content_width() / self.pps;
        self.view_start = self.view_start.max(0.0).min((self.duration - visible).max(0.0));
    }

    pub fn fit_all(&mut self) {
        self.pps = self.min_pps();
        self.view_start = 0.0;
    }

    pub fn set_view(&mut self, a: f64, b: f64) {
        if !(b > a) {
            return;
        }
        self.pps = self.content_width() / (b - a);
        self.view_start = a;
        self.clamp();
    }

    /// The song's start in view, at the same zoom (처음으로).
    pub fn show_start(&mut self) {
        if !(self.view_start > 0.0) {
            return;
        }
        self.view_start = 0.0;
        self.clamp();
    }

    /// Zooms by `factor`, keeping the time under the point `px` where it is.
    pub fn zoom_by(&mut self, factor: f64, px: f64) {
        let anchor = self.t(px);
        self.pps *= factor;
        self.clamp();
        self.view_start = anchor - (px - self.gutter) / self.pps;
        self.clamp();
    }

    /// A click or a drag in 곡 전체: the view's middle goes there, at the same zoom.
    pub fn scroll_overview_to(&mut self, px: f64) {
        let time = self.overview_t(px);
        self.view_start = time - self.visible_seconds() / 2.0;
        self.clamp();
    }

    /// A zoom command, as the Mac timeline answers it: in and out around the cursor (kept inside the time area).
    pub fn apply(&mut self, command: ZoomCommand, cursor: f64) {
        let px = self.x(cursor).max(self.gutter).min(self.width.max(self.gutter));
        match command {
            ZoomCommand::Fit => self.fit_all(),
            ZoomCommand::ZoomIn => self.zoom_by(Self::ZOOM_STEP, px),
            ZoomCommand::ZoomOut => self.zoom_by(1.0 / Self::ZOOM_STEP, px),
            ZoomCommand::Start => self.show_start(),
        }
    }
}
