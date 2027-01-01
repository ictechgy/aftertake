// TimelineCanvas.cs: the song's dual-stage timeline, drawn with Win2D: the whole song on top, and below it, when
// it is open, the detail stage: the pinned ruler and numbered markers, and under them the lanes that scroll (the
// sections, the lyrics, the original, the open marker's fixes and what they changed, the spectrogram, the notes).
// A click opens the marker under it, else moves the playhead; a drag on the ruler selects a stretch, a drag
// anywhere else marks one (on the spectrogram a box also takes its band). A fix's lane is listened to with a click,
// a note picked with one and marked with two, and a lane's name in the header column folds it.
//
// Where the lanes are is Core/TimelineLayout.cs, what they show is Core/TimelineData.cs: both the Mac's
// (TimelineView.swift), as the drawing here is.

using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using AfterTake.Core;
using Microsoft.Graphics.Canvas;
using Microsoft.Graphics.Canvas.Geometry;
using Microsoft.Graphics.Canvas.Text;
using Microsoft.Graphics.Canvas.UI.Xaml;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Windows.System;
using D2DColor = Windows.UI.Color;
using Point = Windows.Foundation.Point;
using Rect = Windows.Foundation.Rect;

namespace AfterTake;

/// <summary>The dual-stage timeline and everything drawn on it. It lives as long as the window; its
/// CanvasControl is made each time the song's workbench is built (<see cref="Attach"/>) and taken out of the
/// tree before the next one (<see cref="Detach"/>: a Win2D control left in the tree keeps its device resources).
///
/// Drawing and the pointer read the same <see cref="Lanes"/>, <see cref="XAt"/> and <see cref="TimeAt"/>, so what
/// is under the pointer is the time that is drawn there.
///
/// The spectrogram is drawn from bitmaps of the tiles in view only: a tile is read from the core when it
/// comes into view (one at a time), and its bitmap is disposed when it leaves the view, when the theme
/// changes or when the spectrogram goes.</summary>
internal sealed class TimelineCanvas
{
    private const float OverviewPad = 36;
    /// <summary>A pointer that moved less than this (DIP) was a click.</summary>
    private const double ClickSlop = 4;
    private const float LabelGap = 66;
    /// <summary>The header column: the middle of a fold chevron, a key cap's left edge, and where a name begins (after a key cap).</summary>
    private const double FoldX = 9, CapX = 14, NameX = 20, CappedX = 38;
    /// <summary>From this many DIP a second on, words are drawn one by one; under it whole lines (the Mac's showsWords).</summary>
    private const double WordsFrom = 45;
    /// <summary>A lyric line's box and a word's bar, from the top of their lane.</summary>
    private const double LineTop = 8, LineHeight = 22, WordTop = 4, WordHeight = 24, WordBar = 30;
    /// <summary>How far one notch of the wheel scrolls the lanes.</summary>
    private const double WheelRow = 48;

    private static readonly CanvasTextFormat Caption = new() { FontSize = 12, WordWrapping = CanvasWordWrapping.NoWrap, TrimmingGranularity = CanvasTextTrimmingGranularity.Character, TrimmingSign = CanvasTrimmingSign.Ellipsis };
    private static readonly CanvasTextFormat Tiny = new() { FontSize = 10, WordWrapping = CanvasWordWrapping.NoWrap, HorizontalAlignment = CanvasHorizontalAlignment.Right };
    private static readonly CanvasTextFormat Digits = new() { FontSize = 12, FontWeight = Microsoft.UI.Text.FontWeights.Bold, WordWrapping = CanvasWordWrapping.NoWrap, HorizontalAlignment = CanvasHorizontalAlignment.Center, VerticalAlignment = CanvasVerticalAlignment.Center };
    private static readonly CanvasTextFormat Symbols = new() { FontFamily = "Segoe MDL2 Assets", FontSize = 12, WordWrapping = CanvasWordWrapping.NoWrap, HorizontalAlignment = CanvasHorizontalAlignment.Center, VerticalAlignment = CanvasVerticalAlignment.Center };
    private static readonly CanvasTextFormat StemSymbols = new() { FontFamily = "Segoe MDL2 Assets", FontSize = 11, WordWrapping = CanvasWordWrapping.NoWrap, HorizontalAlignment = CanvasHorizontalAlignment.Center, VerticalAlignment = CanvasVerticalAlignment.Center };
    private static readonly CanvasTextFormat StemHeaderDigits = new() { FontSize = 10.5f, FontWeight = Microsoft.UI.Text.FontWeights.Bold, WordWrapping = CanvasWordWrapping.NoWrap, HorizontalAlignment = CanvasHorizontalAlignment.Center, VerticalAlignment = CanvasVerticalAlignment.Center };
    private static readonly CanvasStrokeStyle Dashes = new() { CustomDashStyle = [2, 1.5f] };
    private static readonly CanvasStrokeStyle RoundEnds = new() { StartCap = CanvasCapStyle.Round, EndCap = CanvasCapStyle.Round };

    private const ushort Regular = 400, Medium = 500, SemiBold = 600, Bold = 700;
    private static readonly Dictionary<(float Size, ushort Weight, bool Cut), CanvasTextFormat> Formats = [];

    /// <summary>One line of text in the middle of its rectangle's height, cut at the end with "…" (or, not
    /// <paramref name="cut"/>, at the rectangle's edge).</summary>
    private static CanvasTextFormat Format(float size, ushort weight = Regular, bool cut = true) => Formats.TryGetValue((size, weight, cut), out var made) ? made
        : Formats[(size, weight, cut)] = new CanvasTextFormat
        {
            FontSize = size, FontWeight = new Windows.UI.Text.FontWeight { Weight = weight }, WordWrapping = CanvasWordWrapping.NoWrap,
            VerticalAlignment = CanvasVerticalAlignment.Center, Options = CanvasDrawTextOptions.Clip,
            TrimmingGranularity = cut ? CanvasTextTrimmingGranularity.Character : CanvasTextTrimmingGranularity.None,
            TrimmingSign = cut ? CanvasTrimmingSign.Ellipsis : CanvasTrimmingSign.None,
        };

    private enum DragZone { None, Overview, OverviewPan, Ruler, Detail, Mark, ResizeAxis }
    private enum AxisResizeKind { Gutter, Overview, Wave, Spectro, StemRow }

    private sealed class Palette
    {
        public readonly D2DColor Canvas = Of("Canvas"), Lane = Of("Lane"), Surface = Of("Surface"), GutterBg = Of("GutterBg"), Well = Of("Well"), Hairline = Of("Hairline"), Line = Of("Line"), Line2 = Of("Line2"),
            Ink = Of("Ink"), Soft = Of("Soft"), Sub = Of("Sub"), Dim = Of("Dim"), DimFill = Of("DimFill"), Wave = Of("Wave"), WaveEdge = Of("WaveEdge"), WaveNow = Of("WaveNow"),
            HeardWave = Of("HeardWave"), Diff = Of("Diff"), MarkTone = Of("MarkTone"), MarkSoft = Of("MarkSoft"), Accent = Of("Accent"), Caution = Of("Caution"),
            Selected = Of("Selected"), Selection = Of("Selection"), LyricInk = Of("LyricInk"), LyricBar = Of("LyricBar"), LyricNow = Of("LyricNow"), Cycle = Of("Cycle"), Playhead = Of("Playhead");

        private static D2DColor Of(string token) => Ui.Color($"AfterTake{token}Color");
        public D2DColor Tone(Marker mark) => mark.Done ? Dim : MarkTone;
        public D2DColor Wash(Marker mark) => mark.Done ? Faded(Dim, 20) : MarkSoft;
    }

    private static D2DColor Faded(D2DColor color, byte alpha) => D2DColor.FromArgb(alpha, color.R, color.G, color.B);

    /// <summary>A marker as it is drawn; no band is a <see cref="High"/> of 0. One made from a note has its part and pitch.</summary>
    private readonly record struct Marker(string Id, int Number, double Start, double End, bool IsPoint, bool Done, bool Choose, double Low, double High, string Name, string? Part, int? Pitch);

    /// <summary>One of the open marker's fixes: where it plays, and the stretch of the song it is a version of.</summary>
    private sealed record Take(string Id, string Name, string? Sub, int Number, int? Key, int? Slot, string? File, bool Loaded, bool Reading, bool Chosen, double Start, double End,
        (double Start, double End)[] Differs, (double Start, double End)[] Removed);

    /// <summary>A part that has notes, with the piano-roll rows it takes.</summary>
    private sealed record Part(string Id, string Name, int Rows);

    /// <summary>One separated instrument stem lane.</summary>
    private sealed record StemTrack(int Index, string Part, string Name, string? File, bool Fix, bool Loaded, bool Solo, bool Mute, bool HasNotes);

    /// <summary>What the lanes need of the state, read once for each state.</summary>
    private sealed class Scene
    {
        public static readonly Scene None = new(null, 0);

        public readonly Marker[] Marks;
        public readonly string? Selected, CompareFix, NotePart, HeardName;
        public readonly Take[] Takes = [];
        public readonly string TakesTitle = "";
        public readonly Part[] Parts;
        public readonly StemTrack[] Stems;
        public readonly bool CanFoldTakes, TakesFolded, ShowSpectrum, ShowStems, HasNotes, HasSections, HasLyrics, HearingRemoved;
        public readonly int ActiveSlot, ToChoose;
        public readonly double Bpm, LyricsOffset;
        public readonly (string Part, int Pitch, double Start, double End)? Picked;

        public Scene(JsonObject? state, double duration)
        {
            Marks = state.At("marks").Items().OfType<JsonObject>().Select(m =>
            {
                double start = m["start"].Number() ?? 0;
                double end = m["end"].Number() ?? start;
                bool isPoint = m["is_point"] is not null ? m["is_point"].Yes() : end - start < 0.0005;
                var band = m["band"].Span();
                bool done = m["status"].Word() == "resolved";
                return new Marker(m["id"].Word() ?? "", (int)(m["number"].Number() ?? 0), start, end, isPoint, done, !done && m["fixes"].Number() > 0,
                    band?.Start ?? 0, band?.End ?? 0, Strings.Render(m["kind_label"]) ?? "", m["pitch_part"].Word(), (int?)m["pitch"].Number());
            }).ToArray();
            Selected = state.At("selected_mark").Word();
            ToChoose = (int)(state.At("counts").At("to_choose").Number() ?? 0);

            JsonNode? folds = state.At("folds"), audio = state.At("audio");
            CanFoldTakes = folds.At("can_fold_takes").Yes();
            TakesFolded = folds.At("takes_folded").Yes();
            ShowSpectrum = folds.At("show_spectrum").Yes();
            ShowStems = folds.At("show_stems").Yes();
            HasNotes = folds.At("has_notes").Yes();
            HasSections = folds.At("has_sections").Yes();
            HasLyrics = folds.At("has_lyrics").Yes();
            NotePart = folds.At("note_part").Word();
            if (folds.At("picked_note") is { } note && note.At("part").Word() is { } part && note.At("pitch").Number() is { } pitch && note.At("span").Span() is { } span)
                Picked = (part, (int)pitch, span.Start, span.End);
            ActiveSlot = (int)(audio.At("active_slot").Number() ?? 0);
            HearingRemoved = audio.At("hearing_removed").Yes();
            HeardName = Strings.Render(audio.At("active_label"));

            Bpm = state.At("tempo").At("bpm").Number() ?? 0;
            LyricsOffset = state.At("lyrics_offset").Number() ?? 0;
            Parts = state.At("melody").At("tracks").Items().Where(t => t.At("part").Word() is not null).Select(t => new Part(t.At("part").Word()!,
                Strings.Render(t.At("label")) ?? t.At("name").Word() ?? "", t.At("range").Span() is { } range ? (int)(range.End - range.Start) + 1 : 0)).ToArray();
            var soloSet = state.At("stems").At("solo").Items().Select(n => (int?)n.Number()).Where(n => n is >= 0).Select(n => n!.Value).ToHashSet();
            var muteSet = state.At("stems").At("mute").Items().Select(n => (int?)n.Number()).Where(n => n is >= 0).Select(n => n!.Value).ToHashSet();
            var loadedSet = state.At("stems").At("loaded").Items().Select(n => (int?)n.Number()).Where(n => n is >= 0).Select(n => n!.Value).ToHashSet();
            var notePartIds = Parts.Select(pt => pt.Id).ToHashSet(StringComparer.Ordinal);
            Stems = state.At("stems").At("parts").Items().OfType<JsonObject>().Select((s, i) =>
            {
                int idx = (int)(s["index"].Number() ?? i);
                string partId = s["part"].Word() ?? "";
                string label = Strings.Render(s["label"]) ?? s["name"].Word() ?? partId;
                return new StemTrack(idx, partId, label, s["file"].Word(), s["fix"].Yes(), loadedSet.Contains(idx),
                    soloSet.Contains(idx), muteSet.Contains(idx), notePartIds.Contains(partId));
            }).Where(s => s.Part.Length > 0).ToArray();

            if (state.At("open_mark") is not JsonObject open) return;
            CompareFix = open["compare_fix"].Word();
            TakesTitle = Strings.Render(open["takes_group_title"]) ?? "";
            Marker? at = Marks.Where(m => m.Id == open["id"].Word()).Select(m => (Marker?)m).FirstOrDefault();
            Takes = open["lanes"].Items().OfType<JsonObject>().Select(l =>
            {
                var changed = l["changed"].Spans();
                var (start, end) = l["region"].Span() ?? (changed.Length > 0 ? (changed.Min(c => c.Start), changed.Max(c => c.End))
                    : at is { } m ? m.End > m.Start ? (m.Start, m.End) : (m.Start - 0.2, m.Start + 0.2) : (0, duration));
                return new Take(l["id"].Word() ?? "", Strings.Render(l["name"]) ?? "", Strings.Render(l["sub"]), (int)(l["number"].Number() ?? 0), (int?)l["key"].Number(),
                    (int?)l["slot"].Number(), l["audio_file"].Word(), l["loaded"].Yes(), l["reading"].Yes(), l["chosen"].Yes(), start, end, l["differs"].Spans(), l["sound_removed"].Spans());
            }).ToArray();
        }

        /// <summary>The fix the original is compared with.</summary>
        public Take? Compared => Array.Find(Takes, t => t.Id == CompareFix);
        public Part? NotesShown => Array.Find(Parts, t => t.Id == NotePart);
        public bool Hears(Take take) => take.Slot is { } slot && slot == ActiveSlot;
        /// <summary>The marker made from a note.</summary>
        public Marker? MarkOn(MelodyNote note) => Marks.Where(m => m.Part == NotePart && m.Part is not null && m.Pitch == note.Pitch && m.Start <= note.S + 0.02 && note.E <= m.End + 0.02)
            .Select(m => (Marker?)m).FirstOrDefault();
        public bool IsPicked(MelodyNote note) => Picked is { } p && p.Part == NotePart && p.Pitch == note.Pitch && p.Start <= note.S + 0.02 && note.E <= p.End + 0.02;
        public bool StemHeard(StemTrack stem) => !stem.Mute && (!Stems.Any(t => t.Solo) || stem.Solo);
    }

    /// <summary>Where every lane is on the canvas (DIP), scrolled as it is now. One that is not there has no height.</summary>
    private readonly record struct Lanes(LaneRect Ruler, LaneRect Markers, LaneRect Sections, LaneRect Lyrics, LaneRect Wave, LaneRect Takes, LaneRect Diff, LaneRect Spectrum, LaneRect Notes, LaneRect Stems, double Bottom)
    {
        public required TimelineLayout Layout { get; init; }
        /// <summary>Where the pinned lanes end and the scrolled ones are cut off.</summary>
        public double Pinned => Layout.PinnedHeight;
        public bool InView(LaneRect lane) => lane.Meets(Pinned, Bottom);
    }

    private readonly IWorkbench _host;
    private AfterTakeCoreClient _core => _host.Core;
    private CanvasControl? _canvas;
    private Slider? _scroll;
    private bool _dragging;
    private Pointer? _pointer;
    private DragZone _dragZone;
    private double _pressedX, _releasedX;
    private double _dragStart;
    private double _dragEnd;
    private (string Id, int Edge, double Grab, double OrigStart, double OrigEnd, double Start, double End, bool Active)? _dragMark;
    private (AxisResizeKind Kind, Point StartPoint, double StartValue, double? PrevOverride, int StemDivisor, bool Moved, uint PointerId)? _resizeAxis;
    private AxisResizeKind? _hoveredAxis;
    private (AxisResizeKind Kind, int StemDivisor, Point Position, ulong Stamp)? _lastAxisClick;
    private double _overviewPanGrab;
    private float _dragY, _dragEndY;
    private double _minHz, _maxHz;
    private bool _spectrumDrag;
    private bool Moved => Math.Abs(_releasedX - _pressedX) >= ClickSlop;
    private bool HasBox => _spectrumDrag && Math.Abs(_dragY - _dragEndY) >= 6;
    private double _time;
    private double _duration;
    private TimeView _view = TimeView.Whole;
    private double _scrollY;
    private string? _scrolledAt;
    private bool _revealSpectrum;
    private Waveform _song = Waveform.None;
    private readonly Dictionary<string, Waveform> _stems = new(StringComparer.Ordinal);
    private readonly TakeWaveforms _takes = new();
    private (Waveform Song, Waveform Fix, double Start, double End, float Top) _apart = (Waveform.None, Waveform.None, 0, 0, 0);
    private TimelineLyrics _lyrics = TimelineLyrics.None;
    private TimelineTempo _tempo = TimelineTempo.None;
    private TimelineMelody _melody = TimelineMelody.None;
    private (TimelineLyrics Of, double Until, SectionSpan[] Spans) _sections = (TimelineLyrics.None, 0, []);
    private SpectrogramLayout? _spectrum;
    private readonly Dictionary<int, CanvasBitmap> _spectrumTiles = new();
    private bool _tileLoading, _spectrumDark, _computingSpectrum;
    private int _spectrumVersion;
    private JsonObject? _readState;
    private double _readDuration;
    private Scene _scene = Scene.None;
    private readonly Dictionary<(string Text, float Size, ushort Weight), float> _widths = [];
    private readonly HashSet<string> _drawn = [];
    private double _partX = double.MaxValue;
    private (MelodyNote Note, string Part, Point At, ulong Stamp)? _lastNote;
    private Task _acting = Task.CompletedTask;

    public TimelineCanvas(IWorkbench host)
    {
        _host = host;
    }

    // MARK: what the window sets

    /// <summary>The song's length as the transport last gave it (seconds).</summary>
    public double Duration => _duration;

    /// <summary>The transport's numbers for this frame. True when the drawing is out of date.</summary>
    public bool Follow(TransportSnapshot snap)
    {
        bool redraw = snap.IsPlaying || _time != snap.Time || _duration != snap.Duration;
        // The playhead that leaves a zoomed view while playing takes the view along; one scrolled away from does not.
        double before = _time / Math.Max(0.01, _duration), now = snap.Time / Math.Max(0.01, snap.Duration);
        if (snap.IsPlaying && !_dragging && _view.Zoom > 1 && before >= _view.Pan && before <= _view.End && (now > _view.End || now < _view.Pan))
            Show(_view.Panned(now - 0.02 / _view.Zoom));
        _time = snap.Time;
        _duration = snap.Duration;
        return redraw;
    }

    public void Invalidate() => _canvas?.Invalidate();

    /// <summary>A project was opened: the whole song in view, from the first lane.</summary>
    public void ResetView()
    {
        _view = TimeView.Whole;
        _scrollY = 0;
        _scrolledAt = null;
        _revealSpectrum = false;
        _hoveredAxis = null;
        _resizeAxis = null;
        _lastAxisClick = null;
        _readState = null;
        _scene = Scene.None;
    }

    public void ResetZoom() => Show(TimeView.Whole);

    /// <summary>Closer around the playhead. The detail stage is where a zoom shows, so it opens first.</summary>
    public async Task ZoomInAsync()
    {
        bool open = _host.IsDetailStage;
        Show(_view.ZoomedAt(1.5, _time / Math.Max(0.01, _duration)));
        if (!open) await _host.ToggleDetailStageAsync();
    }

    public void ZoomOut() => Show(_view.ZoomedAt(1 / 1.5, _time / Math.Max(0.01, _duration)));

    /// <summary>The song's waveform (slot 0).</summary>
    public void SetPeaks(Waveform song) => _song = song;

    public void SetStem(string part, Waveform wave)
    {
        _stems[part] = wave;
        _canvas?.Invalidate();
    }

    public void ClearStems()
    {
        _stems.Clear();
        _canvas?.Invalidate();
    }

    public void ScrollToStems()
    {
        if (_canvas is null) return;
        Lanes lanes = LanesNow();
        _scrollY = lanes.Layout.ScrollToStems;
        _canvas.Invalidate();
    }

    /// <summary>What the song's files say, for the lanes that show it; null leaves what is there.</summary>
    public void SetSongData(TimelineLyrics? lyrics = null, TimelineTempo? tempo = null, TimelineMelody? melody = null)
    {
        if (lyrics is not null) _lyrics = lyrics.WithOffset(_scene.LyricsOffset);
        if (tempo is not null) _tempo = tempo;
        if (melody is not null) _melody = melody;
        _canvas?.Invalidate();
    }

    /// <summary>The fixes' lanes whose waveform is not here yet, or is from before the files changed.</summary>
    public TakeFile[] MissingTakes() =>
        _takes.Missing(Read().Takes.Where(t => t is { Loaded: true, Slot: not null, File: not null }).Select(t => (t.Slot!.Value, t.File!)));

    public void SetTake(TakeFile read, Waveform wave)
    {
        _takes.Set(read, wave);
        _canvas?.Invalidate();
    }

    /// <summary>The fixes' files changed: their waveforms are read again.</summary>
    public void ReadTakesAgain() => _takes.ReadAgain();

    /// <summary>Another song, or none: nothing of this one is kept.</summary>
    public void ClearSong()
    {
        _song = Waveform.None;
        _stems.Clear();
        _takes.Clear();
        _apart = (Waveform.None, Waveform.None, 0, 0, 0);
        _lyrics = TimelineLyrics.None;
        _tempo = TimelineTempo.None;
        _melody = TimelineMelody.None;
        _sections = (TimelineLyrics.None, 0, []);
        _lastNote = null;
        _hoveredAxis = null;
        _resizeAxis = null;
        _lastAxisClick = null;
        _widths.Clear();
    }

    // MARK: the control

    /// <summary>A new CanvasControl for the workbench being built (after <see cref="Detach"/>).</summary>
    public CanvasControl Attach()
    {
        _canvas = new CanvasControl { MinHeight = 200 };
        _canvas.Draw += DrawTimeline;
        _canvas.PointerPressed += TimelinePressed;
        _canvas.PointerMoved += TimelineMoved;
        _canvas.PointerReleased += TimelineReleased;
        _canvas.PointerExited += TimelineExited;
        _canvas.PointerCaptureLost += TimelineLost;
        _canvas.PointerWheelChanged += TimelineWheel;
        return _canvas;
    }

    public void Detach()
    {
        _dragging = false;
        _dragZone = DragZone.None;
        _dragMark = null;
        _pointer = null;
        _readState = null;
        _scene = Scene.None;
        _drawn.Clear();
        if (_canvas is null) return;
        _canvas.Draw -= DrawTimeline;
        _canvas.PointerPressed -= TimelinePressed;
        _canvas.PointerMoved -= TimelineMoved;
        _canvas.PointerReleased -= TimelineReleased;
        _canvas.PointerExited -= TimelineExited;
        _canvas.PointerCaptureLost -= TimelineLost;
        _canvas.PointerWheelChanged -= TimelineWheel;
        _canvas.RemoveFromVisualTree();
        _canvas = null;
    }

    /// <summary>The slider that pans the view, for the bar being built; the wheel and the keys keep it in step.</summary>
    public Slider BuildScroll()
    {
        _scroll = new Slider { Minimum = 0, Maximum = 100, Width = 106, IsThumbToolTipEnabled = false };
        ToolTipService.SetToolTip(_scroll, Strings.T("확대 구간 좌우 이동"));
        PlaceScroll();
        _scroll.ValueChanged += (_, e) => { _view = _view.Panned(e.NewValue / 100d * (1 - 1 / _view.Zoom)); _canvas?.Invalidate(); };
        return _scroll;
    }

    private void PlaceScroll()
    {
        if (_scroll is null) return;
        bool zoomed = _view.Zoom > 1.001;
        _scroll.Visibility = zoomed ? Visibility.Visible : Visibility.Collapsed;
        _scroll.IsEnabled = zoomed;
        double value = zoomed ? _view.Pan / (1 - 1 / _view.Zoom) * 100 : 0;
        if (Math.Abs(_scroll.Value - value) > 0.001) _scroll.Value = value;
    }

    private void Show(TimeView view)
    {
        _view = view;
        PlaceScroll();
        _canvas?.Invalidate();
    }

    /// <summary>Where the detail stage is in the canvas, for what points at it; null while it is closed.</summary>
    public Rect? DetailArea => _canvas is null || !_host.IsDetailStage ? null : Area(LanesNow().Ruler.Y, _canvas.ActualHeight, false);

    /// <summary>Where the whole song is.</summary>
    public Rect? OverviewArea => _canvas is null ? null : new Rect(0, 0, _canvas.ActualWidth, Math.Max(0, LanesNow().Layout.OverviewHeight));

    /// <summary>Where the spectrogram is; null while none of it is in view.</summary>
    public Rect? SpectrumArea => _canvas is null || LanesNow() is var lanes && !lanes.InView(lanes.Spectrum) ? null
        : Area(Math.Max(lanes.Spectrum.Y, lanes.Pinned), Math.Min(lanes.Spectrum.Bottom, lanes.Bottom), true);

    private Rect Area(double top, double bottom, bool pastGutter)
    {
        float left = pastGutter ? Gutter((float)_canvas!.ActualWidth) : 0;
        return new Rect(left, top, Math.Max(0, _canvas!.ActualWidth - left), Math.Max(0, bottom - top));
    }

    // MARK: the spectrogram

    /// <summary>The spectrogram lane as the state's folds have it: computed when it is shown and not there yet,
    /// dropped (with its bitmaps) when it is hidden.</summary>
    public void ShowSpectrum(bool shown)
    {
        if (shown)
        {
            if (_spectrum is null && !_computingSpectrum) _ = ComputeSpectrumAsync();
        }
        else if (_spectrum is not null || _computingSpectrum) ClearSpectrum();
    }

    public void ClearSpectrum()
    {
        _spectrumVersion++;
        _computingSpectrum = false;
        _spectrum = null;
        foreach (var bitmap in _spectrumTiles.Values) bitmap.Dispose();
        _spectrumTiles.Clear();
        _canvas?.Invalidate();
    }

    private async Task ComputeSpectrumAsync()
    {
        _computingSpectrum = true;
        int version = _spectrumVersion;
        try
        {
            JsonObject result = await _core.CommandAsync(new { type = "ComputeSpectrogram", slot = 0 });
            if (_host.IsClosed || version != _spectrumVersion) return;
            _minHz = result["f_min"]!.GetValue<double>();
            _maxHz = result["f_max"]!.GetValue<double>();
            _spectrum = SpectrogramLayout.From(result);
            _canvas?.Invalidate();
        }
        catch (Exception e) when (e is CoreException or InvalidOperationException or JsonException)
        {
            if (!_host.IsClosed && version == _spectrumVersion) _host.ShowStatus(e.Message);
        }
        finally { if (version == _spectrumVersion) _computingSpectrum = false; }
    }

    private async Task LoadTileAsync(SpectrogramLayout layout, int tile, bool dark)
    {
        _tileLoading = true;
        try
        {
            using var pixels = await Task.Run(() => _core.CopySpectrogramTile(0, tile, dark));
            if (_host.IsClosed || _canvas is null || !ReferenceEquals(layout, _spectrum) || _spectrumDark != dark) return;
            var range = layout.VisibleTiles(_duration, _view.Pan, _view.Zoom);
            if (tile < range.First || tile >= range.End) return;
            _spectrumTiles[tile] = CanvasBitmap.CreateFromBytes(_canvas, pixels.Buffer, pixels.Width, pixels.Height,
                Windows.Graphics.DirectX.DirectXPixelFormat.B8G8R8A8UIntNormalized);
        }
        catch (Exception e) when (e is CoreException or InvalidOperationException or System.Runtime.InteropServices.COMException or ArgumentException)
        {
            if (ReferenceEquals(layout, _spectrum)) { _host.Report(e.Message); ClearSpectrum(); }
        }
        finally
        {
            _tileLoading = false;
            _canvas?.Invalidate();
        }
    }

    // MARK: geometry

    private static float Gutter(float width)
    {
        double maxFit = Math.Max(TimelineLayout.GutterMin, Math.Min(TimelineLayout.GutterMax, width - 200));
        if (App.Preferences.GutterWidth is { } saved && double.IsFinite(saved))
            return (float)Math.Clamp(saved, TimelineLayout.GutterMin, maxFit);
        return (float)Math.Clamp(196, TimelineLayout.GutterMin, maxFit);
    }

    /// <summary>The state as the lanes need it, read once for each state. Another marker is seen from its first lane, and
    /// a spectrogram that was just switched on is brought into view.</summary>
    private Scene Read()
    {
        if (ReferenceEquals(_readState, _host.State) && (_readState is null || _readDuration == _duration)) return _scene;
        _readState = _host.State;
        _readDuration = _duration;
        Scene before = _scene;
        _scene = new Scene(_readState, _duration);
        if (_scene.Selected != _scrolledAt)
        {
            _scrolledAt = _scene.Selected;
            _scrollY = 0;
            _revealSpectrum = false;
        }
        else if (before != Scene.None && _scene.ShowSpectrum != before.ShowSpectrum) _revealSpectrum = _scene.ShowSpectrum;
        _lyrics = _lyrics.WithOffset(_scene.LyricsOffset);
        return _scene;
    }

    private TimelineLayout LayoutOf(double width, double height)
    {
        Scene scene = Read();
        var prefs = App.Preferences;
        return new TimelineLayout(width, height)
        {
            DetailOpen = _host.IsDetailStage, ShowSpectrum = scene.ShowSpectrum, HasSections = scene.HasSections,
            HasLyrics = scene.HasLyrics && prefs.ShowLyrics,
            TakeCount = scene.Takes.Length, NoteRows = scene.NotesShown?.Rows ?? 0, NotesFolded = scene.HasNotes,
            StemCount = scene.ShowStems ? scene.Stems.Length : 0, StemsFolded = !scene.ShowStems && scene.Stems.Length > 0,
            Gutter = Gutter((float)width), ScrollY = _scrollY,
            OverviewOverride = prefs.OverviewHeight, WaveOverride = prefs.WaveHeight,
            SpectroOverride = prefs.SpectroHeight, StemRowOverride = prefs.StemRowHeight,
        };
    }

    private Lanes LanesOf(double width, double height)
    {
        TimelineLayout at = LayoutOf(width, height);
        if (_revealSpectrum && at.DetailOpen && height > at.PinnedHeight)
        {
            _revealSpectrum = false;
            at = at with { ScrollY = _scrollY = at.ScrollToSpectrum };
        }
        LaneRect takes = at.TakesLane.Shown ? at.TakesLane with { Height = at.TakesLane.Height - TimelineLayout.DiffRow } : LaneRect.None;
        return new Lanes(at.RulerLane, at.MarkersLane, at.SectionsLane, at.LyricsLane, at.Wave, takes, at.DiffRect, at.Spectro, at.NotesLane, at.StemsLane, height) { Layout = at };
    }

    private Lanes LanesNow() => LanesOf(_canvas!.ActualWidth, _canvas.ActualHeight);

    private (float Left, float Span) Overview(float width)
    {
        float left = _host.IsDetailStage ? Gutter(width) : OverviewPad;
        return (left, Math.Max(1, (_host.IsDetailStage ? width : width - OverviewPad) - left));
    }

    private float OverviewX(double time, float width)
    {
        var (left, span) = Overview(width);
        return left + (float)(time / Math.Max(0.01, _duration)) * span;
    }

    private double OverviewTimeAt(double x, float width)
    {
        var (left, span) = Overview(width);
        return Math.Clamp((x - left) / span * _duration, 0, Math.Max(0.01, _duration));
    }

    /// <summary>How many DIP a second takes in the detail stage.</summary>
    private double PerSecond(float width) => _view.Zoom * Math.Max(1, width - Gutter(width)) / Math.Max(0.01, _duration);

    private float XAt(double time, float width)
    {
        float gutter = Gutter(width);
        return gutter + (float)((time / Math.Max(0.01, _duration) - _view.Pan) * _view.Zoom * Math.Max(1, width - gutter));
    }

    private double TimeAt(double x, float width)
    {
        float gutter = Gutter(width);
        return Math.Clamp((_view.Pan + (x - gutter) / Math.Max(1, width - gutter) / _view.Zoom) * _duration, 0, Math.Max(0.01, _duration));
    }

    private double Frequency(float y, Lanes lanes) =>
        _minHz * Math.Pow(_maxHz / _minHz, Math.Clamp((lanes.Spectrum.Bottom - y) / Math.Max(1, lanes.Spectrum.Height), 0, 1));

    private float FrequencyY(double hz, Lanes lanes) =>
        (float)(lanes.Spectrum.Bottom - Math.Clamp(Math.Log(Math.Max(hz, 1) / _minHz) / Math.Log(_maxHz / _minHz), 0, 1) * lanes.Spectrum.Height);

    private static Rect FlagAt(float x, Lanes lanes, int number) =>
        new(x, lanes.Markers.Y + 4, Math.Max(20, 12 + 8 * number.ToString().Length), lanes.Markers.Height - 9);

    private MelodyTrack? ShownNotes => _melody.Track(Read().NotePart);

    private NoteGrid Notes(MelodyTrack track, Lanes lanes, float width) => new(lanes.Notes, track.Range, time => XAt(time, width));

    private static Rect Box(LaneRect r) => new(r.X, r.Y, Math.Max(0, r.Width), Math.Max(0, r.Height));

    // MARK: drawing

    private void DrawSpectrum(CanvasDrawingSession ds, Palette p, float width, Lanes lanes)
    {
        float gutter = Gutter(width);
        double height = lanes.Spectrum.Height;
        if (!lanes.InView(lanes.Spectrum) || width <= gutter || height <= 4) return;
        if (_spectrum is not { } layout || _duration <= 0)
        {
            Write(ds, Strings.T("읽는 중…"), gutter + 14, lanes.Spectrum.Middle - 10, width - gutter - 20, 20, p.Sub, Format(12.5f));
            return;
        }
        bool dark = Ui.Theme == ElementTheme.Dark;
        var (first, end) = layout.VisibleTiles(_duration, _view.Pan, _view.Zoom);
        foreach (int index in _spectrumTiles.Keys.Where(i => dark != _spectrumDark || i < first || i >= end).ToArray())
        {
            _spectrumTiles[index].Dispose();
            _spectrumTiles.Remove(index);
        }
        _spectrumDark = dark;
        // Each tile whole at its own time, cut off by the lane: a tile fitted into the part of it in view shows
        // sounds at times they are not at.
        using var lane = ds.CreateLayer(1, new Rect(gutter, lanes.Spectrum.Y, width - gutter, height));
        for (int i = first; i < end; i++)
        {
            if (!_spectrumTiles.TryGetValue(i, out var bitmap))
            {
                if (!_tileLoading) _ = LoadTileAsync(layout, i, dark);
                continue;
            }
            float left = XAt(layout.Edge(i), width), right = XAt(layout.Edge(i + 1), width);
            if (right > left) ds.DrawImage(bitmap, new Rect(left, lanes.Spectrum.Y, right - left, height), bitmap.Bounds);
            _drawn.Add(nameof(Lanes.Spectrum));
        }
    }

    /// <summary>A waveform between two x's, one line a pixel: the lowest and highest sample that falls on it.</summary>
    private static void DrawWave(CanvasDrawingSession ds, float left, float span, double from, double to, float middle, float reach, D2DColor color, Func<double, double, (float Min, float Max)> peak)
    {
        int pixels = (int)Math.Ceiling(span);
        double step = (to - from) / span;
        for (int i = 0; i < pixels; i++)
        {
            var (min, max) = peak(from + i * step, from + (i + 1) * step);
            float x = left + i + 0.5f;
            ds.DrawLine(x, middle - max * reach - 0.5f, x, middle - min * reach + 0.5f, color, 1);
        }
    }

    /// <summary>The same for a stretch of the detail stage: as much of [start, end) as is in view.</summary>
    private void DrawWave(CanvasDrawingSession ds, float w, double start, double end, double middle, double reach, D2DColor color, Func<double, double, (float Min, float Max)> peak)
    {
        float gutter = Gutter(w), left = Math.Max(gutter, MathF.Floor(XAt(start, w))), right = Math.Min(w, MathF.Ceiling(XAt(end, w)));
        if (right <= left) return;
        double begin = _duration * _view.Pan, second = PerSecond(w);
        DrawWave(ds, left, right - left, begin + (left - gutter) / second, begin + (right - gutter) / second, (float)middle, (float)reach, color, peak);
    }

    private static void Write(CanvasDrawingSession ds, string text, double x, double y, double width, double height, D2DColor color, CanvasTextFormat format)
    {
        if (text.Length > 0 && width > 4 && height > 4) ds.DrawText(text, new Rect(x, y, width, height), color, format);
    }

    private float WidthOf(ICanvasResourceCreator on, string text, float size, ushort weight)
    {
        if (_widths.TryGetValue((text, size, weight), out float known)) return known;
        if (_widths.Count > 4000) _widths.Clear();
        using var layout = new CanvasTextLayout(on, text, Format(size, weight, false), 100_000, 100);
        return _widths[(text, size, weight)] = (float)layout.LayoutBoundsIncludingTrailingWhitespace.Width;
    }

    private void DrawTimeline(CanvasControl sender, CanvasDrawEventArgs args) => Draw(args.DrawingSession, (float)sender.ActualWidth, (float)sender.ActualHeight);

    private void Draw(CanvasDrawingSession ds, float w, float h)
    {
        try
        {
            var p = new Palette();
            ds.Clear(p.Canvas);
            if (w <= 1 || h <= 60) return;
            Lanes lanes = LanesOf(w, h);
            _scrollY = lanes.Layout.ClampedScrollY; // a fold or a lower window took room away
            _drawn.Clear();
            if (_host.IsDetailStage)
            {
                DrawDetail(ds, p, w, h, lanes);
                ds.FillRectangle(0, 0, Gutter(w), (float)lanes.Layout.OverviewHeight, p.GutterBg);
            }
            DrawOverview(ds, p, w, (float)lanes.Layout.OverviewHeight);
            if (_host.IsDetailStage) DrawEdges(ds, p, w, h, lanes);
        }
        catch (Exception e)
        {
            App.LogCrash("TimelineCanvas.DrawTimeline", e, e.Message);
        }
    }

    private void DrawOverview(CanvasDrawingSession ds, Palette p, float w, float height)
    {
        var (left, span) = Overview(w);
        string? selected = Read().Selected;
        ds.DrawText(Strings.T("곡 전체"), new Rect(12, 8, Math.Max(80, left - 20), 18), p.Sub, Caption);
        if (_duration > 0)
            DrawWave(ds, left, span, 0, _duration, height * 0.52f, Math.Max(12, height * 0.36f), p.Wave, _song.Between);
        foreach (Marker mark in Read().Marks)
        {
            float x1 = OverviewX(mark.Start, w), x2 = OverviewX(mark.End, w);
            ds.FillRectangle(x1, 0, Math.Max(2, x2 - x1), height, p.Wash(mark));
            ds.DrawLine(x1, 0, x1, height, p.Tone(mark), mark.Id == selected ? 2 : 1.2f);
        }
        if (_host.State?["selection"].Span() is { } picked)
        {
            float x1 = OverviewX(picked.Start, w);
            ds.FillRectangle(x1, 0, Math.Max(2, OverviewX(picked.End, w) - x1), height, p.Selection);
        }
        if (_host.IsDetailStage && _view.Zoom > 1.001)
        {
            float x1 = OverviewX(_duration * _view.Pan, w);
            float wide = Math.Max(4, OverviewX(_duration * _view.End, w) - x1);
            bool activePan = _dragging && _dragZone == DragZone.OverviewPan;
            ds.FillRectangle(x1, 2, wide, Math.Max(1, height - 4), Faded(p.WaveNow, activePan ? (byte)36 : (byte)22));
            ds.DrawRectangle(x1, 2, wide, Math.Max(1, height - 4), Faded(p.WaveNow, activePan ? (byte)215 : (byte)140), activePan ? 1.8f : 1.2f);
        }
        if (_dragging && _dragZone == DragZone.Overview && Moved)
        {
            float x1 = OverviewX(_dragStart, w), x2 = OverviewX(_dragEnd, w);
            ds.FillRectangle(Math.Min(x1, x2), 0, Math.Abs(x2 - x1), height, Faded(p.WaveNow, 35));
        }
        float now = OverviewX(_time, w);
        ds.DrawLine(now, 0, now, height, p.Playhead, 1.6f);
    }

    /// <summary>The detail stage: first the lanes that scroll, cut off where the pinned ones end, then the ruler and
    /// the markers, then what goes over all of them.</summary>
    private void DrawDetail(CanvasDrawingSession ds, Palette p, float w, float h, Lanes lanes)
    {
        Scene scene = Read();
        TimelineLayout layout = lanes.Layout;
        float gutter = Gutter(w), span = Math.Max(1, w - gutter), pinned = (float)lanes.Pinned;
        if (h > pinned)
        {
            using var scrolled = ds.CreateLayer(1, new Rect(0, pinned, w, h - pinned));
            Frame(ds, p, w, lanes.Sections, p.Lane);
            Frame(ds, p, w, lanes.Lyrics, p.Lane);
            Frame(ds, p, w, lanes.Wave, p.Lane, true);
            for (int i = 0; i < scene.Takes.Length; i++) Frame(ds, p, w, layout.TakeRect(i), p.Lane);
            Frame(ds, p, w, lanes.Diff, p.Lane, true);
            Frame(ds, p, w, lanes.Spectrum, p.Lane, true);
            Frame(ds, p, w, layout.SpectroFoldLane, p.Surface, true);
            Frame(ds, p, w, lanes.Notes, p.Lane, true);
            Frame(ds, p, w, layout.NotesFoldLane, p.Surface, true);
            Frame(ds, p, w, layout.StemsHeaderRect, p.Surface);
            if (scene.ShowStems)
                for (int i = 0; i < scene.Stems.Length; i++) Frame(ds, p, w, layout.StemRect(i), p.Lane, i == scene.Stems.Length - 1);
            Frame(ds, p, w, layout.StemsFoldLane, p.Surface, true);
            using (ds.CreateLayer(1, new Rect(gutter, pinned, span, h - pinned)))
            {
                // the ruler's seconds go on through the lanes of a song whose bars are not known
                if (_tempo.Bars.Length == 0)
                    foreach (double tick in Ticks(w)) ds.DrawLine(XAt(tick, w), pinned, XAt(tick, w), h, Faded(p.Sub, 40), 1);
                DrawSections(ds, p, w, lanes);
                DrawLyrics(ds, p, w, lanes, scene);
                DrawBars(ds, p, w, lanes);
                if (_duration > 0 && lanes.InView(lanes.Wave))
                {
                    DrawWave(ds, w, 0, _duration, lanes.Wave.Middle, lanes.Wave.Height * 0.42, p.Wave, _song.Between);
                    if (!_song.IsEmpty) _drawn.Add(nameof(Lanes.Wave));
                }
                DrawTakes(ds, p, w, lanes, scene);
                DrawDiff(ds, p, w, lanes, scene);
                DrawSpectrum(ds, p, w, lanes);
                DrawNotes(ds, p, w, lanes, scene);
                DrawStems(ds, p, w, lanes, scene);
                DrawSpans(ds, p, w, lanes, scene, pinned, pinned, h, false);
            }
            DrawHeaders(ds, p, w, lanes, scene);
            DrawTakesHeader(ds, p, w, lanes, scene);
        }

        Frame(ds, p, w, lanes.Ruler, p.Surface);
        Frame(ds, p, w, lanes.Markers, p.Lane);
        using (ds.CreateLayer(1, new Rect(gutter, lanes.Ruler.Y, span, pinned - lanes.Ruler.Y)))
        {
            DrawRuler(ds, p, w, lanes);
            DrawSpans(ds, p, w, lanes, scene, (float)lanes.Markers.Y, (float)lanes.Ruler.Y, pinned, true);
            DrawFlags(ds, p, w, lanes, scene.Selected);
        }
        DrawPinnedHeaders(ds, p, w, lanes, scene);

        using (ds.CreateLayer(1, new Rect(gutter, lanes.Ruler.Y, span, Math.Max(1, h - lanes.Ruler.Y))))
        {
            DrawDrag(ds, p, w, lanes);
            float now = XAt(_time, w), top = (float)lanes.Ruler.Y;
            ds.DrawLine(now, top, now, h, p.Playhead, 2);
            ds.FillCircle(now, top + 5, 4, p.Playhead);
        }
    }

    /// <summary>The lines between the panes and the header column, and how far the lanes are scrolled.</summary>
    private void DrawEdges(CanvasDrawingSession ds, Palette p, float w, float h, Lanes lanes)
    {
        float gutter = Gutter(w);
        ds.FillRectangle(gutter - 1, 0, 1, h, p.Line);
        ds.FillRectangle(0, (float)lanes.Ruler.Y - 1, w, 1, p.Line);
        ds.FillRectangle(0, (float)lanes.Pinned - 1, w, 1, p.Line);
        if ((_resizeAxis?.Kind ?? _hoveredAxis) is { } axis)
        {
            switch (axis)
            {
                case AxisResizeKind.Gutter:
                    ds.FillRectangle(gutter - 1.5f, 0, 2, h, p.WaveNow);
                    break;
                case AxisResizeKind.Overview:
                    ds.FillRectangle(0, (float)lanes.Layout.OverviewLane.Bottom - 1.5f, w, 2, p.WaveNow);
                    break;
                case AxisResizeKind.Wave when lanes.Wave.Shown && lanes.Wave.Bottom >= lanes.Pinned && lanes.Wave.Bottom <= h:
                    ds.FillRectangle(0, (float)lanes.Wave.Bottom - 1.5f, w, 2, p.WaveNow);
                    break;
                case AxisResizeKind.Spectro when lanes.Spectrum.Shown && lanes.Spectrum.Bottom >= lanes.Pinned && lanes.Spectrum.Bottom <= h:
                    ds.FillRectangle(0, (float)lanes.Spectrum.Bottom - 1.5f, w, 2, p.WaveNow);
                    break;
                case AxisResizeKind.StemRow when lanes.Layout.StemCount > 0:
                    for (int i = 0; i < lanes.Layout.StemCount; i++)
                    {
                        double y = lanes.Layout.StemRect(i).Bottom;
                        if (y >= lanes.Pinned && y <= h) ds.FillRectangle(0, (float)y - 1.5f, w, 2, p.WaveNow);
                    }
                    break;
            }
        }
        if (lanes.Layout.ScrollThumb is { Shown: true } thumb) ds.FillRoundedRectangle(Box(thumb), 1.75f, 1.75f, Faded(p.Sub, 115));
    }

    /// <summary>A lane's ground, with its cell in the header column and the line under both.</summary>
    private static void Frame(CanvasDrawingSession ds, Palette p, float w, LaneRect lane, D2DColor body, bool ends = false)
    {
        if (!lane.Shown) return;
        float gutter = Gutter(w);
        ds.FillRectangle(new Rect(0, lane.Y, gutter, lane.Height), p.GutterBg);
        ds.FillRectangle(new Rect(gutter, lane.Y, Math.Max(0, w - gutter), lane.Height), body);
        ds.FillRectangle(new Rect(0, lane.Bottom - 1, w, 1), ends ? p.Hairline : p.Line2);
    }

    private double[] Ticks(float w) => TimelineMath.Ticks(_duration * _view.Pan, _duration * _view.End, Math.Max(1, w - Gutter(w)), LabelGap);

    private void DrawRuler(CanvasDrawingSession ds, Palette p, float w, Lanes lanes)
    {
        double[] ticks = Ticks(w);
        bool tenths = ticks.Length > 1 && ticks[1] - ticks[0] < 1;
        float top = (float)lanes.Ruler.Y, bottom = (float)lanes.Ruler.Bottom;
        foreach (double tick in ticks)
        {
            float x = XAt(tick, w);
            ds.DrawLine(x, top, x, bottom, Faded(p.Sub, 40), 1);
            if (x + LabelGap - 10 > w) continue;
            string label = Ui.Time(tick);
            ds.DrawText(tenths ? label : label[..^2], new Rect(x + 4, top + 4, LabelGap - 8, 16), p.Sub, Caption);
        }
        if (_host.State?["loop_range"].Span() is { } loop)
        {
            float x = XAt(loop.Start, w);
            bool on = _host.State?["audio"]?["looping"]?.GetValue<bool>() == true;
            ds.FillRectangle(x, bottom - 5, Math.Max(2, XAt(loop.End, w) - x), 4, on ? p.Cycle : Faded(p.Dim, 90));
        }
    }

    /// <summary>What was marked, found and selected, over the lanes between two heights. The open marker's stretch is
    /// washed, but never over the spectrogram, whose colours are being compared: a thin line at each edge there.
    /// The others have a line at their start, and their stretch on the markers' lane.</summary>
    private void DrawSpans(CanvasDrawingSession ds, Palette p, float w, Lanes lanes, Scene scene, float top, float selectionTop, float bottom, bool pinned)
    {
        void Fill(double start, double end, double from, double to, D2DColor color)
        {
            float x = XAt(start, w);
            if (to > from) ds.FillRectangle(new Rect(x, from, Math.Max(2, XAt(end, w) - x), to - from), color);
        }
        void Edge(double time, double from, double to, D2DColor color, float width)
        {
            float x = XAt(time, w);
            if (to > from) ds.DrawLine(x, (float)from, x, (float)to, color, width);
        }
        void Band(double start, double end, double low, double high, D2DColor color, float stroke)
        {
            if (pinned || !lanes.InView(lanes.Spectrum) || _spectrum is null || !(_maxHz > _minHz)) return;
            float x = XAt(start, w), y = FrequencyY(high, lanes);
            ds.DrawRectangle(x, y, Math.Max(3, XAt(end, w) - x), Math.Max(3, FrequencyY(low, lanes) - y), color, stroke);
        }

        foreach (JsonNode? found in _host.State?["shown_suggestions"].Items() ?? [])
        {
            double start = found.At("start").Number() ?? 0, end = found.At("end").Number() ?? start;
            Fill(start, end, top, bottom, Faded(p.Caution, 34));
            Edge(start, top, bottom, p.Caution, 1.5f);
        }

        foreach (Marker rawMark in scene.Marks)
        {
            Marker mark = Shown(rawMark);
            bool open = mark.Id == scene.Selected;
            if (pinned) Fill(mark.Start, mark.End, top, bottom, p.Wash(mark));
            else if (open && !mark.IsPoint)
            {
                LaneRect clear = lanes.Spectrum;
                Fill(mark.Start, mark.End, top, clear.Shown ? Math.Min(clear.Y, bottom) : bottom, p.Wash(mark));
                if (clear.Shown)
                {
                    Fill(mark.Start, mark.End, Math.Max(clear.Bottom, top), bottom, p.Wash(mark));
                    foreach (double edge in new[] { mark.Start, mark.End }) Edge(edge, clear.Y, clear.Bottom, Faded(p.Ink, 140), 1);
                }
            }
            if (pinned || mark.IsPoint || !open) Edge(mark.Start, top, bottom, pinned ? p.Tone(mark) : Faded(p.Tone(mark), open ? (byte)230 : (byte)90), open ? 2 : pinned ? 1.1f : 1);
            if (pinned && !mark.IsPoint) Edge(mark.End, top, bottom, open ? p.Tone(mark) : Faded(p.Tone(mark), 160), open ? 2 : 1.1f);
            if (mark.High > 0) Band(mark.Start, mark.End, mark.Low, mark.High, p.Tone(mark), open ? 2.4f : 1.4f);
        }

        if (_host.State?["selection"].Span() is { } picked)
        {
            Fill(picked.Start, picked.End, selectionTop, bottom, p.Selection);
            foreach (double edge in new[] { picked.Start, picked.End }) Edge(edge, selectionTop, bottom, Faded(p.Ink, 120), 1);
            if (_host.State?["selection_band"].Span() is { } band) Band(picked.Start, picked.End, band.Start, band.End, p.Ink, 1.6f);
        }
    }

    private void DrawDrag(CanvasDrawingSession ds, Palette p, float w, Lanes lanes)
    {
        if (!_dragging || _dragZone is not (DragZone.Ruler or DragZone.Detail) || !(Moved || HasBox)) return;
        float x1 = XAt(_dragStart, w), x2 = XAt(_dragEnd, w);
        double top = _dragZone == DragZone.Ruler ? lanes.Ruler.Y : lanes.Markers.Y, bottom = _dragZone == DragZone.Ruler ? lanes.Markers.Y : lanes.Bottom;
        if (HasBox) (top, bottom) = (Math.Min(_dragY, _dragEndY), Math.Max(_dragY, _dragEndY));
        var box = new Rect(Math.Min(x1, x2), top, Math.Abs(x2 - x1), Math.Max(0, bottom - top));
        if (HasBox) ds.DrawRectangle(box, p.WaveNow, 2);
        ds.FillRectangle(box, Faded(p.WaveNow, 35));
    }

    private Marker Shown(Marker mark) => _dragMark is { } d && d.Id == mark.Id ? mark with { Start = d.Start, End = d.End } : mark;

    private (Rect Flag, double Digits, double NameWidth, bool Named) FlagRect(Marker[] marks, int i, float w, Lanes lanes)
    {
        Marker mark = Shown(marks[i]);
        Rect flag = FlagAt(XAt(mark.Start, w), lanes, mark.Number);
        double digits = flag.Width;
        double next = marks.Skip(i + 1).Select(m => (double)XAt(Shown(m).Start, w)).DefaultIfEmpty(w).First();
        double name = mark.Name.Length * 12 + 10;
        bool named = mark.Name.Length > 0 && flag.X + digits + name < next - 4;
        if (named) flag.Width += name;
        return (flag, digits, name, named);
    }

    private TimelineMath.MarkHitBox[] BuildMarkHitBoxes(Marker[] marks, string? selected, float w, Lanes lanes)
    {
        var list = new List<TimelineMath.MarkHitBox>(marks.Length);
        int front = Array.FindIndex(marks, m => m.Id == selected);
        for (int i = 0; i < marks.Length; i++)
        {
            if (i == front) continue;
            Marker m = Shown(marks[i]);
            Rect flag = FlagRect(marks, i, w, lanes).Flag;
            list.Add(new TimelineMath.MarkHitBox(m.Id, m.Start, m.End, flag.X, flag.X + flag.Width, m.IsPoint));
        }
        if (front >= 0)
        {
            Marker m = Shown(marks[front]);
            Rect flag = FlagRect(marks, front, w, lanes).Flag;
            list.Add(new TimelineMath.MarkHitBox(m.Id, m.Start, m.End, flag.X, flag.X + flag.Width, m.IsPoint));
        }
        return list.ToArray();
    }

    private (string Id, int Edge)? HitMarkDrag(Point at, float w, Lanes lanes, Scene scene)
    {
        if (!_host.IsDetailStage || at.X < Gutter(w) || at.Y < lanes.Markers.Y) return null;
        bool inMarkers = at.Y >= lanes.Markers.Y - 1 && at.Y <= lanes.Markers.Bottom + 1;
        bool inScrolled = at.Y > lanes.Pinned && !lanes.Layout.TakeHeaderRect.Contains(at.X, at.Y);
        if (!inMarkers && !inScrolled) return null;
        return TimelineMath.HitMarkEdge(BuildMarkHitBoxes(scene.Marks, scene.Selected, w, lanes), at.X, inMarkers, inScrolled, t => XAt(t, w));
    }

    /// <summary>Every marker's flag: its number, and its kind where the next flag leaves room (the Mac's drawFlags).</summary>
    private void DrawFlags(CanvasDrawingSession ds, Palette p, float w, Lanes lanes, string? selected)
    {
        Marker[] marks = Read().Marks;
        void Flag(int i)
        {
            Marker mark = Shown(marks[i]);
            var (flag, digits, name, named) = FlagRect(marks, i, w, lanes);
            bool open = mark.Id == selected;
            ds.FillRoundedRectangle(flag, 5, 5, mark.Done ? p.Well : p.Lane);
            if (mark.Choose) ds.FillRoundedRectangle(flag, 5, 5, Faded(p.MarkTone, 31));
            if (!mark.Done || open) ds.DrawRoundedRectangle(flag, 5, 5, p.Tone(mark), open ? 2 : 1);
            D2DColor ink = mark.Done ? p.Sub : p.MarkTone;
            ds.DrawText(mark.Number.ToString(), new Rect(flag.X, flag.Y, digits, flag.Height), ink, Digits);
            if (named) ds.DrawText(mark.Name, new Rect(flag.X + digits, flag.Y + 1, name - 4, flag.Height), ink, Caption);
        }
        int front = Array.FindIndex(marks, m => m.Id == selected);
        for (int i = 0; i < marks.Length; i++) if (i != front) Flag(i);
        if (front >= 0) Flag(front);
    }

    // MARK: the sections and the lyrics

    /// <summary>구간: a block for each section; its name stays in view while any of it is.</summary>
    private void DrawSections(CanvasDrawingSession ds, Palette p, float w, Lanes lanes)
    {
        LaneRect lane = lanes.Sections;
        if (!lanes.InView(lane)) return;
        if (!ReferenceEquals(_sections.Of, _lyrics) || _sections.Until != _duration) _sections = (_lyrics, _duration, _lyrics.Sections(_duration));
        float gutter = Gutter(w);
        foreach (SectionSpan section in _sections.Spans)
        {
            double left = XAt(section.Start, w), right = XAt(section.End, w) - 2;
            if (right < gutter || left > w || right - left <= 2) continue;
            ds.FillRoundedRectangle(new Rect(left, lane.Y + 3, right - left, lane.Height - 7), 4, 4, p.Well);
            _drawn.Add(nameof(Lanes.Sections));
            double x = Math.Max(left + 8, gutter + 6), room = Math.Min(right, w) - x - 4;
            if (room > 14) Write(ds, section.Shown, x, lane.Y + 3, room, lane.Height - 7, p.Sub, Format(11.5f, Medium));
        }
    }

    /// <summary>가사: a text sits where it is sung. Zoomed in, each word begins at its own time, with a bar as long as it is
    /// sung; zoomed out, each line is a box from its first word to its last with as much of its text as fits, and the
    /// line being sung is written whole.</summary>
    private void DrawLyrics(CanvasDrawingSession ds, Palette p, float w, Lanes lanes, Scene scene)
    {
        LaneRect lane = lanes.Lyrics;
        if (!lanes.InView(lane)) return;
        double from = _duration * _view.Pan, to = _duration * _view.End;
        if (PerSecond(w) >= WordsFrom)
        {
            int? now = _lyrics.WordAt(_time);
            LyricWord[] words = _lyrics.Words;
            for (int i = 0; i < words.Length; i++)
            {
                LyricWord word = words[i];
                if (word.E < from || word.S > to + 1) continue;
                double x = XAt(word.S, w), wide = Math.Max(2, XAt(word.E, w) - x), limit = i + 1 < words.Length ? XAt(words[i + 1].S, w) - 3 : x + 400;
                if (word.Index == 0) ds.FillRectangle(new Rect(x - 4, lane.Y + 6, 1, lane.Height - 12), p.Line);
                bool sung = i == now;
                ds.FillRectangle(new Rect(x, lane.Y + WordBar - (sung ? 0.5 : 0), wide, sung ? 3 : 2), sung ? p.LyricNow : p.LyricBar);
                Write(ds, word.Text, x, lane.Y + WordTop, limit - x, WordHeight, word.Est ? p.Sub : p.LyricInk, Format(14, Medium, false));
                _drawn.Add("Words");
            }
        }
        else
        {
            var lines = _lyrics.Lines;
            for (int i = 0; i < lines.Length; i++)
            {
                LyricSpan line = lines[i];
                if (line.E < from || line.S > to) continue;
                double x = XAt(line.S, w), rawWide = Math.Max(3, XAt(line.E, w) - x);
                double nextLimit = i + 1 < lines.Length ? XAt(lines[i + 1].S, w) - 6 : double.PositiveInfinity;
                if (nextLimit - x < 3) continue;
                double wide = Math.Min(rawWide, nextLimit - x);
                ds.FillRoundedRectangle(new Rect(x, lane.Y + LineTop, wide, LineHeight), 4, 4, p.Selected);
                if (wide >= 40) Write(ds, line.Text, x + 5, lane.Y + LineTop, wide - 9, LineHeight, p.LyricInk, Format(12, Medium)); // under that the box alone says where it is
                _drawn.Add(nameof(Lanes.Lyrics));
            }
            if (_lyrics.LineAt(_time) is { } sung)
            {
                double nextLimit = sung + 1 < lines.Length ? XAt(lines[sung + 1].S, w) - 6 : double.PositiveInfinity;
                DrawSung(ds, p, w, lane, lines[sung], nextLimit);
            }
        }

        // Where the compared fix changed the notes, along the bottom; where it only took a sound out, dashed in grey.
        if ((scene.Compared ?? Array.Find(scene.Takes, scene.Hears)) is not { } fix) return;
        float y = (float)lane.Bottom - 3;
        foreach (var (start, end) in fix.Removed) ds.DrawLine(XAt(start, w), y, Math.Max(XAt(start, w) + 2, XAt(end, w)), y, p.Sub, 2, Dashes);
        foreach (var (start, end) in fix.Differs) ds.DrawLine(XAt(start, w), y, Math.Max(XAt(start, w) + 2, XAt(end, w)), y, p.Accent, 2);
    }

    /// <summary>The line being sung, whole over its box and kept on the screen: washed as far as it is sung, the word under way underlined.</summary>
    private void DrawSung(CanvasDrawingSession ds, Palette p, float w, LaneRect lane, LyricSpan line, double nextLimit)
    {
        const float Size = 12.5f;
        double left = XAt(line.S, w);
        double maxRight = Math.Min(w - 2, nextLimit);
        if (maxRight - left < 3) return;
        double rawWide = Math.Max(3, XAt(line.E, w) - left), text = WidthOf(ds, line.Text, Size, SemiBold);
        double wide = Math.Min(rawWide, maxRight - left);
        double x = Math.Min(Math.Max(left + 5, Gutter(w) + 5), Math.Max(left + 5, maxRight - text - 6));
        double start = Math.Min(left, x - 5);
        double plateWidth = Math.Max(3, Math.Min(Math.Max(wide, x + text + 6 - start), maxRight - start));
        var plate = new Rect(start, lane.Y + LineTop, plateWidth, LineHeight);
        ds.FillRoundedRectangle(plate, 4, 4, p.Lane);
        ds.FillRoundedRectangle(plate, 4, 4, p.Selected);
        _drawn.Add("Sung");
        double progressW = Math.Clamp(XAt(_time, w) - left, 2, Math.Max(2, Math.Min(wide, plate.Right - left)));
        if (left < plate.Right)
            ds.FillRoundedRectangle(new Rect(left, plate.Y, progressW, LineHeight), 4, 4, Faded(p.LyricNow, 41));
        double textRoom = Math.Max(0, plate.Right - x - 4);
        if (textRoom >= 8) Write(ds, line.Text, x, plate.Y, textRoom, LineHeight, p.Ink, Format(Size, SemiBold, cut: true));
        if (_lyrics.WordAt(_time) is not { } now || now < line.First || now >= line.End) return;
        string[] parts = line.Text.Split(' ');
        int index = _lyrics.Words[now].Index;
        if (index >= parts.Length) return;
        double before = index == 0 ? 0 : WidthOf(ds, string.Join(' ', parts[..index]) + " ", Size, SemiBold);
        double ux = x + before;
        if (ux >= plate.Right - 2) return;
        double uw = Math.Min(Math.Max(2, WidthOf(ds, parts[index], Size, SemiBold)), plate.Right - ux - 1);
        if (uw >= 2) ds.FillRectangle(new Rect(ux, plate.Bottom - 3.5, uw, 1.5), p.LyricNow);
    }

    /// <summary>마디: a hairline at each bar's first beat behind the original's waveform, and every few bars its number
    /// along the bottom, so that numbers never touch.</summary>
    private void DrawBars(CanvasDrawingSession ds, Palette p, float w, Lanes lanes)
    {
        if (_tempo.BarSeconds <= 0 || !lanes.InView(lanes.Wave)) return;
        double from = _duration * _view.Pan, to = _duration * _view.End, wide = _tempo.BarSeconds * PerSecond(w), top = lanes.Wave.Y + 5, height = lanes.Wave.Height - 10;
        int stride = TimelineTempo.BarStride(wide);
        foreach (TimelineBar bar in _tempo.Bars)
        {
            bool numbered = TimelineTempo.IsNumbered(bar.Number, stride);
            // zoomed far out, only the numbered ones
            if (bar.Start < from - 1 || bar.Start > to + 1 || !numbered && wide < 6) continue;
            double x = Math.Round(XAt(bar.Start, w));
            ds.FillRectangle(new Rect(x, top, 1, height), Faded(p.WaveEdge, 140));
            if (numbered) Write(ds, bar.Number.ToString(), x + 3.5, top + height - 14, 40, 13, p.Sub, Format(9.5f));
            _drawn.Add("Bars");
        }
    }

    // MARK: the open marker's fixes

    /// <summary>수정본: each fix's waveform in a clip over its own stretch of the song: blue, with an edge, while it is the
    /// one heard, else grey.</summary>
    private void DrawTakes(CanvasDrawingSession ds, Palette p, float w, Lanes lanes, Scene scene)
    {
        float gutter = Gutter(w);
        for (int i = 0; i < scene.Takes.Length; i++)
        {
            Take take = scene.Takes[i];
            LaneRect row = lanes.Layout.TakeRect(i);
            double left = XAt(take.Start, w), right = XAt(take.End, w);
            if (right - left < 8) (left, right) = ((left + right) / 2 - 4, (left + right) / 2 + 4);
            if (!lanes.InView(row) || right < gutter - 4 || left > w + 4) continue;
            bool heard = scene.Hears(take);
            var clip = new Rect(left, row.Y + 4, right - left, row.Height - 9);
            ds.FillRoundedRectangle(clip, 5, 5, heard ? p.Lane : p.DimFill);
            Waveform wave = _takes.Of(take.Slot, take.File);
            if (take.Loaded && !wave.IsEmpty)
            {
                using var shape = CanvasGeometry.CreateRoundedRectangle(ds, clip, 5, 5);
                using (ds.CreateLayer(1, shape))
                    DrawWave(ds, w, take.Start, take.End, clip.Y + clip.Height / 2, clip.Height / 2 * 0.9, heard ? p.HeardWave : p.Dim, wave.Between);
                _drawn.Add(nameof(Lanes.Takes));
            }
            if (heard) ds.DrawRoundedRectangle(new Rect(clip.X + 0.75, clip.Y + 0.75, clip.Width - 1.5, clip.Height - 1.5), 5, 5, p.WaveNow, 1.5f);
            if (!take.Loaded && take.Reading) Write(ds, Strings.T("읽는 중…"), Math.Max(right + 8, gutter + 10), row.Middle - 9, 90, 18, p.Sub, Format(11.5f));
        }
    }

    /// <summary>차이: how far the compared fix's peaks are from the original's, over the fix's stretch and at its own
    /// scale (a faint hiss would be a flat line otherwise). The peaks alone, not the samples, so no level is given.</summary>
    private void DrawDiff(CanvasDrawingSession ds, Palette p, float w, Lanes lanes, Scene scene)
    {
        LaneRect lane = lanes.Diff;
        if (!lanes.InView(lane) || scene.Compared is not { Loaded: true } fix) return;
        Waveform wave = _takes.Of(fix.Slot, fix.File);
        if (wave.IsEmpty || _song.IsEmpty) return;
        float gutter = Gutter(w);
        ds.FillRectangle(new Rect(gutter, lane.Middle - 0.5, Math.Max(0, w - gutter), 1), p.Line2);
        if (_apart.Song != _song || _apart.Fix != wave || _apart.Start != fix.Start || _apart.End != fix.End)
            _apart = (_song, wave, fix.Start, fix.End, _song.MostApart(wave, fix.Start, fix.End));
        double reach = (lane.Height - 10) / 2 * 0.92 / Math.Max(_apart.Top, 1e-6);
        DrawWave(ds, w, fix.Start, fix.End, lane.Middle, reach, p.Diff, (a, b) => _song.Apart(wave, a, b));
        _drawn.Add(nameof(Lanes.Diff));
        // beside the stretch, on the side that has room, so it is never on the waveform
        string caption = Strings.T("피크 비교");
        double wide = WidthOf(ds, caption, 10.5f, Medium), x = Math.Max(gutter + 6, XAt(fix.End, w) + 8);
        if (x + wide > w - 10) x = XAt(fix.Start, w) - 8 - wide is var before && before >= gutter + 6 ? before : w - wide - 10;
        Write(ds, caption, x, lane.Middle - 8, wide + 4, 16, p.Sub, Format(10.5f, Medium, false));
    }

    // MARK: the notes

    /// <summary>음표: the shown part's notes as a piano roll, low at the bottom: black keys' rows shaded, a line and a name at
    /// each C, a note's name where it has room. A voice's measured pitch is a thin line over them.</summary>
    private void DrawNotes(CanvasDrawingSession ds, Palette p, float w, Lanes lanes, Scene scene)
    {
        LaneRect lane = lanes.Notes;
        if (!lanes.InView(lane) || ShownNotes is not { } track) return;
        float gutter = Gutter(w);
        NoteGrid grid = Notes(track, lanes, w);
        double rowHeight = grid.RowHeight;
        for (int pitch = track.Range.Low; pitch <= track.Range.High; pitch++)
        {
            var row = new Rect(gutter, grid.YOf(pitch) - rowHeight / 2, Math.Max(0, w - gutter), rowHeight);
            if (TimelineMelody.IsBlackKey(pitch)) ds.FillRectangle(row, Faded(p.Line, 90));
            if (TimelineMelody.Step(pitch) != 0) continue;
            ds.FillRectangle(new Rect(gutter, row.Bottom - 0.5, row.Width, 0.5), p.Line);
            Write(ds, TimelineMelody.NoteName(pitch), gutter + 3, row.Bottom - 13, 30, 13, p.Sub, Format(9));
        }

        double from = _duration * _view.Pan, to = _duration * _view.End;
        float size = (float)Math.Round(Math.Min(9, Math.Max(7, rowHeight)) * 2) / 2;
        foreach (MelodyNote note in track.Notes)
        {
            if (note.E < from || note.S > to) continue;
            LaneRect box = grid.Box(note);
            float corner = (float)Math.Min(2, box.Height / 2);
            bool inside = note.Pitch >= track.Range.Low && note.Pitch <= track.Range.High; // one outside sits on the edge row, fainter
            ds.FillRoundedRectangle(Box(box), corner, corner, Faded(p.Wave, inside ? (byte)204 : (byte)77));
            _drawn.Add(nameof(Lanes.Notes));
            var around = new Rect(box.X - 1, box.Y - 1, box.Width + 2, box.Height + 2);
            if (scene.MarkOn(note) is { } mark)
            {
                bool open = mark.Id == scene.Selected;
                ds.DrawRoundedRectangle(around, 2.5f, 2.5f, Faded(p.Tone(mark), open ? (byte)255 : (byte)191), open ? 2 : 1.25f);
            }
            else if (scene.IsPicked(note)) ds.DrawRoundedRectangle(around, 2.5f, 2.5f, p.Ink, 1.5f);
            if (rowHeight < 7 || box.Width <= 16) continue;
            string name = TimelineMelody.NoteName(note.Pitch);
            if (box.Width > WidthOf(ds, name, size, SemiBold) + 6) Write(ds, name, box.X + 3, box.Middle - 7, box.Width - 3, 14, p.Lane, Format(size, SemiBold, false));
        }

        if (track.Contour.Length == 0) return;
        using var sung = ds.CreateLayer(1, new Rect(gutter, lane.Y, Math.Max(1, w - gutter), lane.Height));
        foreach (var line in TimelineMelody.ContourLines(track.Contour, _melody.Hop, from, to, 1 / PerSecond(w)))
        {
            using var path = new CanvasPathBuilder(ds);
            path.BeginFigure(XAt(line[0].Time, w), (float)grid.YOf(line[0].Pitch));
            foreach (var (time, pitch) in line.Skip(1)) path.AddLine(XAt(time, w), (float)grid.YOf(pitch));
            path.EndFigure(CanvasFigureLoop.Open);
            using var shape = CanvasGeometry.CreatePath(path);
            ds.DrawGeometry(shape, Faded(p.Ink, 115), 1);
            _drawn.Add("Contour");
        }
    }

    // MARK: the header column

    /// <summary>A lane's name in its cell, with a quieter second line, beside the name where the lane is too low for two.</summary>
    private void Name(CanvasDrawingSession ds, Palette p, LaneRect cell, string name, string? sub = null, double left = NameX, double right = 0, D2DColor? ink = null, bool quiet = false)
    {
        if (!cell.Shown) return;
        float size = quiet ? 12 : 12.5f;
        ushort weight = quiet ? Medium : SemiBold;
        double room = right - left;
        bool two = sub is not null && cell.Height >= 40;
        Write(ds, name, left, cell.Middle - (two ? 18 : 9), room, 18, ink ?? p.Ink, Format(size, weight));
        if (sub is null) return;
        double x = two ? left : left + Math.Min(WidthOf(ds, name, size, weight), room) + 7;
        if (two || x < right - 12) Write(ds, sub, x, cell.Middle - (two ? 1 : 9), right - x, 18, p.Sub, Format(11.5f, Medium));
    }

    /// <summary>The digit that plays a lane.</summary>
    private static void KeyCap(CanvasDrawingSession ds, string key, double middle, D2DColor color)
    {
        var cap = new Rect(CapX + 0.5, middle - 8.5, 17, 17);
        ds.DrawRoundedRectangle(cap, 4.5f, 4.5f, Faded(color, 140), 1);
        ds.DrawText(key, cap, color, Digits);
    }

    /// <summary>The speaker of the lane that is heard, at its cell's end. Gives where the name has to stop.</summary>
    private static double Speaker(CanvasDrawingSession ds, Palette p, float gutter, double middle)
    {
        ds.DrawText("\uE767", new Rect(gutter - 26, middle - 8, 16, 16), p.WaveNow, Symbols);
        return gutter - 30;
    }

    private double Tag(CanvasDrawingSession ds, string text, float gutter, double middle, D2DColor color, ushort weight)
    {
        double wide = WidthOf(ds, text, 11.5f, weight);
        Write(ds, text, gutter - 10 - wide, middle - 9, wide + 2, 18, color, Format(11.5f, weight, false));
        return gutter - 18 - wide;
    }

    /// <summary>A group's header: its cell a step darker than the others, and the chevron of whether it is open.</summary>
    private void GroupHeader(CanvasDrawingSession ds, Palette p, LaneRect cell, string name, string? sub, bool open, bool folds = true, float below = 0, double? textRight = null)
    {
        if (!cell.Shown) return;
        ds.FillRectangle(new Rect(0, cell.Y, cell.Width - 1, cell.Height - below), p.Well);
        if (folds)
        {
            float x = (float)FoldX, y = (float)cell.Middle;
            var (a, b, c) = open ? ((-4f, -2f), (0f, 2.5f), (4f, -2f)) : ((-2f, -4f), (2.5f, 0f), (-2f, 4f));
            ds.DrawLine(x + a.Item1, y + a.Item2, x + b.Item1, y + b.Item2, p.Sub, 1.6f, RoundEnds);
            ds.DrawLine(x + b.Item1, y + b.Item2, x + c.Item1, y + c.Item2, p.Sub, 1.6f, RoundEnds);
        }
        Name(ds, p, cell, name, sub, right: textRight ?? cell.Width - 10);
    }

    /// <summary>The names of the lanes that scroll: at an open marker each with the digit it is heard with, and the speaker at the one that is.</summary>
    private void DrawHeaders(CanvasDrawingSession ds, Palette p, float w, Lanes lanes, Scene scene)
    {
        TimelineLayout layout = lanes.Layout;
        float gutter = Gutter(w);
        double end = gutter - 10;
        Name(ds, p, lanes.Sections, Strings.T("구간"), right: end, ink: p.Soft, quiet: true);
        Name(ds, p, lanes.Lyrics, Strings.T("가사"), right: end, ink: p.Soft, quiet: true);
        bool original = scene.ActiveSlot == 0, removed = scene.HearingRemoved && !original;
        if (scene.Takes.Length == 0) Name(ds, p, lanes.Wave, Strings.T("원본"), original ? null : scene.HeardName, right: end);
        else
        {
            KeyCap(ds, "0", lanes.Wave.Middle, original ? p.Ink : p.Sub);
            Name(ds, p, lanes.Wave, Strings.T("원본"), left: CappedX, right: original ? Speaker(ds, p, gutter, lanes.Wave.Middle) : end);
            for (int i = 0; i < scene.Takes.Length; i++)
            {
                Take take = scene.Takes[i];
                LaneRect row = layout.TakeRect(i);
                if (!lanes.InView(row)) continue;
                bool heard = scene.Hears(take);
                // while the difference is heard the speaker is at 차이 alone
                double right = heard && !removed ? Speaker(ds, p, gutter, row.Middle)
                    : take.Chosen ? Tag(ds, Strings.T("선택됨"), gutter, row.Middle, p.Ink, SemiBold) : end;
                if (take.Key is { } key) KeyCap(ds, key.ToString(), row.Middle, heard ? p.Ink : p.Sub);
                Name(ds, p, row, take.Name, take.Sub, CappedX, right, heard ? p.Ink : p.Soft);
            }
            Name(ds, p, lanes.Diff, Strings.T("차이"), scene.Compared is { Number: > 0 } fix ? Strings.T("원본과 수정본 %lld의 차이", fix.Number) : null,
                right: removed ? Speaker(ds, p, gutter, lanes.Diff.Middle) : end);
        }

        GroupHeader(ds, p, layout.SpectroHeader, Strings.T("스펙트로그램"), null, scene.ShowSpectrum, below: scene.ShowSpectrum ? 0 : 1);
        if (lanes.InView(lanes.Spectrum))
        {
            // whose sound it shows, and what its heights are
            Write(ds, Strings.T("원본"), NameX, lanes.Spectrum.Y + TimelineLayout.GroupHeader + 2, Math.Max(0, gutter - 44 - NameX), 18, p.Sub, Format(11.5f, Medium));
            if (_spectrum is not null && _maxHz > _minHz)
                foreach (var (hz, name) in new[] { (200.0, "200"), (1000.0, "1k"), (5000.0, "5k"), (10000.0, "10k") })
                    if (hz > _minHz && hz < _maxHz && FrequencyY(hz, lanes) is var y && y > lanes.Spectrum.Y + TimelineLayout.GroupHeader + 6)
                        ds.DrawText(name, new Rect(gutter - 40, y - 7, 34, 14), p.Sub, Tiny);
        }

        string notes = Strings.T("음표");
        string? part = scene.NotesShown?.Name;
        _partX = part is null || scene.Parts.Length < 2 ? double.MaxValue : NameX + WidthOf(ds, notes, 12.5f, SemiBold) + 3;
        GroupHeader(ds, p, layout.NotesHeader, notes, part is null ? null : scene.Parts.Length > 1 ? part + " ▾" : part, part is not null, below: part is null ? 1 : 0);

        if (scene.Stems.Length == 0) return;
        bool showNotesCol = scene.Stems.Any(t => t.HasNotes);
        if (scene.ShowStems)
        {
            LaneRect strip = layout.StemsHeader;
            var cols = StemColumns(strip, gutter, showNotesCol);
            double headerRight = cols.Length > 0 ? cols.Min(c => c.X) - 6 : gutter - 10;
            GroupHeader(ds, p, strip, Strings.T("스템"), scene.Stems.Length.ToString(), open: true, below: 0, textRight: headerRight);
            if (lanes.InView(strip))
            {
                foreach (var (kind, bx, bw) in cols)
                {
                    var cell = new Rect(bx, strip.Y, bw, strip.Height);
                    if (kind == StemButton.Notes) ds.DrawText("\uEC4F", cell, p.Sub, StemSymbols);
                    else ds.DrawText(kind == StemButton.Solo ? "S" : "M", cell, p.Sub, StemHeaderDigits);
                }
            }
            for (int i = 0; i < scene.Stems.Length; i++)
            {
                StemTrack stem = scene.Stems[i];
                LaneRect row = layout.StemRect(i);
                if (!lanes.InView(row)) continue;
                var buttons = StemButtons(row, stem, gutter, showNotesCol);
                double room = buttons.Length > 0 ? buttons.Min(b => b.Rect.X) - 6 : gutter - 10;
                Name(ds, p, row, stem.Name, left: NameX + 6, right: room, ink: scene.StemHeard(stem) ? p.Ink : p.Sub);
                foreach (var (kind, rect) in buttons)
                {
                    bool ready = kind == StemButton.Notes || stem.Loaded;
                    bool on = kind switch
                    {
                        StemButton.Solo => stem.Solo,
                        StemButton.Mute => stem.Mute,
                        _ => scene.NotePart == stem.Part && scene.NotesShown is not null,
                    };
                    D2DColor fill = !on ? Faded(p.Well, ready ? (byte)255 : (byte)130)
                        : kind == StemButton.Solo ? p.Cycle
                        : kind == StemButton.Mute ? p.Caution
                        : p.Ink;
                    D2DColor ink = !on ? Faded(p.Sub, ready ? (byte)255 : (byte)110)
                        : kind == StemButton.Solo ? Windows.UI.Color.FromArgb(255, 255, 255, 255)
                        : kind == StemButton.Mute ? Windows.UI.Color.FromArgb(255, 28, 23, 13)
                        : p.Canvas;
                    ds.FillRoundedRectangle(rect, 4.5f, 4.5f, fill);
                    string glyph = kind switch
                    {
                        StemButton.Solo => "\uE7F6",
                        StemButton.Mute => "\uE74F",
                        _ => "\uEC4F",
                    };
                    ds.DrawText(glyph, rect, ink, StemSymbols);
                }
            }
        }
        else if (layout.StemsFoldLane.Shown)
        {
            int soloCount = scene.Stems.Count(s => s.Solo);
            int muteCount = scene.Stems.Count(s => s.Mute);
            double tagRight = gutter - 10;
            double minTagLeft = NameX + WidthOf(ds, Strings.T("스템"), 12.5f, SemiBold) + 28;
            GroupHeader(ds, p, layout.StemsHeader, Strings.T("스템"), scene.Stems.Length.ToString(), open: false, below: 1);
            if (muteCount > 0)
            {
                string muteText = Strings.T("뮤트 %lld", muteCount);
                if (tagRight - WidthOf(ds, muteText, 11.5f, Bold) >= minTagLeft)
                    tagRight = Tag(ds, muteText, (float)(tagRight + 10), layout.StemsFoldLane.Middle, p.Caution, Bold);
            }
            if (soloCount > 0)
            {
                string soloText = Strings.T("솔로 %lld", soloCount);
                if (tagRight - WidthOf(ds, soloText, 11.5f, Bold) >= minTagLeft)
                    _ = Tag(ds, soloText, (float)(tagRight + 10), layout.StemsFoldLane.Middle, p.Cycle, Bold);
            }
        }
    }

    private enum StemButton { Notes, Solo, Mute }

    private static (StemButton Kind, double X, double Width)[] StemColumns(LaneRect row, float gutter, bool showNotesCol)
    {
        bool compact = gutter < 168;
        double w = compact ? 22 : 26, gap = compact ? 3 : 4, pad = compact ? 8 : 10;
        double mx = gutter - pad - w;
        double sx = mx - gap - w;
        if (!showNotesCol) return [(StemButton.Solo, sx, w), (StemButton.Mute, mx, w)];
        double nx = sx - gap - w;
        return [(StemButton.Notes, nx, w), (StemButton.Solo, sx, w), (StemButton.Mute, mx, w)];
    }

    private static (StemButton Kind, Rect Rect)[] StemButtons(LaneRect row, StemTrack stem, float gutter, bool showNotesCol)
    {
        double h = Math.Clamp(row.Height - 4, 14, 18);
        double y = row.Middle - h / 2;
        return StemColumns(row, gutter, showNotesCol)
            .Where(c => c.Kind != StemButton.Notes || stem.HasNotes)
            .Select(c => (c.Kind, new Rect(c.X, y, c.Width, h)))
            .ToArray();
    }

    private void DrawStems(CanvasDrawingSession ds, Palette p, float w, Lanes lanes, Scene scene)
    {
        if (!scene.ShowStems || _duration <= 0) return;
        for (int i = 0; i < scene.Stems.Length; i++)
        {
            StemTrack stem = scene.Stems[i];
            LaneRect row = lanes.Layout.StemRect(i);
            if (!lanes.InView(row)) continue;
            if (!_stems.TryGetValue(stem.Part, out Waveform? wave) || wave.IsEmpty) continue;
            bool heard = scene.StemHeard(stem);
            float top = wave.Peak;
            double reach = Math.Max(6, row.Height * 0.40);
            if (top > 1e-3f) reach /= top;
            DrawWave(ds, w, 0, Math.Min(_duration, wave.Seconds), row.Middle, reach,
                heard ? p.Wave : Faded(p.Dim, 110), wave.Between);
            _drawn.Add(nameof(Lanes.Stems));
        }
    }

    /// <summary>The fixes' header, over the lanes that scroll under it.</summary>
    private void DrawTakesHeader(CanvasDrawingSession ds, Palette p, float w, Lanes lanes, Scene scene)
    {
        LaneRect header = lanes.Layout.TakeHeaderRect;
        if (!lanes.InView(header)) return;
        Frame(ds, p, w, header, p.Surface, lanes.Layout.IsTakeHeaderStuck);
        GroupHeader(ds, p, header with { Width = Gutter(w) }, scene.TakesTitle, null, !scene.TakesFolded, scene.CanFoldTakes, 1);
    }

    /// <summary>The song's tempo beside the ruler, and beside the markers how many there are and how many wait for a choice.</summary>
    private void DrawPinnedHeaders(CanvasDrawingSession ds, Palette p, float w, Lanes lanes, Scene scene)
    {
        float gutter = Gutter(w);
        double end = gutter - 10;
        if (scene.Bpm > 0) Name(ds, p, lanes.Ruler, $"{Math.Round(scene.Bpm)} BPM", right: end, ink: p.Sub, quiet: true);
        string name = Strings.T("마커");
        if (scene.ToChoose > 0)
        {
            // in a narrow column the count gives way to the name
            string tag = Strings.T("고를 것 %lld", scene.ToChoose);
            if (NameX + WidthOf(ds, name, 12, Medium) + 8 + WidthOf(ds, tag, 11.5f, Bold) <= end) end = Tag(ds, tag, gutter, lanes.Markers.Middle, p.MarkTone, Bold);
        }
        Name(ds, p, lanes.Markers, name, scene.Marks.Length == 0 ? null : scene.Marks.Length.ToString(), right: end, ink: p.Soft, quiet: true);
    }

    // MARK: the pointer

    /// <summary>A command of the pointer's, and the song read again after it.</summary>
    private void Act(Action command) => _acting = _host.Safe(async () =>
    {
        command();
        await _host.RefreshStateAsync();
    });

    /// <summary>A press on what answers at once: a header, a fix's lane, a note. False where a click or a drag begins.</summary>
    private bool PressLane(Point at, bool menu, ulong stamp)
    {
        float w = (float)_canvas!.ActualWidth;
        Lanes lanes = LanesNow();
        TimelineLayout layout = lanes.Layout;
        Scene scene = Read();
        if (!_host.IsDetailStage || at.Y < lanes.Ruler.Y) return false;
        bool header = at.X < Gutter(w);
        if (at.Y < lanes.Pinned) return header;

        // A second press on a note marks it, wherever the lanes went since: the first one closed the open marker.
        if (!menu && _lastNote is { } last && stamp >= last.Stamp && stamp - last.Stamp <= DoubleClickMicroseconds && Math.Abs(at.X - last.At.X) <= ClickSlop && Math.Abs(at.Y - last.At.Y) <= ClickSlop)
        {
            _lastNote = null;
            Act(() => _host.SelectMark(_core.PickNote(last.Part, last.Note.Pitch, last.Note.S, last.Note.E, mark: true)));
            return true;
        }
        _lastNote = null;

        if (layout.TakeHeaderRect.Contains(at.X, at.Y))
        {
            // it lies over the lanes, so nothing under it is pressed
            if (header && !menu && scene.CanFoldTakes) Act(_core.ToggleTakesFold);
            return true;
        }
        if (header && (layout.NotesHeader.Contains(at.X, at.Y) || lanes.Notes.Contains(at.X, at.Y)))
        {
            bool head = layout.NotesHeader.Contains(at.X, at.Y);
            if (scene.Parts.Length > 1 && (menu || !head || at.X >= _partX)) ChoosePart(at);
            else if (head && !menu) Act(() => _core.SetNotesShown(scene.NotesShown is null));
            return true;
        }
        if (menu) return true;
        if (layout.NotesFoldLane.Contains(at.X, at.Y))
        {
            Act(() => _core.SetNotesShown(true));
            return true;
        }
        if (layout.SpectroHeader.Contains(at.X, at.Y) || layout.SpectroFoldLane.Contains(at.X, at.Y))
        {
            Act(() => _core.SetShowSpectrum(!scene.ShowSpectrum));
            return true;
        }
        if (layout.StemsHeaderRect.Contains(at.X, at.Y) || layout.StemsFoldLane.Contains(at.X, at.Y))
        {
            if (header || layout.StemsFoldLane.Contains(at.X, at.Y)) Act(() => _core.SetShowStems(!scene.ShowStems));
            return true;
        }
        if (header && scene.ShowStems && scene.Stems.Length > 0)
        {
            bool showNotesCol = scene.Stems.Any(t => t.HasNotes);
            for (int i = 0; i < scene.Stems.Length; i++)
            {
                StemTrack stem = scene.Stems[i];
                LaneRect row = layout.StemRect(i);
                if (!row.Contains(at.X, at.Y)) continue;
                foreach (var (kind, rect) in StemButtons(row, stem, Gutter(w), showNotesCol))
                {
                    if (!rect.Contains(at)) continue;
                    if (kind == StemButton.Solo && stem.Loaded) _host.ToggleStemSolo(stem.Index, Down(VirtualKey.Menu));
                    else if (kind == StemButton.Mute && stem.Loaded) _host.ToggleStemMute(stem.Index);
                    else if (kind == StemButton.Notes && stem.HasNotes)
                    {
                        if (scene.NotePart == stem.Part && scene.NotesShown is not null) Act(() => _core.SetNotesShown(false));
                        else Act(() => { _core.SetNotePart(stem.Part); _core.SetNotesShown(true); });
                    }
                    return true;
                }
                return true;
            }
        }
        for (int i = 0; i < scene.Takes.Length; i++)
            if (layout.TakeRect(i).Contains(at.X, at.Y))
            {
                string id = scene.Takes[i].Id;
                Act(() => _core.ListenTo(id, scene.Selected, removed: false));
                return true;
            }
        if (lanes.Diff.Contains(at.X, at.Y))
        {
            // its name goes between the fix and the difference, its lane always plays the difference
            if (header) Act(() => _core.ToggleRemoved());
            else if (scene.CompareFix is { } fix) Act(() => _core.ListenTo(fix, scene.Selected, removed: true));
            return true;
        }
        if (header)
        {
            if (scene.Takes.Length > 0 && lanes.Wave.Contains(at.X, at.Y)) Act(() => _core.PressDigit(0));
            return true;
        }
        if (ShownNotes is { } track && Notes(track, lanes, w).Hit(track.Notes, at.X, at.Y) is { } note)
        {
            if (scene.MarkOn(note) is { } mark) Act(() => _host.SelectMark(_core.SelectMark(mark.Id)));
            else
            {
                _lastNote = (note, track.Part, at, stamp);
                Act(() => _core.PickNote(track.Part, note.Pitch, note.S, note.E));
            }
            return true;
        }
        return false;
    }

    private static ulong DoubleClickMicroseconds => new Windows.UI.ViewManagement.UISettings().DoubleClickTime * 1000UL;

    /// <summary>Which part's notes are shown.</summary>
    private void ChoosePart(Point at)
    {
        var menu = new MenuFlyout();
        foreach (Part part in Read().Parts)
        {
            var item = new ToggleMenuFlyoutItem { Text = part.Name, IsChecked = part.Id == Read().NotePart };
            item.Click += (_, _) => Act(() => _core.SetNotePart(part.Id));
            menu.Items.Add(item);
        }
        menu.ShowAt(_canvas, new FlyoutShowOptions { Position = at });
    }

    private bool HitsStemButton(Point at, float w, Lanes lanes)
    {
        Scene scene = Read();
        float gutter = Gutter(w);
        if (!scene.ShowStems || scene.Stems.Length == 0 || at.X >= gutter || at.Y < lanes.Pinned) return false;
        bool showNotesCol = scene.Stems.Any(t => t.HasNotes);
        for (int i = 0; i < scene.Stems.Length; i++)
        {
            LaneRect row = lanes.Layout.StemRect(i);
            if (!row.Contains(at.X, at.Y)) continue;
            foreach (var (_, rect) in StemButtons(row, scene.Stems[i], gutter, showNotesCol))
                if (new Rect(rect.X - 1.5, rect.Y - 2, rect.Width + 3, rect.Height + 4).Contains(at))
                    return true;
        }
        return false;
    }

    private (AxisResizeKind Kind, int StemDivisor)? HitResizeAxis(Point at, float w, Lanes lanes)
    {
        if (!_host.IsDetailStage || _canvas is null) return null;
        double h = _canvas.ActualHeight;
        float g = Gutter(w);
        // Overview horizontal divider spans the full width.
        if (Math.Abs(at.Y - lanes.Layout.OverviewLane.Bottom) <= 4.0) return (AxisResizeKind.Overview, 1);
        // Keep the gutter handle strictly on the header side so 0:00 marker trimming & seeking stay untouched.
        if (at.X < g && g - at.X <= 6.0 && !HitsStemButton(at, w, lanes)) return (AxisResizeKind.Gutter, 1);
        // Restrict lane-height resize handles to the gutter column so waveform/stem/spectrogram gestures never collide.
        double topGuard = lanes.Layout.TakeCount > 0 ? Math.Max(lanes.Pinned, lanes.Layout.TakeHeaderRect.Bottom) : lanes.Pinned;
        if (at.X >= g || at.Y < topGuard || at.Y > h || HitsStemButton(at, w, lanes)) return null;
        if (lanes.Wave.Shown && lanes.Wave.Bottom >= topGuard && lanes.Wave.Bottom <= h && Math.Abs(at.Y - lanes.Wave.Bottom) <= 4.5)
            return (AxisResizeKind.Wave, 1);
        if (lanes.Spectrum.Shown && lanes.Spectrum.Bottom >= topGuard && lanes.Spectrum.Bottom <= h && Math.Abs(at.Y - lanes.Spectrum.Bottom) <= 4.5)
            return (AxisResizeKind.Spectro, 1);
        if (lanes.Layout.StemCount > 0)
        {
            double best = 3.0;
            int? bestIdx = null;
            for (int i = 0; i < lanes.Layout.StemCount; i++)
            {
                double y = lanes.Layout.StemRect(i).Bottom;
                double d = Math.Abs(at.Y - y);
                if (y >= topGuard && y <= h && d <= best)
                {
                    best = d;
                    bestIdx = i + 1;
                }
            }
            if (bestIdx is { } idx) return (AxisResizeKind.StemRow, idx);
        }
        return null;
    }

    private static double AxisValue(AxisResizeKind kind, float w, Lanes lanes) => kind switch
    {
        AxisResizeKind.Gutter => Gutter(w),
        AxisResizeKind.Overview => lanes.Layout.OverviewLane.Height,
        AxisResizeKind.Wave => lanes.Wave.Height,
        AxisResizeKind.Spectro => lanes.Spectrum.Height,
        AxisResizeKind.StemRow => lanes.Layout.StemRow,
        _ => 0,
    };

    private static double? AxisOverride(AxisResizeKind kind)
    {
        var prefs = App.Preferences;
        return kind switch
        {
            AxisResizeKind.Gutter => prefs.GutterWidth,
            AxisResizeKind.Overview => prefs.OverviewHeight,
            AxisResizeKind.Wave => prefs.WaveHeight,
            AxisResizeKind.Spectro => prefs.SpectroHeight,
            AxisResizeKind.StemRow => prefs.StemRowHeight,
            _ => null,
        };
    }

    private static void SetAxisOverride(AxisResizeKind kind, double? value)
    {
        var prefs = App.Preferences;
        switch (kind)
        {
            case AxisResizeKind.Gutter: prefs.GutterWidth = value; break;
            case AxisResizeKind.Overview: prefs.OverviewHeight = value; break;
            case AxisResizeKind.Wave: prefs.WaveHeight = value; break;
            case AxisResizeKind.Spectro: prefs.SpectroHeight = value; break;
            case AxisResizeKind.StemRow: prefs.StemRowHeight = value; break;
        }
    }

    private void ResetAxis(AxisResizeKind kind)
    {
        SetAxisOverride(kind, null);
        _host.SavePreferences();
    }

    private void TimelinePressed(object sender, PointerRoutedEventArgs e)
    {
        if (_canvas is null || _dragging) return;
        var point = e.GetCurrentPoint(_canvas);
        bool menu = point.Properties.IsRightButtonPressed;
        if (!menu && !point.Properties.IsLeftButtonPressed) return;
        if (!menu && HitResizeAxis(point.Position, (float)_canvas.ActualWidth, LanesNow()) is { } hit)
        {
            if (_lastAxisClick is { } prev
                && prev.Kind == hit.Kind
                && prev.StemDivisor == hit.StemDivisor
                && point.Timestamp - prev.Stamp <= DoubleClickMicroseconds
                && Math.Abs(point.Position.X - prev.Position.X) <= ClickSlop
                && Math.Abs(point.Position.Y - prev.Position.Y) <= ClickSlop)
            {
                _lastAxisClick = null;
                ResetAxis(hit.Kind);
                _canvas.Invalidate();
                return;
            }
            if (!_canvas.CapturePointer(e.Pointer)) return;
            _lastAxisClick = (hit.Kind, hit.StemDivisor, point.Position, point.Timestamp);
            Lanes lanes = LanesNow();
            _resizeAxis = (hit.Kind, point.Position, AxisValue(hit.Kind, (float)_canvas.ActualWidth, lanes), AxisOverride(hit.Kind), hit.StemDivisor, false, e.Pointer.PointerId);
            _dragZone = DragZone.ResizeAxis;
            _dragging = true;
            _pointer = e.Pointer;
            _canvas.Invalidate();
            return;
        }
        if (PressLane(point.Position, menu, point.Timestamp) || menu) return;
        if (!_canvas.CapturePointer(e.Pointer)) return;
        BeginDrag(point.Position);
        _pointer = e.Pointer;
    }

    private void BeginDrag(Point at)
    {
        float w = (float)_canvas!.ActualWidth;
        Lanes lanes = LanesNow();
        _pressedX = _releasedX = at.X;
        if (_host.IsDetailStage && _view.Zoom > 1.001 && at.Y < lanes.Layout.OverviewHeight && _duration > 0)
        {
            float vx1 = OverviewX(_duration * _view.Pan, w);
            float vx2 = vx1 + Math.Max(4, OverviewX(_duration * _view.End, w) - vx1);
            if (at.X >= vx1 - 4 && at.X <= vx2 + 4)
            {
                _spectrumDrag = false;
                _dragZone = DragZone.OverviewPan;
                _dragStart = _dragEnd = OverviewTimeAt(at.X, w);
                _overviewPanGrab = _dragStart / _duration - _view.Pan;
                _dragging = true;
                _canvas.Invalidate();
                return;
            }
        }
        if (HitMarkDrag(at, w, lanes, Read()) is { } hit)
        {
            Marker mark = Array.Find(Read().Marks, m => m.Id == hit.Id);
            if (mark.Id is not null)
            {
                double t = TimeAt(at.X, w);
                _spectrumDrag = false;
                _dragZone = DragZone.Mark;
                _dragStart = _dragEnd = t;
                _dragMark = (mark.Id, hit.Edge, t - mark.Start, mark.Start, mark.End, mark.Start, mark.End, false);
                _dragging = true;
                _canvas.Invalidate();
                return;
            }
        }
        _spectrumDrag = _spectrum is not null && at.Y >= lanes.Pinned && lanes.Spectrum.Contains(at.X, at.Y);
        _dragY = _dragEndY = (float)at.Y;
        _dragZone = at.Y < lanes.Layout.OverviewHeight ? DragZone.Overview : at.Y < lanes.Markers.Y ? DragZone.Ruler : DragZone.Detail;
        _dragStart = _dragEnd = _dragZone == DragZone.Overview ? OverviewTimeAt(at.X, w) : TimeAt(at.X, w);
        _dragging = true;
        _canvas.Invalidate();
    }

    private void MoveTo(Point position)
    {
        float w = (float)_canvas!.ActualWidth;
        Lanes lanes = LanesNow();
        if (_dragZone == DragZone.ResizeAxis && _resizeAxis is { } rz)
        {
            double delta = rz.Kind == AxisResizeKind.Gutter ? position.X - rz.StartPoint.X : position.Y - rz.StartPoint.Y;
            if (!rz.Moved && Math.Abs(delta) < 2.0) return;
            if (!rz.Moved)
            {
                _lastAxisClick = null;
                rz = rz with { Moved = true };
                _resizeAxis = rz;
            }
            var prefs = App.Preferences;
            switch (rz.Kind)
            {
                case AxisResizeKind.Gutter:
                {
                    double maxFit = Math.Max(TimelineLayout.GutterMin, Math.Min(TimelineLayout.GutterMax, w - 200));
                    prefs.GutterWidth = Math.Clamp(Math.Round(rz.StartValue + delta), TimelineLayout.GutterMin, maxFit);
                    break;
                }
                case AxisResizeKind.Overview:
                {
                    double maxFit = Math.Max(TimelineLayout.OverviewDragMin, Math.Min(TimelineLayout.OverviewDragMax, _canvas.ActualHeight - TimelineLayout.DetailMinRoom));
                    prefs.OverviewHeight = Math.Clamp(Math.Round(rz.StartValue + delta), TimelineLayout.OverviewDragMin, maxFit);
                    break;
                }
                case AxisResizeKind.Wave:
                    prefs.WaveHeight = Math.Clamp(Math.Round(rz.StartValue + delta), TimelineLayout.WaveDragMin, TimelineLayout.WaveDragMax);
                    break;
                case AxisResizeKind.Spectro:
                    prefs.SpectroHeight = Math.Clamp(Math.Round(rz.StartValue + delta), TimelineLayout.SpectroDragMin, lanes.Layout.SpectroDragMaxBound);
                    break;
                case AxisResizeKind.StemRow:
                    prefs.StemRowHeight = Math.Clamp(Math.Round(rz.StartValue + delta / Math.Max(1, rz.StemDivisor)), TimelineLayout.StemRowDragMin, TimelineLayout.StemRowDragMax);
                    break;
            }
            return;
        }
        if (_dragZone == DragZone.Mark && _dragMark is { } dm)
        {
            _releasedX = position.X;
            _dragEnd = TimeAt(position.X, w);
            if (!dm.Active && !Moved) return;
            try
            {
                if (!dm.Active)
                {
                    if (!_core.BeginMarkDrag(dm.Id, dm.OrigStart, dm.OrigEnd))
                    {
                        _dragMark = null;
                        _dragging = false;
                        _dragZone = DragZone.None;
                        if (_pointer is { } ptr) _canvas?.ReleasePointerCapture(ptr);
                        _pointer = null;
                        _ = _host.RefreshStateAsync();
                        return;
                    }
                    if (Read().Selected != dm.Id)
                    {
                        _core.SelectMark(dm.Id, seek: false);
                        _host.SelectMark(dm.Id);
                    }
                    dm = dm with { Active = true };
                }
                var (nextStart, nextEnd) = TimelineMath.ComputeMarkDrag(dm.OrigStart, dm.OrigEnd, dm.Edge, dm.Grab, _dragEnd, _duration);
                _dragMark = dm with { Start = nextStart, End = nextEnd };
                if (dm.Edge == 0) _core.MoveMark(dm.Id, nextStart);
                else _core.SetMarkTiming(dm.Id, nextStart, nextEnd);
            }
            catch (CoreException ex)
            {
                _host.ShowStatus(EngineJobs.ErrorMessage(ex));
            }
            return;
        }
        if (_dragZone == DragZone.OverviewPan)
        {
            _releasedX = position.X;
            _dragEnd = OverviewTimeAt(position.X, w);
            Show(_view.Panned(_dragEnd / Math.Max(0.01, _duration) - _overviewPanGrab));
            return;
        }
        if (_spectrumDrag && lanes.Spectrum.Shown)
        {
            double top = Math.Max(lanes.Spectrum.Y, lanes.Pinned);
            _dragEndY = (float)Math.Clamp(position.Y, top, Math.Max(top, lanes.Spectrum.Bottom));
        }
        _releasedX = position.X;
        _dragEnd = _dragZone == DragZone.Overview ? OverviewTimeAt(position.X, w) : TimeAt(position.X, w);
    }

    private void TimelineMoved(object sender, PointerRoutedEventArgs e)
    {
        if (_canvas is null) return;
        Point pos = e.GetCurrentPoint(_canvas).Position;
        if (!_dragging)
        {
            var next = HitResizeAxis(pos, (float)_canvas.ActualWidth, LanesNow())?.Kind;
            if (next != _hoveredAxis)
            {
                _hoveredAxis = next;
                _canvas.Invalidate();
            }
            return;
        }
        if (_pointer is { } held && e.Pointer.PointerId != held.PointerId) return;
        MoveTo(pos);
        _canvas.Invalidate();
    }

    private void TimelineExited(object sender, PointerRoutedEventArgs e)
    {
        if (!_dragging && _hoveredAxis is not null)
        {
            _hoveredAxis = null;
            _canvas?.Invalidate();
        }
    }

    /// <summary>A drag under way is dropped with nothing marked. False when there was none.</summary>
    public bool CancelDrag()
    {
        if (!_dragging) return false;
        var cancelled = _dragMark;
        var cancelledAxis = _dragZone == DragZone.ResizeAxis ? _resizeAxis : null;
        _dragMark = null;
        _resizeAxis = null;
        _hoveredAxis = null;
        _dragging = false;
        _dragZone = DragZone.None;
        if (_pointer is { } pointer) _canvas?.ReleasePointerCapture(pointer);
        _pointer = null;
        if (cancelledAxis is { Moved: true } rz)
            SetAxisOverride(rz.Kind, rz.PrevOverride);
        if (cancelled is { Active: true } dm)
        {
            try
            {
                _core.EndMarkDrag(dm.Id, cancel: true);
                _ = _host.RefreshStateAsync();
            }
            catch (CoreException) { }
        }
        _canvas?.Invalidate();
        return true;
    }

    private void TimelineLost(object sender, PointerRoutedEventArgs e)
    {
        if (_pointer is { } held && e.Pointer.PointerId != held.PointerId) return;
        CancelDrag();
    }

    private async void TimelineReleased(object sender, PointerRoutedEventArgs e)
    {
        try
        {
            if (!_dragging || _canvas is null) return;
            if (_pointer is { } held && e.Pointer.PointerId != held.PointerId) return;
            await ReleaseAsync(e.GetCurrentPoint(_canvas).Position);
        }
        catch (Exception ex)
        {
            App.LogCrash("TimelineCanvas.TimelineReleased", ex, ex.Message);
        }
    }

    private async Task ReleaseAsync(Point position)
    {
        MoveTo(position);
        if (!_dragging) return;
        if (_dragZone == DragZone.ResizeAxis)
        {
            bool moved = _resizeAxis?.Moved == true;
            _resizeAxis = null;
            CancelDrag();
            if (_canvas is not null) _hoveredAxis = HitResizeAxis(position, (float)_canvas.ActualWidth, LanesNow())?.Kind;
            if (moved) _host.SavePreferences();
            return;
        }
        if (_dragZone == DragZone.Mark && _dragMark is { } dm)
        {
            bool active = dm.Active;
            string id = dm.Id;
            _dragMark = null;
            CancelDrag();
            await _host.Safe(async () =>
            {
                if (active) _core.EndMarkDrag(id);
                else if (id != Read().Selected) _host.SelectMark(_core.SelectMark(id));
                else _core.SongClickTo(_dragEnd);
                await _host.RefreshStateAsync();
            });
            return;
        }
        float w = (float)_canvas!.ActualWidth;
        Lanes lanes = LanesNow();
        DragZone zone = _dragZone;
        bool box = HasBox && _spectrum is not null;
        bool panned = zone == DragZone.OverviewPan && Moved;
        CancelDrag();
        if (panned) return;
        await _host.Safe(async () =>
        {
            double lo = Math.Min(_dragStart, _dragEnd), hi = Math.Max(_dragStart, _dragEnd);
            if (!Moved || hi - lo < 0.005)
            {
                // A marker opens on its click; inside the one that is open, and on the ruler, a click moves the playhead.
                // A click on the lyrics goes to the word, or the line, that was clicked.
                double? sung = zone == DragZone.Detail && position.Y >= lanes.Pinned && lanes.Lyrics.Contains(position.X, position.Y) ? LyricStart(position.X, w) : null;
                string? hit = zone == DragZone.Ruler || sung is not null ? null : MarkUnder(position, zone, w, lanes);
                if (hit is not null && hit != Read().Selected) _host.SelectMark(_core.SelectMark(hit));
                else _core.SongClickTo(sung ?? _dragEnd);
            }
            else if (zone == DragZone.Ruler)
            {
                _core.SongSetSelection(lo, hi);
                _core.SongSetSelectionBand(null, null);
            }
            else if (box)
            {
                _core.SongSetSelection(lo, hi);
                _core.SongSetSelectionBand(Frequency(Math.Max(_dragY, _dragEndY), lanes), Frequency(Math.Min(_dragY, _dragEndY), lanes));
            }
            else _host.SelectMark(_core.MarkRange(lo, hi));
            await _host.RefreshStateAsync();
        });
    }

    /// <summary>When the word (or the line, zoomed out) at an x begins; null where nothing was sung before it.</summary>
    private double? LyricStart(double x, float w)
    {
        if (PerSecond(w) < WordsFrom) return _lyrics.Lines.Where(l => XAt(l.S, w) <= x).Select(l => (double?)l.S).LastOrDefault();
        return _lyrics.Words.Where(word => XAt(word.S, w) <= x).Select(word => (LyricWord?)word).LastOrDefault() is { } last && x < XAt(last.E, w) + 200 ? last.S : null;
    }

    /// <summary>The marker a click means: the flag it lands on (the open one's lies on top), else the stretch it falls in.</summary>
    private string? MarkUnder(Point position, DragZone zone, float w, Lanes lanes)
    {
        Marker[] marks = Read().Marks;
        if (zone == DragZone.Detail && position.Y < lanes.Pinned)
        {
            string? selected = Read().Selected;
            var flag = marks.Where(m => FlagAt(XAt(m.Start, w), lanes, m.Number).Contains(position)).OrderBy(m => m.Id == selected).LastOrDefault();
            if (flag.Id is not null) return flag.Id;
        }
        double perPixel = zone == DragZone.Overview ? _duration / Overview(w).Span : _duration / _view.Zoom / Math.Max(1, w - Gutter(w));
        double hz = _spectrumDrag ? Frequency((float)position.Y, lanes) : 0;
        return TimelineMath.MarkAt(marks.Where(m => hz == 0 || m.High <= 0 || hz >= m.Low && hz <= m.High).Select(m => (m.Id, m.Start, m.End)),
            _dragEnd, ClickSlop * perPixel);
    }

    private static bool Down(VirtualKey key) => InputKeyboardSource.GetKeyStateForCurrentThread(key).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down);

    /// <summary>Ctrl and the wheel zoom; the wheel alone scrolls the lanes while they do not all fit. Everything else
    /// (Shift, a wheel that tilts, lanes that all fit) pans a zoomed view.</summary>
    private void TimelineWheel(object sender, PointerRoutedEventArgs e)
    {
        if (_canvas is null) return;
        var point = e.GetCurrentPoint(_canvas);
        double notches = point.Properties.MouseWheelDelta / 120d;
        bool sideways = point.Properties.IsHorizontalMouseWheel;
        if (sideways) notches = -notches;
        e.Handled = true;
        if (!sideways && Down(VirtualKey.Control))
        {
            float w = (float)_canvas.ActualWidth;
            double time = point.Position.Y < LanesNow().Layout.OverviewHeight ? OverviewTimeAt(point.Position.X, w) : TimeAt(point.Position.X, w);
            Show(_view.ZoomedAt(Math.Pow(1.2, notches), time / Math.Max(0.01, _duration)));
            if (notches > 0 && !_host.IsDetailStage) _ = _host.Safe(_host.ToggleDetailStageAsync);
        }
        else if (!sideways && !Down(VirtualKey.Shift) && LanesNow().Layout is { MaxScrollY: > 0 } layout)
        {
            if (!_dragging) ScrollTo(layout.ClampedScrollY - notches * WheelRow);
        }
        else Show(_view.Panned(_view.Pan - notches * 0.08 / _view.Zoom));
    }

    private void ScrollTo(double y)
    {
        _scrollY = y;
        _scrollY = LanesNow().Layout.ClampedScrollY;
        _canvas?.Invalidate();
    }

    // MARK: for the smoke run (UiSmoke.cs), which has no pointer of its own

    /// <summary>What was drawn the last time: a lane that had something in it, and Words, Sung, Bars and Contour.</summary>
    internal IReadOnlyCollection<string> Drawn => _drawn;

    /// <summary>The lanes as they are now; null with no canvas.</summary>
    internal TimelineLayout? Layout => _canvas is null ? null : LanesNow().Layout;

    /// <summary>The middle of the shown part's note that begins first, or null.</summary>
    internal Point? FirstNote
    {
        get
        {
            if (_canvas is null || ShownNotes is not { Notes.Length: > 0 } track) return null;
            LaneRect box = Notes(track, LanesNow(), (float)_canvas.ActualWidth).Box(track.Notes.MinBy(n => n.S));
            return new Point(box.X + box.Width / 2, box.Middle);
        }
    }

    /// <summary>The timeline as it would be at this size, as a PNG in base64.</summary>
    internal async Task<string> PictureAsync(float width, float height)
    {
        double scrolled = _scrollY;
        using var picture = new CanvasRenderTarget(_canvas!.Device, width, height, 96);
        using (CanvasDrawingSession ds = picture.CreateDrawingSession()) Draw(ds, width, height);
        _scrollY = scrolled;
        using var file = new Windows.Storage.Streams.InMemoryRandomAccessStream();
        await picture.SaveAsync(file, CanvasBitmapFileFormat.Png);
        using var copy = new MemoryStream();
        await file.GetInputStreamAt(0).AsStreamForRead().CopyToAsync(copy);
        return Convert.ToBase64String(copy.ToArray());
    }

    /// <summary>Where a time is in the detail stage.</summary>
    internal double XOf(double time) => XAt(time, (float)_canvas!.ActualWidth);

    /// <summary>Scrolls the lanes as the wheel does.</summary>
    internal void ScrollLanes(double y) => ScrollTo(y);

    /// <summary>A click as the pointer makes it; <paramref name="again"/>: the second one of a double click.</summary>
    internal async Task ClickAsync(Point at, bool again = false)
    {
        if (_canvas is null || _dragging) return;
        ulong stamp = again && _lastNote is { } last ? last.Stamp + 1 : (ulong)Environment.TickCount64 * 1000;
        if (PressLane(at, false, stamp))
        {
            await _acting;
            return;
        }
        BeginDrag(at);
        await ReleaseAsync(at);
    }
}
