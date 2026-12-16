// TimelineCanvas.cs: the song's timeline, drawn with Win2D: the waveform, a fix compared with it, the
// markers, the spectrogram's tiles, and the pointer on it (a drag selects or marks, a click moves the cursor).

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

/// <summary>The timeline and everything drawn on it. It lives as long as the window; its CanvasControl is made
/// each time the song's workbench is built (<see cref="Attach"/>) and taken out of the tree before the next
/// one (<see cref="Detach"/>: a Win2D control left in the tree keeps its device resources).
///
/// The spectrogram is drawn from bitmaps of the tiles in view only: a tile is read from the core when it
/// comes into view (one at a time), and its bitmap is disposed when it leaves the view, when the theme
/// changes or when the spectrogram goes.</summary>
internal sealed class TimelineCanvas
{
    private const float Gutter = 196;
    private readonly IWorkbench _host;
    private readonly AfterTakeCoreClient _core;
    private CanvasControl? _canvas;
    private Slider? _scroll;
    private bool _dragging;
    private double _dragStart;
    private double _dragEnd;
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
    private bool _tileLoading, _spectrumDark, _computingSpectrum, _tracedFirstDraw;
    private int _spectrumVersion;

    public TimelineCanvas(IWorkbench host)
    {
        _host = host;
        _core = host.Core;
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
        _scroll = new Slider { Minimum = 0, Maximum = 100, Value = _zoom > 1 ? _pan * 100 / (1 - 1 / _zoom) : 0, Width = 220 };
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

    // MARK: drawing

    private void DrawSpectrum(CanvasDrawingSession ds, float width, float height)
    {
        if (_spectrum is not { } layout || _duration <= 0 || width <= Gutter) return;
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
            float left = XAt(layout.Edge(i), width), right = XAt(layout.Edge(i + 1), width);
            if (right <= left) continue;
            var dest = new Windows.Foundation.Rect(left, height * 0.74, right - left, height * 0.22);
            ds.DrawImage(bitmap, dest, bitmap.Bounds);
        }
    }

    private void DrawTimeline(CanvasControl sender, CanvasDrawEventArgs args)
    {
        bool traceDraw = !_tracedFirstDraw;
        if (traceDraw)
        {
            _tracedFirstDraw = true;
            App.Trace($"TimelineCanvas.DrawTimeline:enter {sender.ActualWidth}x{sender.ActualHeight}");
        }
        try
        {
            var ds = args.DrawingSession;
            D2DColor ink = _host.Root.ActualTheme == ElementTheme.Dark ? D2DColor.FromArgb(255, 245, 245, 247) : D2DColor.FromArgb(255, 28, 28, 30);
            D2DColor sub = _host.Root.ActualTheme == ElementTheme.Dark ? D2DColor.FromArgb(255, 170, 170, 175) : D2DColor.FromArgb(255, 120, 120, 126);
            D2DColor red = D2DColor.FromArgb(230, 210, 64, 68), blue = D2DColor.FromArgb(210, 58, 126, 210);
            ds.Clear(_host.Root.ActualTheme == ElementTheme.Dark ? D2DColor.FromArgb(255, 28, 28, 30) : D2DColor.FromArgb(255, 255, 255, 255));
            float w = (float)sender.ActualWidth, h = (float)sender.ActualHeight;
            if (w <= 1 || h <= 60)
            {
                if (traceDraw) App.Trace("TimelineCanvas.DrawTimeline:early");
                return;
            }
            if (_host.State?["folds"]?["show_spectrum"]?.GetValue<bool>() == true) DrawSpectrum(ds, w, h);
            ds.FillRectangle(0, 0, Gutter, h, _host.Root.ActualTheme == ElementTheme.Dark ? D2DColor.FromArgb(255, 36, 36, 39) : D2DColor.FromArgb(255, 248, 248, 250));
            ds.DrawLine(Gutter, 42, w, 42, sub, 1);
            ds.DrawLine(Gutter, 70, w, 70, sub, 1);
            ds.DrawText("Overview", 18, 12, sub);
            ds.DrawText("Time", 18, 48, sub);
            ds.DrawText("Markers", 18, 76, sub);
            ds.DrawText("Original", 18, h * 0.36f, ink);
            ds.DrawText("Takes", 18, h * 0.58f, ink);
            ds.DrawText("Difference", 18, h * 0.76f, sub);
            if (_host.State?["folds"]?["show_spectrum"]?.GetValue<bool>() == true) ds.DrawText("Spectrogram", 18, h * 0.9f, sub);
            float contentWidth = Math.Max(1, w - Gutter);
            for (int i = 0; i <= 10; i++)
            {
                float x = Gutter + contentWidth * i / 10;
                ds.DrawLine(x, 34, x, h - 12, D2DColor.FromArgb(40, 120, 120, 126), 1);
                ds.DrawText(Ui.Time(_duration * (_pan + (1 / _zoom) * i / 10)), x + 3, 48, sub);
            }
            if (_peakMin.Length > 0 && _duration > 0)
            {
                float mid = h * 0.43f, amp = Math.Max(25, h * 0.2f);
                int stride = Math.Max(1, _peakMin.Length / Math.Max(1, (int)w));
                for (int i = 0; i < _peakMin.Length; i += stride)
                {
                    double t = (double)i / _peakMin.Length;
                    if (t < _pan || t > _pan + 1 / _zoom) continue;
                    float x = Gutter + (float)((t - _pan) * _zoom * contentWidth);
                    ds.DrawLine(x, mid - _peakMax[i] * amp, x, mid - _peakMin[i] * amp, blue, 1.2f);
                }
                if (_compareMin.Length > 0)
                {
                    int count = Math.Min(_compareMin.Length, _peakMin.Length);
                    int compareStride = Math.Max(1, count / Math.Max(1, (int)contentWidth));
                    float diffMid = h * 0.75f, diffAmp = Math.Max(18, h * 0.08f);
                    for (int i = 0; i < count; i += compareStride)
                    {
                        double t = (double)i / count;
                        if (t < _pan || t > _pan + 1 / _zoom) continue;
                        float x = Gutter + (float)((t - _pan) * _zoom * contentWidth);
                        ds.DrawLine(x, mid - _compareMax[i] * amp, x, mid - _compareMin[i] * amp, red, 1.1f);
                        ds.DrawLine(x, diffMid - (_compareMax[i] - _peakMax[i]) * diffAmp,
                            x, diffMid - (_compareMin[i] - _peakMin[i]) * diffAmp, red, 1f);
                    }
                }
            }
            if (_host.State?["marks"] is JsonArray marks)
                foreach (JsonNode? m in marks)
                {
                    double start = m?["start"]?.GetValue<double>() ?? 0, end = m?["end"]?.GetValue<double>() ?? start;
                    float x1 = Gutter + (float)((start / Math.Max(0.01, _duration) - _pan) * _zoom * contentWidth);
                    float x2 = Gutter + (float)((end / Math.Max(0.01, _duration) - _pan) * _zoom * contentWidth);
                    if (x2 < 0 || x1 > w) continue;
                    ds.FillRectangle(Math.Max(0, x1), 46, Math.Max(2, Math.Min(w, x2) - Math.Max(0, x1)), Math.Max(1, h - 54), D2DColor.FromArgb(24, 210, 64, 68));
                    ds.DrawLine(x1, 44, x1, h - 8, red, 1);
                }
            if (_host.State?["shown_suggestions"] is JsonArray suggestions)
            {
                D2DColor amber = D2DColor.FromArgb(220, 214, 145, 24);
                D2DColor amberFill = D2DColor.FromArgb(36, 214, 145, 24);
                foreach (JsonNode? sg in suggestions)
                {
                    double start = sg?["start"]?.GetValue<double>() ?? 0, end = sg?["end"]?.GetValue<double>() ?? start;
                    float x1 = Gutter + (float)((start / Math.Max(0.01, _duration) - _pan) * _zoom * contentWidth);
                    float x2 = Gutter + (float)((end / Math.Max(0.01, _duration) - _pan) * _zoom * contentWidth);
                    if (x2 < 0 || x1 > w) continue;
                    ds.FillRectangle(Math.Max(Gutter, x1), 46, Math.Max(2, Math.Min(w, x2) - Math.Max(Gutter, x1)), Math.Max(1, h - 54), amberFill);
                    ds.DrawLine(x1, 44, x1, h - 8, amber, 1.5f);
                }
            }
            if (_dragging)
            {
                float x1 = XAt(_dragStart, w), x2 = XAt(_dragEnd, w);
                ds.FillRectangle(Math.Min(x1, x2), 48, Math.Abs(x2 - x1), Math.Max(1, h - 56), D2DColor.FromArgb(35, 58, 126, 210));
            }
            float playX = XAt(_time, w);
            ds.DrawLine(playX, 42, playX, h - 4, ink, 2);
            ds.DrawCircle(playX, 42, 4, ink, 2);
            if (traceDraw) App.Trace("TimelineCanvas.DrawTimeline:ok");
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
        _dragging = true; _dragStart = TimeAt(e.GetCurrentPoint(_canvas).Position.X, (float)_canvas.ActualWidth); _dragEnd = _dragStart;
        _canvas.CapturePointer(e.Pointer); _canvas.Invalidate();
    }
    private void TimelineMoved(object sender, PointerRoutedEventArgs e)
    {
        if (!_dragging || _canvas is null) return;
        _dragEnd = TimeAt(e.GetCurrentPoint(_canvas).Position.X, (float)_canvas.ActualWidth); _canvas.Invalidate();
    }
    private async void TimelineReleased(object sender, PointerRoutedEventArgs e)
    {
        try
        {
            if (!_dragging || _canvas is null) return;
            _dragEnd = TimeAt(e.GetCurrentPoint(_canvas).Position.X, (float)_canvas.ActualWidth); _dragging = false;
            _canvas.ReleasePointerCapture(e.Pointer); _canvas.Invalidate();
            await _host.Safe(async () =>
            {
                if (Math.Abs(_dragEnd - _dragStart) > 0.08)
                {
                    if (_host.IsEasy) _host.SelectMark(_core.MarkRange(Math.Min(_dragStart, _dragEnd), Math.Max(_dragStart, _dragEnd)));
                    else _core.SongSetSelection(Math.Min(_dragStart, _dragEnd), Math.Max(_dragStart, _dragEnd));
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
