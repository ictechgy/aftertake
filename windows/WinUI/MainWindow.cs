// MainWindow.cs: the app's one window. It is the shell: the library and the two workbenches it switches
// between, the song workbench's transport bar and footer, and the project it has open.
//
// What it is made of:
//   State/EventPump.cs        the 16 ms tick (snapshot, events) and the one refresh at a time
//   State/EngineJobs.cs       the engine job the footer follows; who waits for a retake commit
//   Input/Shortcuts.cs        the keys
//   Views/TimelineCanvas.cs   the timeline (Win2D): its lanes, the spectrogram's tiles, the pointer
//   Views/SongTopBar.cs       the song's transport bar and the bar over the timeline (a part of this class)
//   Views/SidePanel.cs        the markers, the check-up and the finished song (a part of this class)
//   Views/MarkerDetail.cs     the open marker's fixes and tools (a part of this class)
//   Views/Notices.cs          alerts, dialogs one at a time, the bars that stay, leaving with unsaved edits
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
using Windows.Storage.Pickers;
using WinRT.Interop;

namespace AfterTake;

public sealed partial class MainWindow : Window, IDisposable, IWorkbench, EventPump.ISink
{
    private AfterTakeCoreClient _core;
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
    private EngineJobs _jobs;
    private readonly TimelineCanvas _timeline;
    private EventPump _pump;
    private JsonObject? _state;
    private string? _projectDir;
    private int _projectVersion;
    private bool _blockingCommand;
    private bool _forceClosing;
    private bool _waitingForSetup;
    private string? _selectedMark;
    private bool _detailStage = true;
    private string? _soundPickerMarkId;
    private bool _showManualTools;
    private bool _disposed;
    private TextBlock? _timeLabel;
    private TextBlock? _slotLabel;
    private bool _shownPlaying;
    private TextBlock? _statusLabel;
    private TextBlock? _progressLabel;
    private ProgressBar? _progressBar;
    private Button? _cancelButton;
    private Button? _playButton;
    private Border? _meterL;
    private Border? _meterR;
    private string _status = "AfterTake";
    private long? _importJob, _exportJob, _codecJob;
    private string? _exportedFolder;
    private bool _opening;
    private static readonly bool PhoneLinkAvailable = false;
    private enum WorkbenchView { None, Library, Song, Beat }
    private WorkbenchView _viewKind;
    private Grid? _songLayout;
    private Border? _songTransportHost;
    private Border? _songBannerHost;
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
        ApplyTheme();
        SyncTheme();
        _root.Children.Add(_contentHost);
        _root.Children.Add(_updateBadgeHost);
        _root.Children.Add(_notices);
        SetWindowIcon();
        SetWindowSize();
        WatchPointer();
        _root.ActualThemeChanged += (_, _) => DispatcherQueue.TryEnqueue(OnActualThemeChanged);
        _root.Loaded += FirstLaunch;
        _root.PreviewKeyDown += OnTourKey;
        ShowLibrary();
        _pump.Start();
        Shortcuts.Attach(this, _timeline);
        AppWindow.Closing += OnWindowClosing;
        if (Environment.GetEnvironmentVariable("AFTERTAKE_TEST") != "1")
        {
            _ = Task.Run(() => UpdateInstaller.CleanupStaleDownloads());
            if (Environment.GetCommandLineArgs().Contains("--update-failed", StringComparer.Ordinal))
            {
                UpdateInstaller.LogFailure("setup", new InvalidDataException("Installation did not complete"));
                Notify(Strings.T("업데이트를 완료하지 못해 AfterTake를 다시 열었어요. 다시 시도해 주세요."));
            }
        }
        _ = RunScheduledUpdateCheckAsync();
    }

    private async void OnWindowClosing(AppWindow sender, AppWindowClosingEventArgs args)
    {
        if (_waitingForSetup) { args.Cancel = true; return; }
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
        _aiTimer?.Stop();
        ResetSongShell();
        ResetBeatShell();
        _viewKind = WorkbenchView.None;
        _timeline.Detach();
        _timeline.ClearSpectrum();
    }

    private void ResetSongShell()
    {
        _previousMark = null;
        _previousDetail = _previousSpectrum = _previousStems = null;
        _songLayout = null;
        _songTransportHost = null;
        _songBannerHost = null;
        _songSidePanelHost = null;
        ResetSidePanel();
    }

    /// <summary>A failure nobody waits for (App's last resort): a bar in the window, not a dialog.</summary>
    public void ShowError(string message) => Notify(message);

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
        ShowPlaying(snap.IsPlaying);
        if (_slotLabel is not null) _slotLabel.Text = HeardLabel(snap.ActiveSlot);
        Ui.SetMeter(_meterL, snap.LevelL);
        Ui.SetMeter(_meterR, snap.LevelR);
        if (redraw) _timeline.Invalidate();
        CatchUp();
    }

    /// <summary>The play button as a picture and as a name; touched only when it changes.</summary>
    private void ShowPlaying(bool playing, bool always = false)
    {
        if (_playButton is null || playing == _shownPlaying && !always) return;
        _shownPlaying = playing;
        StudioUi.SetSymbol(_playButton, playing ? "\uE769" : "\uE768", Strings.T(playing ? "일시정지" : "재생"), "Space");
    }

    Task<bool> EventPump.ISink.EventAsync(JsonObject ev)
    {
        string type = ev["type"]?.GetValue<string>() ?? "";
        // Nothing here waits for the user: the tick that carries playback waits for this method.
        if (type == "output_error")
        {
            ShowPlaying(false);
            _status = EngineJobs.ErrorMessage("output_error");
            if (_statusLabel is not null) _statusLabel.Text = _status;
            Notify(_status);
            return Task.FromResult(false);
        }
        if (type == "engine_progress")
        {
            if (!_jobs.Progressed(ev)) return Task.FromResult(false);
            if (_progressLabel is not null) _progressLabel.Text = _jobs.Progress;
            if (_progressBar is not null)
            {
                if (_jobs.Percent is double value)
                { _progressBar.IsIndeterminate = false; _progressBar.Value = value; }
                else _progressBar.IsIndeterminate = true;
                _progressBar.Visibility = Visibility.Visible;
            }
            if (_cancelButton is not null) _cancelButton.Visibility = _jobs.Job is null ? Visibility.Collapsed : Visibility.Visible;
            return Task.FromResult(false);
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
                    if (!cancelled) Notify(EngineJobs.Says(ev), Strings.T("곡을 가져오지 못했어요"));
                }
                else if (ResultFolder(ev) is string folder) _ = OpenProjectAsync(folder);
                else Notify(Strings.T("가져온 프로젝트 폴더를 찾지 못했어요. 곡 목록에서 다시 열어 주세요."), Strings.T("곡을 가져오지 못했어요"));
                return Task.FromResult(false);
            }
            if (job is not null && job == _codecJob)
            {
                _codecJob = null;
                if (success) Notify(Strings.T("코덱 미리듣기를 만들었어요"), severity: InfoBarSeverity.Success);
                else if (!cancelled) Notify(EngineJobs.Says(ev), Strings.T("코덱 미리듣기를 만들지 못했어요"));
                return Task.FromResult(true);
            }
            if (job is not null && job == _exportJob)
            {
                _exportJob = null;
                if (success && _projectDir is not null) _exportedFolder = ResultFolder(ev);
            }
            if (active && !success && !cancelled && ev["app"]?.GetValue<string>() != "retake") Notify(EngineJobs.Says(ev), _jobs.Progress);
            if (active && _projectDir is null) RefreshLibrary();
            return Task.FromResult(true);
        }
        if (type == "files_changed") FilesChanged(ev["files"].Items().Select(f => f.Word() ?? "").ToArray());
        return Task.FromResult(type is "files_changed" or "link_changed" or "mobile_ops_applied");
    }

    private Task RefreshStateAsync() => _pump.RefreshAsync();

    async Task EventPump.ISink.RefreshOnceAsync()
    {
        int version = _projectVersion;
        try
        {
            bool beat = IsBeatProject;
            if (!beat) await ReadSongFilesAsync(version);
            if (_disposed || version != _projectVersion) return;
            JsonObject state = beat ? await _core.CommandAsync(new { type = "GetBeatState" }) : await _core.GetAppStateAsync();
            if (_disposed || version != _projectVersion) return;
            _state = state;
            if (beat) { if (!_pump.RefreshPending) ShowBeatWorkbench(); return; }
            _detailStage = state["detail_stage"]?.GetValue<bool>() ?? !(state["easy"]?.GetValue<bool>() ?? !_detailStage);
            _selectedMark = state["selected_mark"]?.GetValue<string>();
            if (_selectedMark != null && _selectedMark != _previousMark) _pane = Pane.Marks;
            if (!_pump.RefreshPending) ShowWorkbench();
            _ = LoadTakeWaveformsAsync();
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
    bool IWorkbench.OverlayOpen => _tour.IsOpen;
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
    Task<ContentDialogResult> IWorkbench.ShowDialogAsync(ContentDialog dialog) => ShowDialogAsync(dialog);
    void IWorkbench.Notify(string message, string? title, InfoBarSeverity severity) => Notify(message, title, severity);
    Task IWorkbench.SaveSongAsync() => MasterAsync(true);
    Task IWorkbench.StepBackAsync() => ChangeSong(() =>
    {
        if (_soundPickerMarkId is null && !_showManualTools) CloseOpenMark();
        else
        {
            _soundPickerMarkId = null;
            _showManualTools = false;
        }
    });
    Button IWorkbench.Button(string label, Func<Task> action) => Button(label, action);
    Task IWorkbench.RefreshStateAsync() => RefreshStateAsync();

    // MARK: the dialogs (Views/Dialogs)

    private async Task SeparateStemsAsync()
    {
        await new StemsDialog(this).SeparateAsync();
        if (_jobs.Busy) Guide(ContextualGuide.StemsDownload);
    }

    private Task ImportExternalStemsAsync() => new StemsDialog(this).ImportAsync();

    private Task ShowCustomStemRunnersAsync() => new StemsDialog(this).CustomRunnersAsync();

    private Task ShowVocalRetakeAsync(string markId, JsonObject selected) => new RetakeDialog(this).ShowAsync(markId, selected);

    private Task ShowChecklistAsync() => Safe(() => new ChecklistDialog(this).ShowAsync());

    private Task ShowNoticesAsync() => NoticesDialog.ShowAsync(this);

    private Task ShowUpdateDialogAsync(bool recheck) => Safe(async () =>
    {
        UpdateCheckResult? initial = recheck ? null : _lastUpdateResult;
        await UpdateDialog.ShowAsync(this, _updater, initial, info =>
        {
            _lastUpdateResult = info is null ? null : new(UpdateCheckStatus.Available, info);
            SetAvailableUpdate(info);
        }, InstallVerifiedUpdateAsync);
    });

    private async Task InstallVerifiedUpdateAsync(FileStream verified, UpdateInstallPlan plan)
    {
        bool Busy()
        {
            if (!_jobs.Busy && !_opening && !_blockingCommand) return false;
            Notify(Strings.T("진행 중인 작업이 끝나면 다시 업데이트해 주세요."), severity: InfoBarSeverity.Warning);
            return true;
        }

        if (_disposed || _forceClosing || Busy()) return;
        if (_projectDir is not null) await CloseProjectAsync();
        if (_disposed || _forceClosing || _projectDir is not null || Busy()) return;

        _waitingForSetup = _blockingCommand = true;
        _root.IsHitTestVisible = false;
        var outcome = UpdateLaunchResult.Cancelled;
        try
        {
            ShowLibrary(); // its footer says what the window waits for while the UAC prompt is up
            Program.ReleaseRunningMutex();
            outcome = await Task.Run(() => UpdateLaunch.Start(verified, plan));
        }
        catch (Exception e)
        {
            UpdateInstaller.LogFailure("launch", e);
        }
        finally
        {
            verified.Dispose();
            if (outcome != UpdateLaunchResult.Ready) Program.ReacquireRunningMutex();
            _root.IsHitTestVisible = true;
            _waitingForSetup = _blockingCommand = false;
        }
        if (outcome != UpdateLaunchResult.Ready)
        {
            ShowLibrary();
            UpdateInstaller.LogFailure("setup", new InvalidDataException(outcome.ToString()));
            Notify(outcome switch
            {
                UpdateLaunchResult.OtherWindow => Strings.T("다른 AfterTake 창을 닫고 다시 업데이트해 주세요."),
                UpdateLaunchResult.ToolRunning => Strings.T("AfterTake에 연결된 AI 도구를 종료한 뒤 다시 업데이트해 주세요."),
                UpdateLaunchResult.TimedOut => Strings.T("설치 승인을 기다리는 시간이 지났어요. 업데이트를 다시 시도해 주세요."),
                _ => Strings.T("설치가 취소되었거나 시작되지 않았어요. 업데이트를 다시 시도해 주세요."),
            });
            return;
        }
        _forceClosing = true;
        Dispose();
        _core.Dispose();
        Close();
    }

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
        _selectedMark = null;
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
        RenewIdleSession();
        BuildLibrary();
    }

    private string ProjectsPath => Environment.GetEnvironmentVariable("AFTERTAKE_PROJECTS") is { Length: > 0 } custom
        ? custom : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "AfterTake", "Projects");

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
        foreach (string type in DropPlan.AudioTypes.Append(".zip").Concat(DropPlan.MidiTypes)) picker.FileTypeFilter.Add(type);
        InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(this));
        var files = await picker.PickMultipleFilesAsync();
        await TakeInAsync(files.Select(f => (f.Path, false)).ToArray());
    }

    private async Task ImportFolderAsync()
    {
        var picker = new FolderPicker();
        picker.FileTypeFilter.Add("*");
        InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(this));
        if (await picker.PickSingleFolderAsync() is { } folder) await TakeInAsync([(folder.Path, true)]);
    }

    /// <summary>What was picked or dropped, looked at as a whole: one song starts, anything else is said and left alone.</summary>
    private async Task TakeInAsync(IReadOnlyList<(string Path, bool Folder)> items)
    {
        if (_importJob != null || _projectDir != null) return;
        if (items.Any(i => string.IsNullOrEmpty(i.Path)))
        {
            await Alert(Strings.T("가져올 수 없는 파일이에요"), Strings.T("일부 파일의 경로를 읽지 못했어요. 다시 놓아 주세요."));
            return;
        }
        DropPlan plan = DropPlan.Of(items, folder => File.Exists(Path.Combine(folder, "project.json")));
        switch (plan.Action)
        {
            case DropAction.OpenProject: await OpenProjectAsync(plan.Paths[0]); break;
            case DropAction.Import: ImportPaths(plan.Paths); break;
            case DropAction.Nothing: break;
            default:
                (string title, string message) = plan.Action switch
                {
                    DropAction.Unsupported => ("가져올 수 없는 파일이에요", "오디오, 스템, MIDI 파일이나 Suno ZIP, 곡 폴더를 놓아 주세요."),
                    DropAction.OnlyOneProject => ("한 번에 하나만 열 수 있어요", "프로젝트 폴더는 다른 파일 없이 하나만 골라 주세요."),
                    DropAction.SeveralBundles => ("한 번에 한 곡만 가져올 수 있어요", "ZIP이나 곡 폴더는 하나씩 골라 주세요."),
                    _ => ("한 번에 한 곡만 가져올 수 있어요", "전체 곡 파일이 여러 개예요. 한 곡의 전체 곡과 스템만 함께 골라 주세요."),
                };
                string named = string.Join("\n", plan.Rejected.Take(6)) + (plan.Rejected.Count > 6 ? "\n…" : "");
                await Alert(Strings.T(title), Strings.T(message) + (named.Length == 0 ? "" : "\n\n" + named));
                break;
        }
    }

    private void ImportPaths(IReadOnlyList<string> paths)
    {
        var job = _core.Command(new { type = "RunEngine", args = new[] { "import", "--json", "--" }.Concat(paths).ToArray() });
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
        if (_opening) return;
        _opening = true;
        _contentHost.IsHitTestVisible = false;
        try { await Safe(Open); }
        finally
        {
            _opening = false;
            _contentHost.IsHitTestVisible = !_tour.IsOpen;
        }
        async Task Open()
        {
            CommitNoteDraft();
            string? previousDir = _projectDir;
            while (true)
            {
                try
                {
                    await _core.CommandAsync(new { type = "OpenProject", dir = folder });
                    break;
                }
                catch (CoreException ex) when (previousDir is not null && ex.IsUnsavedMarks)
                {
                    Leave choice = await ConfirmLeaveAsync(ex);
                    if (choice == Leave.Retry) continue;
                    if (choice == Leave.Stay) return;
                    await _core.CommandAsync(new { type = "OpenProject", dir = folder, force = true });
                    break;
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
            _timeline.ClearSong();
            string projectFile = Path.Combine(folder, "project.json");
            if (File.Exists(projectFile))
            {
                using JsonDocument doc = JsonDocument.Parse(await File.ReadAllTextAsync(projectFile));
                string? kind = doc.RootElement.TryGetProperty("kind", out JsonElement projectKind) ? projectKind.GetString() : null;
                if (kind == "beat")
                {
                    _state = _core.GetBeatState();
                    _projectDir = folder;
                    StartBeatView();
                    ShowBeatWorkbench();
                    return;
                }
                if (doc.RootElement.TryGetProperty("audio", out JsonElement audio) && audio.ValueKind == JsonValueKind.String)
                    await _core.CommandAsync(new { type = "LoadAudioSlot", slot = 0, path = audio.GetString() });
            }
            _timeline.SetPeaks(await Task.Run(() => _core.ReadWaveform(0)));
            _songFilesDue.UnionWith(SongFiles);
            await ReadSongFilesAsync(_projectVersion);
            _state = await _core.GetAppStateAsync();
            _timeline.ResetView();
            _detailStage = _state["detail_stage"]?.GetValue<bool>() ?? !(_state["easy"]?.GetValue<bool>() ?? !_detailStage);
            _projectDir = folder;
            SendNoteWords();
            _pane = Pane.Marks;
            _selectedMark = _state["selected_mark"]?.GetValue<string>();
            ShowWorkbench();
            _ = LoadTakeWaveformsAsync();
            StartTour(false);
        }
    }

    /// <summary>The words the core writes into memos (an effect's name), in the app's language. A core opens every
    /// project with the Korean ones, so they are sent after each opening and when the language changes.</summary>
    private void SendNoteWords()
    {
        if (_state?["note_keys"] is not JsonArray keys) return;
        _core.SetNoteWords(keys.Select(k => k!.GetValue<string>()).Distinct()
            .Where(k => !k.Contains('%') && Strings.Has(k)).ToDictionary(k => k, k => Strings.T(k)));
    }

    private async Task CloseProjectAsync()
    {
        await Safe(async () =>
        {
            CommitNoteDraft();
            while (true)
            {
                try
                {
                    await _core.CommandAsync(new { type = "CloseProject" });
                    break;
                }
                catch (CoreException e) when (e.Code != "no_project")
                {
                    Leave choice = await ConfirmLeaveAsync(e);
                    if (choice == Leave.Retry) continue;
                    if (choice == Leave.Stay) return;
                    await _core.CommandAsync(new { type = "CloseProject", force = true });
                    break;
                }
                catch (CoreException) { break; } // nothing is open there any more
            }
            _projectDir = null; _state = null; _speedIndex = 3; _soundPickerMarkId = null; _showManualTools = false; _timeline.ClearSong();
            _projectVersion++;
            ShowLibrary();
        });
    }

    // MARK: what the timeline draws of the song's files

    private static readonly string[] SongFiles = ["lyrics.json", "tempo.json", "melody.json"];
    /// <summary>The ones that changed since they were read: a click never reads them again.</summary>
    private readonly HashSet<string> _songFilesDue = [];
    private bool _readingTakes;

    private void FilesChanged(string[] files)
    {
        _songFilesDue.UnionWith(files.Intersect(SongFiles));
        if (files.Contains("candidates.json")) _timeline.ReadTakesAgain();
    }

    /// <summary>Gives the timeline the lyrics, the bars and the notes that are due.</summary>
    private async Task ReadSongFilesAsync(int version)
    {
        if (_songFilesDue.Count == 0) return;
        string[] due = [.. _songFilesDue];
        _songFilesDue.Clear();
        AfterTakeCoreClient core = _core;
        T? Read<T>(string name, Func<JsonNode?, T> parse) where T : class
        {
            if (!due.Contains(name)) return null;
            try { return parse(core.ReadJson(name)); }
            catch (CoreException) { return parse(null); }    // not one of ours, or broken: the lane is not there
        }
        var (lyrics, tempo, melody) = await Task.Run(() =>
            (Read("lyrics.json", file => TimelineLyrics.Parse(file)), Read("tempo.json", TimelineTempo.Parse), Read("melody.json", TimelineMelody.Parse)));
        if (!_disposed && version == _projectVersion) _timeline.SetSongData(lyrics, tempo, melody);
    }

    /// <summary>Reads the waveforms the open marker's lanes do not have yet, one after another, while the lanes are on the
    /// screen. Each is kept until its slot takes another file, so going between fixes reads nothing.</summary>
    private async Task LoadTakeWaveformsAsync()
    {
        if (_readingTakes) return;
        _readingTakes = true;
        try
        {
            while (!_disposed && _projectDir is not null && _timeline.MissingTakes() is { Length: > 0 } missing)
            {
                int version = _projectVersion;
                Waveform wave = await Task.Run(() =>
                {
                    try { return _core.ReadWaveform(missing[0].Slot); }
                    catch (CoreException) { return Waveform.None; }    // the slot was emptied meanwhile
                });
                if (!_disposed && version == _projectVersion) _timeline.SetTake(missing[0], wave);
            }
        }
        catch (InvalidOperationException) { }    // the core was closed with the window
        finally { _readingTakes = false; }
    }

    // MARK: the song workbench

    private void ShowWorkbench()
    {
        if (_viewKind != WorkbenchView.Song || _songLayout is null || _songTransportHost is null || _songBannerHost is null || _songSidePanelHost is null)
        {
            ResetBeatShell();
            _timeline.Detach();
            _contentHost.Children.Clear();
            var layout = new Grid { RowSpacing = 1, Background = Ui.Brush("AfterTakeHairlineBrush") };
            layout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            layout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            layout.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            layout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

            layout.Children.Add(_songTransportHost = new Border());
            _songBannerHost = new Border();
            Grid.SetRow(_songBannerHost, 1);
            layout.Children.Add(_songBannerHost);

            var body = new Grid { ColumnSpacing = 1, Background = Ui.Brush("AfterTakeHairlineBrush") };
            body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(344) });
            Grid.SetRow(body, 2);
            layout.Children.Add(body);

            var stage = new Grid { Background = Ui.Brush("AfterTakeCanvasBrush") };
            stage.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            stage.RowDefinitions.Add(new RowDefinition());
            stage.Children.Add(_stageHost = new Border());
            _waveform = _timeline.Attach();
            Grid.SetRow(_waveform, 1);
            stage.Children.Add(_waveform);
            body.Children.Add(stage);

            _songSidePanelHost = new Border();
            Grid.SetColumn(_songSidePanelHost, 1);
            body.Children.Add(_songSidePanelHost);

            PopulateFooter(layout, 3);
            _songLayout = layout;
            _contentHost.Children.Add(layout);
            _viewKind = WorkbenchView.Song;
        }
        else
        {
            UpdateFooter();
            ShowTimeline();    // it is drawn, not rebuilt: a press on it is answered before the button is let go
            if (Held())
            {
                _drawOwed = true;
                return;
            }
        }
        _drawOwed = false;

        KeepFocus(_songTransportHost, () => _songTransportHost.Child = BuildTransportBar());
        _songBannerHost.Child = SavingStoppedBar();
        KeepFocus(_stageHost, () => _stageHost.Child = BuildStageControls());
        RefreshSidePanel();
        ShowTimeline();
        ObserveGuides();
    }

    private void ShowTimeline()
    {
        // Marker and overview folds have independent preferences. A marker change can
        // reveal the lane without a click on the spectrum toggle.
        _timeline.ShowSpectrum(_detailStage && _state?["folds"]?["show_spectrum"]?.GetValue<bool>() == true);
        _timeline.Invalidate();
    }

    private void PopulateFooter(Grid layout, int footerRow = 2)
    {
        var panel = new StackPanel { Spacing = 4, Padding = new Thickness(16, 6, 16, 6), Background = Ui.Brush("AfterTakeSurfaceBrush") };
        Grid.SetRow(panel, footerRow);
        layout.Children.Add(panel);
        _statusLabel = new TextBlock { TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center };
        _progressLabel = new TextBlock { FontSize = 12, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center, Foreground = Ui.Brush("AfterTakeSubBrush") };
        _progressBar = new ProgressBar { Height = 4 };
        _cancelButton = Button("취소", () =>
        {
            _jobs.Cancel();
            UpdateFooter();
            return Task.CompletedTask;
        });
        var line = StudioUi.Across(12, (_statusLabel, -1), (_progressLabel, -1), (_cancelButton, 0));
        line.MinHeight = 30;
        panel.Children.Add(line);
        panel.Children.Add(_progressBar);
        UpdateFooter();
    }

    private void UpdateFooter()
    {
        JsonNode? said = _state?["status"];
        if (said is JsonObject && said["key"]?.GetValue<string>() == "스템 %lld개가 왼쪽 줄에 생겼어요")
        {
            // Said of the Mac's stem lanes, which this window does not draw yet.
            said = said.DeepClone();
            said["key"] = "로컬 분리 %lld개";
        }
        if (_statusLabel is not null) _statusLabel.Text = _waitingForSetup ? Strings.T("설치 승인을 기다리는 중…") : Strings.Render(said) ?? _status;
        if (_progressLabel is not null) _progressLabel.Text = _waitingForSetup ? "" : _jobs.Progress;
        if (_progressBar is not null)
        {
            _progressBar.Visibility = _jobs.Busy || _waitingForSetup ? Visibility.Visible : Visibility.Collapsed;
            _progressBar.IsIndeterminate = _waitingForSetup || (_jobs.Busy && _jobs.Percent is null);
            if (_jobs.Busy && _jobs.Percent is double pct) _progressBar.Value = pct;
        }
        if (_cancelButton is not null)
            _cancelButton.Visibility = _jobs.Busy && _jobs.Job is not null ? Visibility.Visible : Visibility.Collapsed;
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
            };
            if (await ShowDialogAsync(dialog) != ContentDialogResult.Primary) return;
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

    private Button Button(string label, Func<Task> action)
    {
        var button = StudioUi.OutlineButton(Strings.Has(label) ? Strings.T(label) : label);
        button.Click += async (_, _) => await Safe(action); return button;
    }
}
