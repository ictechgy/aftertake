// TimelineCanvas.cs: the song's dual-stage timeline, drawn with Win2D: the whole song on top, and below it, when
// it is open, the detail stage (ruler, numbered markers, the original's and the compared waveform, their
// difference, the spectrogram). A click opens the marker under it, else moves the playhead; a drag on the ruler
// selects a stretch, a drag anywhere else marks one (on the spectrogram a box also takes its band).

using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using AfterTake.Core;
using Microsoft.Graphics.Canvas;
using Microsoft.Graphics.Canvas.Text;
using Microsoft.Graphics.Canvas.UI.Xaml;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using D2DColor = Windows.UI.Color;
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
    private const float RulerH = 24;
    private const float MarkersH = 28;
    /// <summary>A pointer that moved less than this (DIP) was a click.</summary>
    private const double ClickSlop = 4;
    private const float LabelGap = 66;

    private static readonly CanvasTextFormat Caption = new() { FontSize = 12, WordWrapping = CanvasWordWrapping.NoWrap, TrimmingGranularity = CanvasTextTrimmingGranularity.Character, TrimmingSign = CanvasTrimmingSign.Ellipsis };
    private static readonly CanvasTextFormat Tiny = new() { FontSize = 10, WordWrapping = CanvasWordWrapping.NoWrap, HorizontalAlignment = CanvasHorizontalAlignment.Right };
    private static readonly CanvasTextFormat Digits = new() { FontSize = 12, FontWeight = Microsoft.UI.Text.FontWeights.Bold, WordWrapping = CanvasWordWrapping.NoWrap, HorizontalAlignment = CanvasHorizontalAlignment.Center, VerticalAlignment = CanvasVerticalAlignment.Center };

    private enum DragZone { None, Overview, Ruler, Detail }

    private sealed class Palette
    {
        public readonly D2DColor Canvas = Ui.Color("AfterTakeCanvasColor"), Lane = Ui.Color("AfterTakeWellColor"), Hairline = Ui.Color("AfterTakeHairlineColor"),
            Ink = Ui.Color("AfterTakeInkColor"), Sub = Ui.Color("AfterTakeSubColor"), Dim = Ui.Color("AfterTakeDimColor"), Wave = Ui.Color("AfterTakeWaveColor"),
            WaveNow = Ui.Color("AfterTakeWaveNowColor"), Diff = Ui.Color("AfterTakeDiffColor"), MarkTone = Ui.Color("AfterTakeMarkToneColor"),
            MarkSoft = Ui.Color("AfterTakeMarkSoftColor"), Caution = Ui.Color("AfterTakeCautionColor"), Selection = Ui.Color("AfterTakeSelectionColor"),
            Cycle = Ui.Color("AfterTakeCycleColor"), Playhead = Ui.Color("AfterTakePlayheadColor");

        public D2DColor Tone(Marker mark) => mark.Done ? Dim : MarkTone;
        public D2DColor Wash(Marker mark) => mark.Done ? Faded(Dim, 20) : MarkSoft;
    }

    private static D2DColor Faded(D2DColor color, byte alpha) => D2DColor.FromArgb(alpha, color.R, color.G, color.B);

    /// <summary>A marker as it is drawn; no band is a <see cref="High"/> of 0.</summary>
    private readonly record struct Marker(string Id, int Number, double Start, double End, bool Done, bool Choose, double Low, double High, string Name);

    /// <summary>Where every lane begins (DIP from the top). A lane that is not there begins where the next one does.</summary>
    private readonly record struct Lanes(float Ruler, float Markers, float Wave, float Diff, float Spectrum, float Bottom)
    {
        public bool HasSpectrum => Spectrum < Bottom;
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
    private float _dragY, _dragEndY;
    private double _minHz, _maxHz;
    private bool _spectrumDrag;
    private bool Moved => Math.Abs(_releasedX - _pressedX) >= ClickSlop;
    private bool HasBox => _spectrumDrag && Math.Abs(_dragY - _dragEndY) >= 6;
    private double _time;
    private double _duration;
    private TimeView _view = TimeView.Whole;
    private float[] _peakMin = [];
    private float[] _peakMax = [];
    private float[] _compareMin = [];
    private float[] _compareMax = [];
    private int? _compareSlot;
    private SpectrogramLayout? _spectrum;
    private readonly Dictionary<int, CanvasBitmap> _spectrumTiles = new();
    private bool _tileLoading, _spectrumDark, _computingSpectrum;
    private int _spectrumVersion;
    private JsonObject? _readState;
    private Marker[] _marks = [];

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

    /// <summary>A project was opened: the whole song in view.</summary>
    public void ResetView() => _view = TimeView.Whole;

    public void ResetZoom() => Show(TimeView.Whole);

    /// <summary>Closer around the playhead. The detail stage is where a zoom shows, so it opens first.</summary>
    public async Task ZoomInAsync()
    {
        bool open = _host.IsDetailStage;
        Show(_view.ZoomedAt(1.5, _time / Math.Max(0.01, _duration)));
        if (!open) await _host.ToggleDetailStageAsync();
    }

    public void ZoomOut() => Show(_view.ZoomedAt(1 / 1.5, _time / Math.Max(0.01, _duration)));

    /// <summary>The song's waveform (slot 0). The arrays are kept, not copied: they may be filled after this.</summary>
    public void SetPeaks(float[] min, float[] max)
    {
        _peakMin = min; _peakMax = max;
    }

    public void ClearPeaks()
    {
        _peakMin = []; _peakMax = [];
    }

    /// <summary>The slot whose waveform is drawn over the song's, or null.</summary>
    public int? CompareSlot => _compareSlot;

    public void SetComparison(int? slot, float[] min, float[] max)
    {
        _compareSlot = slot; _compareMin = min; _compareMax = max;
    }

    public void ClearComparison()
    {
        _compareSlot = null; _compareMin = []; _compareMax = [];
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
        _canvas.PointerCaptureLost += TimelineLost;
        _canvas.PointerWheelChanged += TimelineWheel;
        return _canvas;
    }

    public void Detach()
    {
        _dragging = false;
        _dragZone = DragZone.None;
        _pointer = null;
        _readState = null;
        _marks = [];
        if (_canvas is null) return;
        _canvas.Draw -= DrawTimeline;
        _canvas.PointerPressed -= TimelinePressed;
        _canvas.PointerMoved -= TimelineMoved;
        _canvas.PointerReleased -= TimelineReleased;
        _canvas.PointerCaptureLost -= TimelineLost;
        _canvas.PointerWheelChanged -= TimelineWheel;
        _canvas.RemoveFromVisualTree();
        _canvas = null;
    }

    /// <summary>The slider that pans the view, for the bar being built; the wheel and the keys keep it in step.</summary>
    public Slider BuildScroll()
    {
        _scroll = new Slider { Minimum = 0, Maximum = 100, Width = 106, IsThumbToolTipEnabled = false };
        PlaceScroll();
        _scroll.ValueChanged += (_, e) => { _view = _view.Panned(e.NewValue / 100d * (1 - 1 / _view.Zoom)); _canvas?.Invalidate(); };
        return _scroll;
    }

    private void PlaceScroll()
    {
        if (_scroll is null) return;
        _scroll.IsEnabled = _view.Zoom > 1;
        double value = _view.Zoom > 1 ? _view.Pan / (1 - 1 / _view.Zoom) * 100 : 0;
        if (Math.Abs(_scroll.Value - value) > 0.001) _scroll.Value = value;
    }

    private void Show(TimeView view)
    {
        _view = view;
        PlaceScroll();
        _canvas?.Invalidate();
    }

    /// <summary>Where the detail stage is in the canvas, for what points at it; null while it is closed.</summary>
    public Rect? DetailArea => _canvas is null || !_host.IsDetailStage ? null : Area(LanesOf((float)_canvas.ActualHeight).Ruler, false);

    /// <summary>Where the whole song is.</summary>
    public Rect? OverviewArea => _canvas is null ? null
        : new Rect(0, 0, _canvas.ActualWidth, Math.Max(0, LanesOf((float)_canvas.ActualHeight).Ruler));

    /// <summary>Where the spectrogram is; null while it is not drawn.</summary>
    public Rect? SpectrumArea => _canvas is null || !_host.IsDetailStage || !LanesOf((float)_canvas.ActualHeight).HasSpectrum ? null
        : Area(LanesOf((float)_canvas.ActualHeight).Spectrum, true);

    private Rect Area(float top, bool pastGutter)
    {
        float left = pastGutter ? Gutter((float)_canvas!.ActualWidth) : 0;
        return new Rect(left, top, Math.Max(0, _canvas!.ActualWidth - left), Math.Max(0, _canvas.ActualHeight - top));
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

    private static float Gutter(float width) => Math.Clamp(width * 0.2f, 112, 196);

    private Lanes LanesOf(float height)
    {
        if (!_host.IsDetailStage) return new(height, height, height, height, height, height);
        float ruler = Math.Clamp(height - 364, Math.Min(84, height * 0.24f), 120);
        float markers = ruler + RulerH, wave = markers + MarkersH, room = Math.Max(0, height - wave);
        bool spectrum = _host.State?["folds"]?["show_spectrum"]?.GetValue<bool>() == true;
        float specH = spectrum ? Math.Clamp(room * 0.30f, Math.Min(80, room * 0.4f), room) : 0;
        float diffH = _compareMin.Length > 0 ? Math.Min(72, (room - specH) * 0.25f) : 0;
        return new(ruler, markers, wave, height - specH - diffH, height - specH, height);
    }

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
        _minHz * Math.Pow(_maxHz / _minHz, Math.Clamp((lanes.Bottom - y) / Math.Max(1, lanes.Bottom - lanes.Spectrum), 0, 1));

    private float FrequencyY(double hz, Lanes lanes) =>
        lanes.Bottom - (float)Math.Clamp(Math.Log(Math.Max(hz, 1) / _minHz) / Math.Log(_maxHz / _minHz), 0, 1) * (lanes.Bottom - lanes.Spectrum);

    private static Rect FlagAt(float x, Lanes lanes, int number) =>
        new(x, lanes.Markers + 4, Math.Max(20, 12 + 8 * number.ToString().Length), MarkersH - 9);

    /// <summary>The state's markers, read once for each state.</summary>
    private Marker[] Marks()
    {
        if (ReferenceEquals(_readState, _host.State)) return _marks;
        _readState = _host.State;
        _marks = (_readState?["marks"] as JsonArray)?.OfType<JsonObject>().Select(m =>
        {
            double start = m["start"]?.GetValue<double>() ?? 0;
            var band = Pair(m["band"]);
            bool done = m["status"]?.GetValue<string>() == "resolved";
            return new Marker(m["id"]?.GetValue<string>() ?? "", m["number"]?.GetValue<int>() ?? 0, start, m["end"]?.GetValue<double>() ?? start, done,
                !done && m["fixes"]?.GetValue<int>() > 0, band?.Low ?? 0, band?.High ?? 0, Strings.Render(m["kind_label"]) ?? "");
        }).ToArray() ?? [];
        return _marks;
    }

    private static (double Low, double High)? Pair(JsonNode? node) =>
        node is JsonArray { Count: 2 } ends ? (ends[0]!.GetValue<double>(), ends[1]!.GetValue<double>()) : null;

    // MARK: drawing

    private void DrawSpectrum(CanvasDrawingSession ds, float width, Lanes lanes)
    {
        float gutter = Gutter(width), height = lanes.Bottom - lanes.Spectrum;
        if (_spectrum is not { } layout || _duration <= 0 || width <= gutter || height <= 4) return;
        bool dark = _host.Root.ActualTheme == ElementTheme.Dark;
        var (first, end) = layout.VisibleTiles(_duration, _view.Pan, _view.Zoom);
        foreach (int index in _spectrumTiles.Keys.Where(i => dark != _spectrumDark || i < first || i >= end).ToArray())
        {
            _spectrumTiles[index].Dispose();
            _spectrumTiles.Remove(index);
        }
        _spectrumDark = dark;
        // Each tile whole at its own time, cut off by the lane: a tile fitted into the part of it in view shows
        // sounds at times they are not at.
        using var lane = ds.CreateLayer(1, new Rect(gutter, lanes.Spectrum, width - gutter, height));
        for (int i = first; i < end; i++)
        {
            if (!_spectrumTiles.TryGetValue(i, out var bitmap))
            {
                if (!_tileLoading) _ = LoadTileAsync(layout, i, dark);
                continue;
            }
            float left = XAt(layout.Edge(i), width), right = XAt(layout.Edge(i + 1), width);
            if (right > left) ds.DrawImage(bitmap, new Rect(left, lanes.Spectrum, right - left, height), bitmap.Bounds);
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

    private void DrawTimeline(CanvasControl sender, CanvasDrawEventArgs args)
    {
        try
        {
            var ds = args.DrawingSession;
            var p = new Palette();
            ds.Clear(p.Canvas);
            float w = (float)sender.ActualWidth, h = (float)sender.ActualHeight;
            if (w <= 1 || h <= 60) return;
            Lanes lanes = LanesOf(h);
            float gutter = Gutter(w);
            if (_host.IsDetailStage) ds.FillRectangle(0, 0, gutter, h, p.Lane);
            DrawOverview(ds, p, w, lanes.Ruler);
            if (_host.IsDetailStage) DrawDetail(ds, p, w, gutter, lanes);
        }
        catch (Exception e)
        {
            App.LogCrash("TimelineCanvas.DrawTimeline", e, e.Message);
        }
    }

    private void DrawOverview(CanvasDrawingSession ds, Palette p, float w, float height)
    {
        var (left, span) = Overview(w);
        ds.DrawText(Strings.T("곡 전체"), new Rect(12, 8, Math.Max(80, left - 20), 18), p.Sub, Caption);
        if (_duration > 0)
            DrawWave(ds, left, span, 0, 1, height * 0.52f, Math.Max(12, height * 0.36f), p.Wave, (a, b) => TimelineMath.Peak(_peakMin, _peakMax, a, b));
        foreach (Marker mark in Marks())
        {
            float x1 = OverviewX(mark.Start, w), x2 = OverviewX(mark.End, w);
            ds.FillRectangle(x1, 0, Math.Max(2, x2 - x1), height, p.Wash(mark));
            ds.DrawLine(x1, 0, x1, height, p.Tone(mark), mark.Id == Selected ? 2 : 1.2f);
        }
        if (Pair(_host.State?["selection"]) is { } picked)
        {
            float x1 = OverviewX(picked.Low, w);
            ds.FillRectangle(x1, 0, Math.Max(2, OverviewX(picked.High, w) - x1), height, p.Selection);
        }
        if (_host.IsDetailStage && _view.Zoom > 1.001)
        {
            float x1 = OverviewX(_duration * _view.Pan, w);
            float wide = Math.Max(4, OverviewX(_duration * _view.End, w) - x1);
            ds.FillRectangle(x1, 2, wide, Math.Max(1, height - 4), Faded(p.WaveNow, 22));
            ds.DrawRectangle(x1, 2, wide, Math.Max(1, height - 4), Faded(p.WaveNow, 140), 1.2f);
        }
        if (_dragging && _dragZone == DragZone.Overview && Moved)
        {
            float x1 = OverviewX(_dragStart, w), x2 = OverviewX(_dragEnd, w);
            ds.FillRectangle(Math.Min(x1, x2), 0, Math.Abs(x2 - x1), height, Faded(p.WaveNow, 35));
        }
        float now = OverviewX(_time, w);
        ds.DrawLine(now, 0, now, height, p.Playhead, 1.6f);
    }

    private string? Selected => _host.State?["selected_mark"]?.GetValue<string>();

    private void DrawDetail(CanvasDrawingSession ds, Palette p, float w, float gutter, Lanes lanes)
    {
        float span = Math.Max(1, w - gutter);
        if (lanes.HasSpectrum) DrawSpectrum(ds, w, lanes);

        // The gutter: every lane's name, cut to its width, and what the heights of the spectrogram are.
        void Name(string text, float top, D2DColor color) => ds.DrawText(text, new Rect(14, top, gutter - 22, 18), color, Caption);
        void Line(float top, float from) => ds.DrawLine(from, top, w, top, p.Hairline, 1);
        ds.DrawLine(gutter, 0, gutter, lanes.Bottom, p.Hairline, 1);
        Line(lanes.Ruler, 0);
        Line(lanes.Markers, gutter);
        Line(lanes.Wave, gutter);
        Name(Strings.T("마커"), lanes.Markers + 6, p.Sub);
        Name(Strings.T("원본"), lanes.Wave + 8, p.Ink);
        if (lanes.Diff < lanes.Spectrum)
        {
            Line(lanes.Diff, 0);
            Name(Strings.T("피크 비교"), lanes.Diff + 6, p.Sub);
        }
        if (lanes.HasSpectrum)
        {
            Line(lanes.Spectrum, 0);
            Name(Strings.T("스펙트로그램"), lanes.Spectrum + 6, p.Sub);
            if (_spectrum is not null && _maxHz > _minHz)
                foreach (var (hz, name) in new[] { (200.0, "200"), (1000.0, "1k"), (5000.0, "5k"), (10000.0, "10k") })
                    if (hz > _minHz && hz < _maxHz && FrequencyY(hz, lanes) is var y && y > lanes.Spectrum + 24)
                        ds.DrawText(name, new Rect(gutter - 40, y - 7, 34, 14), p.Sub, Tiny);
        }

        double from = _duration * _view.Pan, to = _duration * _view.End;
        double[] ticks = TimelineMath.Ticks(from, to, span, LabelGap);
        bool tenths = ticks.Length > 1 && ticks[1] - ticks[0] < 1;
        foreach (double tick in ticks)
        {
            float x = XAt(tick, w);
            ds.DrawLine(x, lanes.Ruler, x, lanes.Bottom, Faded(p.Sub, 40), 1);
            if (x + LabelGap - 10 > w) continue;
            string label = Ui.Time(tick);
            ds.DrawText(tenths ? label : label[..^2], new Rect(x + 4, lanes.Ruler + 4, LabelGap - 8, 16), p.Sub, Caption);
        }

        float waveH = lanes.Diff - lanes.Wave, middle = lanes.Wave + waveH / 2, reach = waveH * 0.42f;
        if (_duration > 0)
        {
            DrawWave(ds, gutter, span, _view.Pan, _view.End, middle, reach, p.Wave, (a, b) => TimelineMath.Peak(_peakMin, _peakMax, a, b));
            if (lanes.Diff < lanes.Spectrum)
            {
                // The compared version in blue over the original; the lane below is how far their peaks are apart, in grey, with no dB readout.
                DrawWave(ds, gutter, span, _view.Pan, _view.End, middle, reach, p.WaveNow, (a, b) => TimelineMath.Peak(_compareMin, _compareMax, a, b));
                float diffH = lanes.Spectrum - lanes.Diff;
                DrawWave(ds, gutter, span, _view.Pan, _view.End, lanes.Diff + diffH / 2, diffH * 0.42f, p.Diff, (a, b) =>
                {
                    var one = TimelineMath.Peak(_peakMin, _peakMax, a, b);
                    var other = TimelineMath.Peak(_compareMin, _compareMax, a, b);
                    float low = other.Min - one.Min, high = other.Max - one.Max;
                    return (Math.Min(low, high), Math.Max(low, high));
                });
            }
        }

        // From here on everything lies over the lanes, cut off at the gutter.
        using var area = ds.CreateLayer(1, new Rect(gutter, lanes.Ruler, span, lanes.Bottom - lanes.Ruler));
        void Fill(double start, double end, float top, float bottom, D2DColor color)
        {
            float x = XAt(start, w);
            ds.FillRectangle(x, top, Math.Max(2, XAt(end, w) - x), Math.Max(1, bottom - top), color);
        }
        void Box(double start, double end, double low, double high, D2DColor color, float stroke)
        {
            if (!lanes.HasSpectrum || _spectrum is null || !(_maxHz > _minHz)) return;
            float x = XAt(start, w), y = FrequencyY(high, lanes);
            ds.DrawRectangle(x, y, Math.Max(3, XAt(end, w) - x), Math.Max(3, FrequencyY(low, lanes) - y), color, stroke);
        }

        if (_host.State?["shown_suggestions"] is JsonArray suggestions)
            foreach (JsonObject found in suggestions.OfType<JsonObject>())
            {
                double start = found["start"]?.GetValue<double>() ?? 0, end = found["end"]?.GetValue<double>() ?? start;
                Fill(start, end, lanes.Markers, lanes.Bottom, Faded(p.Caution, 34));
                float x = XAt(start, w);
                ds.DrawLine(x, lanes.Markers, x, lanes.Bottom, p.Caution, 1.5f);
            }

        string? selected = Selected;
        foreach (Marker mark in Marks())
        {
            Fill(mark.Start, mark.End, lanes.Markers, lanes.Bottom, p.Wash(mark));
            float x = XAt(mark.Start, w);
            ds.DrawLine(x, lanes.Markers, x, lanes.Bottom, p.Tone(mark), mark.Id == selected ? 2 : 1.1f);
            if (mark.High > 0) Box(mark.Start, mark.End, mark.Low, mark.High, p.Tone(mark), mark.Id == selected ? 2.4f : 1.4f);
        }

        if (Pair(_host.State?["loop_range"]) is { } loop)
        {
            bool on = _host.State?["audio"]?["looping"]?.GetValue<bool>() == true;
            Fill(loop.Low, loop.High, lanes.Markers - 5, lanes.Markers - 1, on ? p.Cycle : Faded(p.Dim, 90));
        }
        if (Pair(_host.State?["selection"]) is { } picked)
        {
            Fill(picked.Low, picked.High, lanes.Ruler, lanes.Bottom, p.Selection);
            foreach (float x in new[] { XAt(picked.Low, w), XAt(picked.High, w) }) ds.DrawLine(x, lanes.Ruler, x, lanes.Bottom, Faded(p.Ink, 120), 1);
            if (Pair(_host.State?["selection_band"]) is { } band) Box(picked.Low, picked.High, band.Low, band.High, p.Ink, 1.6f);
        }

        if (_dragging && _dragZone is DragZone.Ruler or DragZone.Detail && (Moved || HasBox))
        {
            float x1 = XAt(_dragStart, w), x2 = XAt(_dragEnd, w);
            float top = _dragZone == DragZone.Ruler ? lanes.Ruler : lanes.Markers, bottom = _dragZone == DragZone.Ruler ? lanes.Markers : lanes.Bottom;
            if (HasBox)
            {
                (top, bottom) = (Math.Min(_dragY, _dragEndY), Math.Max(_dragY, _dragEndY));
                ds.DrawRectangle(Math.Min(x1, x2), top, Math.Abs(x2 - x1), bottom - top, p.WaveNow, 2);
            }
            ds.FillRectangle(Math.Min(x1, x2), top, Math.Abs(x2 - x1), bottom - top, Faded(p.WaveNow, 35));
        }

        DrawFlags(ds, p, w, lanes, selected);
        float now = XAt(_time, w);
        ds.DrawLine(now, lanes.Ruler, now, lanes.Bottom, p.Playhead, 2);
        ds.FillCircle(now, lanes.Ruler + 5, 4, p.Playhead);
    }

    /// <summary>Every marker's flag: its number, and its kind where the next flag leaves room (the Mac's drawFlags).</summary>
    private void DrawFlags(CanvasDrawingSession ds, Palette p, float w, Lanes lanes, string? selected)
    {
        Marker[] marks = Marks();
        void Flag(int i)
        {
            Marker mark = marks[i];
            Rect flag = FlagAt(XAt(mark.Start, w), lanes, mark.Number);
            double digits = flag.Width, next = marks.Skip(i + 1).Select(m => (double)XAt(m.Start, w)).DefaultIfEmpty(w).First();
            double name = mark.Name.Length * 12 + 10;
            bool named = mark.Name.Length > 0 && flag.X + digits + name < next - 4;
            if (named) flag.Width += name;
            bool open = mark.Id == selected;
            ds.FillRoundedRectangle(flag, 5, 5, mark.Done ? p.Lane : p.Canvas);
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

    // MARK: the pointer

    private void TimelinePressed(object sender, PointerRoutedEventArgs e)
    {
        if (_canvas is null || _dragging) return;
        var point = e.GetCurrentPoint(_canvas);
        if (!point.Properties.IsLeftButtonPressed) return;
        var pos = point.Position;
        float w = (float)_canvas.ActualWidth;
        Lanes lanes = LanesOf((float)_canvas.ActualHeight);
        if (_host.IsDetailStage && pos.Y >= lanes.Ruler && pos.X < Gutter(w)) return;
        _spectrumDrag = _host.IsDetailStage && _spectrum is not null && lanes.HasSpectrum && pos.Y >= lanes.Spectrum;
        _dragY = _dragEndY = (float)pos.Y;
        _pressedX = _releasedX = pos.X;
        _dragZone = pos.Y < lanes.Ruler ? DragZone.Overview : pos.Y < lanes.Markers ? DragZone.Ruler : DragZone.Detail;
        _dragStart = _dragEnd = _dragZone == DragZone.Overview ? OverviewTimeAt(pos.X, w) : TimeAt(pos.X, w);
        _dragging = true;
        _pointer = e.Pointer;
        _canvas.CapturePointer(e.Pointer);
        _canvas.Invalidate();
    }

    private void MoveTo(Windows.Foundation.Point position)
    {
        float w = (float)_canvas!.ActualWidth;
        Lanes lanes = LanesOf((float)_canvas.ActualHeight);
        if (_spectrumDrag) _dragEndY = Math.Clamp((float)position.Y, lanes.Spectrum, lanes.Bottom);
        _releasedX = position.X;
        _dragEnd = _dragZone == DragZone.Overview ? OverviewTimeAt(position.X, w) : TimeAt(position.X, w);
    }

    private void TimelineMoved(object sender, PointerRoutedEventArgs e)
    {
        if (!_dragging || _canvas is null) return;
        MoveTo(e.GetCurrentPoint(_canvas).Position);
        _canvas.Invalidate();
    }

    /// <summary>A drag under way is dropped with nothing marked. False when there was none.</summary>
    public bool CancelDrag()
    {
        if (!_dragging) return false;
        _dragging = false;
        _dragZone = DragZone.None;
        if (_pointer is { } pointer) _canvas?.ReleasePointerCapture(pointer);
        _pointer = null;
        _canvas?.Invalidate();
        return true;
    }

    private void TimelineLost(object sender, PointerRoutedEventArgs e) => CancelDrag();

    private async void TimelineReleased(object sender, PointerRoutedEventArgs e)
    {
        try
        {
            if (!_dragging || _canvas is null) return;
            var position = e.GetCurrentPoint(_canvas).Position;
            MoveTo(position);
            float w = (float)_canvas.ActualWidth;
            Lanes lanes = LanesOf((float)_canvas.ActualHeight);
            DragZone zone = _dragZone;
            bool box = HasBox && _spectrum is not null;
            CancelDrag();
            await _host.Safe(async () =>
            {
                double lo = Math.Min(_dragStart, _dragEnd), hi = Math.Max(_dragStart, _dragEnd);
                if (!Moved || hi - lo < 0.005)
                {
                    // A marker opens on its click; inside the one that is open, and on the ruler, a click moves the playhead.
                    string? hit = zone == DragZone.Ruler ? null : MarkUnder(position, zone, w, lanes);
                    if (hit is not null && hit != Selected) _host.SelectMark(_core.SelectMark(hit));
                    else _core.SongClickTo(_dragEnd);
                }
                else if (zone == DragZone.Ruler) _core.SongSetSelection(lo, hi);
                else if (box)
                {
                    _core.SongSetSelection(lo, hi);
                    _core.SongSetSelectionBand(Frequency(Math.Max(_dragY, _dragEndY), lanes), Frequency(Math.Min(_dragY, _dragEndY), lanes));
                    _host.SelectMark(_core.AddMark());
                }
                else _host.SelectMark(_core.MarkRange(lo, hi));
                await _host.RefreshStateAsync();
            });
        }
        catch (Exception ex)
        {
            App.LogCrash("TimelineCanvas.TimelineReleased", ex, ex.Message);
        }
    }

    /// <summary>The marker a click means: the flag it lands on (the open one's lies on top), else the stretch it falls in.</summary>
    private string? MarkUnder(Windows.Foundation.Point position, DragZone zone, float w, Lanes lanes)
    {
        Marker[] marks = Marks();
        if (zone == DragZone.Detail && position.Y < lanes.Wave)
        {
            string? selected = Selected;
            var flag = marks.Where(m => FlagAt(XAt(m.Start, w), lanes, m.Number).Contains(position)).OrderBy(m => m.Id == selected).LastOrDefault();
            if (flag.Id is not null) return flag.Id;
        }
        double perPixel = zone == DragZone.Overview ? _duration / Overview(w).Span : _duration / _view.Zoom / Math.Max(1, w - Gutter(w));
        double hz = _spectrumDrag ? Frequency((float)position.Y, lanes) : 0;
        return TimelineMath.MarkAt(marks.Where(m => hz == 0 || m.High <= 0 || hz >= m.Low && hz <= m.High).Select(m => (m.Id, m.Start, m.End)),
            _dragEnd, ClickSlop * perPixel);
    }

    private void TimelineWheel(object sender, PointerRoutedEventArgs e)
    {
        if (_canvas is null) return;
        var point = e.GetCurrentPoint(_canvas);
        double notches = point.Properties.MouseWheelDelta / 120d;
        if (point.Properties.IsHorizontalMouseWheel) notches = -notches;
        e.Handled = true;
        if (InputKeyboardSource.GetKeyStateForCurrentThread(Windows.System.VirtualKey.Control).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down)
            && !point.Properties.IsHorizontalMouseWheel)
        {
            float w = (float)_canvas.ActualWidth;
            bool overview = point.Position.Y < LanesOf((float)_canvas.ActualHeight).Ruler;
            double time = overview ? OverviewTimeAt(point.Position.X, w) : TimeAt(point.Position.X, w);
            Show(_view.ZoomedAt(Math.Pow(1.2, notches), time / Math.Max(0.01, _duration)));
            if (notches > 0 && !_host.IsDetailStage) _ = _host.Safe(_host.ToggleDetailStageAsync);
        }
        else Show(_view.Panned(_view.Pan - notches * 0.08 / _view.Zoom));
    }
}
