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
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage;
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
    private Button? _feedbackButton;
    private Border? _feedbackTipHost;
    private FrameworkElement? _feedbackTipCaret;
    private bool _firstLaunchPending = true;
    private UpdateInfo? _availableUpdate;
    private UpdateCheckResult? _lastUpdateResult;
    private EngineJobs _jobs;
    private readonly ManagedRunnerController _managedRunners;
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
    private StackPanel? _footerPanel;
    private TextBlock? _statusLabel;
    private TextBlock? _progressLabel;
    private ProgressBar? _progressBar;
    private Button? _cancelButton;
    private Button? _playButton;
    private Border? _meterL;
    private Border? _meterR;
    private string _status = "AfterTake";
    private long? _importJob, _exportJob, _codecJob, _previewMasterJob, _lyricsAttachJob, _archiveExportJob;
    private int _previewMasterProjectVersion, _exportJobProjectVersion, _importJobProjectVersion, _lyricsAttachProjectVersion, _archiveExportProjectVersion;
    private string? _exportedFolder, _archiveExportOutPath;
    private bool _opening;
    private static readonly bool PhoneLinkAvailable = false;
    private enum WorkbenchView { None, Library, Song, Beat }
    private WorkbenchView _viewKind;
    private Grid? _songLayout;
    private Border? _songTransportHost;
    private Border? _songBannerHost;
    private Border? _songSidePanelHost;
    private ColumnDefinition? _sideColumn;
    private bool _resizingSide;
    private bool _sideMoved;
    private uint? _sidePointerId;
    private double? _sidePrevOverride;
    private double _sideDragStartX, _sideDragStartWidth;
    private Border? _checkupHudHost;
    private Border? _stemsHudHost;
    private Border? _bandBarHost;
    private enum ManualCheckupState { None, Running, Clean, Found }
    private ManualCheckupState _manualCheckupState;
    private int _manualCheckupFound;
    private bool _manualCheckupRequested;
    private bool _pendingCheckupResult;
    private int _pendingCheckupSerial;
    private int _checkupResultEpoch;
    private long? _checkupJobId;
    private int _checkupJobProjectVersion;
    private int _checkupRunSerial;
    private long? _beatsJobId;
    private int _beatsJobProjectVersion;
    private int _pendingBeatsNoticeVersion;
    private int _lyricsNoticeSerial;
    private DispatcherQueueTimer? _checkupDismissTimer;
    private long? _stemsJobId;
    private int _stemsJobProjectVersion;
    private long? _stemsDismissedJobId;
    private bool _stemsCancelling;
    private string _stemsProgressText = "";
    private double? _stemsPercent;
    private readonly StemProgressTracker _stemsTracker = new();
    private string? _stemsEstimateHint;
    private TextBlock? _stemsHudTitle;
    private TextBlock? _stemsHudPct;
    private TextBlock? _stemsHudDetail;
    private TextBlock? _stemsHudEta;
    private ProgressBar? _stemsHudBar;
    private int _speedIndex = 3;

    private bool HasActiveStemsJob => _stemsJobId is not null && _stemsJobProjectVersion == _projectVersion;

    private string StemsTimeHintText() => StemProgressTracker.ResolveDisplayTimeHint(
        _stemsCancelling, _stemsTracker.RemainingHint, _stemsTracker.EnteredPostProgressPhase, _stemsEstimateHint);

    private void SetSelectedMark(string? id)
    {
        if (_selectedMark != id)
        {
            _directEditSubpageMarkId = null;
            _editingNoteMarkId = null;
            _soundPickerMarkId = null;
            _showManualTools = false;
            _compareAiOpen = false;
            _compareDirectOpen = false;
            _workingDirectOpen = false;
        }
        _selectedMark = id;
    }

    private void OnJobCancelled(long jobId)
    {
        if (_stemsJobId == jobId)
        {
            _stemsCancelling = true;
            _stemsProgressText = Strings.T("취소하는 중…");
            _stemsPercent = null;
            _stemsTracker.Reset(DateTimeOffset.UtcNow);
            UpdateStemsHud(rebuild: true);
        }
        if (_checkupJobId == jobId)
        {
            _checkupDismissTimer?.Stop();
            _checkupRunSerial++;
            _pendingCheckupResult = false;
            _checkupResultEpoch++;
            _manualCheckupRequested = false;
            _manualCheckupState = ManualCheckupState.None;
            _checkupJobId = null;
            UpdateCheckupHud();
        }
        if (_beatsJobId == jobId)
        {
            _beatsJobId = null;
            _pendingBeatsNoticeVersion = 0;
        }
    }

    private void CancelStemsJob()
    {
        if (_stemsJobId is long id && _jobs.CancelJob(id))
            UpdateFooter();
    }

    private void CancelCheckupJob()
    {
        _checkupDismissTimer?.Stop();
        _checkupRunSerial++;
        _pendingCheckupResult = false;
        _checkupResultEpoch++;
        _manualCheckupRequested = false;
        _manualCheckupState = ManualCheckupState.None;
        if (_checkupJobId is long id)
        {
            _checkupJobId = null;
            _jobs.CancelJob(id);
        }
        UpdateFooter();
        UpdateCheckupHud();
    }

    public MainWindow(AfterTakeCoreClient core)
    {
        _core = core;
        _jobs = new EngineJobs(core);
        _jobs.JobCancelled += OnJobCancelled;
        _managedRunners = new ManagedRunnerController(() => _core, () => _jobs, OnManagedRunnerInstallFinished);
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
        _root.SizeChanged += (_, _) => PositionFeedbackTip();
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
        _stemsSignature = null;
    }

    private void ResetSongShell(bool preserveJobs = false)
    {
        _previousMark = null;
        _previousDetail = _previousSpectrum = _previousStems = null;
        if (!preserveJobs)
        {
            _checkupDismissTimer?.Stop();
            _checkupDismissTimer = null;
            _checkupRunSerial++;
            _manualCheckupState = ManualCheckupState.None;
            _manualCheckupFound = 0;
            _manualCheckupRequested = false;
            _pendingCheckupResult = false;
            _checkupResultEpoch++;
            _checkupJobId = null;
            _beatsJobId = null;
            _pendingBeatsNoticeVersion = 0;
            _stemsJobId = null;
            _stemsDismissedJobId = null;
            _stemsCancelling = false;
            _stemsProgressText = "";
            _stemsPercent = null;
            _stemsTracker.Reset(DateTimeOffset.UtcNow);
            _stemsEstimateHint = null;
            _stemsSignature = null;
            _stemsAttemptedSignature = null;
        }
        _stemsHudTitle = _stemsHudPct = _stemsHudDetail = _stemsHudEta = null;
        _stemsHudBar = null;
        _stemsButton = null;
        _feedbackButton = null;
        _footerPanel = null;
        _songLayout = null;
        _songTransportHost = null;
        _songBannerHost = null;
        _railHost = null;
        _songSidePanelHost = null;
        _sideColumn = null;
        _resizingSide = false;
        _sideMoved = false;
        _sidePointerId = null;
        _sidePrevOverride = null;
        _checkupHudHost = null;
        _stemsHudHost = null;
        _bandBarHost = null;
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
        if (type == "engine_started")
        {
            _jobs.TrackLive(EngineJobs.JobOf(ev));
            return Task.FromResult(false);
        }
        if (type == "engine_progress")
        {
            long? evJob = EngineJobs.JobOf(ev);
            bool updatedStems = false;
            if (HasActiveStemsJob && evJob == _stemsJobId && !_stemsCancelling && !_jobs.IsCancelled(evJob))
            {
                _stemsProgressText = ev["line"]?.GetValue<string>() ?? "";
                _stemsPercent = StemProgressTracker.ParsePercent(_stemsProgressText);
                _stemsTracker.ObservePercent(_stemsPercent, DateTimeOffset.UtcNow);
                UpdateStemsHud(rebuild: false);
                updatedStems = true;
            }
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
            if (!updatedStems && HasActiveStemsJob && evJob == _stemsJobId && !_stemsCancelling) UpdateStemsHud(rebuild: false);
            return Task.FromResult(false);
        }
        if (type == "engine_done")
        {
            bool active = _jobs.Finished(ev, out bool owned);
            if (_jobs.Busy)
            {
                if (_progressLabel is not null) _progressLabel.Text = _jobs.Progress;
                if (_progressBar is not null)
                {
                    if (_jobs.Percent is double value)
                    { _progressBar.IsIndeterminate = false; _progressBar.Value = value; }
                    else _progressBar.IsIndeterminate = true;
                    _progressBar.Visibility = Visibility.Visible;
                }
                if (_cancelButton is not null) _cancelButton.Visibility = _jobs.Job is null ? Visibility.Collapsed : Visibility.Visible;
            }
            else if (active)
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
            if (_manualCheckupRequested && _checkupJobProjectVersion == _projectVersion && _checkupJobId is long cid && job == cid)
            {
                _checkupJobId = null;
                _manualCheckupRequested = false;
                if (success && !cancelled)
                {
                    _pendingCheckupResult = true;
                    _pendingCheckupSerial = _checkupRunSerial;
                    _checkupResultEpoch++;
                }
                else { _manualCheckupState = ManualCheckupState.None; UpdateCheckupHud(); }
            }
            if (ev["app"]?.GetValue<string>() == "beats" || (_beatsJobId is long bid && job == bid && _beatsJobProjectVersion == _projectVersion))
            {
                _beatsJobId = null;
                if (_projectDir is not null && !IsBeatProject)
                {
                    _songFilesDue.Add("tempo.json");
                    if (success && !cancelled) _pendingBeatsNoticeVersion = _projectVersion;
                }
            }
            if (_stemsJobId is long sid && job == sid)
            {
                _stemsJobId = null;
                _stemsDismissedJobId = null;
                _stemsCancelling = false;
                _stemsProgressText = "";
                _stemsPercent = null;
                _stemsTracker.Reset(DateTimeOffset.UtcNow);
                _stemsEstimateHint = null;
                UpdateStemsHud(rebuild: true);
            }
            if (job is not null && job == _importJob)
            {
                _importJob = null;
                if (_projectDir is null) RefreshLibrary();
                if (!success)
                {
                    if (!cancelled) Notify(EngineJobs.Says(ev), Strings.T("곡을 가져오지 못했어요"));
                    return Task.FromResult(_projectDir is not null);
                }
                if (ResultFolder(ev) is string folder)
                {
                    if (_projectVersion == _importJobProjectVersion && !_opening && !_disposed) _ = OpenProjectAsync(folder);
                    return Task.FromResult(false);
                }
                Notify(Strings.T("가져온 프로젝트 폴더를 찾지 못했어요. 곡 목록에서 다시 열어 주세요."), Strings.T("곡을 가져오지 못했어요"));
                return Task.FromResult(_projectDir is not null);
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
                if (success && _projectDir is not null && _projectVersion == _exportJobProjectVersion) _exportedFolder = ResultFolder(ev);
            }
            if (job is not null && job == _lyricsAttachJob)
            {
                _lyricsAttachJob = null;
                if (_projectDir is not null && _projectVersion == _lyricsAttachProjectVersion)
                {
                    if (success)
                    {
                        _songFilesDue.Add("lyrics.json");
                        if (ResultInt(ev, "lines") is int lineCount)
                            Notify(Strings.T("가사 %lld줄을 불러왔어요", lineCount), severity: InfoBarSeverity.Success);
                        else
                            Notify(Strings.T("가사를 불러왔어요"), severity: InfoBarSeverity.Success);
                        return Task.FromResult(true);
                    }
                    if (!cancelled) Notify(EngineJobs.Says(ev), Strings.T("가사를 불러오지 못했어요"));
                }
                return Task.FromResult(true);
            }
            if (job is not null && job == _archiveExportJob)
            {
                string? outPath = _archiveExportOutPath;
                _archiveExportJob = null;
                _archiveExportOutPath = null;
                if (_projectVersion == _archiveExportProjectVersion)
                {
                    if (success)
                    {
                        string name = string.IsNullOrEmpty(outPath) ? ".aftertake" : Path.GetFileName(outPath);
                        Notify(Strings.T("프로젝트 파일을 저장했어요: %@", name), severity: InfoBarSeverity.Success);
                    }
                    else if (!cancelled) Notify(EngineJobs.Says(ev), Strings.T("프로젝트 파일을 저장하지 못했어요"));
                }
                return Task.FromResult(true);
            }
            if (job is not null && job == _previewMasterJob)
            {
                _previewMasterJob = null;
                if (success && _projectDir is not null && _projectVersion == _previewMasterProjectVersion)
                    _pane = Pane.Master;
            }
            if ((active || owned) && !success && !cancelled && ev["app"]?.GetValue<string>() != "retake")
            {
                string detail = EngineJobs.Says(ev);
                string? title = active && !string.IsNullOrWhiteSpace(_jobs.Progress) && _jobs.Progress != detail ? _jobs.Progress : null;
                Notify(detail, title);
            }
            if ((active || (owned && !_jobs.HasLiveJobs && !_core.HasLiveJobs())) && _projectDir is null) RefreshLibrary();
            return Task.FromResult(true);
        }
        if (type == "files_changed") FilesChanged(ev["files"].Items().Select(f => f.Word() ?? "").ToArray());
        return Task.FromResult(type is "files_changed" or "link_changed" or "mobile_ops_applied");
    }

    private Task RefreshStateAsync() => _pump.RefreshAsync();

    async Task EventPump.ISink.RefreshOnceAsync()
    {
        int version = _projectVersion;
        int checkupEpoch = _checkupResultEpoch;
        int checkupSerial = _checkupRunSerial;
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
            SetSelectedMark(state["selected_mark"]?.GetValue<string>());
            if (_selectedMark != null && _selectedMark != _previousMark) _pane = Pane.Marks;
            if (_pendingCheckupResult
                && checkupEpoch == _checkupResultEpoch
                && checkupSerial == _checkupRunSerial
                && _pendingCheckupSerial == _checkupRunSerial
                && !_manualCheckupRequested
                && !_pump.RefreshPending)
            {
                _pendingCheckupResult = false;
                int foundCount = (state["checkup"]?["findings"] as JsonArray)?.Count ?? 0;
                _manualCheckupFound = foundCount;
                _manualCheckupState = foundCount > 0 ? ManualCheckupState.Found : ManualCheckupState.Clean;
                ScheduleCheckupDismiss(foundCount > 0 ? 10 : 4, _checkupRunSerial);
            }
            if (_pendingBeatsNoticeVersion == version && !_pump.RefreshPending)
            {
                _pendingBeatsNoticeVersion = 0;
                if (state["tempo"]?["bpm"]?.GetValue<double>() is double bpm)
                {
                    int bars = state["tempo"]?["bar_count"]?.GetValue<int>() ?? 0;
                    Notify(Strings.T("박자 분석: %.0f BPM, 마디 %d개", bpm, bars), severity: InfoBarSeverity.Success);
                }
                else
                {
                    Notify(Strings.T("박자를 찾지 못했어요"), severity: InfoBarSeverity.Informational);
                }
            }
            if (!_pump.RefreshPending) ShowWorkbench();
            _ = LoadTakeWaveformsAsync();
        }
        catch (CoreException e) when (e.IsExpectedRefusal) { _status = EngineJobs.ErrorMessage(e); }
        catch (Exception e) { App.LogCrash("MainWindow.RefreshOnceAsync", e, e.Message); _status = EngineJobs.ErrorMessage(e); }
    }

    // MARK: the window as its views and dialogs see it (IWorkbench)

    AfterTakeCoreClient IWorkbench.Core => _core;
    EngineJobs IWorkbench.Jobs => _jobs;
    ManagedRunnerController IWorkbench.ManagedRunners => _managedRunners;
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

    void IWorkbench.ToggleStemSolo(int index, bool exclusive)
    {
        if (_state?["stems"] is not JsonObject stems) return;
        var solo = (stems["solo"] as JsonArray)?.Select(n => n?.GetValue<int>() ?? -1).Where(i => i >= 0).ToHashSet() ?? [];
        var mute = (stems["mute"] as JsonArray)?.Select(n => n?.GetValue<int>() ?? -1).Where(i => i >= 0).ToHashSet() ?? [];
        if (exclusive)
        {
            if (solo.Count == 1 && solo.Contains(index)) solo.Clear();
            else { solo.Clear(); solo.Add(index); }
        }
        else if (!solo.Add(index)) solo.Remove(index);
        _ = Safe(() => ChangeSong(() => _core.SetStemMix(solo, mute)));
    }

    void IWorkbench.ToggleStemMute(int index)
    {
        if (_state?["stems"] is not JsonObject stems) return;
        var solo = (stems["solo"] as JsonArray)?.Select(n => n?.GetValue<int>() ?? -1).Where(i => i >= 0).ToHashSet() ?? [];
        var mute = (stems["mute"] as JsonArray)?.Select(n => n?.GetValue<int>() ?? -1).Where(i => i >= 0).ToHashSet() ?? [];
        if (!mute.Add(index)) mute.Remove(index);
        _ = Safe(() => ChangeSong(() => _core.SetStemMix(solo, mute)));
    }

    void IWorkbench.HearAllStems() => _ = Safe(() => ChangeSong(() => _core.SetStemMix([], [])));
    Task IWorkbench.NudgeLyricsAsync(double delta) => NudgeLyricsAsync(delta);
    Task IWorkbench.ResetLyricsOffsetAsync() => ResetLyricsOffsetAsync();
    Task IWorkbench.ImportFileAsync() => ImportFileAsync();
    Task IWorkbench.CreateBeatAsync() => CreateBeatAsync();
    Task IWorkbench.PickProjectAsync() => PickProjectAsync();
    void IWorkbench.ToggleBeatLoop()
    {
        if (IsBeatProject) _ = Safe(() => ShowBeatAsync(() => _beatLooping = !_beatLooping));
    }

    private async Task NudgeLyricsAsync(double delta)
    {
        if (_viewKind != WorkbenchView.Song || _projectDir is null) return;
        int version = _projectVersion;
        int serial = ++_lyricsNoticeSerial;
        double offset = 0;
        await ChangeSong(() => offset = _core.NudgeLyrics(delta));
        if (!_disposed && version == _projectVersion && serial == _lyricsNoticeSerial)
            Notify(Strings.T("가사 오프셋 %+.2f초", offset), severity: InfoBarSeverity.Informational, replaceKey: "lyrics_offset");
    }

    private async Task ResetLyricsOffsetAsync()
    {
        if (_viewKind != WorkbenchView.Song || _projectDir is null) return;
        int version = _projectVersion;
        int serial = ++_lyricsNoticeSerial;
        await ChangeSong(() => _core.ResetLyricsOffset());
        if (!_disposed && version == _projectVersion && serial == _lyricsNoticeSerial)
            Notify(Strings.T("가사 오프셋 %+.2f초", 0.0), severity: InfoBarSeverity.Informational, replaceKey: "lyrics_offset");
    }

    private async Task AnalyzeBeatsAsync(bool force = false)
    {
        if (_viewKind != WorkbenchView.Song || _projectDir is null || _state?["analyzing_beats"]?.GetValue<bool>() == true || _jobs.Busy)
            return;
        int version = _projectVersion;
        JsonObject reply = _core.AnalyzeBeats(force);
        if (EngineJobs.JobOf(reply) is not long job)
        {
            _beatsJobId = null;
            if (reply["launch_error"] is JsonObject err)
                Notify(EngineJobs.ErrorMessage(err["code"]?.GetValue<string>()), Strings.T("박자를 분석하지 못했어요"));
            UpdateFooter();
            await RefreshStateAsync();
            return;
        }
        _beatsJobId = job;
        _beatsJobProjectVersion = version;
        _jobs.Begin(Strings.T("박자·마디 분석 중…"));
        _jobs.Track(job);
        UpdateFooter();
        await RefreshStateAsync();
    }

    private async Task ToggleDetailStageAsync()
    {
        _detailStage = !_detailStage;
        _core.SetSongEasy(!_detailStage);
        await RefreshStateAsync();
    }
    bool IWorkbench.OverlayOpen => _tour.IsOpen;
    bool IWorkbench.IsClosed => _disposed;
    bool IWorkbench.IsBusy => _blockingCommand || _opening || _importJob != null;
    void IWorkbench.SelectMark(string? id) => SetSelectedMark(id);
    void IWorkbench.Report(string status) => _status = status;
    void IWorkbench.ShowStatus(string status)
    {
        _status = status;
        if (_statusLabel is not null) _statusLabel.Text = status;
        if (_viewKind == WorkbenchView.Song && !string.IsNullOrWhiteSpace(status))
            Notify(status, severity: InfoBarSeverity.Warning);
    }
    Task<JsonObject> IWorkbench.BlockingCommandAsync(Func<JsonObject> command) => BlockingCommandAsync(command);
    Task IWorkbench.Safe(Func<Task> action) => Safe(action);
    Task IWorkbench.Alert(string title, string message) => Alert(title, message);
    Task<ContentDialogResult> IWorkbench.ShowDialogAsync(ContentDialog dialog) => ShowDialogAsync(dialog);
    void IWorkbench.Notify(string message, string? title, InfoBarSeverity severity) => Notify(message, title, severity);
    Task IWorkbench.SaveSongAsync() => MasterAsync(true);
    Task IWorkbench.StepBackAsync() => ChangeSong(() =>
    {
        if (_directEditSubpageMarkId is not null && _directEditSubpageMarkId != _selectedMark)
            _directEditSubpageMarkId = null;
        if (_directEditSubpageMarkId is not null)
        {
            CommitNoteDraft();
            _directEditSubpageMarkId = null;
        }
        else if (_selectingMarks)
        {
            _selectingMarks = false;
            _selectedMarkIds.Clear();
        }
        else if (_soundPickerMarkId is not null || _showManualTools)
        {
            _soundPickerMarkId = null;
            _showManualTools = false;
        }
        else if (_selectedMark is null && _state?["selection_band"] is JsonArray)
        {
            _core.SongSetSelection(null, null);
            _core.SongSetSelectionBand(null, null);
        }
        else CloseOpenMark();
    });
    Button IWorkbench.Button(string label, Func<Task> action) => Button(label, action);
    Task IWorkbench.RefreshStateAsync() => RefreshStateAsync();

    // MARK: the dialogs (Views/Dialogs)

    void IWorkbench.TrackStemsJob(long jobId, StemEstimateTarget? target, string quality, IReadOnlyList<string>? runnerArgs, bool useCudaGpu, bool isManagedRunner) =>
        TrackStemsJob(jobId, target, quality, runnerArgs, useCudaGpu, isManagedRunner);

    private async Task SeparateStemsAsync(string? initialMode = null)
    {
        await new StemsDialog(this).SeparateAsync(initialMode);
        if (HasActiveStemsJob) Guide(ContextualGuide.StemsDownload);
    }

    private Task ImportExternalStemsAsync() => new StemsDialog(this).ImportAsync();

    private Task ShowCustomStemRunnersAsync() => new StemsDialog(this).CustomRunnersAsync();

    private void OnManagedRunnerInstallFinished(bool ok, bool cancelled, string runnerName, string? errorMessage)
    {
        if (_disposed || _dialogs.Busy) return;
        if (cancelled)
            Notify(Strings.T("외부 러너 설치를 취소했어요"), severity: InfoBarSeverity.Informational);
        else if (ok)
            Notify(Strings.T("외부 러너 설치 완료: %@", runnerName), severity: InfoBarSeverity.Success);
        else if (!string.IsNullOrWhiteSpace(errorMessage))
            Notify(errorMessage, Strings.T("외부 러너를 설치하지 못했어요"));
    }

    private void TrackStemsJob(long? jobId, StemEstimateTarget? target, string quality, IReadOnlyList<string>? runnerArgs, bool useCudaGpu = false, bool isManagedRunner = false)
    {
        if (jobId is not long id) return;
        _jobs.TrackLive(id);
        _stemsJobId = id;
        _stemsJobProjectVersion = _projectVersion;
        _stemsDismissedJobId = null;
        _stemsCancelling = false;
        _stemsProgressText = "";
        _stemsPercent = null;
        _stemsTracker.Reset(DateTimeOffset.UtcNow);
        double? duration = _state?["project"]?["duration"]?.GetValue<double>();
        _stemsEstimateHint = target is null ? null : StemTimeEstimator.Estimate(target, duration, quality, runnerArgs, isManagedRunner: isManagedRunner, useCudaGpu: useCudaGpu).HudInitialHintText;
        UpdateStemsHud(rebuild: true);
    }

    private Task ShowVocalRetakeAsync(string markId, JsonObject selected) => new RetakeDialog(this).ShowAsync(markId, selected);

    private Task ShowChecklistAsync() => Safe(() => new ChecklistDialog(this).ShowAsync());

    private Task ShowNoticesAsync() => NoticesDialog.ShowAsync(this);

    private Task ShowFeedbackAsync()
    {
        DismissFeedbackTip();
        return FeedbackDialog.ShowAsync(this);
    }

    private void DismissFeedbackTip()
    {
        if (_tour.DismissFeedbackTip()) SavePreferences();
        if (_feedbackTipHost is not null)
        {
            _root.Children.Remove(_feedbackTipHost);
            _feedbackTipHost = null;
            _feedbackTipCaret = null;
        }
    }

    private void UpdateFeedbackTip()
    {
        bool show = !_disposed
            && _feedbackButton is { Visibility: Visibility.Visible }
            && _tour.ShouldShowFeedbackTip(_dialogs.Busy, _firstLaunchPending);
        if (!show)
        {
            if (_feedbackTipHost is not null)
            {
                _root.Children.Remove(_feedbackTipHost);
                _feedbackTipHost = null;
                _feedbackTipCaret = null;
            }
            return;
        }
        if (_feedbackTipHost is null)
        {
            var caret = new Microsoft.UI.Xaml.Shapes.Polygon
            {
                Points =
                {
                    new Windows.Foundation.Point(0, 7),
                    new Windows.Foundation.Point(7, 0),
                    new Windows.Foundation.Point(14, 7),
                },
                Width = 14,
                Height = 7,
                Fill = Ui.Brush("AfterTakeHudBrush"),
                HorizontalAlignment = HorizontalAlignment.Left,
            };
            _feedbackTipCaret = caret;

            var dismissBtn = StudioUi.QuietButton(Strings.T("알겠어요"), DismissFeedbackTip);
            dismissBtn.Foreground = Ui.Brush("AfterTakeWaveNowBrush");
            dismissBtn.Padding = new Thickness(8, 3, 8, 3);
            dismissBtn.MinHeight = 26;
            dismissBtn.HorizontalAlignment = HorizontalAlignment.Right;
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(dismissBtn, "FeedbackTip.Dismiss");

            var card = new Border
            {
                Width = 276,
                Background = Ui.Brush("AfterTakeHudBrush"),
                CornerRadius = new CornerRadius(10),
                Padding = new Thickness(13, 11, 13, 11),
                Child = StudioUi.Column(8,
                    StudioUi.Across(9,
                        (new FontIcon
                        {
                            Glyph = "\uED15",
                            FontSize = 14,
                            Foreground = Ui.Brush("AfterTakeWaveNowBrush"),
                            VerticalAlignment = VerticalAlignment.Top,
                        }, 0),
                        (StudioUi.Label(Strings.T("사용 중 버그나 불편한 점, 의견이 있으면 여기에서 바로 제보해 주세요."), 12.5, color: "AfterTakeHudInkBrush"), -1)),
                    dismissBtn),
            };

            var stack = new StackPanel { Spacing = 0 };
            stack.Children.Add(caret);
            stack.Children.Add(card);

            _feedbackTipHost = new Border
            {
                HorizontalAlignment = HorizontalAlignment.Left,
                VerticalAlignment = VerticalAlignment.Top,
                Visibility = Visibility.Collapsed,
                Child = stack,
            };
            _root.Children.Add(_feedbackTipHost);
        }
        PositionFeedbackTip();
        _ = DispatcherQueue.TryEnqueue(PositionFeedbackTip);
    }

    private void PositionFeedbackTip()
    {
        if (_disposed || _feedbackTipHost is null || _feedbackButton is null
            || _feedbackButton.Visibility != Visibility.Visible
            || _feedbackButton.XamlRoot is null
            || _root.ActualWidth < 100
            || _feedbackButton.ActualWidth <= 0)
        {
            if (_feedbackTipHost is not null) _feedbackTipHost.Visibility = Visibility.Collapsed;
            return;
        }
        var rect = _feedbackButton.TransformToVisual(_root)
            .TransformBounds(new Windows.Foundation.Rect(0, 0, _feedbackButton.ActualWidth, _feedbackButton.ActualHeight));
        double bubbleW = Math.Min(276, Math.Max(200, _root.ActualWidth - 24));
        bool besideLeftRail = rect.X < 100 || rect.Bottom + 120 > _root.ActualHeight;
        double left, top;
        if (besideLeftRail)
        {
            left = Math.Clamp(rect.Right + 10, 12, Math.Max(12, _root.ActualWidth - bubbleW - 12));
            top = Math.Clamp(rect.Y - 40, 48, Math.Max(48, _root.ActualHeight - 130));
            if (_feedbackTipCaret is not null) _feedbackTipCaret.Visibility = Visibility.Collapsed;
        }
        else
        {
            left = Math.Clamp(rect.X + rect.Width / 2 - bubbleW * 0.72, 12, Math.Max(12, _root.ActualWidth - bubbleW - 12));
            top = Math.Clamp(rect.Bottom + 6, 48, Math.Max(48, _root.ActualHeight - 120));
            double caretLeft = Math.Clamp(rect.X + rect.Width / 2 - left - 7, 14, bubbleW - 28);
            if (_feedbackTipCaret is not null)
            {
                _feedbackTipCaret.Visibility = Visibility.Visible;
                _feedbackTipCaret.Margin = new Thickness(caretLeft, 0, 0, -1);
            }
        }
        _feedbackTipHost.Margin = new Thickness(left, top, 0, 0);
        _feedbackTipHost.Visibility = Visibility.Visible;
    }

    private Task ShowWelcomeThankYouAsync() => ShowDialogAsync(new ContentDialog
    {
        Title = Strings.T("AfterTake를 사용해 주셔서 감사합니다"),
        Content = new TextBlock
        {
            Text = Strings.T("첫 설정을 마쳤어요. 노래 파일을 불러오거나 창에 끌어다 놓아 바로 시작해 보세요. 사용 중 불편한 점이나 의견은 화면 오른쪽 위 ‘문의 · 버그 제보’ 버튼으로 언제든 알려 주세요."),
            TextWrapping = TextWrapping.Wrap,
        },
        PrimaryButtonText = Strings.T("시작하기"),
        DefaultButton = ContentDialogButton.Primary,
    });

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
            Notify(UpdateLaunch.Message(outcome));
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
        SetSelectedMark(null);
        _state = null;
        _exportJob = null;
        _exportedFolder = null;
        _lyricsAttachJob = null;
        _archiveExportJob = null;
        _archiveExportOutPath = null;
        ResetSongShell();
        ResetBeatShell();
        _viewKind = WorkbenchView.Library;
        _playButton = null; _timeLabel = null; _slotLabel = null; _meterL = null; _meterR = null;
        _footerPanel = null; _statusLabel = null; _progressLabel = null; _progressBar = null; _cancelButton = null;
        _timeline.Detach();
        _timeline.ClearSpectrum();
        _stemsSignature = null;
        _stemsAttemptedSignature = null;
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
        if (_importJob != null || _opening) return;
        var picker = new FolderPicker(); picker.FileTypeFilter.Add("*");
        InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(this));
        var folder = await picker.PickSingleFolderAsync();
        if (folder is not null && _importJob == null && !_opening && !_disposed) await OpenProjectAsync(folder.Path);
    }

    private async Task ImportFileAsync()
    {
        if (_importJob != null || _opening || _jobs.Busy) return;
        var picker = new FileOpenPicker();
        foreach (string type in DropPlan.AudioTypes.Append(".zip").Append(DropPlan.ArchiveExtension).Concat(DropPlan.MidiTypes).Concat(DropPlan.LyricsTypes).Distinct())
            picker.FileTypeFilter.Add(type);
        InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(this));
        var files = await picker.PickMultipleFilesAsync();
        if (files is null || files.Count == 0 || _disposed || _importJob != null || _opening || _jobs.Busy) return;
        await TakeInAsync(files.Select(f => (f.Path, false)).ToArray(), allowCloseCurrent: true);
    }

    private async Task AttachLyricsAsync()
    {
        if (_projectDir is null || IsBeatProject || _importJob != null || _opening || _jobs.Busy) return;
        string projectDir = _projectDir;
        int version = _projectVersion;
        var picker = new FileOpenPicker();
        foreach (string type in DropPlan.LyricsTypes) picker.FileTypeFilter.Add(type);
        InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(this));
        var file = await picker.PickSingleFileAsync();
        if (file is null || _disposed || version != _projectVersion || _projectDir != projectDir || IsBeatProject || _importJob != null || _opening || _jobs.Busy)
            return;
        await AttachLyricsFileAsync(file.Path, projectDir, version);
    }

    private Task AttachLyricsFileAsync(string path, string expectedProjectDir, int expectedVersion)
    {
        if (_projectDir != expectedProjectDir || _projectVersion != expectedVersion
            || IsBeatProject || _importJob != null || _opening || _jobs.Busy || string.IsNullOrEmpty(path))
            return Task.CompletedTask;
        var job = _core.Command(new { type = "RunEngine", args = new[] { "attach-lyrics", expectedProjectDir, path, "--json" } });
        long? jobId = EngineJobs.JobOf(job);
        if (jobId is null)
        {
            Notify(Strings.T("가사를 불러오지 못했어요"));
            return Task.CompletedTask;
        }
        _lyricsAttachJob = jobId;
        _lyricsAttachProjectVersion = expectedVersion;
        _jobs.Begin(Strings.T("가사 불러오는 중: %@", Path.GetFileName(path)));
        _jobs.Track(_lyricsAttachJob);
        UpdateFooter();
        return Task.CompletedTask;
    }

    private async Task<bool> FlushBeforeArchiveExportAsync(string projectDir, int version)
    {
        CommitNoteDraft();
        try
        {
            await _core.CommandAsync(new { type = "FlushProject" });
            return !_disposed && version == _projectVersion && _projectDir == projectDir;
        }
        catch (CoreException ex)
        {
            if (!_disposed && version == _projectVersion && _projectDir == projectDir)
            {
                string detail = ex.IsMarksConflict
                    ? Strings.T("다른 창이나 도구에서 마커를 바꿨어요. 충돌을 해결한 뒤 다시 저장해 주세요.")
                    : ex.IsUnsavedMarks
                        ? Strings.T("marks.json을 저장하지 못했어요")
                        : ex.Message;
                Notify(detail, Strings.T("프로젝트 파일을 저장하지 못했어요"));
            }
            return false;
        }
    }

    private void StartExportProjectArchive(string outPath, string expectedProjectDir, int expectedVersion)
    {
        if (_disposed || expectedVersion != _projectVersion || _projectDir != expectedProjectDir
            || _importJob != null || _opening || _jobs.Busy || string.IsNullOrEmpty(outPath))
            return;
        string normalizedOut = DropPlan.IsArchiveFile(outPath) ? outPath : outPath + DropPlan.ArchiveExtension;
        var job = _core.Command(new { type = "RunEngine", args = new[] { "export-project", expectedProjectDir, normalizedOut, "--json" } });
        long? jobId = EngineJobs.JobOf(job);
        if (jobId is null)
        {
            Notify(Strings.T("프로젝트 파일을 저장하지 못했어요"));
            return;
        }
        _archiveExportJob = jobId;
        _archiveExportProjectVersion = expectedVersion;
        _archiveExportOutPath = normalizedOut;
        _jobs.Begin(Strings.T("프로젝트 파일 저장 중…"));
        _jobs.Track(_archiveExportJob);
        UpdateFooter();
    }

    private async Task ExportProjectArchiveToPathAsync(string outPath, string expectedProjectDir, int expectedVersion)
    {
        if (_projectDir != expectedProjectDir || _projectVersion != expectedVersion
            || _importJob != null || _opening || _jobs.Busy || string.IsNullOrEmpty(outPath))
            return;
        if (!await FlushBeforeArchiveExportAsync(expectedProjectDir, expectedVersion)) return;
        StartExportProjectArchive(outPath, expectedProjectDir, expectedVersion);
    }

    private async Task ExportProjectArchiveAsync()
    {
        if (_projectDir is null || _importJob != null || _opening || _jobs.Busy) return;
        string projectDir = _projectDir;
        int version = _projectVersion;
        if (!await FlushBeforeArchiveExportAsync(projectDir, version)) return;
        var picker = new FileSavePicker();
        picker.SuggestedStartLocation = PickerLocationId.DocumentsLibrary;
        picker.FileTypeChoices.Add("AfterTake Project", [DropPlan.ArchiveExtension]);
        picker.SuggestedFileName = Path.GetFileName(projectDir.TrimEnd('/', '\\'));
        InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(this));
        var file = await picker.PickSaveFileAsync();
        if (file is null || _disposed || version != _projectVersion || _projectDir != projectDir || _jobs.Busy) return;
        StartExportProjectArchive(file.Path, projectDir, version);
    }

    private async Task ImportFolderAsync()
    {
        if (_importJob != null || _opening || _jobs.Busy) return;
        var picker = new FolderPicker();
        picker.FileTypeFilter.Add("*");
        InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(this));
        if (await picker.PickSingleFolderAsync() is { } folder && _importJob == null && !_opening && !_jobs.Busy && !_disposed)
            await TakeInAsync([(folder.Path, true)]);
    }

    /// <summary>What was picked or dropped, looked at as a whole: one song starts, anything else is said and left alone.</summary>
    private async Task TakeInAsync(IReadOnlyList<(string Path, bool Folder)> items, bool allowCloseCurrent = false)
    {
        if (_importJob != null || _opening || _jobs.Busy || (!allowCloseCurrent && _projectDir != null)) return;
        if (items.Any(i => string.IsNullOrEmpty(i.Path)))
        {
            await Alert(Strings.T("가져올 수 없는 파일이에요"), Strings.T("일부 파일의 경로를 읽지 못했어요. 다시 놓아 주세요."));
            return;
        }
        DropPlan plan = DropPlan.Of(items, folder => File.Exists(Path.Combine(folder, "project.json")));
        switch (plan.Action)
        {
            case DropAction.OpenProject: await OpenProjectAsync(plan.Paths[0]); break;
            case DropAction.Import:
                ImportPaths(plan.Paths);
                break;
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
        _importJobProjectVersion = _projectVersion;
        _jobs.Begin(Strings.T("오디오 가져오는 중…"));
        _jobs.Track(_importJob);
        if (_projectDir is null) ShowLibrary();
        else if (IsBeatProject) ShowBeatWorkbench();
        else UpdateFooter();
    }

    private static int? ResultInt(JsonObject ev, string key) =>
        EngineStdout.LastInt(ev["stdout"]?.GetValue<string>(), key);

    private static string? ResultFolder(JsonObject ev)
    {
        string? path = EngineStdout.LastString(ev["stdout"]?.GetValue<string>(), "folder");
        return Path.IsPathFullyQualified(path ?? "") && Directory.Exists(path) ? path : null;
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
            _exportJob = null;
            _exportedFolder = null;
            _lyricsAttachJob = null;
            _archiveExportJob = null;
            _archiveExportOutPath = null;
            _viewKind = WorkbenchView.None;
            ResetSongShell();
            ResetBeatShell();
            _speedIndex = 3;
            _soundPickerMarkId = null;
            _showManualTools = false;
            _previewMasterJob = null;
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
            SetSelectedMark(_state["selected_mark"]?.GetValue<string>());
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
            _projectDir = null; _state = null; _speedIndex = 3; _soundPickerMarkId = null; _showManualTools = false; _previewMasterJob = null; _exportJob = null; _exportedFolder = null; _stemsSignature = null; _stemsAttemptedSignature = null; _timeline.ClearSong();
            _projectVersion++;
            ShowLibrary();
        });
    }

    // MARK: what the timeline draws of the song's files

    private static readonly string[] SongFiles = ["lyrics.json", "tempo.json", "melody.json"];
    /// <summary>The ones that changed since they were read: a click never reads them again.</summary>
    private readonly HashSet<string> _songFilesDue = [];
    private bool _readingTakes;
    private string? _stemsSignature;
    private string? _stemsAttemptedSignature;
    private bool _loadingStems;

    private void FilesChanged(string[] files)
    {
        _songFilesDue.UnionWith(files.Intersect(SongFiles));
        if (files.Contains("candidates.json")) _timeline.ReadTakesAgain();
        if (files.Contains("stems.json")) _stemsAttemptedSignature = null;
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

    private static string? StemsSignature(JsonObject? state)
    {
        if (state?["stems"] is not JsonObject stems || stems["has_stems"]?.GetValue<bool>() != true) return null;
        string gen = stems["generation"]?.GetValue<string>() ?? stems["at"]?.GetValue<string>() ?? "";
        var parts = (stems["parts"] as JsonArray)?.OfType<JsonObject>()
            .Select(p => $"{p["index"]?.GetValue<int>()}:{p["part"]?.GetValue<string>()}:{p["file"]?.GetValue<string>()}") ?? [];
        return gen + "|" + string.Join(",", parts);
    }

    private async Task SyncStemsAsync(int version)
    {
        if (_loadingStems || _disposed || version != _projectVersion || _projectDir is null) return;
        string? sig = StemsSignature(_state);
        if (sig == _stemsSignature || (sig is not null && sig == _stemsAttemptedSignature)) return;
        _stemsAttemptedSignature = sig;
        _stemsSignature = null;
        _timeline.ClearStems();
        _loadingStems = true;
        try
        {
            var prevLoaded = (_state?["stems"]?["loaded"] as JsonArray)?.Select(n => n?.GetValue<int>() ?? -1).Where(i => i >= 0).ToArray() ?? [];
            if (sig is null)
            {
                await Task.Run(() =>
                {
                    try { _core.SetStemMix([], []); } catch (CoreException) { }
                    foreach (int idx in prevLoaded)
                    {
                        try { _core.LoadStem(idx, null); } catch (CoreException) { }
                    }
                });
                if (!_disposed && version == _projectVersion)
                {
                    _stemsSignature = null;
                    _timeline.ClearStems();
                    await RefreshStateAsync();
                }
                return;
            }
            var toLoad = (_state?["stems"]?["parts"] as JsonArray)?.OfType<JsonObject>()
                .Select(p => (Index: p["index"]?.GetValue<int>() ?? -1, Part: p["part"]?.GetValue<string>() ?? "", File: p["file"]?.GetValue<string>()))
                .Where(p => p.Index >= 0 && p.Part.Length > 0 && !string.IsNullOrEmpty(p.File))
                .ToArray() ?? [];
            var keepIndices = toLoad.Select(p => p.Index).ToHashSet();
            var (loaded, anyFailed, firstError) = await Task.Run(() =>
            {
                try { _core.SetStemMix([], []); } catch (CoreException) { }
                foreach (int idx in prevLoaded)
                {
                    if (keepIndices.Contains(idx)) continue;
                    try { _core.LoadStem(idx, null); } catch (CoreException) { }
                }
                var results = new List<(string Part, Waveform Wave)>(toLoad.Length);
                bool failed = false;
                string? err = null;
                foreach (var (idx, part, file) in toLoad)
                {
                    if (System.Threading.Volatile.Read(ref _projectVersion) != version)
                    {
                        failed = true;
                        break;
                    }
                    try { results.Add((part, _core.LoadStem(idx, file))); }
                    catch (CoreException ex)
                    {
                        failed = true;
                        err ??= ex.Message;
                        try { _core.LoadStem(idx, null); } catch (CoreException) { }
                        results.Add((part, Waveform.None));
                    }
                }
                return (results, failed, err);
            });
            if (!_disposed && version == _projectVersion && _stemsAttemptedSignature == sig)
            {
                _timeline.ClearStems();
                foreach (var (part, wave) in loaded) _timeline.SetStem(part, wave);
                if (!anyFailed)
                    _stemsSignature = sig;
                else if (firstError is not null && !firstError.Contains("stems_changed", StringComparison.Ordinal))
                    Notify(Strings.T("스템을 읽지 못했어요: %@", firstError), severity: InfoBarSeverity.Warning);
                await RefreshStateAsync();
            }
        }
        catch (InvalidOperationException) { }
        finally
        {
            _loadingStems = false;
            string? nextSig = StemsSignature(_state);
            if (!_disposed && _projectDir is not null && nextSig != _stemsSignature && (nextSig is null || nextSig != _stemsAttemptedSignature))
                _ = SyncStemsAsync(_projectVersion);
        }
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

            var body = new Grid { Background = Ui.Brush("AfterTakeHairlineBrush") };
            body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(64) });
            body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(8) });
            double sideWidth = _prefs.InspectorWidth is { } savedW && double.IsFinite(savedW)
                ? Math.Clamp(savedW, TimelineLayout.InspectorMin, TimelineLayout.InspectorMax)
                : TimelineLayout.InspectorDefault;
            _sideColumn = new ColumnDefinition { Width = new GridLength(sideWidth) };
            body.ColumnDefinitions.Add(_sideColumn);
            Grid.SetRow(body, 2);
            layout.Children.Add(body);

            _railHost = new Border();
            body.Children.Add(_railHost);

            var stage = new Grid { Background = Ui.Brush("AfterTakeCanvasBrush") };
            stage.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            stage.RowDefinitions.Add(new RowDefinition());
            stage.Children.Add(_stageHost = new Border { Visibility = Visibility.Collapsed });
            _waveform = _timeline.Attach();
            Grid.SetRow(_waveform, 1);
            stage.Children.Add(_waveform);

            _checkupHudHost = new Border
            {
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
                Visibility = Visibility.Collapsed,
            };
            Grid.SetRow(_checkupHudHost, 1);
            stage.Children.Add(_checkupHudHost);

            _stemsHudHost = new Border
            {
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Bottom,
                Margin = new Thickness(0, 0, 16, 16),
                Visibility = Visibility.Collapsed,
            };
            Grid.SetRow(_stemsHudHost, 1);
            stage.Children.Add(_stemsHudHost);

            _bandBarHost = new Border
            {
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Bottom,
                Margin = new Thickness(0, 0, 0, 16),
                Visibility = Visibility.Collapsed,
            };
            Grid.SetRow(_bandBarHost, 1);
            stage.Children.Add(_bandBarHost);

            Grid.SetColumn(stage, 1);
            body.Children.Add(stage);

            var sideSplitter = new Border
            {
                Background = Ui.Brush("AfterTakePanelBrush"),
                BorderBrush = Ui.Brush("AfterTakeHairlineBrush"),
                BorderThickness = new Thickness(1, 0, 0, 0),
                IsDoubleTapEnabled = true,
            };
            AutomationProperties.SetAutomationId(sideSplitter, "InspectorSplitter");
            AutomationProperties.SetName(sideSplitter, Strings.T("우측 패널 너비 조절선"));
            void ResetSideBorder()
            {
                sideSplitter.BorderBrush = Ui.Brush("AfterTakeHairlineBrush");
                sideSplitter.BorderThickness = new Thickness(1, 0, 0, 0);
            }
            void EndSideResize(bool canceled)
            {
                bool wasMoved = _sideMoved;
                double? prev = _sidePrevOverride;
                double startWidth = _sideDragStartWidth;
                _resizingSide = false;
                _sideMoved = false;
                _sidePointerId = null;
                _sidePrevOverride = null;
                ResetSideBorder();
                if (canceled && wasMoved && _sideColumn is not null)
                {
                    _prefs.InspectorWidth = prev;
                    _sideColumn.Width = new GridLength(startWidth);
                }
                else if (!canceled && wasMoved)
                {
                    SavePreferences();
                }
            }
            sideSplitter.PointerEntered += (_, _) => { sideSplitter.BorderBrush = Ui.Brush("AfterTakeWaveNowBrush"); sideSplitter.BorderThickness = new Thickness(2, 0, 0, 0); };
            sideSplitter.PointerExited += (_, _) => { if (!_resizingSide) ResetSideBorder(); };
            sideSplitter.PointerPressed += (_, e) =>
            {
                if (_sideColumn is null || !e.GetCurrentPoint(sideSplitter).Properties.IsLeftButtonPressed) return;
                if (!sideSplitter.CapturePointer(e.Pointer)) return;
                _resizingSide = true;
                _sideMoved = false;
                _sidePointerId = e.Pointer.PointerId;
                _sidePrevOverride = _prefs.InspectorWidth;
                _sideDragStartX = e.GetCurrentPoint(_root).Position.X;
                _sideDragStartWidth = _sideColumn.Width.Value;
                sideSplitter.BorderBrush = Ui.Brush("AfterTakeWaveNowBrush");
                sideSplitter.BorderThickness = new Thickness(2, 0, 0, 0);
            };
            sideSplitter.PointerMoved += (_, e) =>
            {
                if (!_resizingSide || _sideColumn is null || e.Pointer.PointerId != _sidePointerId) return;
                double dx = e.GetCurrentPoint(_root).Position.X - _sideDragStartX;
                if (!_sideMoved && Math.Abs(dx) < 2) return;
                _sideMoved = true;
                double next = Math.Clamp(Math.Round(_sideDragStartWidth - dx), TimelineLayout.InspectorMin, TimelineLayout.InspectorMax);
                _sideColumn.Width = new GridLength(next);
                _prefs.InspectorWidth = next;
            };
            sideSplitter.PointerReleased += (_, e) =>
            {
                if (!_resizingSide || e.Pointer.PointerId != _sidePointerId) return;
                sideSplitter.ReleasePointerCapture(e.Pointer);
                EndSideResize(canceled: false);
            };
            sideSplitter.PointerCaptureLost += (_, e) =>
            {
                if (!_resizingSide || e.Pointer.PointerId != _sidePointerId) return;
                EndSideResize(canceled: true);
            };
            sideSplitter.PointerCanceled += (_, e) =>
            {
                if (!_resizingSide || e.Pointer.PointerId != _sidePointerId) return;
                sideSplitter.ReleasePointerCapture(e.Pointer);
                EndSideResize(canceled: true);
            };
            sideSplitter.DoubleTapped += (_, _) =>
            {
                if (_sideColumn is null) return;
                _sideColumn.Width = new GridLength(TimelineLayout.InspectorDefault);
                _prefs.InspectorWidth = null;
                SavePreferences();
            };
            ToolTipService.SetToolTip(sideSplitter, Strings.T("드래그해 우측 패널 너비 조절 · 더블클릭 초기화"));
            Grid.SetColumn(sideSplitter, 2);
            body.Children.Add(sideSplitter);

            _songSidePanelHost = new Border();
            Grid.SetColumn(_songSidePanelHost, 3);
            body.Children.Add(_songSidePanelHost);

            PopulateFooter(layout, 3);
            layout.AllowDrop = true;
            layout.DragOver += (_, e) =>
            {
                if (_jobs.Busy || _importJob != null || !e.DataView.Contains(StandardDataFormats.StorageItems)) return;
                e.AcceptedOperation = DataPackageOperation.Copy;
            };
            layout.Drop += async (_, e) =>
            {
                if (_jobs.Busy || _importJob != null || _projectDir is null || !e.DataView.Contains(StandardDataFormats.StorageItems)) return;
                string dropProjectDir = _projectDir;
                int dropVersion = _projectVersion;
                var view = e.DataView;
                DragOperationDeferral? deferral = e.GetDeferral();
                try
                {
                    await Safe(async () =>
                    {
                        var items = (await view.GetStorageItemsAsync()).Select(i => (i.Path, Folder: i is StorageFolder)).ToArray();
                        deferral.Complete();
                        deferral = null;
                        if (_disposed || _viewKind != WorkbenchView.Song || _projectDir != dropProjectDir || _projectVersion != dropVersion
                            || items.Length != 1 || items[0].Folder) return;
                        string dropped = items[0].Path;
                        if (DropPlan.IsArchiveFile(dropped))
                            await TakeInAsync(items, allowCloseCurrent: true);
                        else if (DropPlan.IsLyricsFile(dropped))
                            await AttachLyricsFileAsync(dropped, dropProjectDir, dropVersion);
                    });
                }
                finally { deferral?.Complete(); }
            };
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
        if (_railHost is not null) KeepFocus(_railHost, () => _railHost.Child = BuildWorkbenchRail());
        RefreshSidePanel();
        ShowTimeline();
        UpdateCheckupHud();
        UpdateStemsHud(rebuild: _stemsHudTitle is null);
        UpdateBandBar();
        ObserveGuides();
        if (StemsSignature(_state) != _stemsSignature && !_loadingStems) _ = SyncStemsAsync(_projectVersion);
    }

    private void ScheduleCheckupDismiss(int seconds, int runSerial)
    {
        _checkupDismissTimer?.Stop();
        int version = _projectVersion;
        var timer = DispatcherQueue.CreateTimer();
        timer.Interval = TimeSpan.FromSeconds(seconds);
        timer.IsRepeating = false;
        timer.Tick += (_, _) =>
        {
            if (_disposed || _checkupRunSerial != runSerial || _projectVersion != version) return;
            _manualCheckupState = ManualCheckupState.None;
            UpdateCheckupHud();
        };
        _checkupDismissTimer = timer;
        timer.Start();
    }

    private void UpdateCheckupHud()
    {
        if (_checkupHudHost is null) return;
        if (_viewKind != WorkbenchView.Song || _manualCheckupState == ManualCheckupState.None)
        {
            _checkupHudHost.Child = null;
            _checkupHudHost.Visibility = Visibility.Collapsed;
            return;
        }
        var content = new StackPanel { Spacing = 8, Width = 292, HorizontalAlignment = HorizontalAlignment.Center };
        UIElement icon;
        string heading;
        string subtitle;
        switch (_manualCheckupState)
        {
            case ManualCheckupState.Running:
                icon = new ProgressRing { IsActive = true, Width = 28, Height = 28, HorizontalAlignment = HorizontalAlignment.Center };
                heading = Strings.T("곡 전체를 점검하고 있어요");
                subtitle = Strings.T("계속 듣거나 작업해도 돼요");
                break;
            case ManualCheckupState.Clean:
                icon = new FontIcon { Glyph = "\uE73E", FontSize = 26, Foreground = Ui.Brush("AfterTakeWaveNowBrush"), HorizontalAlignment = HorizontalAlignment.Center };
                heading = Strings.T("찾은 문제가 없어요");
                subtitle = Strings.T("거슬리는 곳은 파형을 끌어 표시하세요");
                break;
            default:
                icon = new FontIcon { Glyph = "\uE721", FontSize = 26, Foreground = Ui.Brush("AfterTakeWaveNowBrush"), HorizontalAlignment = HorizontalAlignment.Center };
                heading = Strings.T("확인할 곳 %lld개를 찾았어요", _manualCheckupFound);
                subtitle = Strings.T("하나씩 들어 보고 고칠지 정하세요");
                break;
        }
        var titleBlock = StudioUi.Label(heading, 17, true);
        titleBlock.HorizontalTextAlignment = TextAlignment.Center;
        var subBlock = StudioUi.Label(subtitle, 12.5, color: "AfterTakeSubBrush");
        subBlock.HorizontalTextAlignment = TextAlignment.Center;
        content.Children.Add(icon);
        content.Children.Add(titleBlock);
        content.Children.Add(subBlock);

        if (_manualCheckupState == ManualCheckupState.Running)
        {
            var cancel = StudioUi.OutlineButton(Strings.T("점검 취소"), CancelCheckupJob);
            cancel.HorizontalAlignment = HorizontalAlignment.Center;
            cancel.Margin = new Thickness(0, 6, 0, 0);
            content.Children.Add(cancel);
        }
        else if (_manualCheckupState == ManualCheckupState.Found)
        {
            var close = StudioUi.OutlineButton(Strings.T("닫기"), () =>
            {
                _checkupDismissTimer?.Stop();
                _manualCheckupState = ManualCheckupState.None;
                UpdateCheckupHud();
            });
            close.HorizontalAlignment = HorizontalAlignment.Stretch;
            var view = StudioUi.PrimaryButton(Strings.T("결과 보기"), () =>
            {
                _checkupDismissTimer?.Stop();
                _manualCheckupState = ManualCheckupState.None;
                UpdateCheckupHud();
                SwitchPane(Pane.Checkup);
            });
            view.HorizontalAlignment = HorizontalAlignment.Stretch;
            var actions = StudioUi.Across(8, (close, -1), (view, -1));
            actions.Margin = new Thickness(0, 8, 0, 0);
            content.Children.Add(actions);
        }

        var card = new Border
        {
            Child = content,
            Padding = new Thickness(24, 22, 24, _manualCheckupState == ManualCheckupState.Clean ? 24 : 20),
            CornerRadius = new CornerRadius(14),
            Background = Ui.Brush("AfterTakeElevatedBrush"),
            BorderBrush = Ui.Brush("AfterTakeEdgeBrush"),
            BorderThickness = new Thickness(1),
        };
        if (_manualCheckupState == ManualCheckupState.Clean)
        {
            card.Tapped += (_, _) =>
            {
                _checkupDismissTimer?.Stop();
                _manualCheckupState = ManualCheckupState.None;
                UpdateCheckupHud();
            };
        }
        _checkupHudHost.Child = card;
        _checkupHudHost.Visibility = Visibility.Visible;
    }

    private void UpdateStemsHud(bool rebuild)
    {
        if (_stemsHudHost is null) return;
        if (_viewKind != WorkbenchView.Song || !HasActiveStemsJob || _stemsDismissedJobId == _stemsJobId)
        {
            _stemsHudHost.Child = null;
            _stemsHudHost.Visibility = Visibility.Collapsed;
            _stemsHudTitle = _stemsHudPct = _stemsHudDetail = _stemsHudEta = null;
            _stemsHudBar = null;
            return;
        }
        if (rebuild || _stemsHudBar is null)
        {
            _stemsHudTitle = StudioUi.Label(Strings.T("스템 나누는 중…"), 12.5, true);
            _stemsHudTitle.TextWrapping = TextWrapping.NoWrap;
            _stemsHudPct = StudioUi.Label("", 12, true, "AfterTakeWaveNowBrush");
            _stemsHudPct.TextWrapping = TextWrapping.NoWrap;
            var dismiss = StudioUi.SymbolButton("\uE711", Strings.T("닫기"), () =>
            {
                _stemsDismissedJobId = _stemsJobId;
                UpdateStemsHud(rebuild: false);
            });
            dismiss.MinWidth = 24;
            dismiss.MinHeight = 24;
            _stemsHudBar = new ProgressBar { Height = 5 };
            _stemsHudDetail = StudioUi.Label("", 11.5, color: "AfterTakeSubBrush");
            _stemsHudDetail.TextWrapping = TextWrapping.NoWrap;
            _stemsHudEta = StudioUi.Label("", 11.5, color: "AfterTakeSubBrush");
            _stemsHudEta.TextWrapping = TextWrapping.NoWrap;
            var cancel = StudioUi.OutlineButton(Strings.T(_stemsCancelling ? "취소하는 중…" : "분리 취소"), CancelStemsJob);
            cancel.IsEnabled = !_stemsCancelling;
            cancel.MinHeight = 28;
            cancel.Padding = new Thickness(12, 3, 12, 4);
            var card = new Border
            {
                Width = 316,
                Padding = new Thickness(13),
                CornerRadius = new CornerRadius(12),
                Background = Ui.Brush("AfterTakeElevatedBrush"),
                BorderBrush = Ui.Brush("AfterTakeEdgeBrush"),
                BorderThickness = new Thickness(1),
                Child = StudioUi.Column(8,
                    StudioUi.Across(6,
                        (new ProgressRing { IsActive = true, Width = 14, Height = 14 }, 0),
                        (_stemsHudTitle, -1),
                        (_stemsHudPct, 0),
                        (dismiss, 0)),
                    _stemsHudBar,
                    _stemsHudDetail,
                    StudioUi.Across(8, (_stemsHudEta, -1), (cancel, 0))),
            };
            _stemsHudHost.Child = card;
        }
        double? pct = _stemsCancelling ? null : _stemsPercent;
        if (_stemsHudPct is not null) _stemsHudPct.Text = pct is double p ? $"{p:0}%" : "";
        if (_stemsHudBar is not null)
        {
            _stemsHudBar.IsIndeterminate = pct is null;
            if (pct is double value) _stemsHudBar.Value = value;
        }
        if (_stemsHudDetail is not null)
            _stemsHudDetail.Text = string.IsNullOrWhiteSpace(_stemsProgressText) ? Strings.T("나누는 중") : _stemsProgressText;
        if (_stemsHudEta is not null)
            _stemsHudEta.Text = StemsTimeHintText();
        _stemsHudHost.Visibility = Visibility.Visible;
    }

    private void UpdateBandBar()
    {
        if (_bandBarHost is null) return;
        bool spectrumVisible = _detailStage && _state?["folds"]?["show_spectrum"]?.GetValue<bool>() == true;
        if (_viewKind != WorkbenchView.Song
            || !spectrumVisible
            || _state?["selection"] is not JsonArray { Count: 2 } sel
            || _state?["selection_band"] is not JsonArray { Count: 2 } band
            || !(sel[1]!.GetValue<double>() > sel[0]!.GetValue<double>()))
        {
            _bandBarHost.Child = null;
            _bandBarHost.Visibility = Visibility.Collapsed;
            return;
        }
        string hz = $"{band[0]!.GetValue<double>():0}–{band[1]!.GetValue<double>():0} Hz";
        bool solo = _state?["band_solo"]?.GetValue<bool>() == true;
        var create = StudioUi.PrimaryButton("+ " + Strings.T("이 영역 마커 만들기"), () => _ = Safe(() => ChangeSong(() => SetSelectedMark(_core.AddMark()))));
        create.MinHeight = 30;
        create.Padding = new Thickness(10, 3, 10, 4);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(create, "CreateBandMark");
        var soloBtn = StudioUi.OutlineButton(Strings.T(solo ? "대역 듣는 중" : "대역만 듣기"), () => _ = Safe(() => ChangeSong(_core.ToggleBandSolo)));
        soloBtn.MinHeight = 30;
        if (solo) soloBtn.Background = Ui.Brush("AfterTakeSelectedBrush");
        var clear = StudioUi.SymbolButton("\uE711", Strings.T("영역 선택 해제 (Esc)"), () => _ = Safe(() => ChangeSong(() =>
        {
            _core.SongSetSelection(null, null);
            _core.SongSetSelectionBand(null, null);
        })));
        clear.MinWidth = 26;
        clear.MinHeight = 26;
        _bandBarHost.Child = new Border
        {
            Background = Ui.Brush("AfterTakeHudBrush"),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(10, 6, 8, 6),
            Child = StudioUi.Row(8, StudioUi.Label(hz, 12, true, "AfterTakeHudInkBrush"), create, soloBtn, clear),
        };
        _bandBarHost.Visibility = Visibility.Visible;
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
        _footerPanel = panel;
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
        bool showFooter = _waitingForSetup || _jobs.Busy || _importJob != null
            || (_viewKind == WorkbenchView.Library && !string.IsNullOrEmpty(_status) && _status != "AfterTake");
        if (_footerPanel is not null)
            _footerPanel.Visibility = showFooter ? Visibility.Visible : Visibility.Collapsed;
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
        if (export)
        {
            while (true)
            {
                JsonObject state = await _core.GetAppStateAsync();
                if (_disposed || version != _projectVersion) return;
                SaveSongOutcome? outcome = await SaveSongDialog.ShowAsync(this, state);
                if (outcome is null || _disposed || version != _projectVersion) return;
                string? targetFolder = outcome.SaveToFolder ? outcome.Destination : null;
                JsonObject exportedJob;
                try
                {
                    if (outcome.SettingsEdited)
                        _core.SetMasterSettings(outcome.ApprovedSettings, outcome.InitialSettings);
                    exportedJob = await BlockingCommandAsync(() =>
                        _core.StartMaster(
                            outcome.AllowStale,
                            targetFolder,
                            outcome.ApprovedSettings,
                            outcome.AllowStale ? outcome.ApprovedStaleMarks : null,
                            outcome.ApprovedChoices));
                }
                catch (CoreException e) when (e.Code == "stale_fixes")
                {
                    await RefreshStateAsync();
                    string numbers = string.Join(", ", e.Marks);
                    await Alert(Strings.T("고친 곡 저장하기"),
                        Strings.T("마커 %@의 위치나 설정이 바뀐 뒤 이펙트 수정본을 다시 만들지 않았어요. 지금 저장하면 예전 위치·설정의 소리가 들어가요. 다시 만들거나, 예전 수정본 그대로 저장한다고 골라야 저장할 수 있어요.", numbers));
                    continue;
                }
                catch (CoreException e) when (e.Code == "invalid_argument" && e.Message.Contains("master_choices_changed", StringComparison.Ordinal))
                {
                    await RefreshStateAsync();
                    await Alert(Strings.T("고친 곡 저장하기"), Strings.T("선택한 수정본이 바뀌어 저장을 취소했어요. 목록을 확인한 뒤 다시 저장해 주세요."));
                    continue;
                }
                catch (CoreException e) when (e.Code == "invalid_argument" && e.Message.Contains("master_settings_changed", StringComparison.Ordinal))
                {
                    await RefreshStateAsync();
                    await Alert(Strings.T("고친 곡 저장하기"), Strings.T("마스터 설정이 바뀌어 저장을 취소했어요. 설정을 확인한 뒤 다시 저장해 주세요."));
                    return;
                }
                catch (CoreException)
                {
                    await RefreshStateAsync();
                    throw;
                }
                if (EngineJobs.JobOf(exportedJob) is long exportJobId)
                {
                    _jobs.Begin(Strings.T("완성본 만드는 중…"));
                    _jobs.Track(exportJobId);
                    _exportedFolder = null;
                    _exportJob = outcome.SaveToFolder ? exportJobId : null;
                    _exportJobProjectVersion = version;
                    _previewMasterJob = outcome.PreviewInApp ? exportJobId : null;
                    _previewMasterProjectVersion = version;
                }
                if (outcome.PreviewInApp || outcome.SaveToFolder) SwitchPane(Pane.Master);
                UpdateFooter();
                await RefreshStateAsync();
                return;
            }
        }
        JsonObject previewState = await _core.GetAppStateAsync();
        if (_disposed || version != _projectVersion) return;
        string title = Strings.T("완성본 만들기");
        string missing = MarkNumbers(previewState, "missing_chosen_marks");
        if (missing.Length > 0)
        {
            await Alert(title, Strings.T("마커 %@의 수정본 파일이 없어요. 다시 만들거나 원본으로 대체해야 저장할 수 있어요.", missing));
            return;
        }
        string stale = MarkNumbers(previewState, "stale_chosen_marks");
        bool keepOld = stale.Length > 0;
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
        if (_disposed || version != _projectVersion) return;
        JsonObject? expectedPreview = previewState["master_settings"] as JsonObject;
        var approvedPreviewStale = keepOld ? SaveSongDialog.ExtractStaleIdentities(previewState) : null;
        var approvedPreviewChoices = SaveSongDialog.ExtractChosenFixes(previewState);
        JsonObject job;
        try
        {
            job = await BlockingCommandAsync(() => _core.StartMaster(keepOld, null, expectedPreview, approvedPreviewStale, approvedPreviewChoices));
        }
        catch (CoreException e) when (e.Code == "stale_fixes")
        {
            await RefreshStateAsync();
            string numbers = string.Join(", ", e.Marks);
            await Alert(title,
                Strings.T("마커 %@의 위치나 설정이 바뀐 뒤 이펙트 수정본을 다시 만들지 않았어요. 지금 저장하면 예전 위치·설정의 소리가 들어가요. 다시 만들거나, 예전 수정본 그대로 저장한다고 골라야 저장할 수 있어요.", numbers));
            return;
        }
        catch (CoreException e) when (e.Code == "invalid_argument" && e.Message.Contains("master_choices_changed", StringComparison.Ordinal))
        {
            await RefreshStateAsync();
            await Alert(title, Strings.T("선택한 수정본이 바뀌어 저장을 취소했어요. 목록을 확인한 뒤 다시 저장해 주세요."));
            return;
        }
        catch (CoreException e) when (e.Code == "invalid_argument" && e.Message.Contains("master_settings_changed", StringComparison.Ordinal))
        {
            await RefreshStateAsync();
            await Alert(title, Strings.T("마스터 설정이 바뀌어 저장을 취소했어요. 설정을 확인한 뒤 다시 저장해 주세요."));
            return;
        }
        if (EngineJobs.JobOf(job) is long previewJobId)
        {
            _jobs.Begin(Strings.T("완성본 만드는 중…"));
            _jobs.Track(previewJobId);
            _exportedFolder = null;
            _exportJob = null;
        }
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
