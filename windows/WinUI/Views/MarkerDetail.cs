// MarkerDetail.cs: the open marker's page in the side panel (Mac 시안 A parity):
// AI request card on top (with inline note + strength selector), 2-column sound chips below,
// dedicated direct-effect edit subpage with A/B preview & back navigation, and DecisionBar below.
//
// A part of MainWindow. Half-made input (the memo, the pitch and timing numbers) is kept over a refresh.

using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using AfterTake.Core;
using static AfterTake.Core.Strings;
using static AfterTake.StudioUi;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.ApplicationModel.DataTransfer;

namespace AfterTake;

public sealed partial class MainWindow
{
    private (string Mark, TextBox Box, string Saved)? _note;
    private (string Mark, double Cents, double ShiftMs, bool Formant)? _pitchDraft;
    private string? _directEditSubpageMarkId;
    private string? _editingNoteMarkId;
    private bool _noteMountedThisPage;
    private bool _compareAiOpen;
    private bool _compareDirectOpen;
    private bool _workingDirectOpen;

    /// <summary>The memo as typed, given to the core when it was changed. Called when the box loses focus,
    /// before AI request/copy actions, and before the page, project or window closes.</summary>
    private string? CommitNoteDraft()
    {
        if (_note is not var (mark, box, saved) || _projectDir is null) return null;
        string text = Typed(box);
        if (text == saved) return null;
        _note = (mark, box, text);
        Send(() => _core.SetNote(mark, text));
        return mark;
    }

    /// <summary>The open marker's fix that plays now, or null (also while only the difference plays: it is that fix's).</summary>
    private string? HeardFix() => !_core.TrySnapshot(out var snap) || snap.ActiveSlot == 0 ? null
        : Fixes().FirstOrDefault(f => f["loaded"]?.GetValue<bool>() == true && f["slot"]?.GetValue<int>() == snap.ActiveSlot)?["id"]?.GetValue<string>();

    private bool HearsDifference => _state?["audio"]?["hearing_removed"]?.GetValue<bool>() == true;

    private IEnumerable<JsonObject> Fixes() => (_state?["open_mark"]?["rows"] as JsonArray)?.OfType<JsonObject>()
        .SelectMany(r => (r["members"] as JsonArray)?.OfType<JsonObject>() ?? []) ?? [];

    private bool ShouldHideDecisionBar(JsonObject mark, string markId, int shown, int shelved, JsonObject[] cards)
    {
        string? chosen = mark["chosen"]?.GetValue<string>();
        bool comparable = shown > 0 || shelved > 0 || chosen is not null;
        if (comparable) return false;
        if (_directEditSubpageMarkId == markId) return true;
        bool rendering = _state?["rendering_mark"]?.GetValue<string>() == markId;
        if (rendering) return false;
        if (mark["requested"]?.GetValue<string>() is not null) return true;
        bool outside = mark["easy_outside"] is not null;
        bool hasDirectState = mark["band"] is not null || mark["pitch"] is not null || mark["stem"] is not null
            || mark["harmonics"] is not null || mark["kind"]?.GetValue<string>() == "ending"
            || mark["has_chain"]?.GetValue<bool>() == true;
        return !outside && !hasDirectState;
    }

    // MARK: the decision

    /// <summary>이걸로 선택 | 원본 유지 | 보관, always in the same places, for what plays now (the Mac's DecisionBar).</summary>
    private Border DecisionBar(JsonObject mark, string markId)
    {
        string? heard = HeardFix(), chosen = mark["chosen"]?.GetValue<string>();
        int shown = Fixes().Count(), shelved = (_state?["open_mark"]?["archived"] as JsonArray)?.Count ?? 0;
        bool difference = heard is not null && HearsDifference, comparable = shown > 0 || shelved > 0 || chosen is not null;
        void Decide(Action decide)
        {
            if (markId == _selectedMark && heard == HeardFix()) _ = Safe(() => ChangeSong(decide));
        }

        string? hint = difference ? T("차이(빠진 소리)만 듣는 중") : chosen == "original" ? T("이 곳은 원본 그대로 두기로 했어요.")
            : chosen is not null ? T("이 곳은 수정본으로 정했어요.") : heard is null && comparable ? T("수정본을 들으면 고를 수 있어요") : null;
        var body = Column(7);
        if (hint is not null)
        {
            var said = Caption(hint);
            AutomationProperties.SetAutomationId(said, "DecisionHint");
            var line = Across(8, (said, -1));
            if (chosen is not null)
            {
                var clear = QuietButton(T("선택 취소"), () => Decide(() => _core.ClearChoice(markId)));
                AutomationProperties.SetAutomationId(clear, "ClearChoice");
                ToolTipService.SetToolTip(clear, T("선택을 지우고 다시 골라요"));
                line = Across(8, (said, -1), (clear, 0));
            }
            body.Children.Add(line);
        }

        Button first;
        if (difference)
        {
            first = PrimaryButton(T("수정본 전체 듣기"), () => Decide(() => _core.ListenTo(heard!, markId, removed: false)));
            ToolTipService.SetToolTip(first, T("빠진 소리가 아니라 완성된 수정본 소리를 듣고 선택하세요"));
        }
        else
        {
            bool taken = heard is not null && heard == chosen;
            string name = T(taken ? "선택됨" : "이걸로 선택");
            void Choose() => Decide(() => _core.Choose(heard!, markId));
            first = heard is null ? OutlineButton(name, Choose) : PrimaryButton(name, Choose);
            first.IsEnabled = heard is not null && !taken;
            ToolTipService.SetToolTip(first, T(heard is null ? "수정본을 듣는 동안 그 수정본을 골라요" : "이 수정본으로 선택"));
        }
        AutomationProperties.SetAutomationId(first, difference ? "ListenWhole" : "Choose");
        void Keep() => Decide(() => _core.KeepOriginal(markId));
        var keep = comparable && heard is null && chosen is null ? PrimaryButton(T("원본 유지"), Keep) : OutlineButton(T("원본 유지"), Keep);
        keep.IsEnabled = chosen != "original";
        ToolTipService.SetToolTip(keep, T("수정하지 않고 원본 유지"));
        AutomationProperties.SetAutomationId(keep, "KeepOriginal");
        List<(FrameworkElement, double)> cells = [(first, -1), (keep, -1)];
        if (shown >= 2 || shown >= 1 && shelved > 0)
        {
            var archive = SymbolButton("\uE7B8", T("보관"), () => Decide(() => _core.Archive([heard!])));
            archive.IsEnabled = heard is not null && heard != chosen;
            ToolTipService.SetToolTip(archive, T("안 쓸 수정본을 접어 둬요. 번호와 숫자 키는 그대로예요"));
            AutomationProperties.SetAutomationId(archive, "Archive");
            cells.Add((archive, 40));
        }
        foreach (var (cell, _) in cells)
        {
            var button = (Button)cell;
            button.Height = 38;
            button.HorizontalAlignment = HorizontalAlignment.Stretch;
            button.Padding = new Thickness(6, 4, 6, 5);
            if (button.Content is string) button.FontSize = 14;
        }
        body.Children.Add(Across(8, cells.ToArray()));
        return new Border
        {
            Child = body, Padding = new Thickness(12, 10, 12, 11), Background = Ui.Brush("AfterTakePanelBrush"),
            BorderBrush = Ui.Brush("AfterTakeHairlineBrush"), BorderThickness = new Thickness(0, 1, 0, 0),
        };
    }

    // MARK: the page

    /// <summary>Fills the panel with the open marker; what is returned stays under the page.</summary>
    private FrameworkElement? MarkerPage(StackPanel panel, JsonObject mark)
    {
        string markId = _selectedMark!;
        var open = _state?["open_mark"] as JsonObject;
        bool outside = mark["easy_outside"] is not null;
        bool canRetake = open?["can_retake"]?.GetValue<bool>() == true;
        bool resolved = mark["status"]?.GetValue<string>() == "resolved";
        JsonObject[] fixes = Fixes().ToArray();
        int shelved = (open?["archived"] as JsonArray)?.Count ?? 0;
        JsonObject[] cards = (open?["cards"] as JsonArray)?.OfType<JsonObject>().ToArray() ?? [];
        bool hasComparable = fixes.Length > 0 || shelved > 0 || resolved;
        bool hasAnswers = (mark["answers"]?.GetValue<int>() ?? 0) > 0;
        bool inDirectSubpage = _directEditSubpageMarkId == markId;
        bool isChosenMissing = mark["state"]?.GetValue<string>() == "chosen_missing";
        bool rendering = _state?["rendering_mark"]?.GetValue<string>() == markId;
        _noteMountedThisPage = false;

        MarkerHead(panel, mark, markId);
        BandAndNoteMeta(panel, mark, markId);

        if (mark["stale"]?.GetValue<bool>() == true)
        {
            var again = Button("다시 만들기", () => ChangeSong(() => RenderAgain(markId, cards)));
            again.IsEnabled = _state?["rendering_mark"]?.GetValue<string>() is null;
            panel.Children.Add(StudioCard(Across(8, (Caption(T("고른 수정본 이후에 마커 위치나 설정이 바뀌었어요."), "AfterTakeCautionBrush"), -1), (again, 0)), 10));
        }
        else if (isChosenMissing)
        {
            panel.Children.Add(StudioCard(Caption(T("선택한 수정본이 지워졌어요. 다른 수정본을 고르거나 선택을 취소해 주세요."), "AfterTakeAccentTextBrush"), 10));
        }

        if (inDirectSubpage)
        {
            DirectEditSubpageBody(panel, mark, markId, open, cards, fixes, rendering, outside || canRetake);
            MaybeAddStandaloneNoteCard(panel, markId, show: _editingNoteMarkId == markId);
            if (!_noteMountedThisPage) _note = null;
            return null;
        }

        if (hasComparable)
        {
            ListenPart(panel, mark, markId, open, fixes);
            if (outside)
                panel.Children.Add(RetakeButtonRow(markId, mark));
            if (_soundPickerMarkId == markId)
                SoundChipBlock(panel, mark, markId, again: true);
            else
                StrengthPart(panel, mark, markId, open);
            CompareDrawers(panel, mark, markId, open, cards, hasAnswers, resolved, isChosenMissing, outside || canRetake);
        }
        else if (outside)
        {
            if (_soundPickerMarkId == markId)
                SoundChipBlock(panel, mark, markId, again: true);
            else
            {
                AiRequestCard(panel, mark, markId, hasFixes: false, resolved: resolved, primaryAction: true, showHeader: true);
                if (rendering) MakingCard(panel);
                panel.Children.Add(RetakeButtonRow(markId, mark));
                AskFooterLinks(panel, markId, showChipToggle: true, showRetake: false, mark: mark);
            }
        }
        else if (_soundPickerMarkId == markId)
        {
            SoundChipBlock(panel, mark, markId, again: mark["has_chain"]?.GetValue<bool>() == true);
        }
        else if (mark["requested"]?.GetValue<string>() is not null)
        {
            AiRequestCard(panel, mark, markId, hasFixes: false, resolved: resolved, primaryAction: true, showHeader: true);
            if (rendering) MakingCard(panel);
            WorkingDirectDrawer(panel, mark, markId, outside || canRetake);
        }
        else if (rendering)
        {
            MakingCard(panel);
            AiRequestCard(panel, mark, markId, hasFixes: false, resolved: resolved, primaryAction: false, showHeader: true);
        }
        else
        {
            // Fresh marker (시안 A): prominent AI request card on top, 2x3 sound chips right below.
            AiRequestCard(panel, mark, markId, hasFixes: false, resolved: resolved, primaryAction: true, showHeader: true);
            SoundChipBlock(panel, mark, markId, again: false);
            AskFooterLinks(panel, markId, showChipToggle: false, showRetake: canRetake, mark: mark);
        }

        if (_showManualTools && !hasComparable)
            ManualPart(panel, mark, markId, open, cards, outside);

        MaybeAddStandaloneNoteCard(panel, markId, show: resolved || _editingNoteMarkId == markId);
        if (!_noteMountedThisPage) _note = null;
        return ShouldHideDecisionBar(mark, markId, fixes.Length, shelved, cards) ? null : DecisionBar(mark, markId);
    }

    private void MaybeAddStandaloneNoteCard(StackPanel panel, string markId, bool show)
    {
        if (!show || _noteMountedThisPage) return;
        panel.Children.Add(StudioCard(Column(6,
            Label(T("메모"), 12, true, "AfterTakeSubBrush"),
            BuildMarkNoteBox(markId, T("무엇이 거슬리나요? (비워 두어도 돼요)"))), 10));
    }

    private void CloseOpenMark()
    {
        CommitNoteDraft();
        _core.CloseMark();
        _soundPickerMarkId = null;
        _showManualTools = false;
        _directEditSubpageMarkId = null;
        _editingNoteMarkId = null;
        _compareAiOpen = false;
        _compareDirectOpen = false;
        _workingDirectOpen = false;
    }

    private void MarkerHead(StackPanel panel, JsonObject mark, string markId)
    {
        var (status, tone) = MarkStatus(mark, markId);
        string place = Strings.Render(mark["place"]) ?? T("마커");
        double start = mark["start"]?.GetValue<double>() ?? 0, end = mark["end"]?.GetValue<double>() ?? start;
        string range = mark["is_point"]?.GetValue<bool>() == true ? Ui.Time(start) : $"{Ui.Time(start)}–{Ui.Time(end)}";
        string kindName = Strings.Render(mark["kind_label"]) ?? "";
        string subText = string.IsNullOrEmpty(kindName) ? range : $"{range} · {kindName}";
        panel.Children.Add(Across(9, (NumberChip(mark), 0), (Column(1, Label(place, 15, true), Caption(subText)), -1),
            (status is null ? new Border() : StatusPill(status, tone), 0)));
    }

    private Border BuildMarkerNavHeader(JsonObject mark, string markId, bool inDirectSubpage)
    {
        int opened = _projectVersion;
        JsonObject[] allMarks = Marks();
        int index = Array.FindIndex(allMarks, m => m["id"]?.GetValue<string>() == markId);
        var back = QuietButton("‹ " + T(inDirectSubpage ? "마커로 돌아가기" : "마커 목록"), () =>
        {
            if (inDirectSubpage)
            {
                CommitNoteDraft();
                _directEditSubpageMarkId = null;
                RefreshSidePanel();
                return;
            }
            _ = Safe(() => ChangeSong(CloseOpenMark));
        });
        AutomationProperties.SetAutomationId(back, "BackToMarks");
        ToolTipService.SetToolTip(back, "Esc");
        _sideFirst = back;

        Button Step(string glyph, string name, string arrow, string keys, int direction)
        {
            var step = SymbolButton(glyph, T(name).Replace(arrow, keys), () => _ = Safe(() => ChangeSong(() =>
            {
                CommitNoteDraft();
                SetSelectedMark(_core.OpenAdjacentMark(direction));
            })));
            step.IsEnabled = allMarks.Length > 1;
            AutomationProperties.SetAutomationId(step, direction < 0 ? "PreviousMark" : "NextMark");
            return step;
        }
        var navCount = Label($"{Math.Max(1, index + 1)} / {Math.Max(1, allMarks.Length)}", 12, true);
        navCount.VerticalAlignment = VerticalAlignment.Center;
        navCount.Margin = new Thickness(4, 0, 4, 0);
        var navGroup = StudioWell(Row(2,
            Step("\uE70E", "이전 마커 (↑)", "↑", "Alt+←", -1),
            navCount,
            Step("\uE70D", "다음 마커 (↓)", "↓", "Alt+→", 1)), 2);

        var menu = new MenuFlyout();
        var kindSub = new MenuFlyoutSubItem { Text = T("유형") };
        string[] kindLabels = [T("잡음"), T("박자"), T("멜로디"), T("엔딩"), T("mark.kind.other")];
        string currentKind = mark["kind"]?.GetValue<string>() ?? "noise";
        for (int i = 0; i < MarkKinds.Length; i++)
        {
            string k = MarkKinds[i];
            var item = new ToggleMenuFlyoutItem { Text = kindLabels[i], IsChecked = k == currentKind };
            item.Click += (_, _) =>
            {
                if (_projectVersion == opened) _ = Safe(() => ChangeSong(() => _core.SetKind(markId, k)));
            };
            kindSub.Items.Add(item);
        }
        menu.Items.Add(kindSub);
        menu.Items.Add(MenuItem(T("메모 고치기"), () =>
        {
            _editingNoteMarkId = markId;
            if (!_noteMountedThisPage || _note?.Mark != markId)
                RefreshSidePanel();
            _note?.Box.Focus(FocusState.Programmatic);
            return Task.CompletedTask;
        }));
        menu.Items.Add(MenuItem(T("직접 다시 부르기…"), () => ShowVocalRetakeAsync(markId, mark)));
        menu.Items.Add(MenuItem(T("이펙트로 직접 고치기"), () =>
        {
            CommitNoteDraft();
            _directEditSubpageMarkId = markId;
            RefreshSidePanel();
            return Task.CompletedTask;
        }));
        menu.Items.Add(new MenuFlyoutSeparator());
        menu.Items.Add(MenuItem(T("마커 삭제…"), () => ConfirmDeleteMarksAsync([markId])));
        var more = SymbolButton("\uE712", T("마커 메뉴"));
        more.Flyout = menu;

        return new Border
        {
            Height = 44,
            Padding = new Thickness(12, 0, 10, 0),
            BorderBrush = Ui.Brush("AfterTakeHairlineBrush"),
            BorderThickness = new Thickness(0, 0, 0, 1),
            Child = Across(4, (back, 0), (new Border(), -1), (navGroup, 0), (more, 0)),
        };
    }

    private void BandAndNoteMeta(StackPanel panel, JsonObject mark, string markId)
    {
        if (mark["band"] is JsonArray { Count: 2 } band)
        {
            string hz = $"{band[0]!.GetValue<double>():0}–{band[1]!.GetValue<double>():0} Hz";
            bool solo = _state?["band_solo"]?.GetValue<bool>() == true;
            var clear = SymbolButton("\uE711", T("대역 지우기"), () => _ = Safe(() => ChangeSong(() => _core.ClearBand(markId))));
            ToolTipService.SetToolTip(clear, Ui.Keys(T("대역 없이 이 구간 전체를 대상으로 해요. ⌘Z로 다시 되돌릴 수 있어요")));
            panel.Children.Add(Horizontal(Row(6, PillBadge(hz), Button(solo ? "전체 듣기" : "이 대역만 듣기", () => ChangeSong(_core.ToggleBandSolo)), clear)));
        }
    }

    private void MakingCard(StackPanel panel)
    {
        var ring = new ProgressRing { IsActive = true, Width = 16, Height = 16 };
        panel.Children.Add(StudioCard(Column(6,
            Label(T("수정본 만드는 중…"), 14, true),
            Row(8, ring, Caption(T("계속 듣거나 작업해도 돼요")))), 12));
    }

    private Button RetakeButtonRow(string markId, JsonObject mark)
    {
        var btn = Button("직접 다시 부르기…", () => ShowVocalRetakeAsync(markId, mark));
        btn.HorizontalAlignment = HorizontalAlignment.Stretch;
        return btn;
    }

    private void AskFooterLinks(StackPanel panel, string markId, bool showChipToggle, bool showRetake, JsonObject mark)
    {
        var direct = QuietButton(T("이펙트로 직접 고치기") + " ›", () =>
        {
            CommitNoteDraft();
            _directEditSubpageMarkId = markId;
            _soundPickerMarkId = null;
            RefreshSidePanel();
        });
        direct.Foreground = Ui.Brush("AfterTakeSubBrush");
        AutomationProperties.SetAutomationId(direct, "DirectEdit");
        var links = Row(10, direct);
        if (showChipToggle)
        {
            var chips = QuietButton(T("소리 칩으로 고르기"), () => { _soundPickerMarkId = markId; RefreshSidePanel(); });
            chips.Foreground = Ui.Brush("AfterTakeSubBrush");
            links.Children.Add(chips);
        }
        if (showRetake)
        {
            var retake = QuietButton(T("직접 다시 부르기…"), () => _ = Safe(() => ShowVocalRetakeAsync(markId, mark)));
            retake.Foreground = Ui.Brush("AfterTakeSubBrush");
            links.Children.Add(retake);
        }
        panel.Children.Add(Horizontal(links));
    }

    // MARK: AI request card

    private TextBox BuildMarkNoteBox(string markId, string placeholder)
    {
        int opened = _projectVersion;
        JsonObject? mark = Marks().FirstOrDefault(m => m["id"]?.GetValue<string>() == markId);
        string saved = UiText.Lines(Strings.Render(mark?["note"]) ?? "");
        var note = new TextBox
        {
            Text = saved,
            PlaceholderText = placeholder,
            AcceptsReturn = true,
            TextWrapping = TextWrapping.Wrap,
            MinHeight = 56,
        };
        AutomationProperties.SetName(note, T("메모"));
        AutomationProperties.SetAutomationId(note, "MarkNote");
        ToolTipService.SetToolTip(note, T("무엇이 거슬리는지 (마커 이름이 되고, AI 요청에도 들어가요)"));
        note.LostFocus += (_, _) =>
        {
            if (_projectVersion != opened || _note?.Box != note || Typed(note) == _note?.Saved) return;
            CommitNoteDraft();
            _ = RefreshStateAsync();
        };
        note.KeyDown += (_, e) =>
        {
            if (e.Key == Windows.System.VirtualKey.Escape)
                e.Handled = _sideFirst?.Focus(FocusState.Programmatic) == true;
        };
        _note = (markId, note, saved);
        _noteMountedThisPage = true;
        return note;
    }

    private void AiRequestCard(StackPanel panel, JsonObject mark, string markId, bool hasFixes, bool resolved, bool primaryAction, bool showHeader, bool flat = false)
    {
        var inner = Column(10);
        if (resolved)
        {
            inner.Children.Add(Caption(T("선택을 취소하면 다시 요청할 수 있어요.")));
        }
        else if (mark["requested"]?.GetValue<string>() is null)
        {
            bool hasChain = mark["has_chain"]?.GetValue<bool>() == true;
            if (showHeader)
            {
                var head = Across(8, (Label(T("AI에게 요청"), 15, true), -1));
                if (!hasChain)
                {
                    var strength = BuildAmountMenu(mark, markId);
                    head = Across(8, (Label(T("AI에게 요청"), 15, true), -1), (strength, 0));
                }
                inner.Children.Add(head);
            }
            bool linked = SetupGuideDialog.Status() == Connection.Connected;
            inner.Children.Add(Caption(T(linked ? "목록에 담고, 연결한 AI에게 고쳐 달라고 말하면 돼요." : "Claude Code나 Codex를 연결하면 이 마커를 맡길 수 있어요.")));
            inner.Children.Add(BuildMarkNoteBox(markId, T("무엇이 거슬리나요? (비워 두어도 돼요)")));
            if (!showHeader && !hasChain)
                inner.Children.Add(Row(8, Caption(T("강도")), BuildAmountMenu(mark, markId)));

            string addTitle = T(hasFixes ? "다시 요청" : "요청 목록에 추가");
            void Add() => _ = Safe(() => ChangeSong(() =>
            {
                CommitNoteDraft();
                _core.Request(markId);
            }));
            Button add = primaryAction && !hasFixes ? PrimaryButton(addTitle, Add) : OutlineButton(addTitle, Add);
            add.HorizontalAlignment = HorizontalAlignment.Stretch;
            AutomationProperties.SetAutomationId(add, "AddRequest");

            var copy = OutlineButton(T("요청문 복사"), () => _ = Safe(() => CopyRequestAsync(markId)));
            AutomationProperties.SetAutomationId(copy, "CopyRequest");
            ToolTipService.SetToolTip(copy, T("AI 대화창에 붙여 넣을 요청문 복사"));
            inner.Children.Add(Across(8, (add, -1), (copy, 0)));

            if (!linked)
            {
                var setup = QuietButton(T("연결 방법"), () => _ = Safe(ShowSetupAsync));
                setup.Foreground = Ui.Brush("AfterTakeSubBrush");
                inner.Children.Add(setup);
            }
        }
        else
        {
            bool waiting = !hasFixes;
            bool hasChain = mark["has_chain"]?.GetValue<bool>() == true;
            bool seenByAi = waiting && mark["request_seen"]?.GetValue<bool>() == true;
            var statusText = !waiting ? T("수정본 도착") : seenByAi ? T("AI가 읽었어요") : T("요청 대기");
            var pill = StatusPill(statusText, !waiting || seenByAi ? "AfterTakeHeardTextBrush" : "AfterTakeMarkToneBrush");
            AutomationProperties.SetAutomationId(pill, "RequestStatus");
            if (showHeader)
                inner.Children.Add(Across(8, (Label(T("AI에게 요청"), 15, true), -1), (pill, 0)));
            else if (!hasChain)
                inner.Children.Add(Across(8, (pill, 0), (new Border(), -1), (BuildAmountMenu(mark, markId), 0)));
            else
                inner.Children.Add(Across(8, (pill, 0), (new Border(), -1)));

            if (!waiting)
            {
                inner.Children.Add(Caption(T("원하는 변경을 덧붙여 목록에 다시 올릴 수 있어요.")));
                inner.Children.Add(BuildMarkNoteBox(markId, T("예: 1번보다 조금 더 약하게")));
                void Readd() => _ = Safe(() => ChangeSong(() =>
                {
                    CommitNoteDraft();
                    _core.Request(markId);
                }));
                var readd = OutlineButton(T("다시 요청"), Readd);
                readd.HorizontalAlignment = HorizontalAlignment.Stretch;
                AutomationProperties.SetAutomationId(readd, "AddRequest");
                var copy = OutlineButton(T("요청문 복사"), () => _ = Safe(() => CopyRequestAsync(markId)));
                AutomationProperties.SetAutomationId(copy, "CopyRequest");
                inner.Children.Add(Across(8, (readd, -1), (copy, 0)));
                var cancel = QuietButton(T("목록에서 빼기"), () => _ = Safe(() => ChangeSong(() => _core.CancelRequest(markId))));
                AutomationProperties.SetAutomationId(cancel, "CancelRequest");
                inner.Children.Add(cancel);
            }
            else
            {
                inner.Children.Add(BuildMarkNoteBox(markId, T("무엇이 거슬리나요? (비워 두어도 돼요)")));
                inner.Children.Add(Caption(T(seenByAi ? "수정본이 도착하면 이 자리에서 바로 비교할 수 있어요." : "이제 연결한 AI 창에 이 말을 붙여 넣으세요.")));
                var promptCopy = PrimaryButton(T("\"요청한 곳 고쳐 줘\" 복사"), () =>
                {
                    var pkg = new DataPackage();
                    pkg.SetText(T("요청한 곳 고쳐 줘"));
                    Clipboard.SetContent(pkg);
                    Notify(T("명령을 복사했어요. AI 창에 붙여 넣으세요"), severity: InfoBarSeverity.Success);
                });
                promptCopy.HorizontalAlignment = HorizontalAlignment.Stretch;
                inner.Children.Add(promptCopy);
                var copy = QuietButton(T("요청문 복사"), () => _ = Safe(() => CopyRequestAsync(markId)));
                AutomationProperties.SetAutomationId(copy, "CopyRequest");
                var cancel = QuietButton(T("목록에서 빼기"), () => _ = Safe(() => ChangeSong(() => _core.CancelRequest(markId))));
                AutomationProperties.SetAutomationId(cancel, "CancelRequest");
                inner.Children.Add(Row(10, copy, cancel));
            }
        }

        if (flat) panel.Children.Add(inner);
        else
        {
            var well = StudioWell(inner, 14);
            if (showHeader && primaryAction && !resolved && mark["requested"]?.GetValue<string>() is null)
                _markerAiCard = well;
            panel.Children.Add(well);
        }
    }

    private Button BuildAmountMenu(JsonObject mark, string markId)
    {
        string current = mark["amount"]?.GetValue<string>() ?? "normal";
        string[] codes = ["soft", "normal", "hard"];
        string[] labels = [T("약하게"), T("알맞게"), T("세게")];
        int idx = Math.Max(0, Array.IndexOf(codes, current));
        var menu = new MenuFlyout();
        for (int i = 0; i < codes.Length; i++)
        {
            string code = codes[i];
            var item = new ToggleMenuFlyoutItem { Text = labels[i], IsChecked = code == current };
            item.Click += (_, _) => _ = Safe(() => ChangeSong(() => _core.SetAmount(markId, code)));
            menu.Items.Add(item);
        }
        return MenuButton(T("강도 %@", labels[idx]), menu, quiet: true);
    }

    private async Task CopyRequestAsync(string id)
    {
        CommitNoteDraft();
        string text = Strings.Render(_core.RequestText(id)) ?? "";
        var package = new DataPackage();
        package.SetText(text);
        Clipboard.SetContent(package);
        _core.RequestCopied();
        Notify(T("요청문 복사됨. AI에 붙여 넣으세요"), severity: InfoBarSeverity.Success);
        await RefreshStateAsync();
    }

    // MARK: 2-column sound chips

    /// <summary>The 6 fixable sound chips (excluding Suno-only lyrics/melody).</summary>
    private void SoundChipBlock(StackPanel panel, JsonObject mark, string markId, bool again)
    {
        if (_state?["easy_sounds"] is not JsonArray sounds) return;
        var section = Column(8);
        section.Children.Add(Heading(T("소리를 고르면 앱이 바로 고쳐요")));
        if (again)
            section.Children.Add(Caption(Ui.Keys(T("소리를 고르면 지금 이펙트 설정이 새 소리로 바뀌어요. ⌘Z로 한 번에 되돌릴 수 있어요.")), "AfterTakeCautionBrush"));

        var chips = sounds.OfType<JsonObject>()
            .Where(s => s["raw"]?.GetValue<string>() is not ("lyrics" or "melody"))
            .ToArray();
        var grid = new Grid { ColumnSpacing = 8, RowSpacing = 8 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        for (int i = 0; i < chips.Length; i++)
        {
            int row = i / 2, col = i % 2;
            while (grid.RowDefinitions.Count <= row) grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            var info = chips[i];
            if (info["raw"]?.GetValue<string>() is not string sound) continue;
            var pick = Button(Strings.Render(info["label"]) ?? sound, () => ChangeSong(() =>
            {
                CommitNoteDraft();
                _soundPickerMarkId = null;
                _core.EasyFix(markId, sound);
            }));
            pick.HorizontalAlignment = HorizontalAlignment.Stretch;
            pick.HorizontalContentAlignment = HorizontalAlignment.Center;
            pick.MinHeight = 38;
            Grid.SetRow(pick, row);
            Grid.SetColumn(pick, col);
            grid.Children.Add(pick);
        }
        section.Children.Add(grid);

        if (mark["is_point"]?.GetValue<bool>() == true)
        {
            section.Children.Add(Horizontal(Row(6,
                Button("조금 앞부터", () => ChangeSong(() => _core.EasyNudge(markId, true))),
                Button("더 길게", () => ChangeSong(() => _core.EasyNudge(markId, false))))));
        }
        if (again)
            section.Children.Add(OutlineButton(T("그대로 두기"), () => { _soundPickerMarkId = null; RefreshSidePanel(); }));
        if (!again) _markerQuickFixSection = section;
        panel.Children.Add(section);
    }

    private void StrengthPart(StackPanel panel, JsonObject mark, string markId, JsonObject? open)
    {
        string strength = open?["strength_state"]?.GetValue<string>() ?? "none";
        if (strength == "preset")
        {
            string[] codes = ["soft", "normal", "hard"];
            panel.Children.Add(Heading(T("줄이는 정도")));
            panel.Children.Add(SegmentedControl([T("약하게"), T("알맞게"), T("세게")], Array.IndexOf(codes, mark["amount"]?.GetValue<string>() ?? "normal"),
                i => _ = Safe(() => ChangeSong(() => _core.SetEasyLevel(markId, codes[i])))));
            panel.Children.Add(Caption(T("세게 할수록 목소리가 조금 먹먹해질 수 있어요.")));
            var repick = QuietButton(T("다른 소리였어요"), () => { _soundPickerMarkId = markId; RefreshSidePanel(); });
            repick.Foreground = Ui.Brush("AfterTakeSubBrush");
            panel.Children.Add(repick);
        }
        else if (strength == "custom")
        {
            panel.Children.Add(Heading(T("직접 설정됨")));
            panel.Children.Add(Caption(T("직접 조정한 이펙트 설정이에요. 소리를 다시 고르면 새 설정으로 바뀌어요.")));
            panel.Children.Add(Row(8,
                OutlineButton(T("직접 고치기"), () => { _directEditSubpageMarkId = markId; RefreshSidePanel(); }),
                QuietButton(T("소리로 다시 고르기…"), () => { _soundPickerMarkId = markId; RefreshSidePanel(); })));
        }
    }

    private void WorkingDirectDrawer(StackPanel panel, JsonObject mark, string markId, bool showRetake)
    {
        var toggle = QuietButton((_workingDirectOpen ? "▾ " : "▸ ") + T("기다리지 않고 직접 고치기"), () =>
        {
            _workingDirectOpen = !_workingDirectOpen;
            RefreshSidePanel();
        });
        toggle.HorizontalAlignment = HorizontalAlignment.Stretch;
        toggle.HorizontalContentAlignment = HorizontalAlignment.Left;
        panel.Children.Add(StudioCard(toggle, 8));
        if (!_workingDirectOpen) return;
        SoundChipBlock(panel, mark, markId, again: false);
        AskFooterLinks(panel, markId, showChipToggle: false, showRetake: showRetake, mark: mark);
    }

    private void CompareDrawers(StackPanel panel, JsonObject mark, string markId, JsonObject? open, JsonObject[] cards, bool hasFixes, bool resolved, bool isChosenMissing, bool outsideOrRetake)
    {
        if (!resolved || isChosenMissing)
        {
            string aiTeaser = mark["requested"]?.GetValue<string>() is not null
                ? T(hasFixes ? "수정본 도착" : mark["request_seen"]?.GetValue<bool>() == true ? "AI가 읽었어요" : "요청 대기")
                : T("추가 요청");
            var aiBtn = QuietButton("", () => { _compareAiOpen = !_compareAiOpen; RefreshSidePanel(); });
            aiBtn.Content = Across(8, (Label((_compareAiOpen ? "▾ " : "▸ ") + T("AI에게 다시 요청"), 13, true), -1), (Caption(aiTeaser), 0));
            aiBtn.HorizontalAlignment = HorizontalAlignment.Stretch;
            aiBtn.HorizontalContentAlignment = HorizontalAlignment.Stretch;
            panel.Children.Add(StudioCard(aiBtn, 8));
            if (_compareAiOpen)
                AiRequestCard(panel, mark, markId, hasFixes, resolved, primaryAction: false, showHeader: false);
        }

        int activeCount = cards.Count(c => c["active"]?.GetValue<bool>() == true);
        var directBtn = QuietButton("", () => { _compareDirectOpen = !_compareDirectOpen; RefreshSidePanel(); });
        directBtn.Content = Across(8,
            (Label((_compareDirectOpen ? "▾ " : "▸ ") + T("이펙트로 직접 고치기"), 13, true), -1),
            (activeCount > 0 ? Caption(T("%lld개 켜짐", activeCount)) : new Border(), 0));
        directBtn.HorizontalAlignment = HorizontalAlignment.Stretch;
        directBtn.HorizontalContentAlignment = HorizontalAlignment.Stretch;
        panel.Children.Add(StudioCard(directBtn, 8));
        if (_compareDirectOpen)
            ManualPart(panel, mark, markId, open, cards, outsideOrRetake);
    }

    // MARK: direct edit subpage

    private void DirectEditSubpageBody(StackPanel panel, JsonObject mark, string markId, JsonObject? open, JsonObject[] cards, JsonObject[] fixes, bool rendering, bool showRetake)
    {
        panel.Children.Add(Label(T("이펙트로 직접 고치기"), 15, true));
        string? previewId = open?["card_candidate"]?.GetValue<string>() ?? fixes.FirstOrDefault()?["id"]?.GetValue<string>();
        if (previewId is not null)
        {
            int activeSlot = _state?["audio"]?["active_slot"]?.GetValue<int>() ?? 0;
            int selected = activeSlot == 0 ? 0 : (HeardFix() == previewId && !HearsDifference ? 1 : -1);
            var bar = Across(8,
                (Label(T("미리듣기"), 12, color: "AfterTakeSubBrush"), -1),
                (SegmentedControl([T("원본"), T("수정본")], selected, i => _ = Safe(() => ChangeSong(() =>
                {
                    if (i == 0) _core.ListenTo(null, markId);
                    else _core.ListenTo(previewId, markId, removed: false);
                }))), 0));
            panel.Children.Add(StudioWell(bar, 8));
        }
        else if (rendering)
        {
            MakingCard(panel);
        }
        else
        {
            panel.Children.Add(StudioWell(Caption(T("이펙트를 켜면 원본과 바로 비교할 수 있어요")), 10));
        }

        ManualPart(panel, mark, markId, open, cards, outside: !showRetake);
    }

    /// <summary>The marker's effects rendered once more as they are.</summary>
    private void RenderAgain(string markId, JsonObject[] cards)
    {
        var card = cards.FirstOrDefault(c => c["active"]?.GetValue<bool>() == true) ?? cards.FirstOrDefault();
        if (card?["kind"]?.GetValue<string>() is string kind) _core.SetCard(markId, kind, on: card["on"]?.GetValue<bool>());
    }

    /// <summary>One fix to hear. Listening never chooses it.</summary>
    private Button ListenButton(JsonObject fix, string id, string? markId, string? chosen)
    {
        int opened = _projectVersion;
        int? number = fix["key"]?.GetValue<int>() ?? fix["number"]?.GetValue<int>();
        string title = Strings.Render(fix["title"]) ?? Strings.Render(fix["label"]) ?? id;
        bool heard = _state?["audio"]?["active_slot"]?.GetValue<int>() is > 0 and var slot && fix["slot"]?.GetValue<int>() == slot;
        string name = (chosen == id ? "✓ " : "") + (number is int n ? $"{n} · " : "") + title;
        var texts = Column(1, Label(name, 13, chosen == id || heard));
        if (heard) texts.Children.Add(Caption(T(HearsDifference ? "차이 듣는 중" : "재생 중"), "AfterTakeHeardTextBrush"));
        if (fix["melody_changed"]?.GetValue<bool>() == true) texts.Children.Add(Caption(T("멜로디가 바뀌었을 수 있어요"), "AfterTakeAccentTextBrush"));
        var listen = OutlineButton("", () => _ = Safe(async () =>
        {
            await _core.ListenToAsync(id, markId);
            if (_projectVersion == opened) await RefreshStateAsync();
        }));
        listen.Content = texts;
        listen.HorizontalAlignment = HorizontalAlignment.Stretch;
        listen.HorizontalContentAlignment = HorizontalAlignment.Left;
        listen.MinHeight = 38;
        if (heard) listen.Background = Ui.Brush("AfterTakeSelectedBrush");
        AutomationProperties.SetName(listen, name);
        if (Strings.Render(fix["note"]) is { Length: > 0 } note) ToolTipService.SetToolTip(listen, note);
        return listen;
    }

    private void ListenPart(StackPanel panel, JsonObject mark, string markId, JsonObject? open, JsonObject[] fixes)
    {
        string? chosen = mark["chosen"]?.GetValue<string>();
        if (fixes.Length > 0)
        {
            panel.Children.Add(Heading(T("들어 보고 고르기")));
            var original = Button(T("원본"), () => ChangeSong(() => _core.PressDigit(0)));
            original.HorizontalAlignment = HorizontalAlignment.Stretch;
            original.HorizontalContentAlignment = HorizontalAlignment.Left;
            if (chosen == "original") original.Content = "✓ " + T("원본");
            if ((_state?["audio"]?["active_slot"]?.GetValue<int>() ?? 0) == 0) original.Background = Ui.Brush("AfterTakeSelectedBrush");
            var rows = Column(5, original);
            foreach (JsonObject fix in fixes)
                if (fix["id"]?.GetValue<string>() is string id) rows.Children.Add(ListenButton(fix, id, markId, chosen));
            panel.Children.Add(rows);
            var difference = QuietButton(T(HearsDifference ? "차이 듣기 끄기 (R)" : "차이 듣기"), () => _ = Safe(() => ChangeSong(() => _core.ToggleRemoved())));
            ToolTipService.SetToolTip(difference, "R");
            panel.Children.Add(difference);
        }
        if (chosen is not null && _state?["next_to_choose"]?.GetValue<string>() is string next && next != markId
            && Marks().FirstOrDefault(m => m["id"]?.GetValue<string>() == next)?["number"]?.GetValue<int>() is int number)
            panel.Children.Add(Button(T("다음 고를 곳 · %lld", number), () => ChangeSong(() => SetSelectedMark(_core.OpenNextToChoose()))));

        if (open?["archived"] is not JsonArray { Count: > 0 } archived) return;
        panel.Children.Add(Heading(T("보관한 수정본 %lld개", archived.Count)));
        foreach (JsonObject fix in archived.OfType<JsonObject>())
        {
            if (fix["id"]?.GetValue<string>() is not string id) continue;
            var title = Caption(Strings.Render(fix["title"]) ?? Strings.Render(fix["label"]) ?? id);
            panel.Children.Add(Across(6, (title, -1), (Button("꺼내기", () => ChangeSong(() => _core.Unarchive([id]))), 0)));
        }
    }

    // MARK: by hand

    private static readonly string[] MarkKinds = ["noise", "beat", "melody", "ending", "other"];

    private void ManualPart(StackPanel panel, JsonObject mark, string markId, JsonObject? open, JsonObject[] cards, bool outside)
    {
        int opened = _projectVersion;
        Task Change(Action change) => ChangeSong(change);

        if (!outside) panel.Children.Add(RetakeButtonRow(markId, mark));
        string[] kinds = [T("잡음"), T("박자"), T("멜로디"), T("엔딩"), T("mark.kind.other")];
        int kindNow = Math.Max(0, Array.IndexOf(MarkKinds, mark["kind"]?.GetValue<string>()));
        var kind = new ComboBox { ItemsSource = kinds, SelectedIndex = kindNow, MinWidth = 130 };
        AutomationProperties.SetName(kind, T("유형"));
        kind.SelectionChanged += (_, _) =>
        {
            if (_projectVersion == opened && kind.SelectedIndex >= 0 && kind.SelectedIndex != kindNow) _ = Safe(() => Change(() => _core.SetKind(markId, MarkKinds[kind.SelectedIndex])));
        };
        panel.Children.Add(Across(10, (Label(T("유형")), -1), (kind, 0)));
        Button Nudge(string text, double seconds) => Button(text, () => Change(() => _core.NudgeMark(seconds)));
        panel.Children.Add(Across(4, (Label(T("마커 위치 미세 이동")), -1), (Nudge("−0.01 s", -0.01), 0), (Nudge("+0.01 s", 0.01), 0)));

        if (cards.Length > 0) panel.Children.Add(Heading(T("이펙트")));
        foreach (JsonObject card in cards)
            if (card["kind"]?.GetValue<string>() is string cardKind && cardKind != "pitch") panel.Children.Add(EffectCard(markId, cardKind, card));
        var reset = QuietButton(T("이펙트 초기화"), () => _ = Safe(() => Change(() => _core.ResetCards(markId))));
        panel.Children.Add(reset);
        PitchPart(panel, markId, cards.FirstOrDefault(c => c["kind"]?.GetValue<string>() == "pitch"));

        string? harmonics = open?["harmonics"]?.GetValue<string>();
        bool partials = open?["partials_available"]?.GetValue<bool>() == true || harmonics == "partials";
        string?[] limits = [null, "partials", "gaps"];
        var limit = SegmentedControl([T("없음"), T("배음만"), T("배음 사이")], Math.Max(0, Array.IndexOf(limits, harmonics)),
            i => _ = Safe(() => Change(() => _core.SetHarmonics(markId, limits[i]))));
        ((limit.Child as StackPanel)!.Children[1] as Button)!.IsEnabled = partials;
        panel.Children.Add(Heading(T("배음 제한")));
        panel.Children.Add(Horizontal(limit));

        DonorPart(panel, markId, open, cards);
        SimilarPart(panel, markId, open);
        var delete = Button("마커 삭제…", () => ConfirmDeleteMarksAsync([markId]));
        delete.Foreground = Ui.Brush("AfterTakeAccentTextBrush");
        delete.Margin = new Thickness(0, 8, 0, 0);
        panel.Children.Add(delete);
    }

    /// <summary>One effect: on or off, and how strong. The strength is told to the core as it moves and made into
    /// sound once, when it is let go of.</summary>
    private FrameworkElement EffectCard(string markId, string kind, JsonObject card)
    {
        bool on = card["on"]?.GetValue<bool>() == true;
        string name = Strings.Render(card["label"]) ?? kind;
        var toggle = Button((on ? "✓ " : "") + name, () => ChangeSong(() => _core.SetCard(markId, kind, on: !on)));
        toggle.HorizontalAlignment = HorizontalAlignment.Stretch;
        toggle.HorizontalContentAlignment = HorizontalAlignment.Left;
        if (on) toggle.Background = Ui.Brush("AfterTakeSelectedBrush");
        AutomationProperties.SetName(toggle, T(on ? "%@, 켜짐" : "%@, 꺼짐", name));
        if (Strings.Render(card["hint"]) is { Length: > 0 } hint) ToolTipService.SetToolTip(toggle, hint);
        if (!on || card["amount"]?.GetValue<double>() is not double amount) return toggle;

        var value = Caption($"{amount * 100:0}");
        value.HorizontalTextAlignment = TextAlignment.Right;
        var slider = new Slider { Minimum = 0, Maximum = 1, StepFrequency = 0.01, SmallChange = 0.01, LargeChange = 0.1, Value = amount, IsThumbToolTipEnabled = false };
        AutomationProperties.SetName(slider, $"{name} {T("강도")}");
        AutomationProperties.SetAutomationId(slider, "Amount." + kind);
        bool moved = false;
        slider.ValueChanged += (_, e) =>
        {
            moved = true;
            value.Text = $"{e.NewValue * 100:0}";
            Send(() => _core.SetCard(markId, kind, amount: e.NewValue, render: false));
        };
        void LetGo()
        {
            if (!moved) return;
            moved = false;
            _ = Safe(() => ChangeSong(() => _core.SetCard(markId, kind, amount: slider.Value, render: true)));
        }
        var released = new PointerEventHandler((_, _) => LetGo());
        slider.AddHandler(UIElement.PointerReleasedEvent, released, true);
        slider.AddHandler(UIElement.PointerCaptureLostEvent, released, true);
        slider.AddHandler(UIElement.KeyUpEvent, new KeyEventHandler((_, _) => LetGo()), true);
        slider.LostFocus += (_, _) => LetGo();
        return Column(0, toggle, Across(8, (Caption(T("강도")), 0), (slider, -1), (value, 28)));
    }

    /// <summary>Moving one note: numbers that wait for 적용하기, kept over a refresh until then.</summary>
    private void PitchPart(StackPanel panel, string markId, JsonObject? card)
    {
        if (_pitchDraft?.Mark != markId) _pitchDraft = null;
        var now = _pitchDraft ?? (markId, card?["cents"]?.GetValue<double>() ?? 0, card?["shift_ms"]?.GetValue<double>() ?? 0, card?["formant"]?.GetValue<bool>() ?? true);
        NumberBox Number(string header, double limit, double value) => new()
        {
            Header = header, Minimum = -limit, Maximum = limit, SmallChange = 5, Width = 128,
            SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact, Value = value,
        };
        var cents = Number(T("음정") + " (¢)", 200, now.Cents);
        var shift = Number(T("박자") + " (ms)", 120, now.ShiftMs);
        var formant = new CheckBox { Content = T("목소리 톤 유지 (포먼트)"), IsChecked = now.Formant };
        void Draft() => _pitchDraft = (markId, double.IsNaN(cents.Value) ? 0 : cents.Value, double.IsNaN(shift.Value) ? 0 : shift.Value, formant.IsChecked == true);
        cents.ValueChanged += (_, _) => Draft();
        shift.ValueChanged += (_, _) => Draft();
        formant.Click += (_, _) => Draft();
        panel.Children.Add(Heading(T("음정/박자")));
        panel.Children.Add(Row(8, cents, shift));
        panel.Children.Add(formant);
        panel.Children.Add(Button("적용하기", () =>
        {
            Draft();
            var (_, moved, late, voice) = _pitchDraft!.Value;
            _core.SetCard(markId, "pitch", on: true, cents: Math.Clamp(moved, -200, 200), shiftMs: Math.Clamp(late, -120, 120), formant: voice);
            _pitchDraft = null;
            return RefreshStateAsync();
        }));
    }

    /// <summary>What an attenuating effect measures against: the sound around the marker, or the same words sung elsewhere.</summary>
    private void DonorPart(StackPanel panel, string markId, JsonObject? open, JsonObject[] cards)
    {
        string reference = cards.FirstOrDefault(c => c["kind"]?.GetValue<string>() == "attenuate")?["ref"]?.GetValue<string>() ?? "near";
        bool searching = open?["searching_donors"]?.GetValue<bool>() == true;
        panel.Children.Add(Heading(T("기준")));
        var find = Button(searching ? "다른 반복 찾는 중…" : "다른 반복 찾기", () => ChangeSong(() => _core.FindDonors(markId)));
        find.IsEnabled = !searching;
        panel.Children.Add(Horizontal(Row(6, SegmentedControl([T("앞뒤"), T("다른 반복")], reference == "repeat" ? 1 : 0,
            i => _ = Safe(() => ChangeSong(() => _core.SetCardReference(markId, i == 1 ? "repeat" : "near")))), find)));
        if (open?["donors"]?["donors"] is not JsonArray donors) return;
        double? picked = open["donor_offset"]?.GetValue<double>();
        foreach (JsonObject donor in donors.OfType<JsonObject>())
        {
            if (donor["id"]?.GetValue<string>() is not string id) continue;
            double start = donor["start"]?.GetValue<double>() ?? 0, end = donor["end"]?.GetValue<double>() ?? start;
            bool used = picked is double offset && Math.Abs(offset - (donor["offset"]?.GetValue<double>() ?? 0)) < 1e-4;
            string label = (used ? "✓ " : "") + (Strings.Render(donor["label"]) ?? Ui.Time(start)) + (donor["flagged"]?.GetValue<bool>() == true ? " ⚠" : "");
            panel.Children.Add(Column(3, Caption(label), Horizontal(Row(4,
                Button(donor["hearing"]?.GetValue<bool>() == true ? "재생 중" : "듣기", () => ChangeSong(() => _core.ListenAt(start, end))),
                Button("기준으로", () => ChangeSong(() => _core.UseDonor(markId, id)))))));
        }
    }

    private void SimilarPart(StackPanel panel, string markId, JsonObject? open)
    {
        bool searching = open?["searching_similar"]?.GetValue<bool>() == true, undoable = _state?["can_undo_accept_all"]?.GetValue<bool>() == true;
        var actions = Row(4);
        var find = Button(searching ? "비슷한 곳 찾는 중…" : "비슷한 곳 찾기", () => ChangeSong(() => _core.FindSimilar(markId)));
        find.IsEnabled = !searching && open?["can_find_similar"]?.GetValue<bool>() == true;
        actions.Children.Add(find);
        JsonObject[] found = (open?["similar_search"]?["suggestions"] as JsonArray)?.OfType<JsonObject>().ToArray() ?? [];
        if (found.Length > 0) actions.Children.Add(Button("모두 마커 추가", () => ChangeSong(() => _core.AcceptAllSuggestions(markId))));
        if (undoable) actions.Children.Add(Button("되돌리기", () => ChangeSong(() => _core.UndoAcceptAll())));
        panel.Children.Add(Horizontal(actions));
        foreach (JsonObject spot in found)
        {
            if (spot["id"]?.GetValue<string>() is not string id) continue;
            double start = spot["start"]?.GetValue<double>() ?? 0, end = spot["end"]?.GetValue<double>() ?? start;
            panel.Children.Add(Column(3, Caption($"{Strings.Render(spot["place"]) ?? ""} ({Ui.Time(start)})".Trim()), Horizontal(Row(4,
                Button(spot["hearing"]?.GetValue<bool>() == true ? "재생 중" : "듣기", () => ChangeSong(() => _core.ListenAt(start, end))),
                Button("마커 추가", () => ChangeSong(() => _core.AcceptSuggestion(markId, id))),
                Button("제외", () => ChangeSong(() => _core.DismissSuggestion(id)))))));
        }
    }
}
