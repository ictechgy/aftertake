// MarkerDetail.cs: the open marker's page in the side panel: its fixes to hear and choose, what the sound is, the
// request to an AI, and the tools to change it by hand. The three decisions stay under the page (DecisionBar).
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
using Windows.ApplicationModel.DataTransfer;

namespace AfterTake;

public sealed partial class MainWindow
{
    private (string Mark, TextBox Box, string Saved)? _note;
    private (string Mark, double Cents, double ShiftMs, bool Formant)? _pitchDraft;

    /// <summary>The memo as typed, given to the core when it was changed. Called when the box loses the focus, and
    /// before the page, the project or the window goes.</summary>
    private void CommitNoteDraft()
    {
        if (_note is not var (mark, box, saved) || _projectDir is null) return;
        string text = Typed(box);
        if (text == saved) return;
        _note = (mark, box, text);
        Send(() => _core.SetNote(mark, text));
    }

    /// <summary>The open marker's fix that plays now, or null (also while only the difference plays: it is that fix's).</summary>
    private string? HeardFix() => !_core.TrySnapshot(out var snap) || snap.ActiveSlot == 0 ? null
        : Fixes().FirstOrDefault(f => f["loaded"]?.GetValue<bool>() == true && f["slot"]?.GetValue<int>() == snap.ActiveSlot)?["id"]?.GetValue<string>();

    private bool HearsDifference => _state?["audio"]?["hearing_removed"]?.GetValue<bool>() == true;

    private IEnumerable<JsonObject> Fixes() => (_state?["open_mark"]?["rows"] as JsonArray)?.OfType<JsonObject>()
        .SelectMany(r => (r["members"] as JsonArray)?.OfType<JsonObject>() ?? []) ?? [];

    // MARK: the decision

    /// <summary>이걸로 선택 | 원본 유지 | 보관, always in the same places, for what plays now (the Mac's DecisionBar).</summary>
    private Border DecisionBar(JsonObject mark, string markId)
    {
        string? heard = HeardFix(), chosen = mark["chosen"]?.GetValue<string>();
        int shown = Fixes().Count(), shelved = (_state?["open_mark"]?["archived"] as JsonArray)?.Count ?? 0;
        bool difference = heard is not null && HearsDifference, comparable = shown > 0 || shelved > 0 || chosen is not null;
        void Decide(Action decide)
        {
            // What plays may have changed since this was drawn: then the click means nothing.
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
    private FrameworkElement MarkerPage(StackPanel panel, JsonObject mark)
    {
        string markId = _selectedMark!;
        var open = _state?["open_mark"] as JsonObject;
        bool outside = mark["easy_outside"] is not null;
        JsonObject[] fixes = Fixes().ToArray();
        JsonObject[] cards = (open?["cards"] as JsonArray)?.OfType<JsonObject>().ToArray() ?? [];

        MarkerHead(panel, mark, markId);
        if (mark["band"] is JsonArray { Count: 2 } band)
        {
            string hz = $"{band[0]!.GetValue<double>():0}–{band[1]!.GetValue<double>():0} Hz";
            bool solo = _state?["band_solo"]?.GetValue<bool>() == true;
            var clear = SymbolButton("\uE711", T("대역 지우기"), () => _ = Safe(() => ChangeSong(() => _core.ClearBand(markId))));
            ToolTipService.SetToolTip(clear, Ui.Keys(T("대역 없이 이 구간 전체를 대상으로 해요. ⌘Z로 다시 되돌릴 수 있어요")));
            panel.Children.Add(Horizontal(Row(6, PillBadge(hz), Button(solo ? "전체 듣기" : "이 대역만 듣기", () => ChangeSong(_core.ToggleBandSolo)), clear)));
        }
        if (mark["stale"]?.GetValue<bool>() == true)
        {
            var again = Button("다시 만들기", () => ChangeSong(() => RenderAgain(markId, cards)));
            again.IsEnabled = _state?["rendering_mark"]?.GetValue<string>() is null;
            panel.Children.Add(StudioCard(Across(8, (Caption(T("고른 수정본 이후에 마커 위치나 설정이 바뀌었어요."), "AfterTakeCautionBrush"), -1), (again, 0)), 10));
        }
        else if (mark["state"]?.GetValue<string>() == "chosen_missing")
            panel.Children.Add(StudioCard(Caption(T("선택한 수정본이 지워졌어요. 다른 수정본을 고르거나 선택을 취소해 주세요."), "AfterTakeAccentTextBrush"), 10));

        if (outside) panel.Children.Add(Button("직접 다시 부르기…", () => ShowVocalRetakeAsync(markId, mark)));
        SoundPicker(panel, mark, markId, open, fixes.Length > 0 || cards.Any(c => c["active"]?.GetValue<bool>() == true));
        ListenPart(panel, mark, markId, open, fixes);
        RequestPart(panel, mark, markId);

        // Only the arrow says open or closed, in the words' own language.
        panel.Children.Add(QuietButton((_showManualTools ? "▾ " : "▸ ") + T("직접 수정"), () => { _showManualTools = !_showManualTools; RefreshSidePanel(); }));
        if (_showManualTools) ManualPart(panel, mark, markId, open, cards, outside);
        return DecisionBar(mark, markId);
    }

    private void CloseOpenMark()
    {
        _core.CloseMark();
        _soundPickerMarkId = null;
        _showManualTools = false;
    }

    private void MarkerHead(StackPanel panel, JsonObject mark, string markId)
    {
        var back = QuietButton("‹ " + T("마커 목록"), () => _ = Safe(() => ChangeSong(CloseOpenMark)));
        AutomationProperties.SetAutomationId(back, "BackToMarks");
        ToolTipService.SetToolTip(back, "Esc");
        _sideFirst = back;
        Button Step(string glyph, string name, string arrow, string keys, int direction)
        {
            var step = SymbolButton(glyph, T(name).Replace(arrow, keys), () => _ = Safe(() => ChangeSong(() => _selectedMark = _core.OpenAdjacentMark(direction))));
            step.IsEnabled = Marks().Length > 1;
            AutomationProperties.SetAutomationId(step, direction < 0 ? "PreviousMark" : "NextMark");
            return step;
        }
        panel.Children.Add(Across(0, (back, 0), (new Border(), -1),
            (Step("\uE70E", "이전 마커 (↑)", "↑", "Alt+←", -1), 0), (Step("\uE70D", "다음 마커 (↓)", "↓", "Alt+→", 1), 0)));
        var (status, tone) = MarkStatus(mark, markId);
        string place = Strings.Render(mark["place"]) ?? T("마커");
        double start = mark["start"]?.GetValue<double>() ?? 0, end = mark["end"]?.GetValue<double>() ?? start;
        string range = mark["is_point"]?.GetValue<bool>() == true ? Ui.Time(start) : $"{Ui.Time(start)}–{Ui.Time(end)}";
        panel.Children.Add(Across(9, (NumberChip(mark), 0), (Column(1, Label(place, 15, true), Caption(range)), -1),
            (status is null ? new Border() : StatusPill(status, tone), 0)));
    }

    /// <summary>The marker's effects rendered once more as they are.</summary>
    private void RenderAgain(string markId, JsonObject[] cards)
    {
        var card = cards.FirstOrDefault(c => c["active"]?.GetValue<bool>() == true) ?? cards.FirstOrDefault();
        if (card?["kind"]?.GetValue<string>() is string kind) _core.SetCard(markId, kind, on: card["on"]?.GetValue<bool>());
    }

    /// <summary>What the sound is (the app picks the effects for it), then how much of it to take.</summary>
    private void SoundPicker(StackPanel panel, JsonObject mark, string markId, JsonObject? open, bool begun)
    {
        string strength = open?["strength_state"]?.GetValue<string>() ?? "none";
        bool picking = !begun || _soundPickerMarkId == markId;
        if (picking && _state?["easy_sounds"] is JsonArray sounds)
        {
            panel.Children.Add(Heading(T("어떤 소리가 거슬리나요?")));
            var choices = Column(5);
            foreach (var info in sounds.OfType<JsonObject>())
            {
                if (info["raw"]?.GetValue<string>() is not string sound) continue;
                var pick = Button(Strings.Render(info["label"]) ?? sound, () => ChangeSong(() =>
                {
                    _core.EasyFix(markId, sound);
                    _soundPickerMarkId = null;
                }));
                pick.HorizontalAlignment = HorizontalAlignment.Stretch;
                pick.HorizontalContentAlignment = HorizontalAlignment.Left;
                choices.Children.Add(pick);
            }
            panel.Children.Add(choices);
            // Where it plays from: the stretch two seconds earlier, or from three seconds before it.
            panel.Children.Add(Horizontal(Row(6, Button("조금 앞부터", () => ChangeSong(() => _core.EasyNudge(markId, true))),
                Button("더 길게", () => ChangeSong(() => _core.EasyNudge(markId, false))))));
            if (begun) panel.Children.Add(QuietButton(T("그대로 두기"), () => { _soundPickerMarkId = null; RefreshSidePanel(); }));
        }
        if (strength == "preset")
        {
            string[] codes = ["soft", "normal", "hard"];
            panel.Children.Add(Heading(T("줄이는 정도")));
            panel.Children.Add(SegmentedControl([T("약하게"), T("알맞게"), T("세게")], Array.IndexOf(codes, mark["amount"]?.GetValue<string>() ?? "normal"),
                i => _ = Safe(() => ChangeSong(() => _core.SetEasyLevel(markId, codes[i])))));
        }
        else if (strength == "custom") panel.Children.Add(Caption(T("직접 설정됨")));
        if (!picking)
            panel.Children.Add(QuietButton(T("소리로 다시 고르기…"), () => { _soundPickerMarkId = markId; RefreshSidePanel(); }));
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
            panel.Children.Add(Button(T("다음 고를 곳 · %lld", number), () => ChangeSong(() => _selectedMark = _core.OpenNextToChoose())));

        if (open?["archived"] is not JsonArray { Count: > 0 } archived) return;
        panel.Children.Add(Heading(T("보관한 수정본 %lld개", archived.Count)));
        foreach (JsonObject fix in archived.OfType<JsonObject>())
        {
            if (fix["id"]?.GetValue<string>() is not string id) continue;
            var title = Caption(Strings.Render(fix["title"]) ?? Strings.Render(fix["label"]) ?? id);
            panel.Children.Add(Across(6, (title, -1), (Button("꺼내기", () => ChangeSong(() => _core.Unarchive([id]))), 0)));
        }
    }

    /// <summary>Putting the marker on the list an AI reads, and copying the words to paste, are two things: copying
    /// asks nothing of anyone.</summary>
    private void RequestPart(StackPanel panel, JsonObject mark, string markId)
    {
        panel.Children.Add(Heading(T("AI에게 맡기기")));
        if (mark["status"]?.GetValue<string>() == "resolved")
        {
            panel.Children.Add(Caption(T("선택을 취소하면 다시 요청할 수 있어요.")));
            return;
        }
        var copy = QuietButton(T("요청문 복사"), () => _ = Safe(() => CopyRequestAsync(markId)));
        AutomationProperties.SetAutomationId(copy, "CopyRequest");
        ToolTipService.SetToolTip(copy, T("AI 대화창에 붙여 넣을 요청문 복사"));
        if (mark["requested"]?.GetValue<string>() is null)
        {
            var add = Button("요청 목록에 추가", () => ChangeSong(() => _core.Request(markId)));
            AutomationProperties.SetAutomationId(add, "AddRequest");
            panel.Children.Add(Horizontal(Row(6, add, copy)));
            return;
        }
        var status = StatusPill(T(mark["request_seen"]?.GetValue<bool>() == true ? "AI가 확인했어요" : "요청 대기"), "AfterTakeInkBrush");
        AutomationProperties.SetAutomationId(status, "RequestStatus");
        var cancel = QuietButton(T("목록에서 빼기"), () => _ = Safe(() => ChangeSong(() => _core.CancelRequest(markId))));
        AutomationProperties.SetAutomationId(cancel, "CancelRequest");
        panel.Children.Add(Caption(T("요청 목록에 있어요")));
        panel.Children.Add(Horizontal(Row(6, status, cancel, copy)));
    }

    private async Task CopyRequestAsync(string id)
    {
        string text = Strings.Render(_core.RequestText(id)) ?? "";
        var package = new DataPackage();
        package.SetText(text);
        Clipboard.SetContent(package);
        _core.RequestCopied();
        Notify(T("요청문 복사됨. AI에 붙여 넣으세요"), severity: InfoBarSeverity.Success);
        await RefreshStateAsync();
    }

    // MARK: by hand

    private static readonly string[] MarkKinds = ["noise", "beat", "melody", "ending", "other"];

    private void ManualPart(StackPanel panel, JsonObject mark, string markId, JsonObject? open, JsonObject[] cards, bool outside)
    {
        int opened = _projectVersion;
        Task Change(Action change) => ChangeSong(change);

        string saved = UiText.Lines(Strings.Render(mark["note"]) ?? "");
        var note = new TextBox { Text = saved, PlaceholderText = T("메모"), AcceptsReturn = true, TextWrapping = TextWrapping.Wrap };
        AutomationProperties.SetName(note, T("메모"));
        AutomationProperties.SetAutomationId(note, "MarkNote");
        ToolTipService.SetToolTip(note, T("무엇이 거슬리는지 (마커 이름이 되고, AI 요청에도 들어가요)"));
        note.LostFocus += (_, _) =>
        {
            if (_projectVersion != opened || _note?.Box != note || Typed(note) == _note?.Saved) return;
            CommitNoteDraft();
            _ = RefreshStateAsync();
        };
        // Esc ends the typing; the next one closes something.
        note.KeyDown += (_, e) =>
        {
            if (e.Key == Windows.System.VirtualKey.Escape) e.Handled = _sideFirst?.Focus(FocusState.Programmatic) == true;
        };
        _note = (markId, note, saved);
        panel.Children.Add(note);

        if (!outside) panel.Children.Add(Button("직접 다시 부르기…", () => ShowVocalRetakeAsync(markId, mark)));
        string[] kinds = [T("잡음"), T("박자"), T("멜로디"), T("엔딩"), T("mark.kind.other")];
        int kindNow = Math.Max(0, Array.IndexOf(MarkKinds, mark["kind"]?.GetValue<string>()));
        var kind = new ComboBox { ItemsSource = kinds, SelectedIndex = kindNow, MinWidth = 130 };
        AutomationProperties.SetName(kind, T("유형"));
        kind.SelectionChanged += (_, _) =>
        {
            if (_projectVersion == opened && kind.SelectedIndex >= 0 && kind.SelectedIndex != kindNow) _ = Safe(() => Change(() => _core.SetKind(markId, MarkKinds[kind.SelectedIndex])));
        };
        panel.Children.Add(Across(10, (Label(T("유형")), -1), (kind, 0)));
        // The symbol of a unit and a number: the same in every language.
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
        var delete = Button("마커 삭제", () => Change(() => _core.DeleteMark(markId)));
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
