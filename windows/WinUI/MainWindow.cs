using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using AfterTake.Core;
using Microsoft.Graphics.Canvas;
using Microsoft.Graphics.Canvas.UI.Xaml;
using Microsoft.UI;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Input;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage.Pickers;
using WinRT.Interop;
using D2DColor = Windows.UI.Color;

namespace AfterTake;

public sealed partial class MainWindow : Window, IDisposable
{
    private const float Gutter = 196;
    private readonly AfterTakeCoreClient _core;
    private readonly Grid _root = new();
    private DispatcherQueueTimer? _timer;
    private JsonObject? _state;
    private string? _projectDir;
    private int _projectVersion;
    private bool _refreshInFlight, _refreshPending;
    private bool _blockingCommand;
    private string? _selectedMark;
    private bool _easy;
    private bool _disposed;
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
    private bool _tileLoading, _spectrumDark, _computingSpectrum;
    private int _spectrumVersion;
    private CanvasControl? _timeline;
    private TextBlock? _timeLabel;
    private TextBlock? _slotLabel;
    private TextBlock? _statusLabel;
    private TextBlock? _progressLabel;
    private ProgressBar? _progressBar;
    private Button? _cancelButton;
    private Button? _playButton;
    private Border? _meterL;
    private Border? _meterR;
    private Slider? _scroll;
    private string _status = "AfterTake";
    private string _progress = "";
    private bool _engineBusy;
    private long? _engineJob;
    private Action<JsonObject>? _retakeDone;
    private HashSet<string>? _projectsBeforeImport;

    public MainWindow(AfterTakeCoreClient core)
    {
        _core = core;
        Title = "AfterTake";
        Content = _root;
        _root.Background = Brush("AfterTakeCanvasBrush", 255, 255, 255);
        _root.RequestedTheme = ElementTheme.Light;
        SetWindowIcon();
        try { AppWindow.Resize(new Windows.Graphics.SizeInt32(1440, 900)); } catch { }
        ShowLibrary();
        _timer = DispatcherQueue.CreateTimer();
        _timer.Interval = TimeSpan.FromMilliseconds(16);
        _timer.Tick += OnTick;
        _timer.Start();
        _root.AddHandler(UIElement.KeyDownEvent, new KeyEventHandler(OnKeyDown), true);
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _timer?.Stop();
        _timer = null;
        DetachTimeline();
        ClearSpectrum();
    }

    public void ShowError(string message) => _ = Alert("AfterTake", message);

    private void SetWindowIcon()
    {
        try
        {
            string icon = Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.ico");
            if (!File.Exists(icon)) return;
            IntPtr hwnd = WindowNative.GetWindowHandle(this);
            AppWindow.GetFromWindowId(Win32Interop.GetWindowIdFromWindow(hwnd)).SetIcon(icon);
        }
        catch { }
    }

    private async void OnTick(DispatcherQueueTimer sender, object args)
    {
        if (_disposed || _blockingCommand) return;
        if (_core.TrySnapshot(out TransportSnapshot snap))
        {
            bool redraw = snap.IsPlaying || _time != snap.Time || _duration != snap.Duration;
            _time = snap.Time;
            _duration = snap.Duration;
            if (_timeLabel is not null) _timeLabel.Text = $"{Time(_time)} / {Time(_duration)}";
            if (_playButton is not null) _playButton.Content = snap.IsPlaying ? "Ⅱ" : "▶";
            if (_slotLabel is not null) _slotLabel.Text = Strings.Render(_state?["audio"]?["active_label"]) ?? $"{T("원본", "원본")} · {snap.ActiveSlot}";
            SetMeter(_meterL, snap.LevelL);
            SetMeter(_meterR, snap.LevelR);
            if (redraw) _timeline?.Invalidate();
        }
        bool refresh = false;
        foreach (JsonObject ev in _core.PollEvents())
        {
            string type = ev["type"]?.GetValue<string>() ?? "";
            if (type == "engine_progress")
            {
                if (_engineJob is long active && ev["job"]?.GetValue<long>() != active) continue;
                _progress = ev["line"]?.GetValue<string>() ?? "";
                _engineBusy = true;
                _engineJob = ev["job"]?.GetValue<long>() ?? _engineJob;
                if (_progressLabel is not null) _progressLabel.Text = _progress;
                if (_progressBar is not null)
                {
                    Match percent = Regex.Match(_progress, @"(?<value>\d+(?:\.\d+)?)%");
                    if (percent.Success && double.TryParse(percent.Groups["value"].Value, CultureInfo.InvariantCulture, out double value))
                    { _progressBar.IsIndeterminate = false; _progressBar.Value = Math.Clamp(value, 0, 100); }
                    else _progressBar.IsIndeterminate = true;
                    _progressBar.Visibility = Visibility.Visible;
                }
                if (_cancelButton is not null) _cancelButton.Visibility = _engineJob is null ? Visibility.Collapsed : Visibility.Visible;
            }
            else if (type == "engine_done")
            {
                bool active = _engineJob is null || ev["job"]?.GetValue<long>() == _engineJob;
                if (active)
                {
                    _engineBusy = false;
                    _engineJob = null;
                    _progress = ev["ok"]?.GetValue<bool>() == true ? "작업이 끝났어요" : ev["error"]?.ToJsonString() ?? "작업을 마치지 못했어요";
                    if (_progressLabel is not null) _progressLabel.Text = _progress;
                    if (_progressBar is not null) _progressBar.Visibility = Visibility.Collapsed;
                    if (_cancelButton is not null) _cancelButton.Visibility = Visibility.Collapsed;
                }
                if (ev["app"]?.GetValue<string>() == "retake") _retakeDone?.Invoke(ev);
                if (active && _projectDir is null && ev["ok"]?.GetValue<bool>() == true)
                {
                    if (_projectsBeforeImport is not null) await OpenImportedProjectAsync();
                    else RefreshLibrary();
                }
                refresh = true;
            }
            else if (type is "files_changed" or "link_changed" or "mobile_ops_applied") refresh = true;
        }
        if (refresh) await RefreshStateAsync();
    }

    private void DetachTimeline()
    {
        _dragging = false;
        if (_timeline is null) return;
        _timeline.Draw -= DrawTimeline;
        _timeline.PointerPressed -= TimelinePressed;
        _timeline.PointerMoved -= TimelineMoved;
        _timeline.PointerReleased -= TimelineReleased;
        _timeline.PointerWheelChanged -= TimelineWheel;
        _timeline.RemoveFromVisualTree();
        _timeline = null;
    }

    private void ClearSpectrum()
    {
        _spectrumVersion++;
        _computingSpectrum = false;
        _spectrum = null;
        foreach (var bitmap in _spectrumTiles.Values) bitmap.Dispose();
        _spectrumTiles.Clear();
        _timeline?.Invalidate();
    }

    private void ShowLibrary()
    {
        _projectDir = null;
        DetachTimeline();
        ClearSpectrum();
        _root.Children.Clear();
        var page = new Grid { RowSpacing = 22, Background = Brush("AfterTakeCanvasBrush", 255, 255, 255) };
        page.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        page.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        page.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        var top = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, VerticalAlignment = VerticalAlignment.Center };
        top.Children.Add(new TextBlock { Text = "AfterTake", FontSize = 30, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, Margin = new Thickness(0, 0, 20, 0) });
        top.Children.Add(Button(T("곡 가져오기…", "곡 가져오기…"), ImportFileAsync));
        top.Children.Add(Button(T("폴더 열기…", "폴더 열기…"), PickProjectAsync));
        top.Children.Add(Button(T("AfterTake Link", "AfterTake Link"), ShowLinkAsync));
        top.Children.Add(Button("New Beat", CreateBeatAsync));
        top.Children.Add(Button(T("이용 안내 · 고지", "이용 안내 · 고지"), ShowNoticesAsync));
        page.Children.Add(top);
        var intro = new TextBlock { Text = T("곡을 골라 작업을 이어가세요.", "곡을 골라 작업을 이어가세요."), FontSize = 17, Foreground = Brush("AfterTakeSubBrush", 105, 105, 110) };
        Grid.SetRow(intro, 1); page.Children.Add(intro);
        var list = new StackPanel { Spacing = 8 };
        var scroll = new ScrollViewer { Content = list, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        Grid.SetRow(scroll, 2); page.Children.Add(scroll);
        _root.Children.Add(new Border { Padding = new Thickness(44), Child = page, Background = Brush("AfterTakeCanvasBrush", 255, 255, 255) });
        LoadLibraryItems(list);
    }

    private string ProjectsPath => Environment.GetEnvironmentVariable("AFTERTAKE_PROJECTS") is { Length: > 0 } custom
        ? custom : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "AfterTake", "Projects");

    private void LoadLibraryItems(Panel list)
    {
        list.Children.Clear();
        string dir = ProjectsPath;
        try
        {
            if (Directory.Exists(dir))
            {
                foreach (string project in Directory.EnumerateDirectories(dir).OrderByDescending(Directory.GetLastWriteTimeUtc))
                {
                    string captured = project;
                    list.Children.Add(Button(ProjectLabel(project), () => OpenProjectAsync(captured)));
                }
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { _status = e.Message; }
        if (list.Children.Count == 0)
            list.Children.Add(new TextBlock { Text = T("아직 곡이 없어요. 곡을 가져오거나 폴더를 열어 주세요.", "아직 곡이 없어요. 곡을 가져오거나 폴더를 열어 주세요."), Margin = new Thickness(0, 14, 0, 0), Foreground = Brush("AfterTakeSubBrush", 105, 105, 110) });
    }

    private void RefreshLibrary()
    {
        if (_projectDir is not null) return;
        ShowLibrary();
    }

    private async Task PickProjectAsync()
    {
        var picker = new FolderPicker(); picker.FileTypeFilter.Add("*");
        InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(this));
        var folder = await picker.PickSingleFolderAsync();
        if (folder is not null) await OpenProjectAsync(folder.Path);
    }

    private async Task ImportFileAsync()
    {
        var picker = new FileOpenPicker();
        foreach (string ext in new[] { ".wav", ".mp3", ".flac", ".m4a", ".zip" }) picker.FileTypeFilter.Add(ext);
        InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(this));
        var file = await picker.PickSingleFileAsync();
        if (file is null) return;
        _projectsBeforeImport = ExistingProjects();
        _progress = "곡을 가져오는 중이에요"; _engineBusy = true;
        var job = _core.Command(new { type = "RunEngine", args = new[] { "import", file.Path } });
        _engineJob = job["job"]?.GetValue<long>();
        ShowLibrary();
    }

    private HashSet<string> ExistingProjects()
    {
        try { return Directory.Exists(ProjectsPath) ? Directory.EnumerateDirectories(ProjectsPath).ToHashSet(StringComparer.OrdinalIgnoreCase) : new(StringComparer.OrdinalIgnoreCase); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return new(StringComparer.OrdinalIgnoreCase); }
    }

    private async Task OpenImportedProjectAsync()
    {
        HashSet<string> before = _projectsBeforeImport ?? new(StringComparer.OrdinalIgnoreCase);
        _projectsBeforeImport = null;
        try
        {
            string? imported = Directory.EnumerateDirectories(ProjectsPath)
                .Where(path => !before.Contains(path)).OrderByDescending(Directory.GetLastWriteTimeUtc).FirstOrDefault();
            if (imported is not null) await OpenProjectAsync(imported);
            else ShowLibrary();
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { _status = e.Message; ShowLibrary(); }
    }

    private async Task OpenProjectAsync(string folder)
    {
        await Safe(async () =>
        {
            await _core.CommandAsync(new { type = "OpenProject", dir = folder });
            _projectVersion++;
            ClearSpectrum();
            _pan = 0; _zoom = 1;
            _projectDir = folder;
            string projectFile = Path.Combine(folder, "project.json");
            if (File.Exists(projectFile))
            {
                using JsonDocument doc = JsonDocument.Parse(await File.ReadAllTextAsync(projectFile));
                string? kind = doc.RootElement.TryGetProperty("kind", out JsonElement projectKind) ? projectKind.GetString() : null;
                if (kind == "beat")
                {
                    _peakMin = []; _peakMax = []; _compareMin = []; _compareMax = []; _compareSlot = null;
                    _beatSectionId = null; _beatPatternBar = 0; _beatLooping = false; _beatMetronome = false;
                    _state = _core.GetBeatState();
                    ShowBeatWorkbench();
                    return;
                }
                if (doc.RootElement.TryGetProperty("audio", out JsonElement audio) && audio.ValueKind == JsonValueKind.String)
                    await _core.CommandAsync(new { type = "LoadAudioSlot", slot = 0, path = audio.GetString() });
            }
            JsonObject peaks = await _core.CommandAsync(new { type = "ComputePeaks", slot = 0 });
            int blocks = peaks["blocks"]?.GetValue<int>() ?? 0;
            _peakMin = new float[blocks]; _peakMax = new float[blocks];
            if (blocks > 0) _core.CopyPeaks(0, 0, _peakMin, _peakMax);
            _compareSlot = null; _compareMin = []; _compareMax = [];
            _state = await _core.GetAppStateAsync();
            _easy = _state["easy"]?.GetValue<bool>() ?? _easy;
            ShowWorkbench();
        });
    }

    private async Task CloseProjectAsync()
    {
        await Safe(async () =>
        {
            await _core.CommandAsync(new { type = "CloseProject" });
            _projectDir = null; _state = null; _peakMin = []; _peakMax = [];
            _beatSectionId = null; _beatPatternBar = 0; _beatLooping = false; _beatMetronome = false;
            _projectVersion++;
            ShowLibrary();
        });
    }

    private async Task RefreshStateAsync()
    {
        if (_projectDir is null || _disposed) return;
        if (_refreshInFlight) { _refreshPending = true; return; }
        _refreshInFlight = true;
        try
        {
            do
            {
                _refreshPending = false;
                int version = _projectVersion;
                try
                {
                    bool beat = IsBeatProject;
                    JsonObject state = beat ? await _core.CommandAsync(new { type = "GetBeatState" }) : await _core.GetAppStateAsync();
                    if (_disposed || version != _projectVersion) continue;
                    _state = state;
                    if (beat) { if (!_refreshPending) ShowBeatWorkbench(); continue; }
                    _easy = state["easy"]?.GetValue<bool>() ?? _easy;
                    _selectedMark = state["selected_mark"]?.GetValue<string>();
                    await LoadComparisonPeaksAsync(version);
                    if (!_disposed && version == _projectVersion && !_refreshPending) ShowWorkbench();
                }
                catch (CoreException e) { _status = e.Message; }
            } while (_refreshPending && !_disposed && _projectDir is not null);
        }
        finally { _refreshInFlight = false; }
    }

    private async Task LoadComparisonPeaksAsync(int version)
    {
        string? candidateId = _state?["open_mark"]?["compare_fix"]?.GetValue<string>();
        if (candidateId is null) { _compareSlot = null; _compareMin = []; _compareMax = []; return; }
        JsonArray? rows = _state?["open_mark"]?["rows"] as JsonArray;
        JsonObject? candidate = rows?.SelectMany(r => (r?["members"] as JsonArray)?.OfType<JsonObject>() ?? [])
            .FirstOrDefault(c => c["id"]?.GetValue<string>() == candidateId);
        int? slot = candidate?["slot"]?.GetValue<int>();
        if (slot is null || slot == 0 || slot == _compareSlot) return;
        try
        {
            JsonObject info = await _core.CommandAsync(new { type = "ComputePeaks", slot });
            if (_disposed || version != _projectVersion) return;
            int blocks = info["blocks"]?.GetValue<int>() ?? 0;
            var min = new float[blocks]; var max = new float[blocks];
            if (blocks > 0 && _core.CopyPeaks(slot.Value, 0, min, max) == blocks)
            { _compareSlot = slot; _compareMin = min; _compareMax = max; }
        }
        catch (CoreException) { if (version == _projectVersion) { _compareSlot = null; _compareMin = []; _compareMax = []; } }
    }

    private void ShowWorkbench()
    {
        DetachTimeline();
        _root.Children.Clear();
        var layout = new Grid { RowSpacing = 1, Background = Brush("AfterTakeHairlineBrush", 225, 225, 229) };
        layout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        layout.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        layout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        layout.Children.Add(BuildTransportBar());
        var body = new Grid { ColumnSpacing = 1, Background = Brush("AfterTakeHairlineBrush", 225, 225, 229) };
        body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(320) });
        _timeline = new CanvasControl { MinHeight = 400, Background = Brush("AfterTakeCanvasBrush", 255, 255, 255) };
        _timeline.Draw += DrawTimeline;
        _timeline.PointerPressed += TimelinePressed;
        _timeline.PointerMoved += TimelineMoved;
        _timeline.PointerReleased += TimelineReleased;
        _timeline.PointerWheelChanged += TimelineWheel;
        body.Children.Add(_timeline);
        var sidePanel = BuildSidePanel();
        Grid.SetColumn(sidePanel, 1); body.Children.Add(sidePanel);
        Grid.SetRow(body, 1); layout.Children.Add(body);
        var footer = BuildFooter(); Grid.SetRow(footer, 2); layout.Children.Add(footer);
        _root.Children.Add(layout);
        // Marker and overview folds have independent preferences. A marker change can
        // reveal the lane without a click on the spectrum toggle.
        if (_state?["folds"]?["show_spectrum"]?.GetValue<bool>() == true)
        {
            if (_spectrum is null && !_computingSpectrum) _ = ComputeSpectrumAsync();
        }
        else if (_spectrum is not null || _computingSpectrum) ClearSpectrum();
    }

    private async Task ComputeSpectrumAsync()
    {
        _computingSpectrum = true;
        int version = _spectrumVersion;
        try
        {
            JsonObject result = await _core.CommandAsync(new { type = "ComputeSpectrogram", slot = 0 });
            if (_disposed || version != _spectrumVersion) return;
            _spectrum = SpectrogramLayout.From(result);
            _timeline?.Invalidate();
        }
        catch (Exception e) when (e is CoreException or InvalidOperationException or JsonException)
        {
            if (!_disposed && version == _spectrumVersion && _statusLabel is not null)
                _statusLabel.Text = _status = e.Message;
        }
        finally { if (version == _spectrumVersion) _computingSpectrum = false; }
    }

    private FrameworkElement BuildTransportBar()
    {
        var panel = new StackPanel { Spacing = 8, Padding = new Thickness(18, 12, 18, 12), Background = Brush("AfterTakeSurfaceBrush", 255, 255, 255) };
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
        row.Children.Add(Button(T("‹ 곡 목록", "‹ 곡 목록"), CloseProjectAsync));
        row.Children.Add(new TextBlock { Text = Strings.Render(_state?["project"]?["title"]) ?? Path.GetFileName(_projectDir), FontSize = 18, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(8, 0, 14, 0) });
        row.Children.Add(Button(_easy ? "자세히 고치기" : "쉽게 다듬기", async () => { _easy = !_easy; _core.SetSongEasy(_easy); await RefreshStateAsync(); }));
        row.Children.Add(Button("|<", async () => { _core.SongSeek(0); await Task.CompletedTask; }));
        _playButton = Button("▶", async () => { _core.SongTogglePlay(); await Task.CompletedTask; }); row.Children.Add(_playButton);
        _timeLabel = new TextBlock { Text = "00:00 / 00:00", FontFamily = new Microsoft.UI.Xaml.Media.FontFamily("Consolas"), VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(5, 0, 5, 0) }; row.Children.Add(_timeLabel);
        _slotLabel = new TextBlock { Text = "원본", VerticalAlignment = VerticalAlignment.Center, Foreground = Brush("AfterTakeSubBrush", 105, 105, 110) }; row.Children.Add(_slotLabel);
        row.Children.Add(Button("구간 반복", async () => { _core.SongSetLooping(!_core.TrySnapshot(out var s) || !s.IsLooping); await Task.CompletedTask; }));
        row.Children.Add(new TextBlock { Text = "L", VerticalAlignment = VerticalAlignment.Center }); _meterL = Meter(); row.Children.Add(_meterL);
        row.Children.Add(new TextBlock { Text = "R", VerticalAlignment = VerticalAlignment.Center }); _meterR = Meter(); row.Children.Add(_meterR);
        var speed = new ComboBox { Width = 82, ItemsSource = new[] { "0.25x", "0.5x", "0.75x", "1x" }, SelectedIndex = 3 };
        speed.SelectionChanged += (_, _) => _core.Command(new { type = "SetSpeed", rate = new[] { 0.25, 0.5, 0.75, 1.0 }[Math.Clamp(speed.SelectedIndex, 0, 3)] }); row.Children.Add(speed);
        row.Children.Add(Button("음량 맞춤", async () => { bool on = !_core.TrySnapshot(out var snap) || !snap.IsLoudnessMatched; _core.Command(new { type = "SetLoudnessMatch", on }); await Task.CompletedTask; }));
        row.Children.Add(Button("곡 점검", async () => { var job = _core.Command(new { type = "RunCheckup" }); _engineJob = job["job"]?.GetValue<long>() ?? _engineJob; await Task.CompletedTask; }));
        row.Children.Add(Button("스템 분리", SeparateStemsAsync));
        row.Children.Add(Button("외부 스템 가져오기", ImportExternalStemsAsync));
        if (StemSummaryBadge() is string stemBadge)
            row.Children.Add(new Border
            {
                Padding = new Thickness(8, 4, 8, 4),
                CornerRadius = new CornerRadius(5),
                Background = Brush("AfterTakeSurfaceBrush", 242, 242, 246),
                VerticalAlignment = VerticalAlignment.Center,
                Child = new TextBlock { Text = stemBadge, FontSize = 12, Foreground = Brush("AfterTakeSubBrush", 105, 105, 110) },
            });
        row.Children.Add(Button("발매 전 점검표", ShowChecklistAsync));
        row.Children.Add(Button("완성본 만들기", MasterAsync));
        row.Children.Add(Button("Link", ShowLinkAsync));
        row.Children.Add(Button(T("이용 안내 · 고지", "이용 안내 · 고지"), ShowNoticesAsync));
        if (_state?["stems"]?["can_restore_backup"]?.GetValue<bool>() == true)
            row.Children.Add(Button("이전 스템 복원", async () => { _core.RestoreStemsBackup(); await RefreshStateAsync(); }));
        if (_state?["master"] is JsonObject master && master["loaded"]?.GetValue<bool>() == true)
            row.Children.Add(Button("완성본 듣기", async () => { _core.ListenMaster(); await Task.CompletedTask; }));
        if (_state?["codec"] is JsonArray codecs)
            foreach (JsonNode? codec in codecs)
                if (codec?["ready"]?.GetValue<bool>() == true && codec["preset"]?.GetValue<string>() is string preset)
                    row.Children.Add(Button(Strings.Render(codec["name"]) ?? preset, async () => { _core.ListenCodec(preset); await Task.CompletedTask; }));
        panel.Children.Add(row);
        var options = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        options.Children.Add(Button("스펙트로그램", async () =>
        {
            bool on = _state?["folds"]?["show_spectrum"]?.GetValue<bool>() != true;
            _core.SetShowSpectrum(on);
            if (!on) ClearSpectrum();
            await RefreshStateAsync();
        }));
        options.Children.Add(Button("테이크 접기 / 펼치기", async () => { _core.ToggleTakesFold(); await RefreshStateAsync(); }));
        options.Children.Add(Button("스템 표시", async () => { bool on = _state?["folds"]?["show_stems"]?.GetValue<bool>() != true; _core.SetShowStems(on); await RefreshStateAsync(); }));
        if (_state?["folds"]?["has_notes"]?.GetValue<bool>() == true)
        {
            bool notesShown = _state?["folds"]?["notes_shown"]?.GetValue<bool>() == true;
            options.Children.Add(Button(notesShown ? "음표 숨기기" : "음표 표시", async () => { _core.SetNotesShown(!notesShown); await RefreshStateAsync(); }));
        }
        options.Children.Add(new TextBlock { Text = "가로 확대 / 이동", VerticalAlignment = VerticalAlignment.Center });
        _scroll = new Slider { Minimum = 0, Maximum = 100, Value = _zoom > 1 ? _pan * 100 / (1 - 1 / _zoom) : 0, Width = 220 };
        _scroll.ValueChanged += (_, e) => { _pan = e.NewValue / 100d * Math.Max(0, 1 - 1 / _zoom); _timeline?.Invalidate(); };
        options.Children.Add(_scroll); panel.Children.Add(options);
        Grid.SetRow(panel, 0);
        return panel;
    }

    private FrameworkElement BuildSidePanel()
    {
        var panel = new StackPanel { Padding = new Thickness(16), Spacing = 9, Background = Brush("AfterTakeSurfaceBrush", 255, 255, 255) };
        var modes = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        modes.Children.Add(Button("쉽게 다듬기", async () => { _easy = true; _core.SetSongEasy(true); await RefreshStateAsync(); }));
        modes.Children.Add(Button("자세히 고치기", async () => { _easy = false; _core.SetSongEasy(false); await RefreshStateAsync(); }));
        panel.Children.Add(modes);
        panel.Children.Add(new TextBlock { Text = _easy ? "확인할 곳" : "마커", FontSize = 20, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });
        if (!_easy)
        {
            JsonObject? counts = _state?["counts"] as JsonObject;
            if (counts is not null) panel.Children.Add(new TextBlock { Text = counts.ToJsonString(), TextWrapping = TextWrapping.Wrap, Foreground = Brush("AfterTakeSubBrush", 105, 105, 110) });
            panel.Children.Add(Button("다음 고를 곳", async () => { _selectedMark = _core.OpenNextToChoose(); await RefreshStateAsync(); }));
            panel.Children.Add(Button("+ 마커 추가", async () => { _selectedMark = _core.AddMark(); await RefreshStateAsync(); }));
        }
        var marks = _state?["marks"] as JsonArray;
        if (marks is not null)
        {
            foreach (JsonNode? node in marks)
            {
                if (node is not JsonObject mark || mark["id"]?.GetValue<string>() is not string id) continue;
                string label = $"{Time(mark["start"]?.GetValue<double>() ?? 0)}  {Strings.Render(mark["place"]) ?? Strings.Render(mark["name"]) ?? "마커"}";
                panel.Children.Add(Button(label, async () => { _selectedMark = await _core.SelectMarkAsync(id); await RefreshStateAsync(); }));
            }
        }
        JsonArray? easyPlaces = _state?["easy_places"] as JsonArray;
        if (_easy && easyPlaces is not null)
        {
            foreach (JsonNode? place in easyPlaces)
            {
                if (place is not JsonObject item) continue;
                string? markId = item["mark_id"]?.GetValue<string>();
                string? findingId = item["finding_id"]?.GetValue<string>();
                string label = Strings.Render(item["label"]) ?? Strings.Render(item["title"]) ?? markId ?? findingId ?? "확인할 곳";
                panel.Children.Add(Button(label, async () =>
                {
                    if (markId is not null) { _selectedMark = markId; _core.EasyOpen(markId); }
                    else if (findingId is not null) _selectedMark = _core.EasyAccept(findingId);
                    await RefreshStateAsync();
                }));
            }
        }
        JsonObject? selected = marks?.OfType<JsonObject>().FirstOrDefault(m => m["id"]?.GetValue<string>() == _selectedMark);
        if (selected is not null)
        {
            panel.Children.Add(new Border { Height = 1, Background = Brush("AfterTakeHairlineBrush", 225, 225, 229), Margin = new Thickness(0, 4, 0, 4) });
            panel.Children.Add(new TextBlock { Text = Strings.Render(selected["place"]) ?? Strings.Render(selected["name"]) ?? "선택한 마커", FontSize = 17, TextWrapping = TextWrapping.Wrap });
            panel.Children.Add(Button(T("직접 다시 부르기…", "직접 다시 부르기…"), () => ShowVocalRetakeAsync(_selectedMark!, selected)));
            if (_easy)
            {
                if (_state?["easy_sounds"] is JsonArray sounds)
                    foreach (JsonNode? soundNode in sounds)
                    {
                        if (soundNode is not JsonObject soundInfo || soundInfo["raw"]?.GetValue<string>() is not string sound) continue;
                        string title = Strings.Render(soundInfo["label"]) ?? sound;
                        panel.Children.Add(Button(title, async () => { _core.EasyFix(_selectedMark!, sound); await RefreshStateAsync(); }));
                    }
                var level = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
                foreach ((string code, string title) in new[] { ("soft", "약하게"), ("normal", "보통"), ("hard", "강하게") })
                    level.Children.Add(Button(title, async () => { _core.SetEasyLevel(_selectedMark!, code); await RefreshStateAsync(); }));
                panel.Children.Add(level);
                panel.Children.Add(Button("A / B", async () => { _core.ToggleAB(); await Task.CompletedTask; }));
                panel.Children.Add(Button("차이 듣기", async () => { _core.ToggleRemoved(); await Task.CompletedTask; }));
                panel.Children.Add(Button("고치기 적용", async () => { string? candidate = _state?["open_mark"]?["card_candidate"]?.GetValue<string>(); _core.Choose(candidate, _selectedMark); await RefreshStateAsync(); }));
                panel.Children.Add(Button("원본 유지", async () => { _core.KeepOriginal(_selectedMark); await RefreshStateAsync(); }));
                var nudge = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
                nudge.Children.Add(Button("← 조금", async () => { _core.EasyNudge(_selectedMark!, true); await RefreshStateAsync(); }));
                nudge.Children.Add(Button("조금 →", async () => { _core.EasyNudge(_selectedMark!, false); await RefreshStateAsync(); })); panel.Children.Add(nudge);
                panel.Children.Add(Button("마커 삭제", async () => { _core.DeleteMark(_selectedMark!); await RefreshStateAsync(); }));
                panel.Children.Add(Button("삭제 취소", async () => { _core.UndoDelete(); await RefreshStateAsync(); }));
            }
            else
            {
                var kind = new ComboBox { ItemsSource = new[] { "noise", "beat", "melody", "ending", "other" }, SelectedItem = selected["kind"]?.GetValue<string>() ?? "noise" };
                kind.SelectionChanged += (_, _) => { if (kind.SelectedItem is string v) _core.SetKind(_selectedMark!, v); }; panel.Children.Add(kind);
                var note = new TextBox { Text = Strings.Render(selected["note"]) ?? "", PlaceholderText = "메모" };
                note.LostFocus += (_, _) => _core.SetNote(_selectedMark!, note.Text); panel.Children.Add(note);
                if (_state?["open_mark"]?["rows"] is JsonArray fixRows)
                {
                    int digit = 0;
                    foreach (JsonNode? rowNode in fixRows)
                    {
                        if (rowNode?["members"] is not JsonArray members) continue;
                        foreach (JsonNode? fixNode in members)
                        {
                            if (fixNode is not JsonObject fix) continue;
                            string? candidate = fix["id"]?.GetValue<string>();
                            if (candidate is null) continue;
                            string label = $"{digit % 10} · {Strings.Render(fix["title"]) ?? Strings.Render(fix["label"]) ?? candidate}";
                            var fixActions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 3 };
                            fixActions.Children.Add(Button(label, async () => { await _core.ListenToAsync(candidate, _selectedMark); _core.Choose(candidate, _selectedMark); await RefreshStateAsync(); }));
                            fixActions.Children.Add(Button("보관", async () => { _core.Archive(new[] { candidate }); await RefreshStateAsync(); }));
                            panel.Children.Add(fixActions); digit++;
                        }
                    }
                }
                panel.Children.Add(Button("A / B", async () => { _core.ToggleAB(); await Task.CompletedTask; }));
                panel.Children.Add(Button("원본 유지", async () => { _core.KeepOriginal(_selectedMark); await RefreshStateAsync(); }));
                foreach (string card in new[] { "declick", "tonal", "attenuate", "denoise", "deess", "deshimmer", "eq", "pitch" })
                {
                    JsonObject? existing = (_state?["open_mark"]?["cards"] as JsonArray)?.OfType<JsonObject>().FirstOrDefault(c => c["kind"]?.GetValue<string>() == card);
                    bool turnOn = existing?["on"]?.GetValue<bool>() != true;
                    panel.Children.Add(Button($"{card} 도구 · {(turnOn ? "켜기" : "끄기")}", async () =>
                    {
                        _core.SetCard(_selectedMark!, card, on: turnOn,
                            amount: existing?["amount"]?.GetValue<double>(), cents: existing?["cents"]?.GetValue<double>(),
                            shiftMs: existing?["shift_ms"]?.GetValue<double>(), formant: existing?["formant"]?.GetValue<bool>());
                        await RefreshStateAsync();
                    }));
                }
                JsonObject? pitchCard = (_state?["open_mark"]?["cards"] as JsonArray)?.OfType<JsonObject>().FirstOrDefault(c => c["kind"]?.GetValue<string>() == "pitch");
                panel.Children.Add(new TextBlock { Text = "음정 / 박자 (보컬·단선율)", FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, Margin = new Thickness(0, 6, 0, 0) });
                var centsBox = new NumberBox
                {
                    Header = "음정 (센트)",
                    Minimum = -200,
                    Maximum = 200,
                    SmallChange = 5,
                    Width = 120,
                    SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact,
                    Value = pitchCard?["cents"]?.GetValue<double>() ?? 0,
                };
                var shiftBox = new NumberBox
                {
                    Header = "박자 이동 (ms)",
                    Minimum = -120,
                    Maximum = 120,
                    SmallChange = 5,
                    Width = 120,
                    SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact,
                    Value = pitchCard?["shift_ms"]?.GetValue<double>() ?? 0,
                };
                var pitchRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
                pitchRow.Children.Add(centsBox);
                pitchRow.Children.Add(shiftBox);
                panel.Children.Add(pitchRow);
                var formantCheck = new CheckBox { Content = "음색 유지 (포먼트)", IsChecked = pitchCard?["formant"]?.GetValue<bool>() ?? true };
                panel.Children.Add(formantCheck);
                panel.Children.Add(Button("음정·박자 적용", async () =>
                {
                    double cents = double.IsNaN(centsBox.Value) ? 0 : Math.Clamp(centsBox.Value, -200, 200);
                    double shiftMs = double.IsNaN(shiftBox.Value) ? 0 : Math.Clamp(shiftBox.Value, -120, 120);
                    _core.SetCard(_selectedMark!, "pitch", on: true, cents: cents, shiftMs: shiftMs, formant: formantCheck.IsChecked == true);
                    await RefreshStateAsync();
                }));
                JsonObject? openMark = _state?["open_mark"] as JsonObject;
                string? harmonics = openMark?["harmonics"]?.GetValue<string>();
                bool partialsAvailable = openMark?["partials_available"]?.GetValue<bool>() == true;
                var harmRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
                harmRow.Children.Add(Button(harmonics is null ? "배음: 전체 (선택)" : "배음: 전체", async () => { _core.SetHarmonics(_selectedMark!, null); await RefreshStateAsync(); }));
                var partialsBtn = Button(harmonics == "partials" ? "배음만 (선택)" : "배음만", async () => { _core.SetHarmonics(_selectedMark!, "partials"); await RefreshStateAsync(); });
                partialsBtn.IsEnabled = partialsAvailable || harmonics == "partials";
                harmRow.Children.Add(partialsBtn);
                harmRow.Children.Add(Button(harmonics == "gaps" ? "배음 사이만 (선택)" : "배음 사이만", async () => { _core.SetHarmonics(_selectedMark!, "gaps"); await RefreshStateAsync(); }));
                panel.Children.Add(harmRow);

                JsonObject? attCard = (openMark?["cards"] as JsonArray)?.OfType<JsonObject>().FirstOrDefault(c => c["kind"]?.GetValue<string>() == "attenuate");
                string currentRef = attCard?["ref"]?.GetValue<string>() ?? "near";
                var refRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
                refRow.Children.Add(Button(currentRef == "near" ? "기준: 앞뒤 (선택)" : "기준: 앞뒤", async () => { _core.SetCardReference(_selectedMark!, "near"); await RefreshStateAsync(); }));
                refRow.Children.Add(Button(currentRef == "repeat" ? "다른 반복 (선택)" : "다른 반복", async () => { _core.SetCardReference(_selectedMark!, "repeat"); await RefreshStateAsync(); }));
                bool searchingDonors = openMark?["searching_donors"]?.GetValue<bool>() == true;
                var donorsBtn = Button(searchingDonors ? "다른 반복 찾는 중…" : "다른 반복 찾기", async () => { _core.FindDonors(_selectedMark!); await RefreshStateAsync(); });
                donorsBtn.IsEnabled = !searchingDonors;
                refRow.Children.Add(donorsBtn);
                panel.Children.Add(refRow);
                if (openMark?["donors"]?["donors"] is JsonArray donorRows && donorRows.Count > 0)
                {
                    double pickedOffsetValue = 0;
                    bool hasDonorOffset = openMark["donor_offset"] is JsonValue dVal && dVal.TryGetValue<double>(out pickedOffsetValue);
                    double pickedOffset = hasDonorOffset ? pickedOffsetValue : 0;
                    foreach (JsonNode? dNode in donorRows)
                    {
                        if (dNode is not JsonObject dn || dn["id"]?.GetValue<string>() is not string dId) continue;
                        double dStart = dn["start"]?.GetValue<double>() ?? 0, dEnd = dn["end"]?.GetValue<double>() ?? dStart;
                        double dOffset = dn["offset"]?.GetValue<double>() ?? 0;
                        bool active = hasDonorOffset && Math.Abs(pickedOffset - dOffset) < 1e-4;
                        string dLabel = Strings.Render(dn["label"]) ?? Time(dStart);
                        if (dn["flagged"]?.GetValue<bool>() == true) dLabel += " (참고)";
                        panel.Children.Add(new TextBlock { Text = active ? $"[사용 중] {dLabel}" : dLabel, FontSize = 12, Foreground = Brush("AfterTakeSubBrush", 105, 105, 110) });
                        var dRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
                        dRow.Children.Add(Button(dn["hearing"]?.GetValue<bool>() == true ? "재생 중" : "듣기", async () => { _core.ListenAt(dStart, dEnd); await RefreshStateAsync(); }));
                        dRow.Children.Add(Button("기준으로", async () => { _core.UseDonor(_selectedMark!, dId); await RefreshStateAsync(); }));
                        panel.Children.Add(dRow);
                    }
                }

                bool searchingSimilar = openMark?["searching_similar"]?.GetValue<bool>() == true;
                bool canFindSimilar = openMark?["can_find_similar"]?.GetValue<bool>() == true;
                var findSimilarButton = Button(searchingSimilar ? "비슷한 곳 찾는 중…" : "비슷한 곳 찾기", async () => { _core.FindSimilar(_selectedMark!); await RefreshStateAsync(); });
                findSimilarButton.IsEnabled = !searchingSimilar && canFindSimilar;
                panel.Children.Add(findSimilarButton);
                if (openMark?["similar_search"]?["suggestions"] is JsonArray simRows && simRows.Count > 0)
                {
                    var simActions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
                    simActions.Children.Add(Button("모두 마커 추가", async () => { _core.AcceptAllSuggestions(_selectedMark!); await RefreshStateAsync(); }));
                    if (_state?["can_undo_accept_all"]?.GetValue<bool>() == true)
                        simActions.Children.Add(Button("되돌리기", async () => { _core.UndoAcceptAll(); await RefreshStateAsync(); }));
                    panel.Children.Add(simActions);
                    foreach (JsonNode? sNode in simRows)
                    {
                        if (sNode is not JsonObject sg || sg["id"]?.GetValue<string>() is not string sgId) continue;
                        double sStart = sg["start"]?.GetValue<double>() ?? 0, sEnd = sg["end"]?.GetValue<double>() ?? sStart;
                        string place = Strings.Render(sg["place"]) ?? Time(sStart);
                        panel.Children.Add(new TextBlock { Text = $"{place} ({Time(sStart)})", FontSize = 12, Foreground = Brush("AfterTakeSubBrush", 105, 105, 110) });
                        var sgRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
                        sgRow.Children.Add(Button(sg["hearing"]?.GetValue<bool>() == true ? "재생 중" : "듣기", async () => { _core.ListenAt(sStart, sEnd); await RefreshStateAsync(); }));
                        sgRow.Children.Add(Button("마커 추가", async () => { _core.AcceptSuggestion(_selectedMark!, sgId); await RefreshStateAsync(); }));
                        sgRow.Children.Add(Button("제외", async () => { _core.DismissSuggestion(sgId); await RefreshStateAsync(); }));
                        panel.Children.Add(sgRow);
                    }
                }
                else if (_state?["can_undo_accept_all"]?.GetValue<bool>() == true)
                {
                    panel.Children.Add(Button("모두 마커 추가 되돌리기", async () => { _core.UndoAcceptAll(); await RefreshStateAsync(); }));
                }

                panel.Children.Add(Button("도구 초기화", async () => { _core.ResetCards(_selectedMark!); await RefreshStateAsync(); }));
                panel.Children.Add(Button("AI에게 요청 · 복사", async () => await CopyRequestAsync(_selectedMark!)));
            }
        }
        panel.Children.Add(Button("실행 취소", async () => { _core.Undo(); await RefreshStateAsync(); }));
        if (!_easy) panel.Children.Add(Button("다시 실행", async () => { _core.Redo(); await RefreshStateAsync(); }));
        return new ScrollViewer { Content = panel, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, Background = Brush("AfterTakeSurfaceBrush", 255, 255, 255) };
    }

    private FrameworkElement BuildFooter()
    {
        var panel = new StackPanel { Spacing = 4, Padding = new Thickness(16, 8, 16, 8), Background = Brush("AfterTakeSurfaceBrush", 255, 255, 255) };
        _statusLabel = new TextBlock { Text = Strings.Render(_state?["status"]) ?? _status, TextTrimming = TextTrimming.CharacterEllipsis };
        _progressLabel = new TextBlock { Text = _progress, FontSize = 12, Foreground = Brush("AfterTakeSubBrush", 105, 105, 110) };
        _progressBar = new ProgressBar { Height = 4, Visibility = _engineBusy ? Visibility.Visible : Visibility.Collapsed, IsIndeterminate = true };
        panel.Children.Add(_statusLabel); panel.Children.Add(_progressLabel); panel.Children.Add(_progressBar);
        _cancelButton = Button("취소", async () =>
        {
            if (_engineJob is long jobId) _core.Command(new { type = "CancelEngine", job = jobId });
            await Task.CompletedTask;
        });
        _cancelButton.Visibility = _engineBusy && _engineJob is not null ? Visibility.Visible : Visibility.Collapsed;
        panel.Children.Add(_cancelButton);
        return panel;
    }

    private async Task SeparateStemsAsync()
    {
        var panel = new StackPanel { Spacing = 10 };
        var mode = new ComboBox { ItemsSource = new[] { "vocals", "4stems" }, SelectedIndex = 0 };
        var quality = new ComboBox { ItemsSource = new[] { "fast", "precise" }, SelectedIndex = 0 };
        var fourModel = new ComboBox
        {
            ItemsSource = new[]
            {
                "SubRoformer 48k (고품질 · 207 MB)",
                "SCNet Base (빠름 · 13 MB)",
                "Kim + SCNet-large (하이브리드 · 509 MB)",
            },
            SelectedIndex = 0,
            IsEnabled = false,
        };
        var fourModelLabel = new TextBlock { Text = "4스템 모델", Visibility = Visibility.Collapsed };
        fourModel.Visibility = Visibility.Collapsed;
        mode.SelectionChanged += (_, _) =>
        {
            bool showFour = mode.SelectedIndex == 1;
            fourModel.IsEnabled = showFour;
            fourModel.Visibility = showFour ? Visibility.Visible : Visibility.Collapsed;
            fourModelLabel.Visibility = showFour ? Visibility.Visible : Visibility.Collapsed;
        };
        panel.Children.Add(new TextBlock { Text = "분리 방식" }); panel.Children.Add(mode);
        panel.Children.Add(new TextBlock { Text = "품질" }); panel.Children.Add(quality);
        panel.Children.Add(fourModelLabel); panel.Children.Add(fourModel);
        var choose = new ContentDialog { Title = "스템 분리", Content = panel, PrimaryButtonText = "계속", CloseButtonText = "취소", XamlRoot = _root.XamlRoot };
        if (await choose.ShowAsync() != ContentDialogResult.Primary) return;
        bool isFour = mode.SelectedIndex == 1;
        string? chosenModel = !isFour ? null : fourModel.SelectedIndex switch
        {
            0 => "subroformer",
            1 => "scnet",
            _ => "hybrid",
        };
        var notice = new StackPanel { Spacing = 8 };
        string consentLead = !isFour
            ? "로컬 보컬 분리(Kim MelBand RoFormer)는 MIT 가중치(2026-04-22 재라이선스)이지만 원저자가 MUSDB18·MoisesDB(비상업·연구용) 포함 학습을 밝혔습니다. 상업 발매 전 이용 조건을 확인하세요."
            : chosenModel switch
            {
                "subroformer" => "SubRoformer(arXiv:2611.08130 · 48 kHz 네이티브)는 MIT 가중치이지만, 학습 데이터에 MUSDB18-HQ 100곡과 내부 500곡이 포함되어 있습니다. 상업 발매 전 이용 조건을 확인하세요.",
                "scnet" => "SCNet Base ONNX는 MIT 가중치(starrytong/SCNet#35)이지만 MUSDB18-HQ(교육·비상업 데이터셋)로만 학습되었습니다. 상업 발매 전 이용 조건을 확인하세요.",
                _ => "4개 스템(Kim + SCNet-large)은 MIT 가중치이지만 학습 데이터에 연구용·비상업용 음원(MUSDB18·MoisesDB·MUSDB18-HQ)이 포함되어 있습니다. 상업 발매 전 이용 조건을 확인하세요.",
            };
        string downloadNote = !isFour
            ? "모델 가중치는 제3자 저장소(Hugging Face, 약 464 MB)에서 사용자 선택으로 %LOCALAPPDATA%\\AfterTake\\models\\에 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다."
            : chosenModel switch
            {
                "subroformer" => "모델 가중치는 제3자 저장소(Hugging Face, 약 207 MB)에서 사용자 선택으로 %LOCALAPPDATA%\\AfterTake\\models\\에 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다.",
                "scnet" => "모델 가중치는 제3자 저장소(Hugging Face, 약 13 MB)에서 사용자 선택으로 %LOCALAPPDATA%\\AfterTake\\models\\에 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다.",
                _ => "모델 가중치는 제3자 저장소(Hugging Face, 약 509 MB)에서 사용자 선택으로 %LOCALAPPDATA%\\AfterTake\\models\\에 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다.",
            };
        notice.Children.Add(new TextBlock { Text = consentLead, TextWrapping = TextWrapping.Wrap });
        var check = new CheckBox { Content = "안내를 확인했고 계속합니다" };
        notice.Children.Add(check);
        notice.Children.Add(new TextBlock
        {
            Text = downloadNote,
            TextWrapping = TextWrapping.Wrap,
            Foreground = Brush("AfterTakeSubBrush", 105, 105, 110),
        });
        var links = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        if (!isFour)
        {
            links.Children.Add(new HyperlinkButton { Content = "Kim #18 (MIT)", NavigateUri = new Uri("https://huggingface.co/mlx-community/mel-roformer-kim-vocal-2-mlx"), Padding = new Thickness(0) });
            links.Children.Add(new HyperlinkButton { Content = "Kim #3 (데이터셋 공지)", NavigateUri = new Uri("https://github.com/KimberleyJensen/Mel-Band-Roformer-Vocal-Model/issues/3"), Padding = new Thickness(0) });
        }
        else if (chosenModel == "subroformer")
        {
            links.Children.Add(new HyperlinkButton { Content = "SubRoformer 카드", NavigateUri = new Uri("https://huggingface.co/archimickey/SubRoformer"), Padding = new Thickness(0) });
            links.Children.Add(new HyperlinkButton { Content = "라이선스 · 체크포인트 고지", NavigateUri = new Uri("https://github.com/ArchiMickey/SubRoformer/blob/main/docs/checkpoints.md"), Padding = new Thickness(0) });
        }
        else if (chosenModel == "scnet")
        {
            links.Children.Add(new HyperlinkButton { Content = "SCNet Base 카드", NavigateUri = new Uri("https://huggingface.co/audiojs/scnet"), Padding = new Thickness(0) });
            links.Children.Add(new HyperlinkButton { Content = "SCNet #35 (라이선스)", NavigateUri = new Uri("https://github.com/starrytong/SCNet/issues/35"), Padding = new Thickness(0) });
        }
        else
        {
            links.Children.Add(new HyperlinkButton { Content = "Kim #18 (MIT)", NavigateUri = new Uri("https://huggingface.co/mlx-community/mel-roformer-kim-vocal-2-mlx"), Padding = new Thickness(0) });
            links.Children.Add(new HyperlinkButton { Content = "Kim #3 (데이터셋 공지)", NavigateUri = new Uri("https://github.com/KimberleyJensen/Mel-Band-Roformer-Vocal-Model/issues/3"), Padding = new Thickness(0) });
            links.Children.Add(new HyperlinkButton { Content = "SCNet #35 (라이선스)", NavigateUri = new Uri("https://github.com/starrytong/SCNet/issues/35"), Padding = new Thickness(0) });
        }
        notice.Children.Add(links);
        bool accept = false;
        while (true)
        {
            var confirm = new ContentDialog
            {
                Title = isFour ? "연구용·데이터셋 안내" : "데이터셋 라이선스 안내",
                Content = notice,
                PrimaryButtonText = "확인하고 분리",
                SecondaryButtonText = T("이용 안내 · 고지", "이용 안내 · 고지"),
                CloseButtonText = "취소",
                XamlRoot = _root.XamlRoot
            };
            ContentDialogResult outcome = await confirm.ShowAsync();
            if (outcome == ContentDialogResult.Secondary)
            {
                await ShowNoticesAsync();
                continue;
            }
            accept = outcome == ContentDialogResult.Primary && check.IsChecked == true;
            break;
        }
        if (!accept) return;
        await Safe(async () =>
        {
            string modeValue = isFour ? "4stems" : "vocals";
            JsonObject job = chosenModel is null
                ? _core.Command(new { type = "SeparateLocalStems", mode = modeValue, quality = quality.SelectedIndex == 1 ? "precise" : "fast", accept_research_weights = accept })
                : _core.Command(new { type = "SeparateLocalStems", mode = modeValue, quality = quality.SelectedIndex == 1 ? "precise" : "fast", model = chosenModel, accept_research_weights = accept });
            _engineJob = job["job"]?.GetValue<long>() ?? _engineJob;
            await RefreshStateAsync();
        });
    }

    private string? StemSummaryBadge()
    {
        if (_state?["stems"]?["has_stems"]?.GetValue<bool>() != true) return null;
        JsonObject stems = _state["stems"]!.AsObject();
        string? provider = stems["provider"]?.GetValue<string>();
        string? tool = stems["tool"]?.GetValue<string>();
        string? tier = stems["license_tier"]?.GetValue<string>();
        bool sampleLocked = stems["sample_locked"]?.GetValue<bool>() == true;
        string origin = !string.IsNullOrWhiteSpace(tool) ? tool : provider switch
        {
            "aftertake-beat" => T("비트에서 만든 스템", "비트에서 만든 스템"),
            "external" or "import" => T("외부 스템", "외부 스템"),
            "local-mlx" or "local-onnx" => T("로컬 분리", "로컬 분리"),
            "suno" => T("Suno 스템", "Suno 스템"),
            _ => provider ?? T("스템", "스템"),
        };
        string tierLabel = tier switch
        {
            "cleared" => "확인됨",
            "dataset_notice" => "데이터셋 안내",
            "author_restricted" => "연구용",
            _ => "미확인",
        };
        return sampleLocked ? $"{origin} · 샘플 동기화 · {tierLabel}" : $"{origin} · {tierLabel}";
    }

    private async Task ImportExternalStemsAsync()
    {
        var picked = new List<string>();
        var selectedText = new TextBlock { Text = "선택한 파일·폴더가 없어요", TextWrapping = TextWrapping.Wrap, Foreground = Brush("AfterTakeSubBrush", 105, 105, 110) };
        var sampleLockedCheck = new CheckBox { Content = "무손실 샘플 동기화 WAV로 검증", IsChecked = true };
        var toolBox = new TextBox { PlaceholderText = "분리 도구 / DAW 이름 (예: Logic Pro, Moises, LALAL.AI)" };
        var termsBox = new TextBox { PlaceholderText = "이용 약관 URL (선택)" };
        var clearedCheck = new CheckBox { Content = "상업 사용 조건이 확인된 외부 스템으로 표시" };

        var dialog = new ContentDialog
        {
            Title = T("외부 스템 가져오기", "외부 스템 가져오기"),
            PrimaryButtonText = T("가져오기", "가져오기"),
            CloseButtonText = T("취소", "취소"),
            IsPrimaryButtonEnabled = false,
            XamlRoot = _root.XamlRoot,
        };

        void UpdateSelectedLabel()
        {
            dialog.IsPrimaryButtonEnabled = picked.Count > 0;
            if (picked.Count == 0) selectedText.Text = "선택한 파일·폴더가 없어요";
            else selectedText.Text = $"선택한 항목 {picked.Count}개: " + string.Join(", ", picked.Select(Path.GetFileName).Take(4)) + (picked.Count > 4 ? " …" : "");
        }

        var pickFilesBtn = new Button { Content = "파일 고르기…" };
        pickFilesBtn.Click += async (_, _) =>
        {
            var picker = new FileOpenPicker();
            foreach (string ext in new[] { ".wav", ".flac", ".aif", ".aiff", ".mp3", ".m4a", ".zip", ".mid", ".midi" }) picker.FileTypeFilter.Add(ext);
            InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(this));
            var files = await picker.PickMultipleFilesAsync();
            if (files is not null && files.Count > 0)
            {
                picked.Clear();
                foreach (var f in files) picked.Add(f.Path);
                UpdateSelectedLabel();
            }
        };

        var pickFolderBtn = new Button { Content = "폴더 고르기…" };
        pickFolderBtn.Click += async (_, _) =>
        {
            var picker = new FolderPicker();
            picker.FileTypeFilter.Add("*");
            InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(this));
            var folder = await picker.PickSingleFolderAsync();
            if (folder is not null)
            {
                picked.Clear();
                picked.Add(folder.Path);
                UpdateSelectedLabel();
            }
        };

        var pickButtons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        pickButtons.Children.Add(pickFilesBtn);
        pickButtons.Children.Add(pickFolderBtn);

        var content = new StackPanel { Spacing = 10 };
        content.Children.Add(new TextBlock
        {
            Text = "DAW나 상용 도구에서 내보낸 스템 WAV·폴더·ZIP을 가져와요. 무손실 WAV 합산 검증을 통과하면 음정/박자 수정과 직접 다시 부르기를 바로 쓸 수 있어요.",
            TextWrapping = TextWrapping.Wrap,
            Foreground = Brush("AfterTakeSubBrush", 105, 105, 110),
        });
        content.Children.Add(pickButtons);
        content.Children.Add(selectedText);
        content.Children.Add(sampleLockedCheck);
        content.Children.Add(new TextBlock { Text = "분리 도구 / DAW (선택)" });
        content.Children.Add(toolBox);
        content.Children.Add(new TextBlock { Text = "이용 약관 URL (선택)" });
        content.Children.Add(termsBox);
        content.Children.Add(clearedCheck);
        dialog.Content = new ScrollViewer { Content = content, MaxHeight = 520 };

        if (await dialog.ShowAsync() != ContentDialogResult.Primary || picked.Count == 0) return;
        await Safe(async () =>
        {
            _core.ImportStems(
                picked,
                tool: string.IsNullOrWhiteSpace(toolBox.Text) ? null : toolBox.Text.Trim(),
                termsUrl: string.IsNullOrWhiteSpace(termsBox.Text) ? null : termsBox.Text.Trim(),
                commercialCleared: clearedCheck.IsChecked == true,
                sampleLocked: sampleLockedCheck.IsChecked == true);
            await RefreshStateAsync();
        });
    }

    private async Task ShowVocalRetakeAsync(string markId, JsonObject selected)
    {
        if (selected["is_point"]?.GetValue<bool>() == true)
        {
            await Alert("직접 다시 부르기", "구간 마커에서만 직접 다시 부르기를 쓸 수 있어요. 타임라인을 드래그해 구간을 지정해 주세요.");
            return;
        }
        if (_state?["open_mark"]?["can_retake"]?.GetValue<bool>() != true)
        {
            var guide = new ContentDialog
            {
                Title = T("직접 다시 부르기", "직접 다시 부르기"),
                Content = new TextBlock
                {
                    Text = "직접 다시 부르기를 쓰려면 원곡과 샘플 단위로 일치하는 스템(로컬 분리 또는 무손실 외부 스템)이 필요하며, 비상업·연구 제한 가중치 스템에서는 비활성화됩니다.",
                    TextWrapping = TextWrapping.Wrap,
                },
                PrimaryButtonText = "스템 분리…",
                SecondaryButtonText = "외부 스템 가져오기…",
                CloseButtonText = "취소",
                XamlRoot = _root.XamlRoot,
            };
            ContentDialogResult choice = await guide.ShowAsync();
            if (choice == ContentDialogResult.Primary) await SeparateStemsAsync();
            else if (choice == ContentDialogResult.Secondary) await ImportExternalStemsAsync();
            return;
        }

        JsonObject rs = await BlockingCommandAsync(() => _core.StartRetakeSession(markId));
        DispatcherQueueTimer? pollTimer = null;
        try
        {
            bool updating = false;
            long? pendingJob = null;
            double targetStart = rs["target_start_s"]?.GetValue<double>() ?? selected["start"]?.GetValue<double>() ?? 0;
            double targetEnd = rs["target_end_s"]?.GetValue<double>() ?? selected["end"]?.GetValue<double>() ?? targetStart;
            string tier = rs["license_tier"]?.GetValue<string>() ?? "unverified";

            var statusLabel = new TextBlock { Text = "준비됨", FontWeight = Microsoft.UI.Text.FontWeights.SemiBold };
            var peakBar = new ProgressBar { Minimum = 0, Maximum = 1, Value = 0, Height = 8 };
            var errorLabel = new TextBlock { Visibility = Visibility.Collapsed, TextWrapping = TextWrapping.Wrap, Foreground = Brush("AfterTakeMarkRedBrush", 185, 50, 60) };
            var recordBtn = new Button { Content = "녹음" };
            var importBtn = new Button { Content = "WAV 테이크 가져오기…" };
            var takePicker = new ComboBox { MinWidth = 240, Header = "녹음한 테이크" };
            var deleteTakeBtn = new Button { Content = "테이크 삭제", VerticalAlignment = VerticalAlignment.Bottom };

            var gainBox = new NumberBox { Header = "목소리 크기 (dB)", Minimum = -12, Maximum = 12, SmallChange = 0.5, Width = 140, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact, Value = rs["gain_db"]?.GetValue<double>() ?? 0 };
            var latencyBox = new NumberBox { Header = "지연 보정 (ms)", Minimum = -500, Maximum = 500, SmallChange = 5, Width = 140, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact, Value = 0 };
            var roomBox = new NumberBox { Header = "공간감 맞추기", Minimum = 0, Maximum = 0.4, SmallChange = 0.05, Width = 140, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact, Value = rs["room_blend"]?.GetValue<double>() ?? 0 };

            var tail10Btn = new Button { Content = "10 ms" };
            var tail80Btn = new Button { Content = "80 ms" };
            var tail150Btn = new Button { Content = "150 ms" };
            var applyMixBtn = new Button { Content = "적용", VerticalAlignment = VerticalAlignment.Bottom };
            var previewMixBtn = new Button { Content = "미리듣기 (합성)" };
            var previewSoloBtn = new Button { Content = "목소리만 듣기" };
            var commitBtn = new Button { Content = "수정본으로 넣기" };

            var takeIds = new List<string>();

            void ShowError(string message)
            {
                errorLabel.Text = message;
                errorLabel.Visibility = Visibility.Visible;
            }

            void RefreshUi(JsonObject state, bool syncNumbers)
            {
                rs = state;
                bool recording = rs["recording"]?.GetValue<bool>() == true;
                bool playing = rs["playing"]?.GetValue<bool>() == true;
                double peak = rs["input_peak"]?.GetValue<double>() ?? 0;
                double tailMs = rs["tail_fade_ms"]?.GetValue<double>() ?? 80;
                string? activeId = rs["active_take_id"]?.GetValue<string>();
                JsonArray? takes = rs["takes"] as JsonArray;

                statusLabel.Text = recording ? "녹음 중… 마커 끝까지 불러 주세요" : playing ? "미리듣기 재생 중…" : (takes?.Count ?? 0) > 0 ? $"테이크 {takes!.Count}개" : "녹음하거나 WAV 테이크를 가져오세요";
                peakBar.Value = Math.Clamp(peak, 0, 1);
                recordBtn.Content = recording ? "정지" : "녹음";
                importBtn.IsEnabled = !recording;

                updating = true;
                try
                {
                    takeIds.Clear();
                    var labels = new List<string>();
                    int idx = 0;
                    if (takes is not null)
                    {
                        foreach (JsonNode? t in takes)
                        {
                            if (t is not JsonObject to || to["id"]?.GetValue<string>() is not string tid) continue;
                            double dur = to["duration_s"]?.GetValue<double>() ?? 0;
                            double pk = to["peak"]?.GetValue<double>() ?? 0;
                            takeIds.Add(tid);
                            labels.Add($"테이크 {idx + 1} ({dur:0.0}초 · 피크 {pk:0.00})");
                            idx++;
                        }
                    }
                    takePicker.ItemsSource = labels;
                    int selIdx = activeId is null ? -1 : takeIds.IndexOf(activeId);
                    if (selIdx >= 0) takePicker.SelectedIndex = selIdx;

                    if (syncNumbers)
                    {
                        gainBox.Value = rs["gain_db"]?.GetValue<double>() ?? 0;
                        roomBox.Value = rs["room_blend"]?.GetValue<double>() ?? 0;
                        if (selIdx >= 0 && takes?[selIdx] is JsonObject activeTake)
                            latencyBox.Value = activeTake["latency_comp_ms"]?.GetValue<double>() ?? 0;
                    }
                }
                finally { updating = false; }

                bool hasTake = takeIds.Count > 0 && !recording;
                takePicker.IsEnabled = takeIds.Count > 0 && !recording;
                deleteTakeBtn.IsEnabled = hasTake;
                applyMixBtn.IsEnabled = hasTake;
                previewMixBtn.IsEnabled = hasTake;
                previewSoloBtn.IsEnabled = hasTake;
                commitBtn.IsEnabled = hasTake;
                tail10Btn.Content = Math.Abs(tailMs - 10) < 1 ? "10 ms (선택)" : "10 ms";
                tail80Btn.Content = Math.Abs(tailMs - 80) < 1 ? "80 ms (선택)" : "80 ms";
                tail150Btn.Content = Math.Abs(tailMs - 150) < 1 ? "150 ms (선택)" : "150 ms";
            }

            void RunInline(Action body)
            {
                if (_blockingCommand || pendingJob is not null) return;
                try
                {
                    errorLabel.Visibility = Visibility.Collapsed;
                    body();
                }
                catch (Exception e) when (e is CoreException or IOException or UnauthorizedAccessException or InvalidOperationException or JsonException)
                {
                    ShowError(e.Message);
                }
            }

            var dialog = new ContentDialog
            {
                Title = T("직접 다시 부르기", "직접 다시 부르기"),
                CloseButtonText = "닫기",
                XamlRoot = _root.XamlRoot,
            };

            var content = new StackPanel { Spacing = 8, MinWidth = 480 };
            var editor = new ScrollViewer { Content = content, MaxHeight = 560 };
            bool editing = false;
            dialog.Closing += (_, e) => { if (editing) e.Cancel = true; };

            async Task RunRetakeAsync(Func<Task> action)
            {
                if (_disposed || editing || _blockingCommand || pendingJob is not null) return;
                editing = true;
                editor.IsEnabled = false;
                try
                {
                    errorLabel.Visibility = Visibility.Collapsed;
                    await action();
                }
                catch (Exception e) when (e is CoreException or IOException or UnauthorizedAccessException or InvalidOperationException or JsonException)
                {
                    // RecordStop may have stopped the device even if no take could be kept.
                    try { RefreshUi(_core.RetakeGetState(), syncNumbers: false); } catch (CoreException) { }
                    ShowError(e.Message);
                }
                finally
                {
                    editing = false;
                    editor.IsEnabled = pendingJob is null;
                }
            }

            Task StopRecordingAsync() => RunRetakeAsync(async () =>
            {
                JsonObject state = await BlockingCommandAsync(_core.RetakeRecordStop);
                RefreshUi(state, syncNumbers: true);
                if (state["capture_limit_reached"]?.GetValue<bool>() == true) ShowError("Recording reached the capture limit.");
            });

            recordBtn.Click += async (_, _) =>
            {
                if (rs["recording"]?.GetValue<bool>() == true) await StopRecordingAsync();
                else await RunRetakeAsync(async () =>
                    RefreshUi(await BlockingCommandAsync(() => _core.RetakeRecordStart(0)), syncNumbers: false));
            };

            importBtn.Click += async (_, _) => await RunRetakeAsync(async () =>
            {
                var picker = new FileOpenPicker();
                foreach (string ext in new[] { ".wav", ".flac", ".aif", ".aiff", ".mp3", ".m4a" }) picker.FileTypeFilter.Add(ext);
                InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(this));
                var file = await picker.PickSingleFileAsync();
                if (file is null) return;
                string path = file.Path;
                RefreshUi(await BlockingCommandAsync(() => _core.RetakeImportTake(path)), syncNumbers: true);
            });

            takePicker.SelectionChanged += (_, _) =>
            {
                if (updating || takePicker.SelectedIndex < 0 || takePicker.SelectedIndex >= takeIds.Count) return;
                string tid = takeIds[takePicker.SelectedIndex];
                RunInline(() => RefreshUi(_core.RetakeUpdate(activeTakeId: tid), syncNumbers: true));
            };

            deleteTakeBtn.Click += (_, _) =>
            {
                if (takePicker.SelectedIndex < 0 || takePicker.SelectedIndex >= takeIds.Count) return;
                string tid = takeIds[takePicker.SelectedIndex];
                RunInline(() => RefreshUi(_core.RetakeDeleteTake(tid), syncNumbers: true));
            };

            applyMixBtn.Click += (_, _) => RunInline(() =>
            {
                double gain = double.IsNaN(gainBox.Value) ? 0 : Math.Clamp(gainBox.Value, -12, 12);
                double lat = double.IsNaN(latencyBox.Value) ? 0 : Math.Clamp(latencyBox.Value, -500, 500);
                double room = double.IsNaN(roomBox.Value) ? 0 : Math.Clamp(roomBox.Value, 0, 0.4);
                RefreshUi(_core.RetakeUpdate(gainDb: gain, latencyCompMs: lat, roomBlend: room), syncNumbers: true);
            });

            tail10Btn.Click += (_, _) => RunInline(() => RefreshUi(_core.RetakeUpdate(tailFadeMs: 10), syncNumbers: false));
            tail80Btn.Click += (_, _) => RunInline(() => RefreshUi(_core.RetakeUpdate(tailFadeMs: 80), syncNumbers: false));
            tail150Btn.Click += (_, _) => RunInline(() => RefreshUi(_core.RetakeUpdate(tailFadeMs: 150), syncNumbers: false));
            previewMixBtn.Click += async (_, _) => await RunRetakeAsync(async () =>
                RefreshUi(await BlockingCommandAsync(() => _core.RetakePreview(false)), syncNumbers: false));
            previewSoloBtn.Click += async (_, _) => await RunRetakeAsync(async () =>
                RefreshUi(await BlockingCommandAsync(() => _core.RetakePreview(true)), syncNumbers: false));

            _retakeDone = ev =>
            {
                if (pendingJob is null || ev["job"]?.GetValue<long>() != pendingJob) return;
                pendingJob = null;
                if (ev["ok"]?.GetValue<bool>() == true) dialog.Hide();
                else
                {
                    // Leave the selected take and settings available for retry.
                    editor.IsEnabled = true;
                    RefreshUi(rs, syncNumbers: false);
                    ShowError(ev["error"]?["message"]?.GetValue<string>() ?? _progress);
                }
            };
            commitBtn.Click += async (_, _) => await RunRetakeAsync(async () =>
            {
                double gain = double.IsNaN(gainBox.Value) ? 0 : Math.Clamp(gainBox.Value, -12, 12);
                double lat = double.IsNaN(latencyBox.Value) ? 0 : Math.Clamp(latencyBox.Value, -500, 500);
                double room = double.IsNaN(roomBox.Value) ? 0 : Math.Clamp(roomBox.Value, 0, 0.4);
                _core.RetakeUpdate(gainDb: gain, latencyCompMs: lat, roomBlend: room);
                JsonObject started = await BlockingCommandAsync(_core.RetakeCommit);
                pendingJob = _engineJob = started["job"]!.GetValue<long>();
                _engineBusy = true;
                _progress = statusLabel.Text = "수정본 만드는 중…";
                editor.IsEnabled = false;
            });

            content.Children.Add(new TextBlock { Text = $"구간: {Time(targetStart)} ~ {Time(targetEnd)} (앞 2초·뒤 1초 포함 합성)", Foreground = Brush("AfterTakeSubBrush", 105, 105, 110) });
            if (tier != "cleared")
            {
                content.Children.Add(new TextBlock
                {
                    Text = "참고: 현재 스템은 데이터셋·미확인 등급입니다. 상업 음원 발매 전 이용 조건을 확인하세요.",
                    TextWrapping = TextWrapping.Wrap,
                    Foreground = Brush("AfterTakeSubBrush", 105, 105, 110),
                    FontSize = 12,
                });
            }
            content.Children.Add(statusLabel);
            content.Children.Add(peakBar);
            var recRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            recRow.Children.Add(recordBtn);
            recRow.Children.Add(importBtn);
            content.Children.Add(recRow);

            var takeRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            takeRow.Children.Add(takePicker);
            takeRow.Children.Add(deleteTakeBtn);
            content.Children.Add(takeRow);

            var mixNums = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            mixNums.Children.Add(gainBox);
            mixNums.Children.Add(latencyBox);
            mixNums.Children.Add(roomBox);
            mixNums.Children.Add(applyMixBtn);
            content.Children.Add(mixNums);

            var tailRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, VerticalAlignment = VerticalAlignment.Center };
            tailRow.Children.Add(new TextBlock { Text = "경계 페이드:", VerticalAlignment = VerticalAlignment.Center });
            tailRow.Children.Add(tail10Btn);
            tailRow.Children.Add(tail80Btn);
            tailRow.Children.Add(tail150Btn);
            content.Children.Add(tailRow);

            var bottomRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Margin = new Thickness(0, 4, 0, 0) };
            bottomRow.Children.Add(previewMixBtn);
            bottomRow.Children.Add(previewSoloBtn);
            bottomRow.Children.Add(commitBtn);
            content.Children.Add(bottomRow);
            content.Children.Add(errorLabel);

            dialog.Content = editor;
            RefreshUi(rs, syncNumbers: true);

            pollTimer = this.DispatcherQueue.CreateTimer();
            pollTimer.Interval = TimeSpan.FromMilliseconds(100);
            pollTimer.Tick += async (_, _) =>
            {
                try
                {
                    if (pendingJob is not null || editing || _blockingCommand) return;
                    JsonObject cur = _core.RetakeGetState();
                    if (cur["active"]?.GetValue<bool>() != true) return;
                    bool recNow = cur["recording"]?.GetValue<bool>() == true;
                    bool playNow = cur["playing"]?.GetValue<bool>() == true;
                    bool recBefore = rs["recording"]?.GetValue<bool>() == true;
                    if (recBefore && !recNow && (cur["capture_error"] is not null || cur["capture_limit_reached"]?.GetValue<bool>() == true))
                    {
                        await StopRecordingAsync();
                        return;
                    }
                    bool playBefore = rs["playing"]?.GetValue<bool>() == true;
                    peakBar.Value = Math.Clamp(cur["input_peak"]?.GetValue<double>() ?? 0, 0, 1);
                    if (recNow != recBefore || playNow != playBefore) RefreshUi(cur, syncNumbers: false);
                }
                catch { }
            };
            pollTimer.Start();

            await dialog.ShowAsync();
        }
        finally
        {
            // Closing manually detaches the dialog. OnTick still reports the job on the song screen.
            _retakeDone = null;
            pollTimer?.Stop();
            try { await BlockingCommandAsync(_core.RetakeClose); } catch (Exception e) when (e is CoreException or InvalidOperationException) { _status = e.Message; }
        }
    }

    private async Task ShowChecklistAsync()
    {
        await Safe(async () =>
        {
            JsonObject sheet = await Task.Run(() => _core.ReleaseChecklist());
            var content = new StackPanel { Spacing = 7 };
            var compare = new ComboBox { ItemsSource = new[] { "원본과 비교", "수정본 1", "수정본 2", "완성본" }, SelectedIndex = 0 };
            content.Children.Add(compare);
            foreach (JsonNode? row in sheet["rows"]?.AsArray() ?? [])
            {
                content.Children.Add(new TextBlock { Text = $"{Strings.Render(row?["title"])} · {Strings.Render(row?["state_label"] ?? row?["state"])}", TextWrapping = TextWrapping.Wrap, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });
                if (Strings.Render(row?["detail"]) is string detail) content.Children.Add(new TextBlock { Text = detail, TextWrapping = TextWrapping.Wrap, Foreground = Brush("AfterTakeSubBrush", 105, 105, 110) });
                if (Strings.Render(row?["caution"]) is string caution) content.Children.Add(new TextBlock { Text = caution, TextWrapping = TextWrapping.Wrap, Foreground = Brush("AfterTakeMarkRedBrush", 185, 50, 60) });
            }
            var dialog = new ContentDialog { Title = T("발매 전 점검표", "발매 전 점검표"), Content = new ScrollViewer { Content = content, MaxHeight = 520 }, PrimaryButtonText = "선택과 비교", CloseButtonText = "닫기", XamlRoot = _root.XamlRoot };
            if (await dialog.ShowAsync() == ContentDialogResult.Primary)
            {
                int? slot = compare.SelectedIndex switch { 1 => 1, 2 => 2, 3 => 11, _ => null };
                JsonObject updated = await Task.Run(() => _core.ReleaseChecklist(slot));
                await ShowChecklistResultAsync(updated);
            }
        });
    }

    private async Task ShowChecklistResultAsync(JsonObject sheet)
    {
        var content = new StackPanel { Spacing = 6 };
        foreach (JsonNode? row in sheet["rows"]?.AsArray() ?? [])
        {
            content.Children.Add(new TextBlock { Text = $"{Strings.Render(row?["title"])} · {Strings.Render(row?["state_label"] ?? row?["state"])}", TextWrapping = TextWrapping.Wrap });
            if (Strings.Render(row?["caution"]) is string caution)
                content.Children.Add(new TextBlock { Text = caution, TextWrapping = TextWrapping.Wrap, Foreground = Brush("AfterTakeMarkRedBrush", 185, 50, 60) });
        }
        await new ContentDialog { Title = "비교 결과", Content = new ScrollViewer { Content = content, MaxHeight = 520 }, CloseButtonText = "닫기", XamlRoot = _root.XamlRoot }.ShowAsync();
    }

    private async Task MasterAsync()
    {
        await Safe(async () =>
        {
            var dialog = new ContentDialog { Title = "완성본 만들기", Content = "현재 곡을 바탕으로 완성본을 렌더링할까요?", PrimaryButtonText = "만들기", CloseButtonText = "취소", XamlRoot = _root.XamlRoot };
            if (await dialog.ShowAsync() == ContentDialogResult.Primary)
            {
                var job = await BlockingCommandAsync(() => _core.StartMaster());
                _engineBusy = true;
                _progress = "완성본 만드는 중…";
                _engineJob = job["job"]?.GetValue<long>();
                await RefreshStateAsync();
            }
        });
    }

    private static string? LoadNoticeText(string fileName)
    {
        try
        {
            string? dir = AppContext.BaseDirectory;
            for (int depth = 0; depth < 6 && !string.IsNullOrEmpty(dir); depth++)
            {
                string candidate = Path.Combine(dir, fileName);
                if (File.Exists(candidate)) return File.ReadAllText(candidate);
                dir = Path.GetDirectoryName(dir.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar));
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        return null;
    }

    private async Task ShowNoticesAsync()
    {
        var bodyPanel = new StackPanel { Spacing = 10 };
        var sectionPicker = new ComboBox
        {
            ItemsSource = new[] { "이용 안내 · 면책", "오픈소스 · 서드파티 고지", "AfterTake 라이선스" },
            SelectedIndex = 0,
            HorizontalAlignment = HorizontalAlignment.Stretch,
        };

        void RenderTab(int index)
        {
            bodyPanel.Children.Clear();
            if (index == 0)
            {
                bodyPanel.Children.Add(new TextBlock { Text = "1. 소프트웨어 라이선스 및 무보증(AS IS)", FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });
                bodyPanel.Children.Add(new TextBlock
                {
                    Text = "AfterTake 앱과 오디오 엔진은 MIT 라이선스 오픈소스로 제공되며, 법령이 허용하는 범위 내에서 어떠한 명시적·묵시적 보증 없이 현 상태 그대로(AS IS) 제공됩니다.",
                    TextWrapping = TextWrapping.Wrap,
                    Foreground = Brush("AfterTakeSubBrush", 105, 105, 110),
                });
                bodyPanel.Children.Add(new TextBlock { Text = "2. AI 모델 온디맨드 다운로드 고지", FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, Margin = new Thickness(0, 4, 0, 0) });
                bodyPanel.Children.Add(new TextBlock
                {
                    Text = "AfterTake 설치 파일 안에는 AI 모델 가중치가 들어 있지 않습니다. 로컬 AI 기능을 처음 실행할 때 제3자 저장소(Hugging Face 등)에서 SHA-256 검증을 거쳐 사용자 캐시 폴더(%LOCALAPPDATA%\\AfterTake\\models\\)로 직접 내려받습니다.",
                    TextWrapping = TextWrapping.Wrap,
                    Foreground = Brush("AfterTakeSubBrush", 105, 105, 110),
                });
                bodyPanel.Children.Add(new TextBlock
                {
                    Text = "• Kim MelBand RoFormer (ONNX 보컬 분리 · 약 464 MB): 가중치는 2026-04-22 MIT 재라이선스(#18)이나, 원저자가 MUSDB18·MoisesDB(비상업·연구용) 포함 학습을 밝혔습니다(#3). 최초 실행 전 동의가 필요합니다.\n• SubRoformer 48k (DirectML / CPU 4스템 · 약 207 MB): 코드·가중치 MIT(arXiv:2611.08130)이나 MUSDB18-HQ 100곡과 내부 500곡 학습 데이터 안내 동의가 필요합니다.\n• SCNet Base / SCNet-large (ONNX 4스템 · 약 13 MB / 45 MB): 가중치는 MIT(#35)이나 MUSDB18-HQ(교육·비상업 데이터셋)로 학습되었습니다.\n• 기타 온디맨드 모델: RMVPE(MIT · 약 177 MB), Basic Pitch(Apache-2.0 · 약 0.23 MB), Beat This!(MIT · 약 182 MB), LAION CLAP(Apache-2.0 · 약 590 MB) — 해당 기능 실행 시 자동 다운로드됩니다.",
                    TextWrapping = TextWrapping.Wrap,
                    Foreground = Brush("AfterTakeSubBrush", 105, 105, 110),
                });
                var links = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
                links.Children.Add(new HyperlinkButton { Content = "Kim 모델 카드", NavigateUri = new Uri("https://huggingface.co/mlx-community/mel-roformer-kim-vocal-2-mlx"), Padding = new Thickness(0) });
                links.Children.Add(new HyperlinkButton { Content = "Kim #3 공지", NavigateUri = new Uri("https://github.com/KimberleyJensen/Mel-Band-Roformer-Vocal-Model/issues/3"), Padding = new Thickness(0) });
                links.Children.Add(new HyperlinkButton { Content = "SubRoformer 카드", NavigateUri = new Uri("https://huggingface.co/archimickey/SubRoformer"), Padding = new Thickness(0) });
                links.Children.Add(new HyperlinkButton { Content = "SCNet Base 카드", NavigateUri = new Uri("https://huggingface.co/audiojs/scnet"), Padding = new Thickness(0) });
                links.Children.Add(new HyperlinkButton { Content = "SCNet #35 라이선스", NavigateUri = new Uri("https://github.com/starrytong/SCNet/issues/35"), Padding = new Thickness(0) });
                bodyPanel.Children.Add(links);
                bodyPanel.Children.Add(new TextBlock { Text = "3. 사용자 책임 및 상업 발매 안내", FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, Margin = new Thickness(0, 4, 0, 0) });
                bodyPanel.Children.Add(new TextBlock
                {
                    Text = "원곡·스템·가사·MIDI의 저작권, 외부 AI 서비스 약관, 다운로드한 모델 가중치의 이용 조건 준수 및 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다. 상업 음원 발매용으로는 DAW나 상용 스템 도구에서 만든 무손실 WAV 스템(‘외부 스템 가져오기’) 사용을 권장합니다.",
                    TextWrapping = TextWrapping.Wrap,
                    Foreground = Brush("AfterTakeSubBrush", 105, 105, 110),
                });
            }
            else
            {
                string fileName = index == 1 ? "THIRD_PARTY_NOTICES.md" : "LICENSE";
                string text = LoadNoticeText(fileName) ?? (index == 1
                    ? "THIRD_PARTY_NOTICES.md 파일을 찾지 못했어요. 배포 폴더의 안내 문서를 확인해 주세요."
                    : "LICENSE 파일을 찾지 못했어요. AfterTake는 MIT 라이선스로 배포됩니다.");
                bodyPanel.Children.Add(new TextBlock
                {
                    Text = text,
                    FontFamily = new Microsoft.UI.Xaml.Media.FontFamily("Consolas"),
                    FontSize = 11.5,
                    IsTextSelectionEnabled = true,
                    TextWrapping = TextWrapping.Wrap,
                });
            }
        }

        sectionPicker.SelectionChanged += (_, _) => RenderTab(Math.Clamp(sectionPicker.SelectedIndex, 0, 2));
        RenderTab(0);

        var root = new StackPanel { Spacing = 10, Width = 580 };
        root.Children.Add(sectionPicker);
        root.Children.Add(new ScrollViewer { Content = bodyPanel, MaxHeight = 460, VerticalScrollBarVisibility = ScrollBarVisibility.Auto });
        await new ContentDialog
        {
            Title = T("이용 안내 · 라이선스 및 모델 고지", "이용 안내 · 라이선스 및 모델 고지"),
            Content = root,
            CloseButtonText = "닫기",
            XamlRoot = _root.XamlRoot,
        }.ShowAsync();
    }

    private async Task ShowLinkAsync()
    {
        await Safe(async () =>
        {
            // StartLink is idempotent and returns the current status.
            JsonObject state = await BlockingCommandAsync(() => _core.StartLink());
            var content = new StackPanel { Spacing = 8, MinWidth = 420 };
            var qr = new CanvasControl { Width = 220, Height = 220, HorizontalAlignment = HorizontalAlignment.Center };
            bool[,]? matrix = null;
            var info = new TextBlock { HorizontalAlignment = HorizontalAlignment.Center, FontSize = 16 };
            var uriText = new TextBlock { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true };
            var warning = new TextBlock { TextWrapping = TextWrapping.Wrap, Foreground = Brush("AfterTakeSubBrush", 105, 105, 110) };
            var devices = new TextBlock { TextWrapping = TextWrapping.Wrap };
            qr.Draw += (_, e) =>
            {
                e.DrawingSession.Clear(D2DColor.FromArgb(255, 255, 255, 255));
                if (matrix is null) return;
                float cell = Math.Min((float)qr.ActualWidth, (float)qr.ActualHeight) / matrix.GetLength(0);
                for (int y = 0; y < matrix.GetLength(0); y++) for (int x = 0; x < matrix.GetLength(1); x++)
                    if (matrix[y, x]) e.DrawingSession.FillRectangle(x * cell, y * cell, cell, cell, D2DColor.FromArgb(255, 28, 28, 30));
            };
            void UpdateStatus(JsonObject value)
            {
                state = value;
                string host = LinkHost(state);
                string pin = state["pin"]?.GetValue<string>() ?? "------";
                int left = state["pairing_seconds_left"]?.GetValue<int>() ?? 0;
                info.Text = $"{host}  |  PIN {pin}  |  {left}s";
                string? uri = state["pairing_uri"]?.GetValue<string>();
                uriText.Text = uri ?? "Pairing QR is unavailable until a Tailscale address is ready.";
                matrix = uri is null ? null : NativeQrEncoder.Encode(uri);
                warning.Text = state["pairing_host_is_tailscale"]?.GetValue<bool>() == true
                    ? "Pairing is open for new devices. Connections use the Tailscale network."
                    : "A Tailscale address was not found. Start Tailscale before pairing a phone.";
                if (state["devices"] is JsonArray list)
                    devices.Text = list.Count == 0 ? "No paired devices." : string.Join("\n", list.Select(d => d?["name"]?.GetValue<string>() ?? d?["device_id"]?.GetValue<string>() ?? "Paired device"));
                else devices.Text = "";
                qr.Invalidate();
            }
            UpdateStatus(state);
            content.Children.Add(qr);
            content.Children.Add(info);
            content.Children.Add(uriText);
            content.Children.Add(warning);
            content.Children.Add(devices);
            var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            actions.Children.Add(Button("Rotate PIN", async () => { _core.RotateLinkPin(); UpdateStatus(_core.GetLinkStatus()); await Task.CompletedTask; }));
            actions.Children.Add(Button("Revoke devices", async () => { _core.RevokeLinkDevices(); UpdateStatus(_core.GetLinkStatus()); await Task.CompletedTask; }));
            actions.Children.Add(Button("Stop Link", async () => { _core.StopLink(); UpdateStatus(_core.GetLinkStatus()); await Task.CompletedTask; }));
            content.Children.Add(actions);
            try { await new ContentDialog { Title = "AfterTake Link", Content = content, CloseButtonText = "Close", XamlRoot = _root.XamlRoot }.ShowAsync(); }
            finally { qr.RemoveFromVisualTree(); }
        });
    }

    private static string LinkHost(JsonObject status) =>
        status["pairing_host"]?.GetValue<string>() ?? status["bind_host"]?.GetValue<string>() ?? "No network address";

    private async Task CopyRequestAsync(string id)
    {
        await Safe(async () =>
        {
            JsonNode? text = _core.Request(id);
            string copy = Strings.Render(text) ?? "";
            var package = new DataPackage(); package.SetText(copy); Clipboard.SetContent(package);
            _core.RequestCopied(); await Alert("AI에게 요청", copy);
        });
    }

    private async Task LoadTileAsync(SpectrogramLayout layout, int tile, bool dark)
    {
        _tileLoading = true;
        try
        {
            using var pixels = await Task.Run(() => _core.CopySpectrogramTile(0, tile, dark));
            if (_disposed || _timeline is null || !ReferenceEquals(layout, _spectrum) || _spectrumDark != dark) return;
            var range = layout.VisibleTiles(_duration, _pan, _zoom);
            if (tile < range.First || tile >= range.End) return;
            _spectrumTiles[tile] = CanvasBitmap.CreateFromBytes(_timeline, pixels.Buffer, pixels.Width, pixels.Height,
                Windows.Graphics.DirectX.DirectXPixelFormat.B8G8R8A8UIntNormalized);
        }
        catch (Exception e) when (e is CoreException or InvalidOperationException or System.Runtime.InteropServices.COMException or ArgumentException)
        {
            if (ReferenceEquals(layout, _spectrum)) { _status = e.Message; ClearSpectrum(); }
        }
        finally
        {
            _tileLoading = false;
            _timeline?.Invalidate();
        }
    }

    private void DrawSpectrum(CanvasDrawingSession ds, float width, float height)
    {
        if (_spectrum is not { } layout || _duration <= 0 || width <= Gutter) return;
        bool dark = _root.ActualTheme == ElementTheme.Dark;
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
        var ds = args.DrawingSession;
        D2DColor ink = _root.ActualTheme == ElementTheme.Dark ? D2DColor.FromArgb(255, 245, 245, 247) : D2DColor.FromArgb(255, 28, 28, 30);
        D2DColor sub = _root.ActualTheme == ElementTheme.Dark ? D2DColor.FromArgb(255, 170, 170, 175) : D2DColor.FromArgb(255, 120, 120, 126);
        D2DColor red = D2DColor.FromArgb(230, 210, 64, 68), blue = D2DColor.FromArgb(210, 58, 126, 210);
        ds.Clear(_root.ActualTheme == ElementTheme.Dark ? D2DColor.FromArgb(255, 28, 28, 30) : D2DColor.FromArgb(255, 255, 255, 255));
        float w = (float)sender.ActualWidth, h = (float)sender.ActualHeight;
        if (_state?["folds"]?["show_spectrum"]?.GetValue<bool>() == true) DrawSpectrum(ds, w, h);
        ds.FillRectangle(0, 0, Gutter, h, _root.ActualTheme == ElementTheme.Dark ? D2DColor.FromArgb(255, 36, 36, 39) : D2DColor.FromArgb(255, 248, 248, 250));
        ds.DrawLine(Gutter, 42, w, 42, sub, 1);
        ds.DrawLine(Gutter, 70, w, 70, sub, 1);
        ds.DrawText("Overview", 18, 12, sub);
        ds.DrawText("Time", 18, 48, sub);
        ds.DrawText("Markers", 18, 76, sub);
        ds.DrawText("Original", 18, h * 0.36f, ink);
        ds.DrawText("Takes", 18, h * 0.58f, ink);
        ds.DrawText("Difference", 18, h * 0.76f, sub);
        if (_state?["folds"]?["show_spectrum"]?.GetValue<bool>() == true) ds.DrawText("Spectrogram", 18, h * 0.9f, sub);
        float contentWidth = Math.Max(1, w - Gutter);
        for (int i = 0; i <= 10; i++)
        {
            float x = Gutter + contentWidth * i / 10;
            ds.DrawLine(x, 34, x, h - 12, D2DColor.FromArgb(40, 120, 120, 126), 1);
            ds.DrawText(Time(_duration * (_pan + (1 / _zoom) * i / 10)), x + 3, 48, sub);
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
        if (_state?["marks"] is JsonArray marks)
            foreach (JsonNode? m in marks)
            {
                double start = m?["start"]?.GetValue<double>() ?? 0, end = m?["end"]?.GetValue<double>() ?? start;
                float x1 = Gutter + (float)((start / Math.Max(0.01, _duration) - _pan) * _zoom * contentWidth);
                float x2 = Gutter + (float)((end / Math.Max(0.01, _duration) - _pan) * _zoom * contentWidth);
                if (x2 < 0 || x1 > w) continue;
                ds.FillRectangle(Math.Max(0, x1), 46, Math.Max(2, Math.Min(w, x2) - Math.Max(0, x1)), h - 54, D2DColor.FromArgb(24, 210, 64, 68));
                ds.DrawLine(x1, 44, x1, h - 8, red, 1);
            }
        if (_state?["shown_suggestions"] is JsonArray suggestions)
        {
            D2DColor amber = D2DColor.FromArgb(220, 214, 145, 24);
            D2DColor amberFill = D2DColor.FromArgb(36, 214, 145, 24);
            foreach (JsonNode? sg in suggestions)
            {
                double start = sg?["start"]?.GetValue<double>() ?? 0, end = sg?["end"]?.GetValue<double>() ?? start;
                float x1 = Gutter + (float)((start / Math.Max(0.01, _duration) - _pan) * _zoom * contentWidth);
                float x2 = Gutter + (float)((end / Math.Max(0.01, _duration) - _pan) * _zoom * contentWidth);
                if (x2 < 0 || x1 > w) continue;
                ds.FillRectangle(Math.Max(Gutter, x1), 46, Math.Max(2, Math.Min(w, x2) - Math.Max(Gutter, x1)), h - 54, amberFill);
                ds.DrawLine(x1, 44, x1, h - 8, amber, 1.5f);
            }
        }
        if (_dragging)
        {
            float x1 = XAt(_dragStart, w), x2 = XAt(_dragEnd, w);
            ds.FillRectangle(Math.Min(x1, x2), 48, Math.Abs(x2 - x1), h - 56, D2DColor.FromArgb(35, 58, 126, 210));
        }
        float playX = XAt(_time, w);
        ds.DrawLine(playX, 42, playX, h - 4, ink, 2);
        ds.DrawCircle(playX, 42, 4, ink, 2);
    }

    private void TimelinePressed(object sender, PointerRoutedEventArgs e)
    {
        if (_timeline is null) return;
        _dragging = true; _dragStart = TimeAt(e.GetCurrentPoint(_timeline).Position.X, (float)_timeline.ActualWidth); _dragEnd = _dragStart;
        _timeline.CapturePointer(e.Pointer); _timeline.Invalidate();
    }
    private void TimelineMoved(object sender, PointerRoutedEventArgs e)
    {
        if (!_dragging || _timeline is null) return;
        _dragEnd = TimeAt(e.GetCurrentPoint(_timeline).Position.X, (float)_timeline.ActualWidth); _timeline.Invalidate();
    }
    private async void TimelineReleased(object sender, PointerRoutedEventArgs e)
    {
        if (!_dragging || _timeline is null) return;
        _dragEnd = TimeAt(e.GetCurrentPoint(_timeline).Position.X, (float)_timeline.ActualWidth); _dragging = false;
        _timeline.ReleasePointerCapture(e.Pointer); _timeline.Invalidate();
        await Safe(async () =>
        {
            if (Math.Abs(_dragEnd - _dragStart) > 0.08)
            {
                if (_easy) _selectedMark = _core.MarkRange(Math.Min(_dragStart, _dragEnd), Math.Max(_dragStart, _dragEnd));
                else _core.SongSetSelection(Math.Min(_dragStart, _dragEnd), Math.Max(_dragStart, _dragEnd));
            }
            else _core.SongClickTo(_dragEnd);
            await RefreshStateAsync();
        });
    }
    private void TimelineWheel(object sender, PointerRoutedEventArgs e)
    {
        int delta = e.GetCurrentPoint(_timeline).Properties.MouseWheelDelta;
        if (InputKeyboardSource.GetKeyStateForCurrentThread(Windows.System.VirtualKey.Control).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down)) _zoom = Math.Clamp(_zoom * (delta > 0 ? 1.2 : 0.83), 1, 32);
        else _pan = Math.Clamp(_pan - Math.Sign(delta) * 0.04 / _zoom, 0, Math.Max(0, 1 - 1 / _zoom));
        UpdateViewport();
    }

    private void UpdateViewport()
    {
        _pan = Math.Clamp(_pan, 0, Math.Max(0, 1 - 1 / _zoom));
        if (_scroll is not null) _scroll.Value = _zoom > 1 ? _pan / (1 - 1 / _zoom) * 100 : 0;
        _timeline?.Invalidate();
    }

    private static bool InEditor(DependencyObject? node)
    {
        for (; node is not null; node = VisualTreeHelper.GetParent(node))
            if (node is TextBox or NumberBox or ComboBox or ComboBoxItem or PasswordBox or RichEditBox) return true;
        return false;
    }

    private void OnKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (_disposed || _blockingCommand || _projectDir is null || _root.XamlRoot is null || InEditor(e.OriginalSource as DependencyObject)
            || InEditor(FocusManager.GetFocusedElement(_root.XamlRoot) as DependencyObject)) return;
        bool ctrl = InputKeyboardSource.GetKeyStateForCurrentThread(Windows.System.VirtualKey.Control).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down);
        bool shift = InputKeyboardSource.GetKeyStateForCurrentThread(Windows.System.VirtualKey.Shift).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down);
        try
        {
            if (IsBeatProject)
            {
                if (e.Key == Windows.System.VirtualKey.Space) _core.BeatTogglePlay();
                else if (ctrl && e.Key == Windows.System.VirtualKey.Z) { if (shift) _core.BeatRedo(); else _core.BeatUndo(); _ = RefreshStateAsync(); }
                return;
            }
            if (e.Key == Windows.System.VirtualKey.Space) _core.SongTogglePlay();
            else if (ctrl && e.Key == Windows.System.VirtualKey.Z) { if (shift) _core.Redo(); else _core.Undo(); _ = RefreshStateAsync(); }
            else if ((int)e.Key == 0xC0) _core.ToggleAB(); // VK_OEM_3: the backtick key
            else if (e.Key == Windows.System.VirtualKey.R) _core.ToggleRemoved();
            else if (e.Key == Windows.System.VirtualKey.M) { _selectedMark = _core.AddMark(); _ = RefreshStateAsync(); }
            else if (e.Key == Windows.System.VirtualKey.L && _core.TrySnapshot(out var s)) _core.SongSetLooping(!s.IsLooping);
            else if (e.Key == Windows.System.VirtualKey.Escape) { _core.CloseMark(); _ = RefreshStateAsync(); }
            else if (e.Key == Windows.System.VirtualKey.Left && InputKeyboardSource.GetKeyStateForCurrentThread(Windows.System.VirtualKey.Menu).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down)) { _selectedMark = _core.OpenAdjacentMark(-1); _ = RefreshStateAsync(); }
            else if (e.Key == Windows.System.VirtualKey.Right && InputKeyboardSource.GetKeyStateForCurrentThread(Windows.System.VirtualKey.Menu).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down)) { _selectedMark = _core.OpenAdjacentMark(1); _ = RefreshStateAsync(); }
            else if (e.Key == Windows.System.VirtualKey.Number0 || e.Key == Windows.System.VirtualKey.Number1 || e.Key == Windows.System.VirtualKey.Number2 || e.Key == Windows.System.VirtualKey.Number3 || e.Key == Windows.System.VirtualKey.Number4 || e.Key == Windows.System.VirtualKey.Number5 || e.Key == Windows.System.VirtualKey.Number6 || e.Key == Windows.System.VirtualKey.Number7 || e.Key == Windows.System.VirtualKey.Number8 || e.Key == Windows.System.VirtualKey.Number9) _core.PressDigit((int)e.Key - (int)Windows.System.VirtualKey.Number0);
            else if (e.Key == Windows.System.VirtualKey.Add) { _zoom = Math.Min(32, _zoom * 1.2); UpdateViewport(); }
            else if (e.Key == Windows.System.VirtualKey.Subtract) { _zoom = Math.Max(1, _zoom / 1.2); UpdateViewport(); }
        }
        catch (CoreException ex) { _status = ex.Message; }
    }

    // While a device or filesystem command holds the native session lock, skip polling it
    // on the UI thread. This also keeps a fast completion queued until its job id is known.
    private async Task<JsonObject> BlockingCommandAsync(Func<JsonObject> command)
    {
        if (_blockingCommand) throw new InvalidOperationException("A command is in progress.");
        _blockingCommand = true;
        try { return await Task.Run(command); }
        finally { _blockingCommand = false; }
    }

    private async Task Safe(Func<Task> action)
    {
        if (_blockingCommand || _disposed) return;
        try { await action(); }
        catch (Exception e) when (e is CoreException or IOException or UnauthorizedAccessException or InvalidOperationException or JsonException)
        { _status = e.Message; await Alert("AfterTake", e.Message); }
    }
    private async Task Alert(string title, string message)
    {
        try { await new ContentDialog { Title = title, Content = new TextBlock { Text = message, TextWrapping = TextWrapping.Wrap }, CloseButtonText = "닫기", XamlRoot = _root.XamlRoot }.ShowAsync(); }
        catch { }
    }
    private Button Button(string label, Func<Task> action)
    {
        var button = new Button { Content = label, Padding = new Thickness(10, 6, 10, 6), MinWidth = 36 };
        button.Content = Strings.Has(label) ? Strings.T(label) : label;
        button.Click += async (_, _) => await Safe(action); return button;
    }
    private static Border Meter() => new() { Width = 62, Height = 8, CornerRadius = new CornerRadius(4), Background = new SolidColorBrush(D2DColor.FromArgb(255, 232, 232, 235)), Child = new Border { Width = 2, HorizontalAlignment = HorizontalAlignment.Left, Background = new SolidColorBrush(D2DColor.FromArgb(255, 58, 126, 210)), CornerRadius = new CornerRadius(4) } };
    private static void SetMeter(Border? border, double value)
    {
        if (border?.Child is Border fill) fill.Width = Math.Clamp(value, 0, 1) * border.Width;
    }
    private float XAt(double time, float width) => Gutter + (float)((time / Math.Max(0.01, _duration) - _pan) * _zoom * Math.Max(1, width - Gutter));
    private double TimeAt(double x, float width) => Math.Clamp((_pan + ((x - Gutter) / Math.Max(1, width - Gutter)) / _zoom) * _duration, 0, Math.Max(0.01, _duration));
    private static string Time(double seconds)
    {
        if (!double.IsFinite(seconds) || seconds < 0) seconds = 0;
        int minutes = (int)(seconds / 60); return $"{minutes:00}:{seconds % 60:00.0}";
    }
    private static string T(string key, string fallback) => Strings.Has(key) ? Strings.T(key) : fallback;
    private static Brush Brush(string key, byte r, byte g, byte b) => Application.Current.Resources.TryGetValue(key, out object? brush) && brush is Brush value ? value : new SolidColorBrush(D2DColor.FromArgb(255, r, g, b));
}
