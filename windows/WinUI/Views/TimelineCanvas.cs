// TimelineCanvas.cs: the song's dual-stage timeline, drawn with Win2D: whole-song overview on top (always
// spanning OverviewPad..w-OverviewPad), optional detail stage below (ruler, markers, original + compared
// waveforms, peak comparison row, spectrogram tiles), and unified pointer gestures (ruler drag selects a range,
// overview/detail waveform drag creates a marker).

using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using AfterTake.Core;
using Microsoft.Graphics.Canvas;
using Microsoft.Graphics.Canvas.UI.Xaml;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using D2DColor = Windows.UI.Color;

namespace AfterTake;

/// <summary>The dual-stage timeline and everything drawn on it. It lives as long as the window; its
/// CanvasControl is made each time the song's workbench is built (<see cref="Attach"/>) and taken out of the
/// tree before the next one (<see cref="Detach"/>: a Win2D control left in the tree keeps its device resources).
///
/// The spectrogram is drawn from bitmaps of the tiles in view only: a tile is read from the core when it
/// comes into view (one at a time), and its bitmap is disposed when it leaves the view, when the theme
/// changes or when the spectrogram goes.</summary>
internal sealed class TimelineCanvas
{
    private const float Gutter = 196;
    private const float OverviewPad = 36;
    private const float OverviewIdeal = 120;
    private const float OverviewMin = 84;
    private const float DetailMinRoom = 364;
    private const float RulerH = 24;
    private const float MarkersH = 28;

    private enum DragZone { None, Overview, Ruler, Detail }

    private readonly struct Palette
    {
        public readonly D2DColor Canvas, Lane, Hairline, Ink, Sub, Dim, Wave, WaveNow, Diff, MarkTone, MarkSoft, Caution, CautionSoft;

        private Palette(
            D2DColor canvas, D2DColor lane, D2DColor hairline, D2DColor ink, D2DColor sub, D2DColor dim,
            D2DColor wave, D2DColor waveNow, D2DColor diff, D2DColor markTone, D2DColor markSoft,
            D2DColor caution, D2DColor cautionSoft)
        {
            Canvas = canvas; Lane = lane; Hairline = hairline; Ink = ink; Sub = sub; Dim = dim;
            Wave = wave; WaveNow = waveNow; Diff = diff; MarkTone = markTone; MarkSoft = markSoft;
            Caution = caution; CautionSoft = cautionSoft;
        }

        public static Palette Current()
        {
            var caution = Ui.Color("AfterTakeCautionColor");
            var faint = caution;
            faint.A = 34;
            return new(Ui.Color("AfterTakeCanvasColor"), Ui.Color("AfterTakeWellColor"),
                Ui.Color("AfterTakeHairlineColor"), Ui.Color("AfterTakeInkColor"), Ui.Color("AfterTakeSubColor"),
                Ui.Color("AfterTakeDimColor"), Ui.Color("AfterTakeWaveColor"), Ui.Color("AfterTakeWaveNowColor"),
                Ui.Color("AfterTakeDiffColor"), Ui.Color("AfterTakeMarkToneColor"), Ui.Color("AfterTakeMarkSoftColor"),
                caution, faint);
        }
    }

    private readonly IWorkbench _host;
    private AfterTakeCoreClient _core => _host.Core;
    private CanvasControl? _canvas;
    private Slider? _scroll;
    private bool _dragging;
    private DragZone _dragZone;
    private double _dragStart;
    private double _dragEnd;
    private float _spectrumTop, _dragY, _dragEndY;
    private double _minHz, _maxHz;
    private bool _spectrumDrag;
    private bool HasBox => _spectrumDrag && Math.Abs(_dragY - _dragEndY) >= 6;
    private double Frequency(float y, float height) =>
        _minHz * Math.Pow(_maxHz / _minHz, Math.Clamp((height - y) / Math.Max(1, height - _spectrumTop), 0, 1));
    private double _time;
    private double _duration;
    private double _zoom = 1;
    private double _pan;
    private float[] _peakMin = [];
    private float[] _peakMax = [];
    private float[] _compareMin = [];
    private float[] _compareMax = [];
    private int? _compareSlot;
    private SpectrogramLayout? _spectrum;
    private readonly Dictionary<int, CanvasBitmap> _spectrumTiles = new();
    private bool _tileLoading, _spectrumDark, _computingSpectrum;
    private int _spectrumVersion;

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
        _time = snap.Time;
        _duration = snap.Duration;
        return redraw;
    }

    public void Invalidate() => _canvas?.Invalidate();

    /// <summary>A project was opened: the whole song in view.</summary>
    public void ResetView()
    {
        _pan = 0; _zoom = 1;
    }

    public void ResetZoom()
    {
        _pan = 0; _zoom = 1; UpdateViewport();
    }

    public void ZoomIn()
    {
        _zoom = Math.Min(32, _zoom * 1.2); UpdateViewport();
    }

    public void ZoomOut()
    {
        _zoom = Math.Max(1, _zoom / 1.2); UpdateViewport();
    }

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
        _canvas = new CanvasControl { MinHeight = 400 };
        _canvas.Draw += DrawTimeline;
        _canvas.PointerPressed += TimelinePressed;
        _canvas.PointerMoved += TimelineMoved;
        _canvas.PointerReleased += TimelineReleased;
        _canvas.PointerWheelChanged += TimelineWheel;
        return _canvas;
    }

    public void Detach()
    {
        _dragging = false;
        _dragZone = DragZone.None;
        if (_canvas is null) return;
        _canvas.Draw -= DrawTimeline;
        _canvas.PointerPressed -= TimelinePressed;
        _canvas.PointerMoved -= TimelineMoved;
        _canvas.PointerReleased -= TimelineReleased;
        _canvas.PointerWheelChanged -= TimelineWheel;
        _canvas.RemoveFromVisualTree();
        _canvas = null;
    }

    /// <summary>The slider that pans the view, for the transport bar being built; the wheel and the keys keep it in step.</summary>
    public Slider BuildScroll()
    {
        _scroll = new Slider { Minimum = 0, Maximum = 100, Value = _zoom > 1 ? _pan * 100 / (1 - 1 / _zoom) : 0, Width = 106 };
        _scroll.ValueChanged += (_, e) => { _pan = e.NewValue / 100d * Math.Max(0, 1 - 1 / _zoom); _canvas?.Invalidate(); };
        return _scroll;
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
            var range = layout.VisibleTiles(_duration, _pan, _zoom);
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

    private float OverviewHeight(float h) => _host.IsDetailStage ? Math.Clamp(h - DetailMinRoom, OverviewMin, OverviewIdeal) : h;

    private float OverviewLeft() => _host.IsDetailStage ? Gutter : OverviewPad;

    private float OverviewRight(float w) => _host.IsDetailStage ? w : w - OverviewPad;

    private float OverviewX(double time, float width)
    {
        float left = OverviewLeft();
        float span = Math.Max(1, OverviewRight(width) - left);
        return left + (float)(time / Math.Max(0.01, _duration)) * span;
    }

    private double OverviewTimeAt(double x, float width)
    {
        float left = OverviewLeft();
        float span = Math.Max(1, OverviewRight(width) - left);
        return Math.Clamp((x - left) / span * _duration, 0, Math.Max(0.01, _duration));
    }

    // MARK: drawing

    private void DrawSpectrum(CanvasDrawingSession ds, float width, float top, float height)
    {
        if (_spectrum is not { } layout || _duration <= 0 || width <= Gutter || height <= 4) return;
        bool dark = _host.Root.ActualTheme == ElementTheme.Dark;
        var (first, end) = layout.VisibleTiles(_duration, _pan, _zoom);
        foreach (int index in _spectrumTiles.Keys.Where(i => dark != _spectrumDark || i < first || i >= end).ToArray())
        {
            _spectrumTiles[index].Dispose();
            _spectrumTiles.Remove(index);
        }
        _spectrumDark = dark;
        for (int i = first; i < end; i++)
        {
            if (!_spectrumTiles.TryGetValue(i, out var bitmap))
            {
                if (!_tileLoading) _ = LoadTileAsync(layout, i, dark);
                continue;
            }
            float left = Math.Max(Gutter, XAt(layout.Edge(i), width)), right = Math.Min(width, XAt(layout.Edge(i + 1), width));
            if (right <= left) continue;
            var dest = new Windows.Foundation.Rect(left, top, right - left, height);
            ds.DrawImage(bitmap, dest, bitmap.Bounds);
        }
    }

    private void DrawTimeline(CanvasControl sender, CanvasDrawEventArgs args)
    {
        try
        {
            var ds = args.DrawingSession;
            var p = Palette.Current();
            ds.Clear(p.Canvas);
            float w = (float)sender.ActualWidth, h = (float)sender.ActualHeight;
            if (w <= 1 || h <= 60) return;

            bool detailOpen = _host.IsDetailStage;
            float overviewH = OverviewHeight(h);
            float overviewMid = overviewH * 0.52f;
            float overviewAmp = Math.Max(18, overviewH * 0.36f);
            float overviewLeft = OverviewLeft();
            float overviewWidth = Math.Max(1, OverviewRight(w) - overviewLeft);

            // Top pane: aligns to Gutter..w when detail stage is open, centered OverviewPad..w-OverviewPad when closed.
            if (detailOpen)
            {
                ds.FillRectangle(0, 0, Gutter, h, p.Lane);
                ds.DrawText(Ui.T("곡 전체", "곡 전체"), 18, 10, p.Sub);
            }
            else
            {
                ds.DrawText(Ui.T("곡 전체", "곡 전체"), 12, 8, p.Sub);
            }
            if (_peakMin.Length > 0 && _duration > 0)
            {
                int stride = Math.Max(1, _peakMin.Length / Math.Max(1, (int)overviewWidth));
                for (int i = 0; i < _peakMin.Length; i += stride)
                {
                    double t = (double)i / _peakMin.Length * _duration;
                    float x = OverviewX(t, w);
                    ds.DrawLine(x, overviewMid - _peakMax[i] * overviewAmp, x, overviewMid - _peakMin[i] * overviewAmp, p.Wave, 1.1f);
                }
            }
            if (_host.State?["marks"] is JsonArray overviewMarks)
            {
                foreach (JsonNode? m in overviewMarks)
                {
                    double start = m?["start"]?.GetValue<double>() ?? 0;
                    double end = m?["end"]?.GetValue<double>() ?? start;
                    bool done = m?["status"]?.GetValue<string>() == "resolved";
                    D2DColor lineColor = done ? p.Dim : p.MarkTone;
                    D2DColor fillColor = done ? D2DColor.FromArgb(20, p.Dim.R, p.Dim.G, p.Dim.B) : p.MarkSoft;
                    float x1 = OverviewX(start, w);
                    float x2 = OverviewX(end, w);
                    ds.FillRectangle(x1, 0, Math.Max(2, x2 - x1), overviewH, fillColor);
                    ds.DrawLine(x1, 0, x1, overviewH, lineColor, 1.2f);
                }
            }
            if (detailOpen && _zoom > 1.001)
            {
                float vx1 = OverviewX(_duration * _pan, w);
                float vx2 = OverviewX(_duration * (_pan + 1 / _zoom), w);
                D2DColor boxStroke = D2DColor.FromArgb(140, p.WaveNow.R, p.WaveNow.G, p.WaveNow.B);
                D2DColor boxFill = D2DColor.FromArgb(22, p.WaveNow.R, p.WaveNow.G, p.WaveNow.B);
                ds.FillRectangle(vx1, 2, Math.Max(4, vx2 - vx1), Math.Max(1, overviewH - 4), boxFill);
                ds.DrawRectangle(vx1, 2, Math.Max(4, vx2 - vx1), Math.Max(1, overviewH - 4), boxStroke, 1.2f);
            }
            if (_dragging && _dragZone == DragZone.Overview)
            {
                float dx1 = OverviewX(_dragStart, w);
                float dx2 = OverviewX(_dragEnd, w);
                ds.FillRectangle(Math.Min(dx1, dx2), 0, Math.Abs(dx2 - dx1), overviewH, D2DColor.FromArgb(35, p.WaveNow.R, p.WaveNow.G, p.WaveNow.B));
            }
            float overviewPlayX = OverviewX(_time, w);
            ds.DrawLine(overviewPlayX, 0, overviewPlayX, overviewH, p.Ink, 1.6f);

            if (!detailOpen) return;

            // Bottom pane: detail stage.
            float detailTop = overviewH;
            float rulerTop = detailTop;
            float markersTop = rulerTop + RulerH;
            float lanesTop = markersTop + MarkersH;
            float lanesH = Math.Max(1, h - lanesTop);
            bool showSpectrum = _host.State?["folds"]?["show_spectrum"]?.GetValue<bool>() == true;
            bool hasCompare = _compareMin.Length > 0;
            float specH = showSpectrum ? Math.Max(80, lanesH * 0.30f) : 0;
            float specTop = _spectrumTop = h - specH;
            float diffH = hasCompare ? Math.Max(48, Math.Min(72, (lanesH - specH) * 0.25f)) : 0;
            float diffTop = specTop - diffH;
            float waveH = Math.Max(48, diffTop - lanesTop);
            float waveMid = lanesTop + waveH * 0.5f;
            float waveAmp = Math.Max(22, waveH * 0.42f);

            if (showSpectrum) DrawSpectrum(ds, w, specTop, specH);

            ds.DrawLine(Gutter, 0, Gutter, h, p.Hairline, 1);
            ds.DrawLine(0, detailTop, w, detailTop, p.Hairline, 1);
            ds.DrawLine(Gutter, markersTop, w, markersTop, p.Hairline, 1);
            ds.DrawLine(Gutter, lanesTop, w, lanesTop, p.Hairline, 1);
            ds.DrawText(Ui.T("마커", "마커"), 18, markersTop + 6, p.Sub);
            ds.DrawText(Ui.T("원본", "원본"), 18, lanesTop + 12, p.Ink);
            if (hasCompare)
            {
                ds.DrawLine(0, diffTop, w, diffTop, p.Hairline, 1);
                ds.DrawText(Ui.T("피크 비교", "피크 비교"), 18, diffTop + 10, p.Sub);
            }
            if (showSpectrum)
            {
                ds.DrawLine(0, specTop, w, specTop, p.Hairline, 1);
                ds.DrawText(Ui.T("스펙트로그램", "스펙트로그램"), 18, specTop + 10, p.Sub);
            }

            float contentWidth = Math.Max(1, w - Gutter);
            for (int i = 0; i <= 10; i++)
            {
                float x = Gutter + contentWidth * i / 10;
                ds.DrawLine(x, rulerTop, x, h, D2DColor.FromArgb(40, p.Sub.R, p.Sub.G, p.Sub.B), 1);
                ds.DrawText(Ui.Time(_duration * (_pan + (1 / _zoom) * i / 10)), x + 3, rulerTop + 4, p.Sub);
            }

            if (_peakMin.Length > 0 && _duration > 0)
            {
                int stride = Math.Max(1, _peakMin.Length / Math.Max(1, (int)contentWidth));
                for (int i = 0; i < _peakMin.Length; i += stride)
                {
                    double t = (double)i / _peakMin.Length;
                    if (t < _pan || t > _pan + 1 / _zoom) continue;
                    float x = Gutter + (float)((t - _pan) * _zoom * contentWidth);
                    ds.DrawLine(x, waveMid - _peakMax[i] * waveAmp, x, waveMid - _peakMin[i] * waveAmp, p.Wave, 1.2f);
                }
                if (hasCompare)
                {
                    int count = Math.Min(_compareMin.Length, _peakMin.Length);
                    int compareStride = Math.Max(1, count / Math.Max(1, (int)contentWidth));
                    float diffMid = diffTop + diffH * 0.5f;
                    float diffAmp = Math.Max(16, diffH * 0.42f);
                    for (int i = 0; i < count; i += compareStride)
                    {
                        double t = (double)i / count;
                        if (t < _pan || t > _pan + 1 / _zoom) continue;
                        float x = Gutter + (float)((t - _pan) * _zoom * contentWidth);
                        // Comparison waveform in blue (WaveNow); peak comparison lane in neutral grey (Diff), with no dB readout.
                        ds.DrawLine(x, waveMid - _compareMax[i] * waveAmp, x, waveMid - _compareMin[i] * waveAmp, p.WaveNow, 1.1f);
                        ds.DrawLine(x, diffMid - (_compareMax[i] - _peakMax[i]) * diffAmp,
                            x, diffMid - (_compareMin[i] - _peakMin[i]) * diffAmp, p.Diff, 1f);
                    }
                }
            }

            if (_host.State?["marks"] is JsonArray marks)
            {
                foreach (JsonNode? m in marks)
                {
                    double start = m?["start"]?.GetValue<double>() ?? 0, end = m?["end"]?.GetValue<double>() ?? start;
                    float x1 = Gutter + (float)((start / Math.Max(0.01, _duration) - _pan) * _zoom * contentWidth);
                    float x2 = Gutter + (float)((end / Math.Max(0.01, _duration) - _pan) * _zoom * contentWidth);
                    if (x2 < Gutter || x1 > w) continue;
                    bool done = m?["status"]?.GetValue<string>() == "resolved";
                    D2DColor lineColor = done ? p.Dim : p.MarkTone;
                    D2DColor fillColor = done ? D2DColor.FromArgb(20, p.Dim.R, p.Dim.G, p.Dim.B) : p.MarkSoft;
                    float left = Math.Max(Gutter, x1);
                    ds.FillRectangle(left, markersTop, Math.Max(2, Math.Min(w, x2) - left), Math.Max(1, h - markersTop), fillColor);
                    ds.DrawLine(Math.Max(Gutter, x1), markersTop, Math.Max(Gutter, x1), h, lineColor, 1.1f);
                }
            }

            if (_host.State?["shown_suggestions"] is JsonArray suggestions)
            {
                foreach (JsonNode? sg in suggestions)
                {
                    double start = sg?["start"]?.GetValue<double>() ?? 0, end = sg?["end"]?.GetValue<double>() ?? start;
                    float x1 = Gutter + (float)((start / Math.Max(0.01, _duration) - _pan) * _zoom * contentWidth);
                    float x2 = Gutter + (float)((end / Math.Max(0.01, _duration) - _pan) * _zoom * contentWidth);
                    if (x2 < Gutter || x1 > w) continue;
                    float left = Math.Max(Gutter, x1);
                    ds.FillRectangle(left, markersTop, Math.Max(2, Math.Min(w, x2) - left), Math.Max(1, h - markersTop), p.CautionSoft);
                    ds.DrawLine(Math.Max(Gutter, x1), markersTop, Math.Max(Gutter, x1), h, p.Caution, 1.5f);
                }
            }

            if (_dragging && _dragZone is DragZone.Ruler or DragZone.Detail)
            {
                float x1 = Math.Max(Gutter, XAt(_dragStart, w));
                float x2 = Math.Max(Gutter, XAt(_dragEnd, w));
                float yTop = _dragZone == DragZone.Ruler ? rulerTop : lanesTop;
                float yH = _dragZone == DragZone.Ruler ? RulerH : Math.Max(1, h - lanesTop);
                if (HasBox)
                {
                    yTop = Math.Min(_dragY, _dragEndY);
                    yH = Math.Abs(_dragY - _dragEndY);
                    ds.DrawRectangle(Math.Min(x1, x2), yTop, Math.Abs(x2 - x1), yH, p.WaveNow, 2);
                }
                ds.FillRectangle(Math.Min(x1, x2), yTop, Math.Abs(x2 - x1), yH, D2DColor.FromArgb(35, p.WaveNow.R, p.WaveNow.G, p.WaveNow.B));
            }

            float playX = XAt(_time, w);
            if (playX >= Gutter)
            {
                ds.DrawLine(playX, rulerTop, playX, h, p.Ink, 2);
                ds.DrawCircle(playX, rulerTop + 4, 4, p.Ink, 2);
            }
        }
        catch (Exception e)
        {
            App.LogCrash("TimelineCanvas.DrawTimeline", e, e.Message);
        }
    }

    // MARK: the pointer

    private void TimelinePressed(object sender, PointerRoutedEventArgs e)
    {
        if (_canvas is null) return;
        var pos = e.GetCurrentPoint(_canvas).Position;
        float w = (float)_canvas.ActualWidth;
        float h = (float)_canvas.ActualHeight;
        float overviewH = OverviewHeight(h);
        if (_host.IsDetailStage && pos.Y >= overviewH && pos.X < Gutter) return;
        _spectrumDrag = _host.IsDetailStage && _spectrum != null && _spectrumTop > 0 && pos.Y >= _spectrumTop;
        _dragY = _dragEndY = (float)pos.Y;
        if (!_host.IsDetailStage || pos.Y < overviewH)
        {
            _dragZone = DragZone.Overview;
            _dragStart = OverviewTimeAt(pos.X, w);
        }
        else if (pos.Y < overviewH + RulerH)
        {
            _dragZone = DragZone.Ruler;
            _dragStart = TimeAt(pos.X, w);
        }
        else
        {
            _dragZone = DragZone.Detail;
            _dragStart = TimeAt(pos.X, w);
        }
        _dragging = true;
        _dragEnd = _dragStart;
        _canvas.CapturePointer(e.Pointer);
        _canvas.Invalidate();
    }

    private void TimelineMoved(object sender, PointerRoutedEventArgs e)
    {
        if (!_dragging || _canvas is null) return;
        var position = e.GetCurrentPoint(_canvas).Position;
        double x = position.X;
        if (_spectrumDrag) _dragEndY = Math.Clamp((float)position.Y, _spectrumTop, Math.Max(_spectrumTop, (float)_canvas.ActualHeight));
        float w = (float)_canvas.ActualWidth;
        _dragEnd = _dragZone == DragZone.Overview ? OverviewTimeAt(x, w) : TimeAt(x, w);
        _canvas.Invalidate();
    }

    private async void TimelineReleased(object sender, PointerRoutedEventArgs e)
    {
        try
        {
            if (!_dragging || _canvas is null) return;
            double x = e.GetCurrentPoint(_canvas).Position.X;
            float w = (float)_canvas.ActualWidth;
            float h = (float)_canvas.ActualHeight;
            DragZone zone = _dragZone;
            _dragEnd = zone == DragZone.Overview ? OverviewTimeAt(x, w) : TimeAt(x, w);
            _dragging = false;
            _dragZone = DragZone.None;
            _canvas.ReleasePointerCapture(e.Pointer);
            _canvas.Invalidate();
            await _host.Safe(async () =>
            {
                if (Math.Abs(_dragEnd - _dragStart) > 0.08)
                {
                    double lo = Math.Min(_dragStart, _dragEnd), hi = Math.Max(_dragStart, _dragEnd);
                    if (zone == DragZone.Ruler) _core.SongSetSelection(lo, hi);
                    else if (HasBox && _spectrum != null)
                    {
                        _core.SongSetSelection(lo, hi);
                        _core.SongSetSelectionBand(Frequency(Math.Max(_dragY, _dragEndY), h), Frequency(Math.Min(_dragY, _dragEndY), h));
                        _host.SelectMark(_core.AddMark());
                    }
                    else _host.SelectMark(_core.MarkRange(lo, hi));
                }
                else _core.SongClickTo(_dragEnd);
                await _host.RefreshStateAsync();
            });
        }
        catch (Exception ex)
        {
            App.LogCrash("TimelineCanvas.TimelineReleased", ex, ex.Message);
        }
    }

    private void TimelineWheel(object sender, PointerRoutedEventArgs e)
    {
        int delta = e.GetCurrentPoint(_canvas).Properties.MouseWheelDelta;
        if (InputKeyboardSource.GetKeyStateForCurrentThread(Windows.System.VirtualKey.Control).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down)) _zoom = Math.Clamp(_zoom * (delta > 0 ? 1.2 : 0.83), 1, 32);
        else _pan = Math.Clamp(_pan - Math.Sign(delta) * 0.04 / _zoom, 0, Math.Max(0, 1 - 1 / _zoom));
        UpdateViewport();
    }

    private void UpdateViewport()
    {
        _pan = Math.Clamp(_pan, 0, Math.Max(0, 1 - 1 / _zoom));
        if (_scroll is not null) _scroll.Value = _zoom > 1 ? _pan / (1 - 1 / _zoom) * 100 : 0;
        _canvas?.Invalidate();
    }

    private float XAt(double time, float width) => Gutter + (float)((time / Math.Max(0.01, _duration) - _pan) * _zoom * Math.Max(1, width - Gutter));
    private double TimeAt(double x, float width) => Math.Clamp((_pan + ((x - Gutter) / Math.Max(1, width - Gutter)) / _zoom) * _duration, 0, Math.Max(0.01, _duration));
}
