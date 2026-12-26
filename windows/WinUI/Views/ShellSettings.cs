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
            case WorkbenchView.Song: ResetSongShell(preserveJobs: true); ShowWorkbench(); break;
        }
        if (_availableUpdate != null) SetAvailableUpdate(_availableUpdate);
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
            bool showingLang = _tour.ShouldShowFirstLaunchLanguage(_catalog.Length != 0);
            if (showingLang)
                SwitchLanguage(AppLanguages.FirstChoice(await FirstLaunchLanguageDialog.ShowAsync(this), App.SystemLanguage));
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
        });
    }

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

    private Button OverflowButton(bool library = false, bool song = false)
    {
        var b = Named(QuietButton("⋯"), T("더 보기"), "Overflow");
        b.FontSize = 20;
        var menu = new MenuFlyout();
        if (song)
        {
            menu.Items.Add(MenuItem(T("음량 맞춰 비교하기"), () =>
            {
                bool on = !_core.TrySnapshot(out var snap) || !snap.IsLoudnessMatched;
                _core.Command(new { type = "SetLoudnessMatch", on });
                return Task.CompletedTask;
            }));
            menu.Items.Add(MenuItem(T("발매 전 점검표…"), ShowChecklistAsync));
            menu.Items.Add(MenuItem(T("되돌리기"), () => ChangeSong(() => _core.Undo())));
            menu.Items.Add(MenuItem(T("다시 실행"), () => ChangeSong(() => _core.Redo())));
            menu.Items.Add(new MenuFlyoutSeparator());
            menu.Items.Add(MenuItem(T("단축키 보기…"), () => ShortcutsDialog.ShowAsync(this), "Shortcuts"));
        }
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
        menu.Items.Add(MenuItem(T("업데이트 확인…"), () => ShowUpdateDialogAsync(true)));
        if (!library) menu.Items.Add(MenuItem(T("폴더 열기"), OpenOutputFolderAsync));
        b.Flyout = menu;
        return b;
    }

    private async Task ShowSetupAsync()
    {
        await SetupGuideDialog.ShowAsync(this);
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
        if (_aiPill == null) return;
        var status = SetupGuideDialog.Status();
        if (_aiStatus == status) return;
        _aiStatus = status;
        ShowAiWord();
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
