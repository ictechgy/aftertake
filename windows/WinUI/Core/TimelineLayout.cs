// TimelineLayout.cs: where the song timeline's lanes are. The Mac app's TimelineLayout (TimelineView.swift) and the
// core's (windows/core/src/layout.rs), number for number, so a marker's lanes stand at the same heights in every one
// of them. The paired spectrogram is left out: this timeline does not draw it.
//
// No WinUI type is used here, so Core.Tests runs all of it.

using System;

namespace AfterTake.Core;

/// <summary>A lane's rectangle, y down. One that is not there is <see cref="None"/>.</summary>
public readonly record struct LaneRect(double X, double Y, double Width, double Height)
{
    public static readonly LaneRect None = default;

    public double Right => X + Width;
    public double Bottom => Y + Height;
    public double Middle => Y + Height / 2;
    /// <summary>Whether the lane has any room (구간 and 가사 keep their place with none).</summary>
    public bool Shown => Height > 0;

    public bool Contains(double x, double y) => Shown && x >= X && x < Right && y >= Y && y < Bottom;
    /// <summary>Whether any of the lane lies between two heights.</summary>
    public bool Meets(double top, double bottom) => Shown && Y < bottom && Bottom > top;
}

/// <summary>What a drag on a divider of the timeline resizes.</summary>
public enum AxisResizeKind { Gutter, Overview, Wave, Spectro, StemRow }

/// <summary>The timeline's lanes, top to bottom: the whole song, then (with the detail stage open) the pinned ruler
/// and markers, and under them, scrolling, the sections, the lyrics, the original's waveform, the open marker's
/// fixes with their difference, the spectrogram and the notes.
///
/// With a marker's fixes open the spectrogram comes right under the difference (it is what they are compared on) and
/// the notes follow it; otherwise the spectrogram is last.</summary>
public sealed record TimelineLayout(double Width, double Height)
{
    public const double OverviewIdeal = 120, OverviewMin = 84, DetailMinRoom = 364;
    public const double Ruler = 24, Markers = 28, Sections = 24, Lyrics = 38;
    public const double WaveMax = 260, WaveWithSpectrum = 136, WaveMin = 96;
    public const double SpectroMin = 140;
    /// <summary>A group's header row: a folded spectrogram, folded notes, or stems.</summary>
    public const double GroupHeader = 28;
    public const double SpectroFold = GroupHeader;
    public const double StemHeader = GroupHeader;
    public const double TakeHeader = 36, TakeRow = 40, DiffRow = 48;
    /// <summary>What an open marker's spectrogram leaves of the notes or stems under it, so they are seen to be there.</summary>
    public const double Peek = 34;

    // Resizable axis clamp bounds (Hybrid v3). Default layout constants above stay unchanged.
    public const double GutterMin = 148, GutterMax = 280;
    public const double InspectorMin = 328, InspectorMax = 460, InspectorDefault = 364;
    public const double OverviewDragMin = 48, OverviewDragMax = 220;
    public const double WaveDragMin = 64, WaveDragMax = 300;
    public const double SpectroDragMin = 90, SpectroDragMax = 380;
    public const double StemRowDragMin = 26, StemRowDragMax = 84;

    public bool DetailOpen { get; init; } = true;
    public bool ShowSpectrum { get; init; }
    public bool HasSections { get; init; } = true;
    public bool HasLyrics { get; init; } = true;
    /// <summary>The open marker's fixes that have a lane (0: none open, or it has none).</summary>
    public int TakeCount { get; init; }
    /// <summary>The piano roll's semitone rows (0: no part is shown, see <see cref="NotesFolded"/>).</summary>
    public int NoteRows { get; init; }
    /// <summary>The song has notes and shows no part of them: their header row alone.</summary>
    public bool NotesFolded { get; init; }
    /// <summary>The instruments' rows (0: none, or folded: see <see cref="StemsFolded"/>).</summary>
    public int StemCount { get; init; }
    /// <summary>The instruments are folded to their header row.</summary>
    public bool StemsFolded { get; init; }
    /// <summary>The header column, left of the time area.</summary>
    public double Gutter { get; init; } = 196;
    /// <summary>How far down the lanes under <see cref="PinnedHeight"/> are asked to be scrolled.</summary>
    public double ScrollY { get; init; }
    /// <summary>Optional user-dragged lane heights; null keeps the exact default layout formula.</summary>
    public double? OverviewOverride { get; init; }
    public double? WaveOverride { get; init; }
    public double? SpectroOverride { get; init; }
    public double? StemRowOverride { get; init; }

    private LaneRect Row(double y, double height) => new(0, y, Width, height);

    // MARK: what is pinned

    public double OverviewHeight
    {
        get
        {
            if (!DetailOpen) return Height;
            double maxFit = Math.Max(OverviewDragMin, Height - DetailMinRoom);
            if (OverviewOverride is { } o && double.IsFinite(o))
                return Math.Clamp(o, OverviewDragMin, Math.Min(OverviewDragMax, maxFit));
            return Math.Max(OverviewMin, Math.Min(OverviewIdeal, Height - DetailMinRoom));
        }
    }
    /// <summary>Where the pinned lanes end and the scrolled ones begin.</summary>
    public double PinnedHeight => DetailOpen ? OverviewHeight + Ruler + Markers : Height;
    public LaneRect OverviewLane => Row(0, OverviewHeight);
    public LaneRect RulerLane => DetailOpen ? Row(OverviewHeight, Ruler) : LaneRect.None;
    public LaneRect MarkersLane => DetailOpen ? Row(OverviewHeight + Ruler, Markers) : LaneRect.None;

    // MARK: heights

    private double SectionsHeight => HasSections ? Sections : 0;
    private double LyricsHeight => HasLyrics ? Lyrics : 0;
    private double Rest => Math.Max(60, Height - PinnedHeight);

    private double DefaultStemRow => StemCount <= 2 ? 48 : StemCount <= 4 ? 36 : 26;
    public double StemRow => StemRowOverride is { } o && double.IsFinite(o)
        ? Math.Clamp(o, StemRowDragMin, StemRowDragMax)
        : DefaultStemRow;
    private bool HasStemsBlock => DetailOpen && (StemCount > 0 || StemsFolded);
    private double DefaultStemsHeight => StemCount > 0 ? StemCount * DefaultStemRow + StemHeader : StemsFolded ? GroupHeader : 0;
    private double StemsHeight => StemCount > 0 ? StemCount * StemRow + StemHeader : StemsFolded ? GroupHeader : 0;

    /// <summary>Whether a part's notes are open as a piano roll.</summary>
    public bool ShowNotes => DetailOpen && NoteRows > 0;
    /// <summary>About 8 a semitone.</summary>
    public double NotesHeight => Math.Clamp(NoteRows * 8.0 + 4, 96, 240);
    private bool HasNotesBlock => DetailOpen && (ShowNotes || NotesFolded);
    private double NotesSpace => ShowNotes ? NotesHeight : NotesFolded ? GroupHeader : 0;

    private bool HasTakes => DetailOpen && TakeCount > 0;
    private double TakesHeight => HasTakes ? TakeHeader + TakeCount * TakeRow + DiffRow : 0;
    private double DefaultSpectroNeed => !DetailOpen ? 0 : ShowSpectrum ? SpectroMin : SpectroFold;
    public double SpectroDragMaxBound
    {
        get
        {
            if (!DetailOpen || !ShowSpectrum) return SpectroDragMax;
            double below = SpectroFirst && (HasNotesBlock || HasStemsBlock)
                ? (ShowNotes || StemCount > 0 ? Peek : NotesSpace + StemsHeight)
                : 0;
            double autoHeight = Math.Max(SpectroMin, Height - SpectroTop - below);
            return Math.Max(SpectroDragMax, autoHeight);
        }
    }
    /// <summary>Whether the spectrogram comes before the notes: right under an open marker's difference.</summary>
    public bool SpectroFirst => HasTakes;

    // MARK: the lanes before they are scrolled

    private LaneRect SectionsBase => Row(PinnedHeight, SectionsHeight);
    private LaneRect LyricsBase => Row(SectionsBase.Bottom, LyricsHeight);

    private LaneRect WaveBase
    {
        get
        {
            if (WaveOverride is { } o && double.IsFinite(o))
                return Row(LyricsBase.Bottom, Math.Clamp(o, WaveDragMin, WaveDragMax));
            double ideal = ShowSpectrum ? WaveWithSpectrum : WaveMax;
            double below = HasTakes ? 0 : DefaultStemsHeight + NotesSpace; // independent of downstream overrides
            double height = Rest - SectionsHeight - LyricsHeight - below - TakesHeight - DefaultSpectroNeed;
            return Row(LyricsBase.Bottom, Math.Max(WaveMin, Math.Min(ideal, height)));
        }
    }

    private LaneRect TakesBase => HasTakes ? Row(WaveBase.Bottom, TakesHeight) : LaneRect.None;
    private double SpectroTop => SpectroFirst ? TakesBase.Bottom : HasStemsBlock ? StemsBlock.Bottom : HasNotesBlock ? NotesBase.Bottom : WaveBase.Bottom;

    private LaneRect SpectroBase
    {
        get
        {
            if (!DetailOpen || !ShowSpectrum) return LaneRect.None;
            double below = SpectroFirst && (HasNotesBlock || HasStemsBlock)
                ? (ShowNotes || StemCount > 0 ? Peek : NotesSpace + StemsHeight)
                : 0;
            double autoHeight = Math.Max(SpectroMin, Height - SpectroTop - below);
            if (SpectroOverride is { } o && double.IsFinite(o))
                return Row(SpectroTop, Math.Clamp(o, SpectroDragMin, Math.Max(SpectroDragMax, autoHeight)));
            return Row(SpectroTop, autoHeight);
        }
    }

    private LaneRect FoldBase => DetailOpen && !ShowSpectrum ? Row(SpectroTop, SpectroFold) : LaneRect.None;
    private double AfterSpectro => ShowSpectrum ? SpectroBase.Bottom : FoldBase.Bottom;
    /// <summary>The notes, open or folded.</summary>
    private LaneRect NotesBase => HasNotesBlock ? Row(SpectroFirst ? AfterSpectro : WaveBase.Bottom, NotesSpace) : LaneRect.None;
    /// <summary>The instruments with their header strip, or their folded row.</summary>
    private LaneRect StemsBlock => HasStemsBlock
        ? Row(HasNotesBlock ? NotesBase.Bottom : SpectroFirst ? AfterSpectro : WaveBase.Bottom, StemsHeight)
        : LaneRect.None;
    private LaneRect StemsBase => DetailOpen && StemCount > 0
        ? new LaneRect(0, StemsBlock.Y + StemHeader, Width, StemsBlock.Height - StemHeader)
        : LaneRect.None;

    // MARK: scrolling

    public double ContentBottom => !DetailOpen ? 0
        : SpectroFirst && (HasNotesBlock || HasStemsBlock) ? (HasStemsBlock ? StemsBlock.Bottom : NotesBase.Bottom)
        : AfterSpectro;
    public double MaxScrollY => DetailOpen ? Math.Max(0, ContentBottom - Height) : 0;
    public double ClampedScrollY => double.IsFinite(ScrollY) ? Math.Min(Math.Max(ScrollY, 0), MaxScrollY) : 0;

    /// <summary>The scroll that brings the instruments into view.</summary>
    public double ScrollToStems => !HasStemsBlock || MaxScrollY <= 0 ? ClampedScrollY : Math.Clamp(StemsBlock.Y - PinnedHeight, 0, MaxScrollY);

    /// <summary>The scroll that shows the open spectrogram, with the difference over it where both fit under the fixes'
    /// header; the scroll as it is when they are in view already.</summary>
    public double ScrollToSpectrum
    {
        get
        {
            if (!ShowSpectrum || MaxScrollY <= 0) return ClampedScrollY;
            if (!HasTakes) return MaxScrollY;
            double top = PinnedHeight + TakeHeader;
            if (Spectro.Bottom <= Height && DiffRect.Y >= top) return ClampedScrollY;
            double spectroNeed = SpectroOverride is { } o && double.IsFinite(o) ? SpectroBase.Height : SpectroMin;
            return Math.Clamp((Height - top >= DiffRow + spectroNeed ? TakesBase.Bottom - DiffRow : SpectroBase.Y) - top, 0, MaxScrollY);
        }
    }

    private LaneRect Scrolled(LaneRect lane) => lane == LaneRect.None ? lane : lane with { Y = lane.Y - ClampedScrollY };

    /// <summary>The scroll thumb at the right edge; <see cref="LaneRect.None"/> when everything is in view.</summary>
    public LaneRect ScrollThumb
    {
        get
        {
            if (MaxScrollY <= 0) return LaneRect.None;
            double top = PinnedHeight + 4, track = Math.Max(20, Height - top - 4), content = Math.Max(track, ContentBottom - PinnedHeight);
            double thumb = Math.Min(track, Math.Max(24, track * track / content));
            return new LaneRect(Width - 6, top + (track - thumb) * (ClampedScrollY / MaxScrollY), 3.5, thumb);
        }
    }

    // MARK: the lanes as they are on the screen

    /// <summary>No height while the song has no section names.</summary>
    public LaneRect SectionsLane => !DetailOpen ? LaneRect.None : HasSections ? Scrolled(SectionsBase) : Row(PinnedHeight, 0);
    /// <summary>No height while the song has no lyrics.</summary>
    public LaneRect LyricsLane => !DetailOpen ? LaneRect.None : HasLyrics ? Scrolled(LyricsBase) : Row(SectionsLane.Bottom, 0);
    public LaneRect Wave => DetailOpen ? Scrolled(WaveBase) : LaneRect.None;
    /// <summary>The fixes' header, their lanes and the difference, as one block.</summary>
    public LaneRect TakesLane => Scrolled(TakesBase);
    public LaneRect TakeRect(int index) => HasTakes ? Row(TakesLane.Y + TakeHeader + index * TakeRow, TakeRow) : LaneRect.None;
    public LaneRect DiffRect => HasTakes ? Row(TakesLane.Bottom - DiffRow, DiffRow) : LaneRect.None;
    /// <summary>The open spectrogram (none while it is folded).</summary>
    public LaneRect Spectro => Scrolled(SpectroBase);
    /// <summary>The folded spectrogram's row (none while it is open).</summary>
    public LaneRect SpectroFoldLane => Scrolled(FoldBase);
    /// <summary>The open piano roll (none while the notes are folded).</summary>
    public LaneRect NotesLane => ShowNotes ? Scrolled(NotesBase) : LaneRect.None;
    /// <summary>The folded notes' row (none while a part is shown, or the song has no notes).</summary>
    public LaneRect NotesFoldLane => ShowNotes || !NotesFolded ? LaneRect.None : Scrolled(NotesBase);
    public LaneRect StemsLane => Scrolled(StemsBase);
    public LaneRect StemsHeaderRect => DetailOpen && StemCount > 0 ? Row(StemsLane.Y - StemHeader, StemHeader) : LaneRect.None;
    public LaneRect StemsFoldLane => !DetailOpen || StemCount > 0 || !StemsFolded ? LaneRect.None : Scrolled(StemsBlock);
    public LaneRect StemRect(int index) => DetailOpen && index >= 0 && index < StemCount ? Row(StemsLane.Y + index * StemRow, StemRow) : LaneRect.None;

    /// <summary>The fixes' header: it stays right under the pinned lanes while the fixes, the difference or the
    /// spectrogram scroll by, and leaves with the last of them.</summary>
    public LaneRect TakeHeaderRect
    {
        get
        {
            if (!HasTakes) return LaneRect.None;
            double end = ShowSpectrum ? Spectro.Bottom : DiffRect.Bottom;
            return Row(Math.Min(end - TakeHeader, Math.Max(PinnedHeight, TakesLane.Y)), TakeHeader);
        }
    }

    public bool IsTakeHeaderStuck => HasTakes && TakeHeaderRect.Y > TakesLane.Y + 0.5;

    /// <summary>The spectrogram's header in the header column: its folded row, or the top of its open lane's cell.</summary>
    public LaneRect SpectroHeader => Header(ShowSpectrum ? Spectro : SpectroFoldLane);
    /// <summary>The notes' header, the same way.</summary>
    public LaneRect NotesHeader => Header(ShowNotes ? NotesLane : NotesFoldLane);
    /// <summary>The stems' header strip (or folded row) in the header column.</summary>
    public LaneRect StemsHeader => Header(StemCount > 0 ? StemsHeaderRect : StemsFoldLane);

    /// <summary>The lane whose bottom edge is under a height in the header column, for dragging it taller (with the
    /// stem rows above that edge, which share the drag). The waveform ends where the fixes' header begins: its divider
    /// is taken first, and only at that header's top edge; the lanes that scroll under the header are not.</summary>
    public (AxisResizeKind Kind, int StemDivisor)? HitLaneDivider(double y)
    {
        if (!DetailOpen || y < PinnedHeight || y > Height) return null;
        if (Wave.Shown && Wave.Bottom >= PinnedHeight && Wave.Bottom <= Height && Math.Abs(y - Wave.Bottom) <= 4.5
            && (TakeCount == 0 || Wave.Bottom >= TakeHeaderRect.Y - 0.5 && y <= TakeHeaderRect.Y + 2.0))
            return (AxisResizeKind.Wave, 1);
        double topGuard = TakeCount > 0 ? Math.Max(PinnedHeight, TakeHeaderRect.Bottom) : PinnedHeight;
        if (y < topGuard) return null;
        if (Spectro.Shown && Spectro.Bottom >= topGuard && Spectro.Bottom <= Height && Math.Abs(y - Spectro.Bottom) <= 4.5)
            return (AxisResizeKind.Spectro, 1);
        double best = 3.0;
        int divisor = 0;
        for (int i = 0; i < StemCount; i++)
        {
            double bottom = StemRect(i).Bottom, d = Math.Abs(y - bottom);
            if (bottom >= topGuard && bottom <= Height && d <= best)
            {
                best = d;
                divisor = i + 1;
            }
        }
        return divisor > 0 ? (AxisResizeKind.StemRow, divisor) : null;
    }

    private LaneRect Header(LaneRect lane) => lane.Shown ? new LaneRect(0, lane.Y, Gutter, GroupHeader) : LaneRect.None;
}
