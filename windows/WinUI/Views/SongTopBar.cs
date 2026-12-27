// SongTopBar.cs: the song's transport bar (what is heard, where, and saving it) and the bar over the timeline.
//
// A part of MainWindow. The transport bar gives things up one by one as the window gets narrower, measured with
// the words the language really has; what is heard, the switch and saving stay to the last.

using System.Globalization;
using System.Text.Json.Nodes;
using AfterTake.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using static AfterTake.StudioUi;
using static AfterTake.Core.Strings;

namespace AfterTake;

public sealed partial class MainWindow
{
    private Border _stageHost = null!;
    private FrameworkElement _waveform = null!;
    private Button _saveButton = null!;

    private async Task ChangeSong(Action change)
    {
        change();
        await RefreshStateAsync();
    }

    private FrameworkElement BuildTransportBar()
    {
        var audio = _state?["audio"];
        var backWord = Label(T("곡 목록"), 13);
        var back = QuietButton("", () => _ = CloseProjectAsync());
        back.Content = Row(6, new FontIcon { Glyph = "\uE76B", FontSize = 11 }, backWord);
        Named(back, T("곡 목록"), "BackToLibrary");
        var title = Label(Strings.Render(_state?["project"]?["title"]) ?? Path.GetFileName(_projectDir) ?? "", 15, true);
        title.TextWrapping = TextWrapping.NoWrap;
        var home = SymbolButton("\uE892", T("처음으로"), () => _ = Safe(() => ChangeSong(() => _core.SongSeek(0))), "Home");
        _playButton = PlayButton(() => _ = Safe(() => ChangeSong(() => _core.SongTogglePlay())));
        ShowPlaying(audio?["playing"]?.GetValue<bool>() == true, always: true);
        _timeLabel = Label("00:00.0 / 00:00.0", 13, true);
        _slotLabel = Label(HeardLabel(audio?["active_slot"]?.GetValue<int>() ?? 0), 11, color: "AfterTakeSubBrush");
        _timeLabel.FontFamily = new FontFamily("Consolas");
        _timeLabel.TextWrapping = _slotLabel.TextWrapping = TextWrapping.NoWrap;
        // A width of its own: the numbers and names that change while playing move nothing beside them.
        var readout = Column(1, _timeLabel, _slotLabel);
        readout.Width = 130;
        readout.VerticalAlignment = VerticalAlignment.Center;
        var range = RangeReadout();
        var meters = Column(3, Row(4, Label("L", 10), _meterL = Ui.Meter()), Row(4, Label("R", 10), _meterR = Ui.Meter()));
        meters.VerticalAlignment = VerticalAlignment.Center;

        bool looping = audio?["looping"]?.GetValue<bool>() == true;
        var loopWord = Label(T("구간 반복"), 13);
        var loop = OutlineButton("", () => _ = Safe(() => ChangeSong(() =>
            _core.SongSetLooping(!_core.TrySnapshot(out var s) || !s.IsLooping))));
        loop.Content = Row(6, new FontIcon { Glyph = "\uE8EE", FontSize = 13 }, loopWord);
        AutomationProperties.SetName(loop, T(looping ? "구간 반복, 켜짐" : "구간 반복, 꺼짐"));
        ToolTipService.SetToolTip(loop, T(looping ? "구간 반복 끄기 (L)" : "구간 반복 (L) · 구간이 없으면 현재 위치 앞뒤 2초를 반복해요"));
        if (looping)
        {
            loop.Background = Ui.Brush("AfterTakeSelectedBrush");
            loop.BorderBrush = Ui.Brush("AfterTakeInkBrush");
        }

        string[] speeds = ["0.25×", "0.5×", "0.75×", "1×"];
        var menu = new MenuFlyout();
        for (int i = 0; i < speeds.Length; i++)
        {
            int index = i;
            menu.Items.Add(MenuItem(speeds[i], () =>
            {
                ((IWorkbench)this).StepSpeed(index - _speedIndex);
                return Task.CompletedTask;
            }));
        }
        var speed = MenuButton(speeds[_speedIndex], menu, quiet: true);
        AutomationProperties.SetName(speed, T("재생 속도") + " " + speeds[_speedIndex]);
        ToolTipService.SetToolTip(speed, T("재생 속도") + " ([ ])");

        var tools = Row(6, home, _playButton, readout, range, meters, loop, speed);
        if (audio?["hearing_removed"]?.GetValue<bool>() == true)
            tools.Children.Add(EndButton(T("차이 듣기"), () => _core.ToggleRemoved()));
        if (_state?["band_solo"]?.GetValue<bool>() == true)
            tools.Children.Add(EndButton(T("대역만"), _core.ToggleBandSolo));
        if (AbSwitch(audio) is { } ab) tools.Children.Add(ab);
        var zoom = Row(0, SymbolButton("\uE71F", T("축소 (−)"), _timeline.ZoomOut),
            SymbolButton("\uE8A3", T(_detailStage ? "확대 (+)" : "정밀 보기로 확대 (+)"), () => _ = Safe(_timeline.ZoomInAsync)));
        if (_detailStage) zoom.Children.Insert(0, SymbolButton("\uE9A6", T("곡 전체 보기 (F)"), _timeline.ResetZoom));
        tools.Children.Add(zoom);

        var undo = SymbolButton("\uE7A7", T("되돌리기"), () => _ = Safe(() => ChangeSong(() => _core.Undo())), "Ctrl+Z");
        undo.IsEnabled = _state?["undo"]?["can_undo"]?.GetValue<bool>() == true;
        var settings = SettingsGearButton();
        _saveButton = SaveButton();
        var ai = AiButton();
        var actions = Row(6, ai, undo, settings, OverflowButton(song: true), _saveButton);

        var bar = Across(10, (back, 0), (title, -1), (tools, 0), (actions, 0));
        // In this order: first what says something twice or has a key of its own.
        Action<bool>[] steps =
        [
            away => range.Visibility = Seen(!away),
            away => meters.Visibility = Seen(!away),
            away => loopWord.Visibility = Seen(!away),
            away => title.Visibility = Seen(!away),
            away => { _aiCompact = away; ShowAiWord(); },
            away => zoom.Visibility = Seen(!away),
            away => backWord.Visibility = Seen(!away),
            away => _saveButton.Content = T(away ? "topbar.save.short" : "고친 곡 저장…"),
            away => speed.Visibility = Seen(!away),
        ];
        double Needed()
        {
            double width = title.Visibility == Visibility.Visible ? 3 * bar.ColumnSpacing + 90 : 3 * bar.ColumnSpacing;
            foreach (FrameworkElement part in new FrameworkElement[] { back, tools, actions })
            {
                part.Measure(new Windows.Foundation.Size(double.PositiveInfinity, double.PositiveInfinity));
                width += part.DesiredSize.Width;
            }
            return width;
        }
        bar.SizeChanged += (_, e) =>
        {
            if (e.NewSize.Width == e.PreviousSize.Width) return;
            foreach (var give in steps) give(false);
            foreach (var give in steps)
            {
                if (Needed() <= e.NewSize.Width) break;
                give(true);
            }
        };
        return StudioBar(bar, 56);
    }

    private static Visibility Seen(bool shown) => shown ? Visibility.Visible : Visibility.Collapsed;

    private static Button PlayButton(Action toggle)
    {
        var play = PrimaryButton("", toggle);
        play.Width = 44;
        play.Height = 34;
        play.Padding = new Thickness(0);
        play.CornerRadius = Ui.Radius("AfterTakeRadiusControl");
        AutomationProperties.SetAutomationId(play, "Play");
        return play;
    }

    /// <summary>A way of listening that is on, with its own way out.</summary>
    private Button EndButton(string text, Action end)
    {
        var button = OutlineButton("", () => _ = Safe(() => ChangeSong(end)));
        button.Content = Row(6, Label(text, 13), new FontIcon { Glyph = "\uE711", FontSize = 10 });
        AutomationProperties.SetName(button, text);
        button.Background = Ui.Brush("AfterTakeMarkSoftBrush");
        return button;
    }

    /// <summary>What the transport plays now, in the words of the last state read.</summary>
    private string HeardLabel(int slot) => (slot == (_state?["audio"]?["active_slot"]?.GetValue<int>() ?? -1)
        ? Strings.Render(_state?["audio"]?["active_label"]) : null) ?? (slot == 0 ? T("원본") : T("수정본"));

    /// <summary>The stretch the transport is about: the open marker's or the selection.</summary>
    private FrameworkElement RangeReadout()
    {
        var readout = _state?["readout_range"];
        string name = readout?["marker"]?.GetValue<int>() is int number ? T("마커 %lld", number) : T("구간");
        string span = "—";
        if (readout?["range"] is JsonArray { Count: 2 } ends)
        {
            double start = ends[0]!.GetValue<double>(), end = ends[1]!.GetValue<double>();
            span = end - start < 0.005 ? Hundredths(start) : $"{Hundredths(start)}–{Hundredths(end)}";
        }
        var value = Label(span, 12, true);
        value.FontFamily = new FontFamily("Consolas");
        value.TextWrapping = TextWrapping.NoWrap;
        var column = Column(1, Label(name, 11, color: "AfterTakeSubBrush"), value);
        column.Width = 130;
        column.VerticalAlignment = VerticalAlignment.Center;
        return column;

        static string Hundredths(double seconds) =>
            string.Create(CultureInfo.InvariantCulture, $"{(int)(seconds / 60)}:{seconds % 60:00.00}");
    }

    /// <summary>The switch the ` key turns: the finished song and its codec version when one of them plays, else the
    /// original and a fix. None with nothing to compare.</summary>
    private Border? AbSwitch(JsonNode? audio)
    {
        int slot = audio?["active_slot"]?.GetValue<int>() ?? 0;
        if (audio?["codec_pair"]?.GetValue<int>() is int pair)
        {
            var version = (_state?["codec"] as JsonArray)?.OfType<JsonObject>().FirstOrDefault(c => c["slot"]?.GetValue<int>() == pair);
            string name = Strings.Render(version?["name"]) ?? version?["preset"]?.GetValue<string>() ?? T("코덱 미리듣기");
            return Switch(T("완성본"), name, slot == pair ? 1 : 0, s => s == pair ? 1 : 0, "완성본과 코덱 미리듣기 전환 (` 키). 0은 원본, 1–9는 열린 마커의 수정본으로 가요");
        }
        bool target = slot != 0 || _state?["master"] is JsonObject || _state?["loose_candidates"] is JsonArray { Count: > 0 }
            || (_state?["marks"] as JsonArray)?.OfType<JsonObject>().Any(m => m["fixes"]?.GetValue<int>() > 0) == true;
        return target ? Switch(T("원본"), Strings.Render(audio?["fixed_label"]) ?? T("수정본"), slot == 0 ? 0 : 1, s => s == 0 ? 0 : 1,
            "원본과 수정본 전환 (` 키). 숫자 키로 바로 골라 들어요: 0 원본, 1–9 이 마커의 수정본") : null;

        Border Switch(string first, string second, int side, Func<int, int> sideOf, string help)
        {
            // Asked of the transport at the click, not of the state drawn: the ` key may have turned it since.
            var control = SegmentedControl([first, second], side, i => _ = Safe(() => ChangeSong(() =>
            {
                if (_core.TrySnapshot(out var s) && sideOf(s.ActiveSlot) != i) _core.ToggleAB();
            })));
            AutomationProperties.SetAutomationId(control, "AbSwitch");
            ToolTipService.SetToolTip(control, T(help));
            return control;
        }
    }

    /// <summary>Saving is the next step only when something is chosen and nothing waits for a choice; until then it
    /// is there without calling for it.</summary>
    private Button SaveButton()
    {
        bool chosen = (_state?["marks"] as JsonArray)?.OfType<JsonObject>()
            .Any(m => m["chosen"]?.GetValue<string>() is { Length: > 0 } fix && fix != "original") == true;
        bool ready = chosen && _state?["counts"]?["to_choose"]?.GetValue<int>() is not > 0;
        void Save() => _ = Safe(() => MasterAsync(true));
        var save = ready ? PrimaryButton(T("고친 곡 저장…"), Save) : OutlineButton(T("고친 곡 저장…"), Save);
        save.MinHeight = 34;
        save.IsEnabled = !_jobs.Busy;
        AutomationProperties.SetName(save, T("고친 곡 저장…"));
        AutomationProperties.SetAutomationId(save, "Save");
        ToolTipService.SetToolTip(save, Ui.Keys(T("지금까지 고른 수정본과 곡 다듬기를 합쳐 파일로 저장해요 (⌘S)")));
        return save;
    }

    // MARK: the bar over the timeline

    private FrameworkElement BuildStageControls()
    {
        var detail = OutlineButton(T("정밀 보기"), () => _ = Safe(ToggleDetailStageAsync));
        if (_detailStage)
        {
            detail.Background = Ui.Brush("AfterTakeSelectedBrush");
            detail.BorderBrush = Ui.Brush("AfterTakeInkBrush");
            detail.FontWeight = Microsoft.UI.Text.FontWeights.SemiBold;
        }
        AutomationProperties.SetAutomationId(detail, "DetailToggle");
        ToolTipService.SetToolTip(detail, "Ctrl+0");

        bool hasStems = _state?["stems"]?["has_stems"]?.GetValue<bool>() == true;
        int stemCount = _state?["stems"]?["part_count"]?.GetValue<int>() ?? 0;
        string stemsLabel = hasStems && stemCount > 0 ? T("스템 %lld", stemCount) : T("스템 분리");

        var flyout = new Flyout { Placement = Microsoft.UI.Xaml.Controls.Primitives.FlyoutPlacementMode.BottomEdgeAlignedLeft };
        flyout.Opening += (_, _) => flyout.Content = BuildStemsQuickContent(flyout);
        _stemsButton = MenuButton(stemsLabel, flyout);
        if (hasStems && stemCount > 0)
        {
            _stemsButton.Background = Ui.Brush("AfterTakeSelectedBrush");
            _stemsButton.BorderBrush = Ui.Brush("AfterTakeInkBrush");
            _stemsButton.FontWeight = Microsoft.UI.Text.FontWeights.SemiBold;
        }
        AutomationProperties.SetAutomationId(_stemsButton, "StemsButton");
        var leftRow = Row(6, detail, _stemsButton);
        if (!_detailStage) return StudioBar(Horizontal(leftRow), 46);

        var rightRow = Row(6, _timeline.BuildScroll());
        var rightScroller = Horizontal(rightRow);
        rightScroller.HorizontalAlignment = HorizontalAlignment.Right;
        return StudioBar(Across(8, (leftRow, 0), (rightScroller, -1)), 46);
    }

    private Button? _stemsButton;

    private FrameworkElement BuildStemsQuickContent(Flyout flyout)
    {
        double? duration = _state?["project"]?["duration"]?.GetValue<double>();
        var body = Column(10);
        body.Width = 304;
        body.Padding = new Thickness(2);

        if (HasActiveStemsJob)
        {
            double? pct = _stemsCancelling ? null : _stemsPercent;
            body.Children.Add(Across(8,
                (new ProgressRing { IsActive = true, Width = 16, Height = 16 }, 0),
                (Label(T("스템 나누는 중…"), 13.5, true), -1),
                (pct is double p ? Label($"{p:0}%", 12.5, true, "AfterTakeWaveNowBrush") : new Border(), 0)));
            body.Children.Add(new ProgressBar { Height = 5, IsIndeterminate = pct is null, Value = pct ?? 0 });
            if (!string.IsNullOrEmpty(_stemsProgressText))
                body.Children.Add(Caption(_stemsProgressText));
            string etaText = StemsTimeHintText();
            if (!string.IsNullOrEmpty(etaText))
                body.Children.Add(Caption(etaText));
            var cancel = OutlineButton(T(_stemsCancelling ? "취소하는 중…" : "분리 취소"), () =>
            {
                flyout.Hide();
                CancelStemsJob();
            });
            cancel.IsEnabled = !_stemsCancelling;
            cancel.HorizontalAlignment = HorizontalAlignment.Stretch;
            body.Children.Add(cancel);
            return body;
        }

        Button ActionRow(string glyph, string title, string? subtitle, string? badge, Func<Task> action, bool enabled = true)
        {
            var texts = subtitle is null ? Column(0, Label(title, 13, true)) : Column(1, Label(title, 13, true), Caption(subtitle));
            var btn = QuietButton("", () =>
            {
                flyout.Hide();
                _ = Safe(action);
            });
            btn.IsEnabled = enabled;
            btn.HorizontalAlignment = HorizontalAlignment.Stretch;
            btn.HorizontalContentAlignment = HorizontalAlignment.Stretch;
            btn.Padding = new Thickness(8, 6, 8, 6);
            btn.Content = Across(10,
                (new FontIcon { Glyph = glyph, FontSize = 14, Foreground = Ui.Brush(enabled ? "AfterTakeInkBrush" : "AfterTakeSubBrush") }, 0),
                (texts, -1),
                (badge is null ? new Border() : Caption(badge), 0));
            return btn;
        }

        bool hasStems = _state?["stems"]?["has_stems"]?.GetValue<bool>() == true;
        JsonObject[] stemParts = (_state?["stems"]?["parts"] as JsonArray)?.OfType<JsonObject>().ToArray() ?? [];
        var soloSet = (_state?["stems"]?["solo"] as JsonArray)?.Select(n => n?.GetValue<int>() ?? -1).Where(i => i >= 0).ToHashSet() ?? [];
        var muteSet = (_state?["stems"]?["mute"] as JsonArray)?.Select(n => n?.GetValue<int>() ?? -1).Where(i => i >= 0).ToHashSet() ?? [];
        var loadedSet = (_state?["stems"]?["loaded"] as JsonArray)?.Select(n => n?.GetValue<int>() ?? -1).Where(i => i >= 0).ToHashSet() ?? [];
        int stemCount = stemParts.Length > 0 ? stemParts.Length : _state?["stems"]?["part_count"]?.GetValue<int>() ?? 0;
        if (hasStems && stemCount > 0)
        {
            var header = Across(8,
                (Label(T("스템 %lld개", stemCount), 14, true), -1),
                (PillBadge(StemProvenance(_state!["stems"]!)), 0));
            if (soloSet.Count > 0 || muteSet.Count > 0)
            {
                var hearAll = QuietButton(T("모든 스템 듣기"), () =>
                {
                    flyout.Hide();
                    ((IWorkbench)this).HearAllStems();
                });
                header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                Grid.SetColumn(hearAll, header.ColumnDefinitions.Count - 1);
                header.Children.Add(hearAll);
            }
            body.Children.Add(header);

            if (stemParts.Length > 0)
            {
                int cols = stemParts.Length >= 9 ? 3 : 2;
                var grid = new Grid { ColumnSpacing = 6, RowSpacing = 6 };
                for (int c = 0; c < cols; c++)
                    grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                for (int i = 0; i < stemParts.Length; i++)
                {
                    int rowIdx = i / cols;
                    if (rowIdx >= grid.RowDefinitions.Count)
                        grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
                    JsonObject sp = stemParts[i];
                    int partIndex = sp["index"]?.GetValue<int>() ?? i;
                    bool soloed = soloSet.Contains(partIndex);
                    bool loaded = loadedSet.Contains(partIndex);
                    bool fix = sp["fix"]?.GetValue<bool>() == true;
                    string label = Render(sp["label"]) ?? sp["name"]?.GetValue<string>() ?? sp["part"]?.GetValue<string>() ?? "";
                    var content = soloed
                        ? Row(4, new FontIcon { Glyph = "\uE7F6", FontSize = 11, Foreground = Ui.Brush("AfterTakeWaveNowBrush") },
                            Label(label, 12, true, "AfterTakeWaveNowBrush"))
                        : (UIElement)Label(label, 12, false, fix ? "AfterTakeInkBrush" : "AfterTakeSubBrush");
                    var pill = QuietButton("", () =>
                    {
                        flyout.Hide();
                        ((IWorkbench)this).ToggleStemSolo(partIndex, false);
                    });
                    pill.Content = content;
                    pill.IsEnabled = loaded;
                    pill.HorizontalAlignment = HorizontalAlignment.Stretch;
                    pill.Height = 30;
                    pill.Padding = new Thickness(6, 0, 6, 0);
                    pill.CornerRadius = new CornerRadius(7);
                    pill.BorderThickness = new Thickness(1);
                    pill.Background = Ui.Brush(soloed ? "AfterTakeSelectedBrush" : "AfterTakeWellBrush");
                    pill.BorderBrush = Ui.Brush(soloed ? "AfterTakeWaveNowBrush" : "AfterTakeHairlineBrush");
                    Grid.SetRow(pill, rowIdx);
                    Grid.SetColumn(pill, i % cols);
                    grid.Children.Add(pill);
                }
                body.Children.Add(grid);
                if (loadedSet.Count < stemParts.Length && !_loadingStems)
                {
                    var retryStems = QuietButton(T("다시 읽기"), () =>
                    {
                        flyout.Hide();
                        _stemsAttemptedSignature = null;
                        _ = SyncStemsAsync(_projectVersion);
                    });
                    body.Children.Add(retryStems);
                }
            }
        }
        else
        {
            body.Children.Add(Column(2,
                Label(T("스템 분리"), 14, true),
                Caption(T("보컬·악기를 따로 듣고 한 파트만 다듬어요"))));
        }

        var localCard = Column(2);
        string voxEta = StemTimeEstimator.Estimate(StemEstimateTarget.LocalVocals, duration, "fast").CompactBadgeText;
        string fourEta = StemTimeEstimator.Estimate(StemEstimateTarget.LocalFour("subroformer"), duration, "fast").CompactBadgeText;
        localCard.Children.Add(ActionRow("\uE720", T("보컬 · 반주 분리"), T("목소리와 반주 2개로 빠르게 나눠요"), voxEta, () => SeparateStemsAsync("vocals")));
        localCard.Children.Add(ActionRow("\uE81E", T("4스템 분리"), T("보컬 · 드럼 · 베이스 · 그 밖"), fourEta, () => SeparateStemsAsync("4stems")));
        body.Children.Add(Label(T(hasStems && stemCount > 0 ? "다시 나누기" : "이 PC에서 나누기"), 12, true, "AfterTakeSubBrush"));
        body.Children.Add(StudioCard(localCard, 6));

        var toolsCard = Column(2);
        toolsCard.Children.Add(ActionRow("\uE838", T("스템 가져오기…"), T("WAV · 폴더 · Suno ZIP"), null, ImportExternalStemsAsync));
        toolsCard.Children.Add(ActionRow("\uE80A", T("12스템 외부 러너…"), T("커스텀 스템 러너…"), null, ShowCustomStemRunnersAsync));
        try
        {
            if (_core.ListStemRunners()["runners"] is JsonArray runners)
            {
                foreach (JsonObject runner in runners.OfType<JsonObject>().Take(3))
                {
                    string? rid = runner["id"]?.GetValue<string>();
                    if (string.IsNullOrWhiteSpace(rid)) continue;
                    string rname = runner["name"]?.GetValue<string>() ?? rid;
                    string exe = runner["executable"]?.GetValue<string>() ?? "";
                    string[] args = (runner["args"] as JsonArray)?.Select(n => n?.GetValue<string>() ?? "").ToArray() ?? [];
                    string rEta = StemTimeEstimator.Estimate(StemEstimateTarget.FromCustomRunner(rid, rname, exe, args), duration, "fast", args).CompactBadgeText;
                    string capturedId = rid;
                    string capturedName = rname;
                    toolsCard.Children.Add(ActionRow("\uE756", rname, null, rEta, async () =>
                    {
                        JsonObject job = _core.RunCustomStemRunner(capturedId);
                        if (EngineJobs.JobOf(job) is not long jobId) return;
                        _jobs.Begin(T("커스텀 러너 실행 중: %@", capturedName));
                        _jobs.Track(jobId);
                        TrackStemsJob(jobId, StemEstimateTarget.FromCustomRunner(capturedId, capturedName, exe, args), "fast", args);
                        await RefreshStateAsync();
                    }));
                }
            }
        }
        catch (CoreException ex)
        {
            string msg = ex.Code is "decode" or "unsupported_schema_version" or "io"
                ? T("외부 스템 러너 목록을 읽지 못했어요. ‘12스템 외부 러너…’에서 설정을 확인해 주세요.")
                : EngineJobs.ErrorMessage(ex);
            toolsCard.Children.Add(Caption(msg, "AfterTakeAccentTextBrush"));
        }
        body.Children.Add(Label(T("가져오기 · 외부 도구"), 12, true, "AfterTakeSubBrush"));
        body.Children.Add(StudioCard(toolsCard, 6));

        if (_state?["stems"]?["can_restore_backup"]?.GetValue<bool>() == true)
            body.Children.Add(ActionRow("\uE7A7", T("이전 스템 되돌리기 (%@)", BackupLabel(_state["stems"]!["backup"])), null, null, RestoreStemsAsync));

        if (hasStems && stemCount > 0)
        {
            var viewStems = QuietButton(T("스템 줄 보기"), () =>
            {
                flyout.Hide();
                _ = Safe(async () =>
                {
                    if (!_detailStage) await ToggleDetailStageAsync();
                    await ChangeSong(() => _core.SetShowStems(true));
                    _timeline.ScrollToStems();
                });
            });
            body.Children.Add(Across(8, (viewStems, 0), (Caption(T("무료 · 실행 전 데이터셋 안내")), -1)));
        }
        else
        {
            body.Children.Add(Caption(T("무료 · 실행 전 데이터셋 안내")));
        }
        return body;
    }

    /// <summary>The kept set comes back over the one in use, so both are shown before it does.</summary>
    private async Task RestoreStemsAsync()
    {
        if (_state?["stems"] is not JsonObject stems || stems["backup"] is not JsonObject backup) return;
        int version = _projectVersion;
        string now = StemProvenance(stems), kept = BackupLabel(backup);
        var body = Column(14, new TextBlock
        {
            Text = T("지금 스템(%@)을 지우고 보관해 둔 %@으로 되돌려요. 원곡, 마커, 이미 만든 수정본은 그대로 남아요.", now, kept),
            TextWrapping = TextWrapping.Wrap,
        }, Card(T("지금 스템"), now, stems), Card(T("되돌릴 스템"), kept, backup));
        if (!await ConfirmAsync(T("이전 스템으로 되돌리기"), body, T("이전 스템으로 되돌리기"))) return;
        if (_disposed || version != _projectVersion) return;
        await ChangeSong(() =>
        {
            JsonObject reply = _core.RestoreStemsBackup();
            if (EngineJobs.JobOf(reply) is long jobId)
            {
                _jobs.Begin(T("이전 스템으로 되돌리기"));
                _jobs.Track(jobId);
                TrackStemsJob(jobId, null, "fast", null);
            }
        });

        static Border Card(string head, string source, JsonNode set)
        {
            var facts = new List<string>();
            if (set["part_count"]?.GetValue<int>() is int parts) facts.Add(T("스템 %lld개", parts));
            if (DateTimeOffset.TryParse(set["at"]?.GetValue<string>(), CultureInfo.InvariantCulture, DateTimeStyles.None, out var at))
                facts.Add(at.LocalDateTime.ToString("g", CultureInfo.CurrentCulture));
            return StudioCard(Column(3, Label(head, 12, color: "AfterTakeSubBrush"), Label(source, 14, true),
                Label(string.Join(" · ", facts), 12, color: "AfterTakeSubBrush")), 12);
        }
    }

    // The words of the Mac's StemsSection.swift: stemsProvenance, externalStemsTierLabel and backupLabel.

    private static string StemProvenance(JsonNode stems)
    {
        string? tier = stems["license_tier"]?.GetValue<string>();
        string? tool = stems["tool"]?.GetValue<string>();
        bool locked = stems["sample_locked"]?.GetValue<bool>() == true;
        if (stems["provider"]?.GetValue<string>() == "aftertake-beat")
            return T(tier is "author_restricted" or "dataset_notice" ? "비트에서 만든 스템 (연구용 가중치)" : "비트에서 만든 스템");
        if (stems["is_external_split"]?.GetValue<bool>() == true)
            return (string.IsNullOrWhiteSpace(tool) ? T(locked ? "외부 스템 (샘플 동기화)" : "외부 스템") : tool.Trim()) + " · " + T(tier switch
            {
                "author_restricted" => "비상업·연구용",
                "dataset_notice" => "데이터셋 안내",
                "cleared" => "상업 사용 확인됨",
                _ => "상업 사용 미확인",
            });
        if (stems["is_local_split"]?.GetValue<bool>() != true && !locked) return T("Suno 스템");
        return T(tier switch
        {
            "author_restricted" => "로컬 분리 (연구용 가중치)",
            "dataset_notice" => "로컬 분리 (데이터셋 안내 · MIT)",
            "cleared" => "로컬 분리 (MIT)",
            _ => "로컬 분리",
        });
    }

    private static string BackupLabel(JsonNode? backup)
    {
        int count = backup?["part_count"]?.GetValue<int>() ?? 0;
        return backup?["provider"]?.GetValue<string>() switch
        {
            "local-mlx" or "local-onnx" => backup["license_tier"]?.GetValue<string>() switch
            {
                "author_restricted" => T("로컬 분리 %lld개 (연구용 가중치)", count),
                "dataset_notice" => T("로컬 분리 %lld개 (데이터셋 안내)", count),
                _ => T("로컬 분리 %lld개", count),
            },
            "aftertake-beat" => T("비트에서 만든 스템 %lld개", count),
            "suno" => T("Suno 스템 %lld개", count),
            _ => T("가져온 스템 %lld개", count),
        };
    }
}
