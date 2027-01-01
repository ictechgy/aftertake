using System.Runtime.InteropServices;
using AfterTake.Core;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using WinRT.Interop;
using static AfterTake.StudioUi;
using static AfterTake.Core.Strings;

namespace AfterTake;

public sealed partial class MainWindow
{
    private readonly AppPreferences _prefs = App.Preferences;
    private readonly OnboardingLogic _tour = new(App.Preferences, OnboardingLogic.Suppressed(
        Environment.GetCommandLineArgs().Contains("--self-check"), Environment.GetEnvironmentVariable));
    private DispatcherQueueTimer? _aiTimer;
    private Button? _aiPill;
    private Connection? _aiStatus;
    private bool _aiCompact;

    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(IntPtr window, int attribute, ref int value, int size);

    private ElementTheme ResolvedTheme() => _root.RequestedTheme != ElementTheme.Default
        ? _root.RequestedTheme
        : _root.IsLoaded
            ? _root.ActualTheme
            : (Application.Current.RequestedTheme == ApplicationTheme.Dark ? ElementTheme.Dark : ElementTheme.Light);

    private void ApplyTheme(bool refresh = false)
    {
        _root.RequestedTheme = _prefs.Theme switch
        {
            "dark" => ElementTheme.Dark, "light" => ElementTheme.Light, _ => ElementTheme.Default
        };
        if (refresh) RefreshTheme();
    }

    private void SyncTheme()
    {
        Ui.Theme = ResolvedTheme();
        int dark = Ui.Theme == ElementTheme.Dark ? 1 : 0;
        DwmSetWindowAttribute(WindowNative.GetWindowHandle(this), 20, ref dark, sizeof(int));
        if (Microsoft.UI.Windowing.AppWindowTitleBar.IsCustomizationSupported())
        {
            var bar = AppWindow.TitleBar;
            bar.BackgroundColor = bar.ButtonBackgroundColor = bar.InactiveBackgroundColor =
                bar.ButtonInactiveBackgroundColor = Ui.Color("AfterTakeCanvasColor");
            bar.ForegroundColor = bar.ButtonForegroundColor = Ui.Color("AfterTakeInkColor");
            bar.InactiveForegroundColor = bar.ButtonInactiveForegroundColor = Ui.Color("AfterTakeSubColor");
            bar.ButtonHoverBackgroundColor = Ui.Color("AfterTakeWellColor");
            bar.ButtonHoverForegroundColor = Ui.Color("AfterTakeInkColor");
            bar.ButtonPressedBackgroundColor = Ui.Color("AfterTakeSelectedColor");
            bar.ButtonPressedForegroundColor = Ui.Color("AfterTakeInkColor");
        }
        _root.Background = Ui.Brush("AfterTakeCanvasBrush");
        foreach (var child in _notices.Children)
            if (child is Border ground) ground.Background = Ui.Brush("AfterTakeSurfaceBrush");
    }

    private void OnActualThemeChanged()
    {
        if (_disposed || ResolvedTheme() == Ui.Theme) return;
        RefreshTheme();
    }

    private void RefreshTheme()
    {
        if (_disposed) return;
        SyncTheme();
        _timeline.ClearSpectrum();
        RedrawShell();
        _timeline.Invalidate();
    }

    private void RedrawShell()
    {
        switch (_viewKind)
        {
            case WorkbenchView.Library: ShowLibrary(); break;
            case WorkbenchView.Beat: ResetBeatShell(); ShowBeatWorkbench(); break;
            case WorkbenchView.Song: _timeline.CancelDrag(); ResetSongShell(preserveJobs: true); ShowWorkbench(); break;
        }
        if (_availableUpdate != null) SetAvailableUpdate(_availableUpdate);
        if (_feedbackTipHost is not null)
        {
            _root.Children.Remove(_feedbackTipHost);
            _feedbackTipHost = null;
            _feedbackTipCaret = null;
        }
        UpdateFeedbackTip();
        if (_tour.IsOpen) DrawTour();
    }

    private async void FirstLaunch(object sender, RoutedEventArgs args)
    {
        _root.Loaded -= FirstLaunch;
        if (ResolvedTheme() != Ui.Theme) RefreshTheme();
        _aiTimer = DispatcherQueue.CreateTimer();
        _aiTimer.Interval = TimeSpan.FromSeconds(10);
        _aiTimer.Tick += (_, _) => UpdateAiStatus();
        _aiTimer.Start();
        await Safe(async () =>
        {
            try
            {
                bool showingLang = _tour.ShouldShowFirstLaunchLanguage(_catalog.Length != 0);
                if (showingLang)
                {
                    _tour.ArmWelcomeThankYou();
                    SwitchLanguage(AppLanguages.FirstChoice(await FirstLaunchLanguageDialog.ShowAsync(this), App.SystemLanguage));
                }
                var (currentVersion, _) = UpdateChecker.ReadAssemblyVersion();
                bool hasHistory = _prefs.LanguagePromptSeen || _prefs.LibraryTourSeen || _prefs.SpotlightTourSeen
                    || _prefs.OnboardingSkipped || _catalog.Length != 0;
                bool suppressed = OnboardingLogic.Suppressed(
                    Environment.GetCommandLineArgs().Contains("--self-check"), Environment.GetEnvironmentVariable);
                var notesDecision = ReleaseNotesCatalog.EvaluateLaunch(
                    currentVersion, _prefs.LastSeenReleaseNotesVersion, hasHistory, showingLang, suppressed);
                if (notesDecision.Kind == ReleaseNotesLaunchKind.RecordSilently && notesDecision.Version is string silentVer)
                {
                    _prefs.LastSeenReleaseNotesVersion = silentVer;
                    SavePreferences();
                }
                else if (notesDecision.Kind == ReleaseNotesLaunchKind.PresentAndRecord && notesDecision.Version is string showVer)
                {
                    _prefs.LastSeenReleaseNotesVersion = showVer;
                    SavePreferences();
                    await ReleaseNotesDialog.ShowAsync(this, openedFromUpdate: true);
                }
                if (!_disposed) StartTour(true);
            }
            finally
            {
                _firstLaunchPending = false;
                UpdateFeedbackTip();
            }
        });
    }

    void IWorkbench.SavePreferences() => SavePreferences();

    private void SavePreferences()
    {
        try { _prefs.Save(); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            Notify(EngineJobs.ErrorMessage(e));
        }
    }

    private void SwitchTheme(string code)
    {
        _prefs.Theme = code;
        SavePreferences();
        ApplyTheme(refresh: true);
    }

    private void SwitchLanguage(string code)
    {
        string before = App.LanguageTag();
        _prefs.Language = code;
        _prefs.LanguagePromptSeen = true;
        App.ApplyLanguage();
        SavePreferences();
        if (_viewKind == WorkbenchView.Song) SendNoteWords();
        RedrawShell();
        if (_projectDir is not null && App.LanguageTag() != before)
            Notify(T("언어를 바꿨어요. 엔진이 쓰는 일부 문구는 곡 목록으로 돌아가면 새 언어로 바뀌어요."), severity: InfoBarSeverity.Informational);
    }

    // The v1 core accepts lang only at creation. Never tear down playback, an edit stack or an import.
    private void RenewIdleSession()
    {
        if (App.CoreLanguage == App.LanguageTag() || _importJob != null || _jobs.HasLiveJobs || _core.HasLiveJobs()) return;
        _pump.Stop();
        try
        {
            _jobs.Detach();
            _core = App.CreateSession();
            _jobs = new EngineJobs(_core);
            _jobs.JobCancelled += OnJobCancelled;
            _managedRunners.OnSessionRenewed();
        }
        finally
        {
            _pump = new EventPump(_core, DispatcherQueue, this);
            _pump.Start();
        }
    }

    private MenuFlyoutItem MenuItem(string text, Func<Task> action, string? id = null)
    {
        var item = new MenuFlyoutItem { Text = text };
        if (id != null) AutomationProperties.SetAutomationId(item, id);
        item.Click += (_, _) => DispatcherQueue.TryEnqueue(async () => await Safe(action));
        return item;
    }

    private IEnumerable<MenuFlyoutItemBase> Choices(bool language)
    {
        IEnumerable<(string code, string label)> options = language
            ? new[] { ("system", T("시스템 언어 따르기")) }.Concat(FirstLaunchLanguageDialog.Languages.Select(x => (x.Code, x.Native)))
            : new[] { ("system", T("시스템")), ("light", T("라이트")), ("dark", T("다크")) };
        foreach (var (code, label) in options)
        {
            var item = MenuItem(label, () =>
            {
                if (language) SwitchLanguage(code);
                else SwitchTheme(code);
                return Task.CompletedTask;
            }, (language ? "Language." : "Theme.") + code);
            if (code == (language ? _prefs.Language : _prefs.Theme)) item.Icon = new SymbolIcon(Symbol.Accept);
            yield return item;
        }
    }

    private Button SettingButton(bool language)
    {
        var b = SymbolButton(language ? "\uE774" : "\uE706", T(language ? "언어" : "화면 테마"));
        AutomationProperties.SetAutomationId(b, language ? "Language" : "Theme");
        var menu = new MenuFlyout();
        menu.Opening += (_, _) =>
        {
            menu.Items.Clear();
            foreach (var choice in Choices(language)) menu.Items.Add(choice);
        };
        b.Flyout = menu;
        return b;
    }

    private Button SettingsGearButton()
    {
        var b = SymbolButton("\uE713", T("설정"), () => _ = Safe(ShowSettingsDialogAsync));
        AutomationProperties.SetAutomationId(b, "Settings");
        return b;
    }

    private Button FeedbackTopBarButton(bool compact)
    {
        Button b;
        if (compact)
        {
            b = SymbolButton("\uED15", T("문의 · 버그 제보"), () => _ = Safe(ShowFeedbackAsync));
        }
        else
        {
            b = OutlineButton("", () => _ = Safe(ShowFeedbackAsync));
            b.Content = IconText("\uED15", T("문의 · 버그 제보"), 12);
            b.CornerRadius = new CornerRadius(16);
            b.Padding = new Thickness(11, 4, 11, 5);
            b.MinHeight = 30;
            ToolTipService.SetToolTip(b, T("문의 · 버그 제보"));
            Named(b, T("문의 · 버그 제보"));
        }
        AutomationProperties.SetAutomationId(b, "FeedbackButton");
        _feedbackButton = b;
        b.Loaded += (_, _) => UpdateFeedbackTip();
        b.SizeChanged += (_, _) => PositionFeedbackTip();
        return b;
    }

    private async Task ShowSettingsDialogAsync()
    {
        bool syncing = true;
        var themeChoices = new[] { ("system", T("시스템")), ("light", T("라이트")), ("dark", T("다크")) };
        int themeIndex = Math.Max(0, Array.FindIndex(themeChoices, x => x.Item1 == _prefs.Theme));
        var themeSeg = SegmentedControl(themeChoices.Select(x => x.Item2).ToArray(), themeIndex, i =>
        {
            if (syncing) return;
            SwitchTheme(themeChoices[i].Item1);
        });

        var langChoices = new[] { ("system", T("시스템 언어 따르기")) }
            .Concat(FirstLaunchLanguageDialog.Languages.Select(x => (x.Code, x.Native)))
            .ToArray();
        var langBox = new ComboBox
        {
            ItemsSource = langChoices.Select(x => x.Item2).ToArray(),
            SelectedIndex = Math.Max(0, Array.FindIndex(langChoices, x => x.Item1 == _prefs.Language)),
            MinWidth = 170,
        };
        AutomationProperties.SetName(langBox, T("언어"));
        langBox.SelectionChanged += (_, _) =>
        {
            if (syncing || langBox.SelectedIndex < 0) return;
            SwitchLanguage(langChoices[langBox.SelectedIndex].Item1);
        };

        FrameworkElement SettingRow(string title, string detail, FrameworkElement control) =>
            Across(12,
                (string.IsNullOrEmpty(detail)
                    ? (FrameworkElement)Label(title, 13.5, true)
                    : Column(2, Label(title, 13.5, true), Label(detail, 12, color: "AfterTakeSubBrush")), -1),
                (control, 0));

        var content = Column(16,
            Column(8,
                Label(T("화면"), 13.5, true),
                StudioCard(Column(12,
                    SettingRow(T("화면 테마"), T("라이트, 다크, 또는 Windows 시스템 설정을 따라가요."), themeSeg),
                    new Border { Height = 1, Background = Ui.Brush("AfterTakeHairlineBrush") },
                    SettingRow(T("언어"), "", langBox)), 14)));

        if (_viewKind == WorkbenchView.Song && _projectDir is not null)
        {
            var detailToggle = new ToggleSwitch
            {
                IsOn = _detailStage, OnContent = "", OffContent = "", MinWidth = 0, VerticalAlignment = VerticalAlignment.Center
            };
            AutomationProperties.SetName(detailToggle, T("정밀 보기 열기"));
            detailToggle.Toggled += (_, _) =>
            {
                if (syncing || detailToggle.IsOn == _detailStage) return;
                _ = Safe(ToggleDetailStageAsync);
            };

            bool spectrumOn = _state?["folds"]?["show_spectrum"]?.GetValue<bool>() == true;
            var spectrumToggle = new ToggleSwitch
            {
                IsOn = spectrumOn, OnContent = "", OffContent = "", MinWidth = 0, VerticalAlignment = VerticalAlignment.Center
            };
            AutomationProperties.SetName(spectrumToggle, T("스펙트로그램 보기"));
            AutomationProperties.SetAutomationId(spectrumToggle, "SpectrumToggle");
            spectrumToggle.Toggled += (_, _) =>
            {
                if (syncing) return;
                bool want = spectrumToggle.IsOn;
                _ = Safe(() => ChangeSong(() => _core.SetShowSpectrum(want)));
            };

            bool loudOn = _core.TrySnapshot(out var snap) && snap.IsLoudnessMatched;
            var loudToggle = new ToggleSwitch
            {
                IsOn = loudOn, OnContent = "", OffContent = "", MinWidth = 0, VerticalAlignment = VerticalAlignment.Center
            };
            AutomationProperties.SetName(loudToggle, T("음량 맞춰 비교하기"));
            loudToggle.Toggled += (_, _) =>
            {
                if (syncing) return;
                bool want = loudToggle.IsOn;
                _ = Safe(() => ChangeSong(() => _core.Command(new { type = "SetLoudnessMatch", on = want })));
            };

            content.Children.Add(Column(8,
                Label(T("무대"), 13.5, true),
                StudioCard(Column(12,
                    SettingRow(T("정밀 보기 열기"), T("확대 파형, 수정본 비교 줄, 스펙트로그램과 스템을 곡 전체 파형 아래에 열어요."), detailToggle),
                    new Border { Height = 1, Background = Ui.Brush("AfterTakeHairlineBrush") },
                    SettingRow(T("스펙트로그램 보기"), Ui.Keys(T("정밀 보기에서 주파수 그림을 함께 보여줘요. (⌘2)")), spectrumToggle)), 14)));
            content.Children.Add(Column(8,
                Label(T("듣기"), 13.5, true),
                StudioCard(SettingRow(T("음량 맞춰 비교하기"), T("원본과 수정본의 크기를 맞춰 비교해요."), loudToggle), 14)));
        }

        syncing = false;
        await ShowDialogAsync(new ContentDialog
        {
            Title = T("설정"),
            Content = new ScrollViewer { Content = content, MaxHeight = Math.Clamp(_root.ActualHeight - 220, 180, 560) },
            CloseButtonText = T("닫기"),
        });
    }

    private Button OverflowButton(bool library = false, bool song = false)
    {
        var b = Named(QuietButton("⋯"), T("더 보기"), "Overflow");
        b.FontSize = 20;
        var menu = new MenuFlyout();
        if (song)
        {
            menu.Opening += (_, _) =>
            {
                menu.Items.Clear();
                menu.Items.Add(MenuItem(T("AI · 엔진 연결"), ShowSetupAsync));
                menu.Items.Add(MenuItem(T("발매 전 점검표…"), ShowChecklistAsync));
                menu.Items.Add(MenuItem(T("휴대폰 앱 연결 준비 중"), ShowLinkAsync, "Phone"));
                menu.Items.Add(MenuItem(T("폴더 열기"), OpenOutputFolderAsync));
                var exportProj = MenuItem(T("프로젝트 파일로 내보내기 (.aftertake)…"), ExportProjectArchiveAsync);
                exportProj.IsEnabled = !_jobs.Busy;
                menu.Items.Add(exportProj);
                var resetLayout = MenuItem(T("레이아웃 크기 초기화"), () => { ResetWorkbenchLayout(); return Task.CompletedTask; });
                resetLayout.IsEnabled = _prefs.GutterWidth is not null || _prefs.InspectorWidth is not null
                    || _prefs.OverviewHeight is not null || _prefs.WaveHeight is not null
                    || _prefs.SpectroHeight is not null || _prefs.StemRowHeight is not null;
                menu.Items.Add(resetLayout);
                menu.Items.Add(new MenuFlyoutSeparator());
                var beats = MenuItem(T("박자·마디 분석"), () => AnalyzeBeatsAsync());
                beats.IsEnabled = !_jobs.Busy && _state?["analyzing_beats"]?.GetValue<bool>() != true;
                menu.Items.Add(beats);
                bool hasLyrics = _state?["folds"]?["has_lyrics"]?.GetValue<bool>() == true;
                double lyricsOffset = _state?["lyrics_offset"]?.GetValue<double>() ?? 0;
                var lyricsSub = new MenuFlyoutSubItem { Text = T("가사") };
                var importLyrics = MenuItem(T("가사 불러오기…"), AttachLyricsAsync);
                importLyrics.IsEnabled = !_jobs.Busy;
                lyricsSub.Items.Add(importLyrics);
                lyricsSub.Items.Add(new MenuFlyoutSeparator());
                lyricsSub.Items.Add(new MenuFlyoutItem { Text = T("가사 오프셋 %+.2f초", lyricsOffset), IsEnabled = false });
                lyricsSub.Items.Add(new MenuFlyoutSeparator());
                var n1 = MenuItem(T("가사 0.01초 당기기") + " (Ctrl+[)", () => NudgeLyricsAsync(-0.01));
                var n2 = MenuItem(T("가사 0.01초 밀기") + " (Ctrl+])", () => NudgeLyricsAsync(0.01));
                var n3 = MenuItem(T("가사 0.1초 당기기") + " (Ctrl+Shift+[)", () => NudgeLyricsAsync(-0.1));
                var n4 = MenuItem(T("가사 0.1초 밀기") + " (Ctrl+Shift+])", () => NudgeLyricsAsync(0.1));
                n1.IsEnabled = n2.IsEnabled = n3.IsEnabled = n4.IsEnabled = hasLyrics;
                lyricsSub.Items.Add(n1);
                lyricsSub.Items.Add(n2);
                lyricsSub.Items.Add(n3);
                lyricsSub.Items.Add(n4);
                lyricsSub.Items.Add(new MenuFlyoutSeparator());
                var resetLyrics = MenuItem(T("가사 오프셋 초기화"), ResetLyricsOffsetAsync);
                resetLyrics.IsEnabled = hasLyrics && Math.Abs(lyricsOffset) > 1e-6;
                lyricsSub.Items.Add(resetLyrics);
                menu.Items.Add(lyricsSub);
                menu.Items.Add(new MenuFlyoutSeparator());
                menu.Items.Add(MenuItem(T("사용법 보기"), () => { StartTour(false, true); return Task.CompletedTask; }, "ReplaySong"));
                menu.Items.Add(MenuItem(T("단축키"), () => ShortcutsDialog.ShowAsync(this), "Shortcuts"));
                menu.Items.Add(MenuItem(T("릴리즈 노트"), () => ReleaseNotesDialog.ShowAsync(this), "ReleaseNotes"));
                menu.Items.Add(MenuItem(T("문의 · 버그 제보…"), ShowFeedbackAsync, "Feedback"));
                menu.Items.Add(MenuItem(T("이용 안내 · 모델 고지"), ShowNoticesAsync, "Notices"));
                menu.Items.Add(MenuItem(T("업데이트 확인…"), () => ShowUpdateDialogAsync(true)));
            };
        }
        else
        {
            if (!library)
            {
                foreach (bool language in new[] { false, true })
                {
                    var sub = new MenuFlyoutSubItem { Text = T(language ? "언어" : "화면 테마") };
                    foreach (var choice in Choices(language)) sub.Items.Add(choice);
                    menu.Items.Add(sub);
                }
                menu.Items.Add(MenuItem(T("AI 연결"), ShowSetupAsync));
            }
            menu.Items.Add(MenuItem(T("휴대폰 앱 연결 준비 중"), ShowLinkAsync, "Phone"));
            menu.Items.Add(MenuItem(T("이용 안내 · 고지"), ShowNoticesAsync, "Notices"));
            menu.Items.Add(MenuItem(T("릴리즈 노트…"), () => ReleaseNotesDialog.ShowAsync(this), "ReleaseNotes"));
            menu.Items.Add(MenuItem(T("문의 · 버그 제보…"), ShowFeedbackAsync, "Feedback"));
            menu.Items.Add(MenuItem(T("업데이트 확인…"), () => ShowUpdateDialogAsync(true)));
            if (!library)
            {
                menu.Items.Add(MenuItem(T("폴더 열기"), OpenOutputFolderAsync));
                var exportBeatProj = MenuItem(T("프로젝트 파일로 내보내기 (.aftertake)…"), ExportProjectArchiveAsync);
                exportBeatProj.IsEnabled = !_jobs.Busy;
                menu.Items.Add(exportBeatProj);
            }
        }
        b.Flyout = menu;
        return b;
    }

    private async Task ShowSetupAsync()
    {
        await SetupGuideDialog.ShowAsync(this, UpdateAiStatus);
        UpdateAiStatus();
    }

    private Button AiButton()
    {
        _aiPill = Named(OutlineButton("", () => _ = Safe(ShowSetupAsync)), T("AI 연결"), "AiSetup");
        _aiPill.CornerRadius = new CornerRadius(20);
        _aiStatus = null;
        _aiCompact = false;
        UpdateAiStatus();
        return _aiPill;
    }

    private void UpdateAiStatus()
    {
        var status = SetupGuideDialog.Status();
        if (_aiStatus == status) return;
        _aiStatus = status;
        if (_aiPill != null) ShowAiWord();
        if (_viewKind == WorkbenchView.Song) UpdateRailAiDot();
    }

    /// <summary>A light and a word; the light alone where the bar has no room (the name and the tip still say it).</summary>
    private void ShowAiWord()
    {
        if (_aiPill == null) return;
        bool connected = _aiStatus == Connection.Connected;
        string word = T(connected ? "AI 연결됨" : "AI 연결");
        var light = Label("●", 10, color: connected ? "AfterTakeWaveNowBrush" : "AfterTakeDimBrush");
        _aiPill.Content = _aiCompact ? light : Row(6, light, Label(word, 12, true));
        ToolTipService.SetToolTip(_aiPill, word);
    }
}
