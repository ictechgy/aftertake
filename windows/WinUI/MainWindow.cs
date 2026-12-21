// MainWindow.cs: the app's one window. It is the shell: the library and the two workbenches it switches
// between, the song workbench's transport bar and footer, and the project it has open.
//
// What it is made of:
//   State/EventPump.cs        the 16 ms tick (snapshot, events) and the one refresh at a time
//   State/EngineJobs.cs       the engine job the footer follows; who waits for a retake commit
//   Input/Shortcuts.cs        the keys
//   Views/TimelineCanvas.cs   the timeline (Win2D): waveform, markers, the spectrogram's tiles, the pointer
//   Views/SidePanel.cs        the markers and the open marker's tools (a part of this class)
//   Views/Dialogs/            retake, Link, stems, the release checklist, the notices
//   Views/Ui.cs               brushes, texts, the meter
//   BeatWorkbenchView.cs      the beat workbench (a part of this class)
// The views and dialogs know the window as an IWorkbench (Views/IWorkbench.cs).

using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using AfterTake.Core;
using Microsoft.UI;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage.Pickers;
using WinRT.Interop;

namespace AfterTake;

public sealed partial class MainWindow : Window, IDisposable, IWorkbench, EventPump.ISink
{
    private readonly AfterTakeCoreClient _core;
    private readonly Grid _root = new();
    private readonly Grid _contentHost = new();
    private readonly Border _updateBadgeHost = new()
    {
        HorizontalAlignment = HorizontalAlignment.Right,
        VerticalAlignment = VerticalAlignment.Bottom,
        Margin = new Thickness(0, 0, 20, 20),
        Visibility = Visibility.Collapsed,
    };
    private readonly UpdateChecker _updater = new();
    private UpdateInfo? _availableUpdate;
    private UpdateCheckResult? _lastUpdateResult;
    private readonly EngineJobs _jobs;
    private readonly TimelineCanvas _timeline;
    private readonly EventPump _pump;
    private JsonObject? _state;
    private string? _projectDir;
    private int _projectVersion;
    private bool _blockingCommand;
    private bool _forceClosing;
    private string? _selectedMark;
    private bool _detailStage = true;
    private string? _soundPickerMarkId;
    private bool _showManualTools;
    private bool _disposed;
    private TextBlock? _timeLabel;
    private TextBlock? _slotLabel;
    private TextBlock? _statusLabel;
    private TextBlock? _progressLabel;
    private ProgressBar? _progressBar;
    private Button? _cancelButton;
    private Button? _playButton;
    private Border? _meterL;
    private Border? _meterR;
    private string _status = "AfterTake";
    private long? _importJob, _exportJob;
    private string? _exportedFolder;
    private bool _beatNoticeShown;
    private static readonly bool PhoneLinkAvailable = false;
    private enum WorkbenchView { None, Library, Song, Beat }
    private WorkbenchView _viewKind;
    private Grid? _songLayout;
    private Border? _songTransportHost;
    private Border? _songSidePanelHost;
    private int _speedIndex = 3;

    public MainWindow(AfterTakeCoreClient core)
    {
        _core = core;
        _jobs = new EngineJobs(core);
        _timeline = new TimelineCanvas(this);
        _pump = new EventPump(core, DispatcherQueue, this);
        Title = "AfterTake";
        Content = _root;
        _root.Background = Ui.Brush("AfterTakeCanvasBrush");
        _root.RequestedTheme = ElementTheme.Light;
        _root.Children.Add(_contentHost);
        _root.Children.Add(_updateBadgeHost);
        SetWindowIcon();
        try { AppWindow.Resize(new Windows.Graphics.SizeInt32(1440, 900)); } catch { }
        ShowLibrary();
        _pump.Start();
        Shortcuts.Attach(this, _timeline);
        AppWindow.Closing += OnWindowClosing;
        _ = RunScheduledUpdateCheckAsync();
    }

    private async void OnWindowClosing(AppWindow sender, AppWindowClosingEventArgs args)
    {
        if (_disposed || _forceClosing || _projectDir is null) return;
        args.Cancel = true;
        await CloseProjectAsync();
        if (_projectDir is null && !_disposed)
        {
            _forceClosing = true;
            Close();
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _pump.Stop();
        ResetSongShell();
        ResetBeatShell();
        _viewKind = WorkbenchView.None;
        _timeline.Detach();
        _timeline.ClearSpectrum();
    }

    private void ResetSongShell()
    {
        _songLayout = null;
        _songTransportHost = null;
        _songSidePanelHost = null;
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

    // MARK: the tick (EventPump.ISink)

    bool EventPump.ISink.Polling => !(_disposed || _blockingCommand);

    bool EventPump.ISink.Refreshable => !(_projectDir is null || _disposed);

    void EventPump.ISink.Snapshot(TransportSnapshot snap)
    {
        bool redraw = _timeline.Follow(snap);
        if (_timeLabel is not null) _timeLabel.Text = $"{Ui.Time(snap.Time)} / {Ui.Time(snap.Duration)}";
        if (_playButton is not null) _playButton.Content = snap.IsPlaying ? "Ⅱ" : "▶";
        if (_slotLabel is not null) _slotLabel.Text = Strings.Render(_state?["audio"]?["active_label"]) ?? $"{Ui.T("원본", "원본")} · {snap.ActiveSlot}";
        Ui.SetMeter(_meterL, snap.LevelL);
        Ui.SetMeter(_meterR, snap.LevelR);
        if (redraw) _timeline.Invalidate();
    }

    async Task<bool> EventPump.ISink.EventAsync(JsonObject ev)
    {
        string type = ev["type"]?.GetValue<string>() ?? "";
        if (type == "output_error")
        {
            if (_playButton is not null) _playButton.Content = "▶";
            _status = EngineJobs.ErrorMessage("output_error");
            if (_statusLabel is not null) _statusLabel.Text = _status;
            await Alert("AfterTake", _status);
            return false;
        }
        if (type == "engine_progress")
        {
            if (!_jobs.Progressed(ev)) return false;
            if (_progressLabel is not null) _progressLabel.Text = _jobs.Progress;
            if (_progressBar is not null)
            {
                if (_jobs.Percent is double value)
                { _progressBar.IsIndeterminate = false; _progressBar.Value = value; }
                else _progressBar.IsIndeterminate = true;
                _progressBar.Visibility = Visibility.Visible;
            }
            if (_cancelButton is not null) _cancelButton.Visibility = _jobs.Job is null ? Visibility.Collapsed : Visibility.Visible;
            return false;
        }
        if (type == "engine_done")
        {
            bool active = _jobs.Finished(ev);
            if (active)
            {
                if (_progressLabel is not null) _progressLabel.Text = _jobs.Progress;
                if (_progressBar is not null)
                {
                    _progressBar.IsIndeterminate = false;
                    _progressBar.Visibility = Visibility.Collapsed;
                }
                if (_cancelButton is not null) _cancelButton.Visibility = Visibility.Collapsed;
            }
            _jobs.RetakeFinished(ev);
            long? job = EngineJobs.JobOf(ev);
            bool success = ev["ok"]?.GetValue<bool>() == true;
            bool cancelled = ev["error"]?["code"]?.GetValue<string>() == "engine_cancelled";
            if (job is not null && job == _importJob)
            {
                _importJob = null;
                RefreshLibrary();
                if (!success)
                {
                    if (!cancelled) await Alert(Strings.T("곡을 가져오지 못했어요"), _jobs.Progress);
                }
                else if (ResultFolder(ev) is string folder) await OpenProjectAsync(folder);
                else await Alert(Strings.T("곡을 가져오지 못했어요"), Strings.T("가져온 프로젝트 폴더를 찾지 못했어요. 곡 목록에서 다시 열어 주세요."));
                return false;
            }
            if (job is not null && job == _exportJob)
            {
                _exportJob = null;
                if (success && _projectDir is not null) _exportedFolder = ResultFolder(ev);
            }
            if (active && !success && !cancelled && ev["app"]?.GetValue<string>() != "retake")
                await Alert("AfterTake", _jobs.Progress);
            if (active && _projectDir is null) RefreshLibrary();
            return true;
        }
        return type is "files_changed" or "link_changed" or "mobile_ops_applied";
    }

    private Task RefreshStateAsync() => _pump.RefreshAsync();

    async Task EventPump.ISink.RefreshOnceAsync()
    {
        int version = _projectVersion;
        try
        {
            bool beat = IsBeatProject;
            JsonObject state = beat ? await _core.CommandAsync(new { type = "GetBeatState" }) : await _core.GetAppStateAsync();
            if (_disposed || version != _projectVersion) return;
            _state = state;
            if (beat) { if (!_pump.RefreshPending) ShowBeatWorkbench(); return; }
            _detailStage = state["detail_stage"]?.GetValue<bool>() ?? !(state["easy"]?.GetValue<bool>() ?? !_detailStage);
            _selectedMark = state["selected_mark"]?.GetValue<string>();
            await LoadComparisonPeaksAsync(version);
            if (!_disposed && version == _projectVersion && !_pump.RefreshPending) ShowWorkbench();
        }
        catch (CoreException e) when (e.IsExpectedRefusal) { _status = EngineJobs.ErrorMessage(e); }
        catch (Exception e) { App.LogCrash("MainWindow.RefreshOnceAsync", e, e.Message); _status = EngineJobs.ErrorMessage(e); }
    }

    // MARK: the window as its views and dialogs see it (IWorkbench)

    AfterTakeCoreClient IWorkbench.Core => _core;
    EngineJobs IWorkbench.Jobs => _jobs;
    FrameworkElement IWorkbench.Root => _root;
    DispatcherQueue IWorkbench.Dispatcher => DispatcherQueue;
    IntPtr IWorkbench.WindowHandle => WindowNative.GetWindowHandle(this);
    JsonObject? IWorkbench.State => _state;
    bool IWorkbench.HasProject => _projectDir is not null;
    bool IWorkbench.IsBeatProject => IsBeatProject;
    bool IWorkbench.IsDetailStage => _detailStage;
    Task IWorkbench.ToggleDetailStageAsync() => ToggleDetailStageAsync();
    void IWorkbench.StepSpeed(int delta)
    {
        _speedIndex = Math.Clamp(_speedIndex + delta, 0, 3);
        _core.Command(new { type = "SetSpeed", rate = new[] { 0.25, 0.5, 0.75, 1.0 }[_speedIndex] });
        _ = RefreshStateAsync();
    }

    private async Task ToggleDetailStageAsync()
    {
        _detailStage = !_detailStage;
        _core.SetSongEasy(!_detailStage);
        await RefreshStateAsync();
    }
    bool IWorkbench.IsClosed => _disposed;
    bool IWorkbench.IsBusy => _blockingCommand;
    void IWorkbench.SelectMark(string? id) => _selectedMark = id;
    void IWorkbench.Report(string status) => _status = status;
    void IWorkbench.ShowStatus(string status)
    {
        if (_statusLabel is not null) _statusLabel.Text = _status = status;
    }
    Task<JsonObject> IWorkbench.BlockingCommandAsync(Func<JsonObject> command) => BlockingCommandAsync(command);
    Task IWorkbench.Safe(Func<Task> action) => Safe(action);
    Task IWorkbench.Alert(string title, string message) => Alert(title, message);
    Button IWorkbench.Button(string label, Func<Task> action) => Button(label, action);
    Task IWorkbench.RefreshStateAsync() => RefreshStateAsync();

    // MARK: the dialogs (Views/Dialogs)

    private Task SeparateStemsAsync() => new StemsDialog(this).SeparateAsync();

    private Task ImportExternalStemsAsync() => new StemsDialog(this).ImportAsync();

    private Task ShowCustomStemRunnersAsync() => new StemsDialog(this).CustomRunnersAsync();

    private Task ShowVocalRetakeAsync(string markId, JsonObject selected) => new RetakeDialog(this).ShowAsync(markId, selected);

    private Task ShowChecklistAsync() => Safe(() => new ChecklistDialog(this).ShowAsync());

    private Task ShowNoticesAsync() => NoticesDialog.ShowAsync(_root);

    private Task ShowUpdateDialogAsync(bool recheck) => Safe(async () =>
    {
        UpdateCheckResult? initial = recheck ? null : _lastUpdateResult;
        await UpdateDialog.ShowAsync(_root, _updater, initial, SetAvailableUpdate);
    });

    private void SetAvailableUpdate(UpdateInfo? info)
    {
        _availableUpdate = info;
        if (_disposed || !_updater.IsBadgeVisible(info))
        {
            _updateBadgeHost.Child = null;
            _updateBadgeHost.Visibility = Visibility.Collapsed;
            return;
        }
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, VerticalAlignment = VerticalAlignment.Center };
        row.Children.Add(new TextBlock
        {
            Text = Strings.T("새 버전 %@", $"v{info!.Version}"),
            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
            VerticalAlignment = VerticalAlignment.Center,
        });
        var updateBtn = new Button
        {
            Content = Strings.T("업데이트하기"),
            Padding = new Thickness(10, 4, 10, 4),
        };
        updateBtn.Click += async (_, _) => await ShowUpdateDialogAsync(recheck: false);
        row.Children.Add(updateBtn);
        var dismissBtn = new Button
        {
            Content = "×",
            Padding = new Thickness(8, 2, 8, 2),
            MinWidth = 28,
        };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(dismissBtn, Strings.T("이 알림 닫기"));
        dismissBtn.Click += (_, _) =>
        {
            if (_availableUpdate is UpdateInfo current) _updater.DismissBadge(current);
            SetAvailableUpdate(null);
        };
        row.Children.Add(dismissBtn);
        _updateBadgeHost.Child = new Border
        {
            Background = Ui.Brush("AfterTakeSurfaceBrush"),
            BorderBrush = Ui.Brush("AfterTakeHairlineBrush"),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(14, 10, 10, 10),
            Child = row,
        };
        _updateBadgeHost.Visibility = Visibility.Visible;
    }

    private async Task RunScheduledUpdateCheckAsync()
    {
        if (!_updater.ShouldRunScheduledCheck(isSelfCheck: false)) return;
        try
        {
            await Task.Delay(3000);
            if (_disposed) return;
            UpdateCheckResult result = await _updater.CheckAsync(manual: false);
            if (_disposed) return;
            _lastUpdateResult = result;
            if (result.Status == UpdateCheckStatus.Available && result.Update is UpdateInfo info)
                DispatcherQueue.TryEnqueue(() => SetAvailableUpdate(info));
        }
        catch { }
    }

    private Task ShowLinkAsync() => PhoneLinkAvailable
        ? Safe(() => new LinkDialog(this).ShowAsync())
        : Alert(Strings.T("휴대폰 앱 연결 준비 중"), Strings.T("iPhone 앱(AfterTake Link) 연결 기능은 현재 준비 중이에요. 정식 출시 후 이용하실 수 있어요."));

    // MARK: the library

    private void ShowLibrary()
    {
        _projectDir = null;
        _state = null;
        _exportJob = null;
        _exportedFolder = null;
        ResetSongShell();
        ResetBeatShell();
        _viewKind = WorkbenchView.Library;
        _playButton = null; _timeLabel = null; _slotLabel = null; _meterL = null; _meterR = null;
        _statusLabel = null; _progressLabel = null; _progressBar = null; _cancelButton = null;
        _timeline.Detach();
        _timeline.ClearSpectrum();
        _contentHost.Children.Clear();
        var page = new Grid { RowSpacing = 22, Background = Ui.Brush("AfterTakeCanvasBrush") };
        page.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        page.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        page.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        var top = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10, VerticalAlignment = VerticalAlignment.Center };
        top.Children.Add(new TextBlock { Text = "AfterTake", FontSize = 30, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, Margin = new Thickness(0, 0, 20, 0) });
        top.Children.Add(Button(Ui.T("곡 가져오기…", "곡 가져오기…"), ImportFileAsync));
        top.Children.Add(Button(Ui.T("폴더 열기…", "폴더 열기…"), PickProjectAsync));
        top.Children.Add(Button(Ui.T("AfterTake Link", "AfterTake Link"), ShowLinkAsync));
        top.Children.Add(Button(Ui.T("새 비트…", "새 비트…"), CreateBeatAsync));
        top.Children.Add(Button(Ui.T("이용 안내 · 고지", "이용 안내 · 고지"), ShowNoticesAsync));
        top.Children.Add(Button(Ui.T("업데이트 확인…", "업데이트 확인…"), () => ShowUpdateDialogAsync(recheck: true)));
        foreach (var control in top.Children.OfType<Control>()) control.IsEnabled = _importJob is null;
        page.Children.Add(top);
        var intro = new TextBlock { Text = Ui.T("곡을 골라 작업을 이어가세요.", "곡을 골라 작업을 이어가세요."), FontSize = 17, Foreground = Ui.Brush("AfterTakeSubBrush") };
        Grid.SetRow(intro, 1); page.Children.Add(intro);
        var list = new StackPanel { Spacing = 8 };
        var scroll = new ScrollViewer { Content = list, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        scroll.IsEnabled = _importJob is null;
        Grid.SetRow(scroll, 2); page.Children.Add(scroll);
        page.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        PopulateFooter(page, 3);
        _contentHost.Children.Add(new Border { Padding = new Thickness(44), Child = page, Background = Ui.Brush("AfterTakeCanvasBrush") });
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
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { _status = EngineJobs.ErrorMessage(e); UpdateFooter(); }
        if (list.Children.Count == 0)
            list.Children.Add(new TextBlock { Text = Ui.T("아직 곡이 없어요. 곡을 가져오거나 폴더를 열어 주세요.", "아직 곡이 없어요. 곡을 가져오거나 폴더를 열어 주세요."), Margin = new Thickness(0, 14, 0, 0), Foreground = Ui.Brush("AfterTakeSubBrush") });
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
        var job = _core.Command(new { type = "RunEngine", args = new[] { "import", "--json", "--", file.Path } });
        _importJob = EngineJobs.JobOf(job);
        _jobs.Begin(Strings.T("오디오 가져오는 중…"));
        _jobs.Track(_importJob);
        ShowLibrary();
    }

    private static string? ResultFolder(JsonObject ev)
    {
        try
        {
            string? path = JsonNode.Parse(ev["stdout"]?.GetValue<string>() ?? "")?["folder"]?.GetValue<string>();
            return Path.IsPathFullyQualified(path ?? "") && Directory.Exists(path) ? path : null;
        }
        catch (Exception e) when (e is JsonException or InvalidOperationException) { return null; }
    }

    // MARK: the project

    private async Task OpenProjectAsync(string folder)
    {
        await Safe(async () =>
        {
            string? previousDir = _projectDir;
            while (true)
            {
                try
                {
                    await _core.CommandAsync(new { type = "OpenProject", dir = folder });
                    break;
                }
                catch (CoreException ex) when (previousDir is not null && ex.Message.Contains("marks.json", StringComparison.OrdinalIgnoreCase))
                {
                    int choice = await ConfirmUnsavedLeaveAsync();
                    if (choice == 1) continue;
                    if (choice == 2)
                    {
                        await _core.CommandAsync(new { type = "OpenProject", dir = folder, force = true });
                        break;
                    }
                    return;
                }
            }
            _projectDir = null;
            _projectVersion++;
            _viewKind = WorkbenchView.None;
            ResetSongShell();
            ResetBeatShell();
            _speedIndex = 3;
            _soundPickerMarkId = null;
            _showManualTools = false;
            _timeline.ClearSpectrum();
            _timeline.ResetView();
            string projectFile = Path.Combine(folder, "project.json");
            if (File.Exists(projectFile))
            {
                using JsonDocument doc = JsonDocument.Parse(await File.ReadAllTextAsync(projectFile));
                string? kind = doc.RootElement.TryGetProperty("kind", out JsonElement projectKind) ? projectKind.GetString() : null;
                if (kind == "beat")
                {
                    _timeline.ClearPeaks(); _timeline.ClearComparison();
                    _beatSectionId = null; _beatPatternBar = 0; _beatLooping = false; _beatMetronome = false;
                    _state = _core.GetBeatState();
                    _projectDir = folder;
                    ShowBeatWorkbench();
                    // --self-check and binding tests never create a MainWindow.
                    if (!_beatNoticeShown)
                    {
                        _beatNoticeShown = true;
                        await Alert(Strings.T("비트 만들기 (베타)"), Strings.T("비트 만들기 기능은 현재 베타 모드여서 일부 기능이 완벽하지 않을 수 있어요."));
                    }
                    return;
                }
                if (doc.RootElement.TryGetProperty("audio", out JsonElement audio) && audio.ValueKind == JsonValueKind.String)
                    await _core.CommandAsync(new { type = "LoadAudioSlot", slot = 0, path = audio.GetString() });
            }
            JsonObject peaks = await _core.CommandAsync(new { type = "ComputePeaks", slot = 0 });
            int blocks = peaks["blocks"]?.GetValue<int>() ?? 0;
            var peakMin = new float[blocks]; var peakMax = new float[blocks];
            _timeline.SetPeaks(peakMin, peakMax);
            if (blocks > 0) _core.CopyPeaks(0, 0, peakMin, peakMax);
            _timeline.ClearComparison();
            _state = await _core.GetAppStateAsync();
            _detailStage = _state["detail_stage"]?.GetValue<bool>() ?? !(_state["easy"]?.GetValue<bool>() ?? !_detailStage);
            _projectDir = folder;
            ShowWorkbench();
        });
    }

    private async Task CloseProjectAsync()
    {
        await Safe(async () =>
        {
            while (true)
            {
                try
                {
                    await _core.CommandAsync(new { type = "CloseProject" });
                    break;
                }
                catch (CoreException)
                {
                    int choice = await ConfirmUnsavedLeaveAsync();
                    if (choice == 1) continue;
                    if (choice == 2)
                    {
                        await _core.CommandAsync(new { type = "CloseProject", force = true });
                        break;
                    }
                    return;
                }
            }
            _projectDir = null; _state = null; _speedIndex = 3; _soundPickerMarkId = null; _showManualTools = false; _timeline.ClearPeaks();
            _beatSectionId = null; _beatPatternBar = 0; _beatLooping = false; _beatMetronome = false;
            _projectVersion++;
            ShowLibrary();
        });
    }

    // 1 = Retry, 2 = Discard & Close, 0 = Cancel
    private async Task<int> ConfirmUnsavedLeaveAsync()
    {
        try
        {
            var dialog = new ContentDialog
            {
                Title = Ui.T("편집 내용을 저장하지 못했어요", "편집 내용을 저장하지 못했어요"),
                Content = new TextBlock
                {
                    Text = Ui.T("변경 사항이 아직 저장되지 않아 화면을 닫지 않았어요. 저장 권한을 확인한 뒤 다시 시도하거나 복구 사본을 저장하세요.", "변경 사항이 아직 저장되지 않아 화면을 닫지 않았어요. 저장 권한을 확인한 뒤 다시 시도하세요."),
                    TextWrapping = TextWrapping.Wrap,
                },
                PrimaryButtonText = Ui.T("다시 시도", "다시 시도"),
                SecondaryButtonText = Ui.T("지우고 닫기", "지우고 닫기"),
                CloseButtonText = Ui.T("취소", "취소"),
                DefaultButton = ContentDialogButton.Primary,
                XamlRoot = _root.XamlRoot,
            };
            var result = await dialog.ShowAsync();
            return result == ContentDialogResult.Primary ? 1 : result == ContentDialogResult.Secondary ? 2 : 0;
        }
        catch { return 0; }
    }

    private async Task LoadComparisonPeaksAsync(int version)
    {
        string? candidateId = _state?["open_mark"]?["compare_fix"]?.GetValue<string>();
        if (candidateId is null) { _timeline.ClearComparison(); return; }
        JsonArray? rows = _state?["open_mark"]?["rows"] as JsonArray;
        JsonObject? candidate = rows?.SelectMany(r => (r?["members"] as JsonArray)?.OfType<JsonObject>() ?? [])
            .FirstOrDefault(c => c["id"]?.GetValue<string>() == candidateId);
        int? slot = candidate?["slot"]?.GetValue<int>();
        if (slot is null || slot == 0 || slot == _timeline.CompareSlot) return;
        try
        {
            JsonObject info = await _core.CommandAsync(new { type = "ComputePeaks", slot });
            if (_disposed || version != _projectVersion) return;
            int blocks = info["blocks"]?.GetValue<int>() ?? 0;
            var min = new float[blocks]; var max = new float[blocks];
            if (blocks > 0 && _core.CopyPeaks(slot.Value, 0, min, max) == blocks)
            { _timeline.SetComparison(slot, min, max); }
        }
        catch (CoreException) { if (version == _projectVersion) { _timeline.ClearComparison(); } }
    }

    // MARK: the song workbench

    private void ShowWorkbench()
    {
        if (_viewKind != WorkbenchView.Song || _songLayout is null || _songTransportHost is null || _songSidePanelHost is null)
        {
            ResetBeatShell();
            _timeline.Detach();
            _contentHost.Children.Clear();
            var layout = new Grid { RowSpacing = 1, Background = Ui.Brush("AfterTakeHairlineBrush") };
            layout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            layout.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            layout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

            _songTransportHost = new Border();
            Grid.SetRow(_songTransportHost, 0);
            layout.Children.Add(_songTransportHost);

            var body = new Grid { ColumnSpacing = 1, Background = Ui.Brush("AfterTakeHairlineBrush") };
            body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(344) });
            Grid.SetRow(body, 1);
            layout.Children.Add(body);

            body.Children.Add(_timeline.Attach());

            _songSidePanelHost = new Border();
            Grid.SetColumn(_songSidePanelHost, 1);
            body.Children.Add(_songSidePanelHost);

            PopulateFooter(layout);
            _songLayout = layout;
            _contentHost.Children.Add(layout);
            _viewKind = WorkbenchView.Song;
        }
        else
        {
            UpdateFooter();
        }

        _songTransportHost.Child = BuildTransportBar();
        _songSidePanelHost.Child = BuildSidePanel();

        // Marker and overview folds have independent preferences. A marker change can
        // reveal the lane without a click on the spectrum toggle.
        _timeline.ShowSpectrum(_detailStage && _state?["folds"]?["show_spectrum"]?.GetValue<bool>() == true);
        _timeline.Invalidate();
    }

    private FrameworkElement BuildTransportBar()
    {
        var panel = new StackPanel { Spacing = 8, Padding = new Thickness(18, 12, 18, 12), Background = Ui.Brush("AfterTakeSurfaceBrush") };

        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
        panel.Children.Add(new ScrollViewer { Content = row, HorizontalScrollMode = ScrollMode.Enabled,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Auto, VerticalScrollMode = ScrollMode.Disabled });
        row.Children.Add(Button(Ui.T("‹ 곡 목록", "‹ 곡 목록"), CloseProjectAsync));
        row.Children.Add(new TextBlock { Text = Strings.Render(_state?["project"]?["title"]) ?? Path.GetFileName(_projectDir), FontSize = 18, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(8, 0, 14, 0) });
        row.Children.Add(Button(_detailStage ? Ui.T("접기", "접기") : Ui.T("정밀 보기", "정밀 보기"), ToggleDetailStageAsync));
        row.Children.Add(Button("|<", async () => { _core.SongSeek(0); await Task.CompletedTask; }));
        _playButton = Button("▶", async () => { _core.SongTogglePlay(); await Task.CompletedTask; }); row.Children.Add(_playButton);
        _timeLabel = new TextBlock { Text = "00:00 / 00:00", FontFamily = new Microsoft.UI.Xaml.Media.FontFamily("Consolas"), VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(5, 0, 5, 0) }; row.Children.Add(_timeLabel);
        _slotLabel = new TextBlock { Text = Ui.T("원본", "원본"), VerticalAlignment = VerticalAlignment.Center, Foreground = Ui.Brush("AfterTakeSubBrush") }; row.Children.Add(_slotLabel);
        row.Children.Add(Button("구간 반복", async () => { _core.SongSetLooping(!_core.TrySnapshot(out var s) || !s.IsLooping); await Task.CompletedTask; }));
        row.Children.Add(new TextBlock { Text = "L", VerticalAlignment = VerticalAlignment.Center }); _meterL = Ui.Meter(); row.Children.Add(_meterL);
        row.Children.Add(new TextBlock { Text = "R", VerticalAlignment = VerticalAlignment.Center }); _meterR = Ui.Meter(); row.Children.Add(_meterR);
        var speed = new ComboBox { Width = 82, ItemsSource = new[] { "0.25x", "0.5x", "0.75x", "1x" }, SelectedIndex = _speedIndex };
        speed.SelectionChanged += (_, _) =>
        {
            _speedIndex = Math.Clamp(speed.SelectedIndex, 0, 3);
            _core.Command(new { type = "SetSpeed", rate = new[] { 0.25, 0.5, 0.75, 1.0 }[_speedIndex] });
        };
        row.Children.Add(speed);
        row.Children.Add(Button("음량 맞춤", async () => { bool on = !_core.TrySnapshot(out var snap) || !snap.IsLoudnessMatched; _core.Command(new { type = "SetLoudnessMatch", on }); await Task.CompletedTask; }));
        row.Children.Add(Button("곡 점검", async () => { var job = _core.Command(new { type = "RunCheckup" }); _jobs.Track(EngineJobs.JobOf(job) ?? _jobs.Job); await Task.CompletedTask; }));
        row.Children.Add(Button("스템 분리", SeparateStemsAsync));
        row.Children.Add(Button("외부 스템 가져오기", ImportExternalStemsAsync));
        row.Children.Add(Button("커스텀 러너", ShowCustomStemRunnersAsync));
        if (StemSummaryBadge() is string stemBadge)
            row.Children.Add(new Border
            {
                Padding = new Thickness(8, 4, 8, 4),
                CornerRadius = new CornerRadius(5),
                Background = Ui.Brush("AfterTakeSurfaceBrush"),
                VerticalAlignment = VerticalAlignment.Center,
                Child = new TextBlock { Text = stemBadge, FontSize = 12, Foreground = Ui.Brush("AfterTakeSubBrush") },
            });
        var finish = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        panel.Children.Add(finish);
        finish.Children.Add(Button("완성본 만들기", () => MasterAsync(false)));
        finish.Children.Add(Button("완성본 저장…", () => MasterAsync(true)));
        finish.Children.Add(Button("폴더 열기", OpenOutputFolderAsync));
        finish.Children.Add(Button("발매 전 점검표", ShowChecklistAsync));
        row.Children.Add(Button("Link", ShowLinkAsync));
        row.Children.Add(Button(Ui.T("이용 안내 · 고지", "이용 안내 · 고지"), ShowNoticesAsync));
        row.Children.Add(Button(Ui.T("업데이트 확인…", "업데이트 확인…"), () => ShowUpdateDialogAsync(recheck: true)));
        if (_state?["stems"]?["can_restore_backup"]?.GetValue<bool>() == true)
            row.Children.Add(Button("이전 스템 복원", async () => { _core.RestoreStemsBackup(); await RefreshStateAsync(); }));
        if (_state?["master"] is JsonObject master && master["loaded"]?.GetValue<bool>() == true)
            finish.Children.Add(Button("완성본 듣기", async () => { _core.ListenMaster(); await Task.CompletedTask; }));
        if (_state?["codec"] is JsonArray codecs)
            foreach (JsonNode? codec in codecs)
                if (codec?["ready"]?.GetValue<bool>() == true && codec["preset"]?.GetValue<string>() is string preset)
                    row.Children.Add(Button(Strings.Render(codec["name"]) ?? preset, async () => { _core.ListenCodec(preset); await Task.CompletedTask; }));

        if (_detailStage)
        {
            var options = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            panel.Children.Add(options);
            options.Children.Add(Button(Ui.T("스펙트로그램", "스펙트로그램"), async () =>
            {
                bool on = _state?["folds"]?["show_spectrum"]?.GetValue<bool>() != true;
                _core.SetShowSpectrum(on);
                if (!on) _timeline.ClearSpectrum();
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
            options.Children.Add(_timeline.BuildScroll());
        }
        return panel;
    }

    private void PopulateFooter(Grid layout, int footerRow = 2)
    {
        var panel = new StackPanel { Spacing = 4, Padding = new Thickness(16, 8, 16, 8), Background = Ui.Brush("AfterTakeSurfaceBrush") };
        Grid.SetRow(panel, footerRow);
        layout.Children.Add(panel);
        _statusLabel = new TextBlock { TextTrimming = TextTrimming.CharacterEllipsis };
        _progressLabel = new TextBlock { FontSize = 12, Foreground = Ui.Brush("AfterTakeSubBrush") };
        _progressBar = new ProgressBar { Height = 4 };
        panel.Children.Add(_statusLabel); panel.Children.Add(_progressLabel);
        panel.Children.Add(_progressBar);
        _cancelButton = Button("취소", async () =>
        {
            _jobs.Cancel();
            UpdateFooter();
            await Task.CompletedTask;
        });
        panel.Children.Add(_cancelButton);
        UpdateFooter();
    }

    private void UpdateFooter()
    {
        if (_statusLabel is not null) _statusLabel.Text = Strings.Render(_state?["status"]) ?? _status;
        if (_progressLabel is not null) _progressLabel.Text = _jobs.Progress;
        if (_progressBar is not null)
        {
            _progressBar.Visibility = _jobs.Busy ? Visibility.Visible : Visibility.Collapsed;
            _progressBar.IsIndeterminate = _jobs.Busy && _jobs.Percent is null;
            if (_jobs.Busy && _jobs.Percent is double pct) _progressBar.Value = pct;
        }
        if (_cancelButton is not null)
            _cancelButton.Visibility = _jobs.Busy && _jobs.Job is not null ? Visibility.Visible : Visibility.Collapsed;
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
            "aftertake-beat" => Ui.T("비트에서 만든 스템", "비트에서 만든 스템"),
            "external" or "import" => Ui.T("외부 스템", "외부 스템"),
            "local-mlx" or "local-onnx" => Ui.T("로컬 분리", "로컬 분리"),
            "suno" => Ui.T("Suno 스템", "Suno 스템"),
            _ => provider ?? Ui.T("스템", "스템"),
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

    private Task OpenOutputFolderAsync()
    {
        string? folder = _exportedFolder ?? _projectDir;
        if (!Directory.Exists(folder)) throw new DirectoryNotFoundException();
        System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(folder) { UseShellExecute = true });
        return Task.CompletedTask;
    }

    private static string MarkNumbers(JsonObject state, string key) =>
        string.Join(", ", (state[key] as JsonArray ?? []).Select(n => n!.GetValue<int>()));

    private async Task MasterAsync(bool export)
    {
        if (_projectDir is null || _jobs.Busy) return;
        int version = _projectVersion;
        string? destination = null;
        if (export)
        {
            var picker = new FolderPicker();
            picker.FileTypeFilter.Add("*");
            InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(this));
            destination = (await picker.PickSingleFolderAsync())?.Path;
            if (destination is null) return;
        }
        JsonObject state = await _core.GetAppStateAsync();
        if (_disposed || version != _projectVersion) return;
        string title = Strings.T(export ? "완성본 저장" : "완성본 만들기");
        string missing = MarkNumbers(state, "missing_chosen_marks");
        if (missing.Length > 0)
        {
            await Alert(title, Strings.T("마커 %@의 수정본 파일이 없어요. 다시 만들거나 원본으로 대체해야 저장할 수 있어요.", missing));
            return;
        }
        string stale = MarkNumbers(state, "stale_chosen_marks");
        bool keepOld = stale.Length > 0;
        if (keepOld || !export)
        {
            var dialog = new ContentDialog
            {
                Title = title,
                Content = keepOld
                    ? Strings.T("마커 %@의 위치나 설정이 바뀐 뒤 이펙트 수정본을 다시 만들지 않았어요. 지금 저장하면 예전 위치·설정의 소리가 들어가요. 다시 만들거나, 예전 수정본 그대로 저장한다고 골라야 저장할 수 있어요.", stale)
                    : Strings.T("이 곡의 완성본을 만들까요?"),
                PrimaryButtonText = Strings.T(keepOld ? "예전 위치/설정으로 만든 수정본 그대로 저장" : "만들기"),
                CloseButtonText = Strings.T(keepOld ? "취소하고 다시 만들기" : "취소"),
                DefaultButton = ContentDialogButton.Close,
                XamlRoot = _root.XamlRoot,
            };
            if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
        }
        if (_disposed || version != _projectVersion) return;
        var job = await BlockingCommandAsync(() => _core.StartMaster(keepOld, destination));
        _jobs.Begin(Strings.T("완성본 만드는 중…"));
        _jobs.Track(EngineJobs.JobOf(job));
        _exportedFolder = null;
        _exportJob = export ? _jobs.Job : null;
        UpdateFooter();
        await RefreshStateAsync();
    }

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

    // MARK: commands and failures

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
        catch (CoreException e) when (e.Code is "missing_fixes" or "stale_fixes")
        {
            string numbers = string.Join(", ", e.Marks);
            string message = e.Code == "missing_fixes"
                ? Strings.T("마커 %@의 수정본 파일이 없어요. 다시 만들거나 원본으로 대체해야 저장할 수 있어요.", numbers)
                : Strings.T("마커 %@의 위치나 설정이 바뀐 뒤 이펙트 수정본을 다시 만들지 않았어요. 지금 저장하면 예전 위치·설정의 소리가 들어가요. 다시 만들거나, 예전 수정본 그대로 저장한다고 골라야 저장할 수 있어요.", numbers);
            await Alert("AfterTake", message);
        }
        catch (Exception e)
        {
            if (e is not CoreException { IsExpectedRefusal: true })
                App.LogCrash("MainWindow.Safe", e, e.Message);
            _status = EngineJobs.ErrorMessage(e);
            await Alert("AfterTake", _status);
        }
    }

    private async Task Alert(string title, string message)
    {
        try { await new ContentDialog { Title = title, Content = new TextBlock { Text = message, TextWrapping = TextWrapping.Wrap }, CloseButtonText = Strings.T("닫기"), XamlRoot = _root.XamlRoot }.ShowAsync(); }
        catch { }
    }
    private Button Button(string label, Func<Task> action)
    {
        var button = new Button { Content = label, Padding = new Thickness(10, 6, 10, 6), MinWidth = 36 };
        button.Content = Strings.Has(label) ? Strings.T(label) : label;
        button.Click += async (_, _) => await Safe(action); return button;
    }
}
