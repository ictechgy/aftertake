using System.Text.Json.Nodes;
using AfterTake.Core;
using Microsoft.UI.Xaml;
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
        var back = QuietButton("‹ " + T("곡 목록"), () => _ = CloseProjectAsync());
        var title = Label(Strings.Render(_state?["project"]?["title"]) ?? Path.GetFileName(_projectDir) ?? "", 15, true);
        title.MaxLines = 1;
        var home = Named(QuietButton("|<", () => _ = Safe(() => ChangeSong(() => _core.SongSeek(0)))), T("처음으로"));
        _playButton = PrimaryButton(audio?["playing"]?.GetValue<bool>() == true ? "Ⅱ" : "▶", () => _ = Safe(() => ChangeSong(() => _core.SongTogglePlay())));
        _playButton.Width = 38;
        _playButton.Padding = new Thickness(0);
        _playButton.CornerRadius = new CornerRadius(20);
        _timeLabel = Label("00:00.0 / 00:00.0", 13, true);
        _slotLabel = Label(T("원본"), 11, color: "AfterTakeSubBrush");
        _timeLabel.FontFamily = _slotLabel.FontFamily = new FontFamily("Consolas");
        _slotLabel.MaxLines = 1;
        _slotLabel.MaxWidth = 136;
        var meters = Column(1, Row(4, Label("L", 10), _meterL = Ui.Meter()), Row(4, Label("R", 10), _meterR = Ui.Meter()));
        var loop = OutlineButton(T("구간 반복"), () => _ = Safe(() => ChangeSong(() =>
            _core.SongSetLooping(!_core.TrySnapshot(out var s) || !s.IsLooping))));
        loop.CornerRadius = new CornerRadius(16);
        if (audio?["looping"]?.GetValue<bool>() == true) loop.Background = Ui.Brush("AfterTakeMarkSoftBrush");
        string[] speeds = ["0.25×", "0.5×", "0.75×", "1×"];
        var speed = Named(QuietButton(speeds[_speedIndex] + " ⌄"), T("재생 속도"));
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
        speed.Flyout = menu;
        var tools = Row(6, home, _playButton, Column(0, _timeLabel, _slotLabel), meters, loop, speed);
        if (audio?["hearing_removed"]?.GetValue<bool>() == true)
            tools.Children.Add(OutlineButton(T("차이 듣기") + " ×", () => _ = Safe(() => ChangeSong(() => _core.ToggleRemoved()))));
        if (_state?["band_solo"]?.GetValue<bool>() == true)
            tools.Children.Add(OutlineButton(T("대역만") + " ×", () => _ = Safe(() => ChangeSong(_core.ToggleBandSolo))));
        int slot = audio?["active_slot"]?.GetValue<int>() ?? 0;
        tools.Children.Add(SegmentedControl([T("원본"), Strings.Render(audio?["fixed_label"]) ?? T("수정본")], slot == 0 ? 0 : 1,
            i => _ = Safe(() => ChangeSong(() =>
            {
                if (_core.TrySnapshot(out var s) && (s.ActiveSlot == 0) != (i == 0)) _core.ToggleAB();
            }))));
        tools.Children.Add(SymbolButton("\uE9A6", T("곡 전체 보기 (F)"), _timeline.ResetZoom));
        tools.Children.Add(SymbolButton("\uE71F", T("축소 (−)"), _timeline.ZoomOut));
        tools.Children.Add(SymbolButton("\uE8A3", T("확대 (+)"), () => _ = Safe(async () =>
        {
            if (!_detailStage) await ToggleDetailStageAsync();
            _timeline.ZoomIn();
        })));
        _saveButton = PrimaryButton(T("고친 곡 저장…"), () => _ = Safe(() => MasterAsync(true)));
        var actions = Row(8, AiButton(), _saveButton, OverflowButton(song: true));
        var transport = Horizontal(tools);
        var bar = Across(10, (back, 0), (title, -1), (transport, 0), (actions, 0));
        bar.SizeChanged += (_, e) =>
        {
            double width = e.NewSize.Width;
            meters.Visibility = width < 1140 ? Visibility.Collapsed : Visibility.Visible;
            title.Visibility = width < 980 ? Visibility.Collapsed : Visibility.Visible;
            transport.MaxWidth = Math.Max(120, width - actions.ActualWidth - back.ActualWidth - (width < 980 ? 32 : 140));
        };
        return StudioBar(bar, 56);
    }

    private FrameworkElement BuildStageControls()
    {
        var detail = OutlineButton(T(_detailStage ? "정밀 닫기" : "정밀 보기"), () => _ = Safe(ToggleDetailStageAsync));
        var stems = Named(OutlineButton(T("스템 분리") + " ⌄"), T("스템 분리"));
        var menu = new MenuFlyout();
        menu.Items.Add(MenuItem(T("스템 분리"), SeparateStemsAsync));
        menu.Items.Add(MenuItem(T("외부 스템 가져오기"), ImportExternalStemsAsync));
        menu.Items.Add(MenuItem(T("커스텀 스템 러너…"), ShowCustomStemRunnersAsync));
        if (_state?["stems"]?["can_restore_backup"]?.GetValue<bool>() == true)
            menu.Items.Add(MenuItem(T("이전 스템으로 되돌리기"), () => ChangeSong(() => _core.RestoreStemsBackup())));
        stems.Flyout = menu;
        var row = Row(6, detail, stems);
        if (StemSummaryBadge() is string provenance) row.Children.Add(PillBadge(provenance));
        if (_detailStage)
        {
            var folds = _state?["folds"];
            void Toggle(string key, string flag, Action<bool> change)
            {
                bool on = folds?[flag]?.GetValue<bool>() == true;
                var button = QuietButton(T(key), () => _ = Safe(() => ChangeSong(() => change(!on))));
                if (on) button.Background = Ui.Brush("AfterTakeSelectedBrush");
                row.Children.Add(button);
            }
            Toggle("스펙트로그램", "show_spectrum", on => _core.SetShowSpectrum(on));
            Toggle("수정본 줄 접기/펼치기", "takes_folded", _ => _core.ToggleTakesFold());
            Toggle("스템 줄 보기", "show_stems", on => _core.SetShowStems(on));
            if (folds?["has_notes"]?.GetValue<bool>() == true) Toggle("음표 보기", "notes_shown", on => _core.SetNotesShown(on));
            row.Children.Add(_timeline.BuildScroll());
        }
        return StudioBar(Horizontal(row), 46);
    }
}
