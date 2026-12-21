// SidePanel.cs: the song workbench's unified right side (markers, inline findings, and the open marker's tools).
//
// A part of MainWindow: every button here changes the marker the window has open and reads the state again.

using System;
using System.Linq;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using AfterTake.Core;
using static AfterTake.Core.Strings;
using static AfterTake.StudioUi;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace AfterTake;

public sealed partial class MainWindow
{
    private enum Pane { Marks, Checkup, Master }
    private Pane _pane;

    private void SwitchPane(Pane pane)
    {
        _pane = pane;
        ShowWorkbench();
        if (pane != Pane.Marks) Guide(pane == Pane.Checkup ? ContextualGuide.CheckupTab : ContextualGuide.MasterTab);
    }

    private FrameworkElement BuildSidePanel()
    {
        var marks = _state?["marks"] as JsonArray;
        var panel = Column(9);
        panel.Padding = new Thickness(14);
        var sticky = new Border();
        var layout = new Grid { Background = Ui.Brush("AfterTakePanelBrush") };
        layout.RowDefinitions.Add(new RowDefinition { Height = new GridLength(34) });
        layout.RowDefinitions.Add(new RowDefinition());
        layout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        Button Tab(Pane pane, string name)
        {
            var tab = Named(QuietButton(name, () => SwitchPane(pane)), name, "Pane." + pane);
            tab.HorizontalAlignment = HorizontalAlignment.Stretch;
            tab.Height = 34;
            tab.CornerRadius = new CornerRadius(0);
            tab.BorderThickness = new Thickness(0, 0, 0, 2);
            tab.BorderBrush = Ui.Brush(_pane == pane ? "AfterTakeInkBrush" : "AfterTakeHairlineBrush");
            tab.Foreground = Ui.Brush(_pane == pane ? "AfterTakeInkBrush" : "AfterTakeSubBrush");
            return tab;
        }
        var tabs = Across(0, (Tab(Pane.Marks, T("마커 %lld", marks?.Count ?? 0)), -1),
            (Tab(Pane.Checkup, T("곡 점검")), -1), (Tab(Pane.Master, T("완성본")), -1),
            (Named(QuietButton("?", () => StartTour(false, true)), T("사용법"), "ReplaySong"), 34));
        layout.Children.Add(tabs);
        var scroll = new ScrollViewer { Content = panel, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        Grid.SetRow(scroll, 1);
        layout.Children.Add(scroll);
        Grid.SetRow(sticky, 2);
        layout.Children.Add(sticky);
        if (_pane == Pane.Master) MasterPane(panel);
        else if (_pane == Pane.Checkup) CheckupPane(panel);
        else
        {
            var selected = marks?.OfType<JsonObject>().FirstOrDefault(m => m["id"]?.GetValue<string>() == _selectedMark);
            if (selected == null) MarkList(panel, marks);
            else MarkerDetails(panel, selected, sticky);
            panel.Children.Add(Row(6, Button(T("되돌리기"), () => ChangeSong(() => _core.Undo())),
                Button(T("다시 실행"), () => ChangeSong(() => _core.Redo()))));
        }
        return layout;
    }

    private void MasterPane(StackPanel panel)
    {
        panel.Children.Add(Label(T("완성본"), 18, true));
        panel.Children.Add(PrimaryButton(T("완성본 만들기"), () => _ = Safe(() => MasterAsync(false))));
        panel.Children.Add(Button("완성본 저장…", () => MasterAsync(true)));
        panel.Children.Add(Button("발매 전 점검표", ShowChecklistAsync));
        panel.Children.Add(Button("폴더 열기", OpenOutputFolderAsync));
        if (_state?["master"]?["loaded"]?.GetValue<bool>() == true)
            panel.Children.Add(Button("완성본 듣기", () => ChangeSong(() => _core.ListenMaster())));
        if (_state?["codec"] is JsonArray { Count: > 0 } codecs)
        {
            panel.Children.Add(Label(T("스트리밍 코덱 미리듣기"), 15, true));
            foreach (var codec in codecs)
                if (codec?["ready"]?.GetValue<bool>() == true && codec["preset"]?.GetValue<string>() is string preset)
                    panel.Children.Add(Button(Strings.Render(codec["name"]) ?? preset, () => ChangeSong(() => _core.ListenCodec(preset))));
        }
    }

    private async Task CheckupAsync()
    {
        _pane = Pane.Checkup;
        var job = _core.Command(new { type = "RunCheckup" });
        _jobs.Track(EngineJobs.JobOf(job) ?? _jobs.Job);
        await RefreshStateAsync();
        Guide(ContextualGuide.CheckupTab);
    }

    private void CheckupPane(StackPanel panel)
    {
        bool running = _state?["checkup"]?["running"]?.GetValue<bool>() == true;
        var run = PrimaryButton(T(running ? "곡 점검 중…" : "곡 점검 시작"), () => _ = Safe(CheckupAsync));
        run.IsEnabled = !running;
        panel.Children.Add(run);
        if (_state?["checkup"]?["findings"] is not JsonArray findings) return;
        foreach (var item in findings.OfType<JsonObject>())
        {
            if (item["id"]?.GetValue<string>() is not string id || item["dismissed"]?.GetValue<bool>() == true) continue;
            var actions = Row(4);
            if (item["start"]?.GetValue<double>() is double start)
            {
                double end = item["end"]?.GetValue<double>() ?? start;
                actions.Children.Add(Button("들어 보기", () => ChangeSong(() => _core.ListenAt(start, end))));
                actions.Children.Add(Button(item["fixable"]?.GetValue<bool>() == true ? "수정본 만들기" : "마커로 남기기",
                    () => ChangeSong(() => _selectedMark = _core.EasyAccept(id))));
            }
            actions.Children.Add(QuietButton(T("괜찮아요"), () => _ = Safe(() => ChangeSong(() => _core.DismissFinding(id)))));
            panel.Children.Add(StudioCard(Column(5, Label(Strings.Render(item["easy_title"]) ?? Strings.Render(item["title"]) ?? id, 14, true),
                Label(Strings.Render(item["easy_detail"]) ?? Strings.Render(item["detail"]) ?? ""), Horizontal(actions)), 10));
        }
        if (_state?["checkup"]?["dismissed"]?.GetValue<int>() > 0)
            panel.Children.Add(Button("제외한 항목 다시 보기", () => ChangeSong(() => _core.ResetDismissedFindings())));
    }

    private void MarkList(StackPanel panel, JsonArray? marks)
    {
        int projectGen = _projectVersion;
        if (marks is not { Count: > 0 })
        {
            panel.Children.Add(StudioCard(Column(12, Label(T("파형에서 거슬리는 부분을 끌어 표시하세요."), 15, true),
                Button(T("곡 점검 시작"), CheckupAsync))));
        }
        var listActions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        int choices = _state?["counts"]?["to_choose"]?.GetValue<int>() ?? 0;
        if (choices > 0)
            listActions.Children.Add(Button(T("선택 필요 %lld", choices), () => ChangeSong(() => _selectedMark = _core.OpenNextToChoose())));
        listActions.Children.Add(Button("+ " + Ui.T("마커 추가", "마커 추가"), async () => { _selectedMark = _core.AddMark(); await RefreshStateAsync(); }));
        panel.Children.Add(listActions);

        if (marks is not null)
        {
            foreach (JsonNode? node in marks)
            {
                if (node is not JsonObject mark || mark["id"]?.GetValue<string>() is not string id) continue;
                string label = $"{Ui.Time(mark["start"]?.GetValue<double>() ?? 0)}  {Strings.Render(mark["place"]) ?? Strings.Render(mark["name"]) ?? Ui.T("마커", "마커")}";
                var marker = Button(label, async () =>
                {
                    string? next = await _core.SelectMarkAsync(id);
                    if (_projectVersion != projectGen) return;
                    _selectedMark = next;
                    await RefreshStateAsync();
                });
                marker.HorizontalAlignment = HorizontalAlignment.Stretch;
                marker.HorizontalContentAlignment = HorizontalAlignment.Left;
                marker.MinHeight = 42;
                panel.Children.Add(marker);
            }
        }

    }

    private string? HeardFix()
    {
        if (_state?["audio"]?["hearing_removed"]?.GetValue<bool>() == true ||
            !_core.TrySnapshot(out var snap) || snap.ActiveSlot == 0) return null;
        return (_state?["open_mark"]?["rows"] as JsonArray)?.OfType<JsonObject>()
            .SelectMany(r => (r["members"] as JsonArray)?.OfType<JsonObject>() ?? [])
            .FirstOrDefault(f => f["loaded"]?.GetValue<bool>() == true && f["slot"]?.GetValue<int>() == snap.ActiveSlot)?["id"]?.GetValue<string>();
    }

    private Border DecisionBar(string markId, string? chosen)
    {
        string? heard = HeardFix();
        void Decide(Action decide)
        {
            if (markId == _selectedMark && heard == HeardFix()) _ = Safe(() => ChangeSong(decide));
        }
        var choose = PrimaryButton(T(heard != null && heard == chosen ? "선택됨" : "이걸로 선택"),
            () => Decide(() => _core.Choose(heard!, markId)));
        var keep = OutlineButton(T("원본 유지"), () => Decide(() => _core.KeepOriginal(markId)));
        var archive = QuietButton(T("보관"), () => Decide(() => _core.Archive([heard!])));
        choose.IsEnabled = archive.IsEnabled = heard != null && heard != chosen;
        keep.IsEnabled = chosen != "original";
        foreach (var b in new[] { choose, keep, archive })
        {
            b.Padding = new Thickness(4, 4, 4, 5);
            b.HorizontalAlignment = HorizontalAlignment.Stretch;
            b.FontSize = 12;
        }
        return StudioBar(Across(5, (choose, -1), (keep, -1), (archive, 68)), 56);
    }

    private void MarkerDetails(StackPanel panel, JsonObject selected, Border sticky)
    {
        int projectGen = _projectVersion;
        string markId = _selectedMark!;
        string? chosenId = selected["chosen"]?.GetValue<string>();
        JsonObject? openMark = _state?["open_mark"] as JsonObject;
        bool isOutside = selected["easy_outside"] is not null;

        var back = QuietButton("‹ " + T("마커 목록"), () => _ = Safe(() => ChangeSong(() =>
        {
            _core.CloseMark();
            _soundPickerMarkId = null;
            _showManualTools = false;
        })));
        panel.Children.Add(Across(8, (back, 0), (Label(Strings.Render(selected["place"]) ?? T("마커"), 15, true), -1)));
        sticky.Child = DecisionBar(markId, chosenId);
        if (selected["band"] is JsonArray { Count: 2 } band)
        {
            string hz = $"{band[0]!.GetValue<double>():0}–{band[1]!.GetValue<double>():0} Hz";
            panel.Children.Add(Row(8, PillBadge(hz), Button("대역만", () => ChangeSong(_core.ToggleBandSolo)),
                Button("×", () => ChangeSong(() => _core.ClearBand(markId)))));
        }

        if (isOutside)
            panel.Children.Add(Button(Ui.T("직접 다시 부르기…", "직접 다시 부르기…"), () => ShowVocalRetakeAsync(markId, selected)));

        JsonArray? fixRows = openMark?["rows"] as JsonArray;
        bool hasFixes = fixRows is not null && fixRows.Any(r => (r?["members"] as JsonArray)?.Count > 0);
        JsonArray? cardsArray = openMark?["cards"] as JsonArray;
        bool hasActiveCards = cardsArray is not null && cardsArray.Any(c => c?["active"]?.GetValue<bool>() == true);
        bool showSoundPicker = (!hasFixes && !hasActiveCards) || _soundPickerMarkId == markId;
        string strengthState = openMark?["strength_state"]?.GetValue<string>() ?? "none";
        string currentAmount = selected["amount"]?.GetValue<string>() ?? "normal";

        if (showSoundPicker && _state?["easy_sounds"] is JsonArray sounds)
        {
            foreach (JsonNode? soundNode in sounds)
            {
                if (soundNode is not JsonObject soundInfo || soundInfo["raw"]?.GetValue<string>() is not string sound) continue;
                string title = Strings.Render(soundInfo["label"]) ?? sound;
                panel.Children.Add(Button(title, async () =>
                {
                    _core.EasyFix(markId, sound);
                    _soundPickerMarkId = null;
                    await RefreshStateAsync();
                }));
            }
        }
        else if (strengthState != "custom")
        {
            panel.Children.Add(Button(Ui.T("소리로 다시 고르기…", "소리로 다시 고르기…"), async () =>
            {
                _soundPickerMarkId = markId;
                ShowWorkbench();
                await Task.CompletedTask;
            }));
        }

        if (strengthState == "preset")
        {
            var level = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
            foreach ((string code, string title) in new[]
            {
                ("soft", Ui.T("약하게", "약하게")),
                ("normal", Ui.T("알맞게", "알맞게")),
                ("hard", Ui.T("세게", "세게")),
            })
            {
                string prefix = currentAmount == code ? "✓ " : "";
                level.Children.Add(Button(prefix + title, async () =>
                {
                    _core.SetEasyLevel(markId, code);
                    await RefreshStateAsync();
                }));
            }
            panel.Children.Add(Horizontal(level));
        }
        else if (strengthState == "custom")
        {
            panel.Children.Add(new TextBlock
            {
                Text = Ui.T("직접 설정됨", "직접 설정됨"),
                Foreground = Ui.Brush("AfterTakeSubBrush"),
                FontSize = 12,
            });
            if (!showSoundPicker)
            {
                panel.Children.Add(Button(Ui.T("소리로 다시 고르기…", "소리로 다시 고르기…"), async () =>
                {
                    _soundPickerMarkId = markId;
                    ShowWorkbench();
                    await Task.CompletedTask;
                }));
            }
        }

        if (fixRows is not null)
        {
            foreach (JsonNode? rowNode in fixRows)
            {
                if (rowNode?["members"] is not JsonArray members) continue;
                foreach (JsonNode? fixNode in members)
                {
                    if (fixNode is not JsonObject fix) continue;
                    string? candidate = fix["id"]?.GetValue<string>();
                    if (candidate is null) continue;
                    int? keyNum = fix["key"]?.GetValue<int>() ?? fix["number"]?.GetValue<int>();
                    string prefix = keyNum is int n ? $"{n} · " : "";
                    string label = $"{prefix}{Strings.Render(fix["title"]) ?? Strings.Render(fix["label"]) ?? candidate}";
                    var listen = Button(label, async () =>
                    {
                        // Listening never auto-chooses a fix.
                        await _core.ListenToAsync(candidate, markId);
                        if (_projectVersion != projectGen) return;
                        await RefreshStateAsync();
                    });
                    listen.HorizontalAlignment = HorizontalAlignment.Stretch;
                    if (chosenId == candidate) listen.Content = "✓ " + label;
                    if (candidate == HeardFix()) listen.Background = Ui.Brush("AfterTakeSelectedBrush");
                    panel.Children.Add(listen);
                }
            }
        }

        panel.Children.Add(QuietButton(T("차이 듣기"), () => _ = Safe(() => ChangeSong(() => _core.ToggleRemoved()))));

        if (openMark?["archived"] is JsonArray archived && archived.Count > 0)
        {
            string countText = Strings.Has("보관한 수정본 %lld개")
                ? Strings.T("보관한 수정본 %lld개", (long)archived.Count)
                : $"보관한 수정본 {archived.Count}개";
            panel.Children.Add(new TextBlock { Text = countText, FontSize = 12, Foreground = Ui.Brush("AfterTakeSubBrush"), Margin = new Thickness(0, 4, 0, 0) });
            foreach (JsonNode? archNode in archived)
            {
                if (archNode is not JsonObject arch || arch["id"]?.GetValue<string>() is not string archId) continue;
                string archLabel = Strings.Render(arch["title"]) ?? Strings.Render(arch["label"]) ?? archId;
                var archRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
                archRow.Children.Add(new TextBlock { Text = archLabel, VerticalAlignment = VerticalAlignment.Center, Foreground = Ui.Brush("AfterTakeSubBrush"), MaxWidth = 210, TextTrimming = TextTrimming.CharacterEllipsis });
                archRow.Children.Add(Button(Ui.T("꺼내기", "꺼내기"), async () =>
                {
                    _core.Unarchive(new[] { archId });
                    await RefreshStateAsync();
                }));
                panel.Children.Add(archRow);
            }
        }

        bool manualOpen = _showManualTools;
        panel.Children.Add(Button((manualOpen ? "▾ " : "▸ ") + Ui.T("직접 수정", "직접 수정"), async () =>
        {
            _showManualTools = !_showManualTools;
            ShowWorkbench();
            await Task.CompletedTask;
        }));

        if (manualOpen)
        {
            if (!isOutside)
                panel.Children.Add(Button(Ui.T("직접 다시 부르기…", "직접 다시 부르기…"), () => ShowVocalRetakeAsync(markId, selected)));

            var kind = new ComboBox { ItemsSource = new[] { "noise", "beat", "melody", "ending", "other" }, SelectedItem = selected["kind"]?.GetValue<string>() ?? "noise" };
            kind.SelectionChanged += (_, _) =>
            {
                if (_projectVersion != projectGen) return;
                if (kind.SelectedItem is string v) _core.SetKind(markId, v);
            };
            panel.Children.Add(kind);
            var note = new TextBox { Text = Strings.Render(selected["note"]) ?? "", PlaceholderText = T("메모") };
            note.LostFocus += (_, _) =>
            {
                if (_projectVersion != projectGen) return;
                _core.SetNote(markId, note.Text);
            };
            panel.Children.Add(note);

            var nudge = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
            nudge.Children.Add(Button("←", async () => { _core.EasyNudge(markId, true); await RefreshStateAsync(); }));
            nudge.Children.Add(Button("→", async () => { _core.EasyNudge(markId, false); await RefreshStateAsync(); }));
            panel.Children.Add(Row(8, Label(T("마커 위치 미세 이동")), nudge));

            if (cardsArray is not null)
            {
                foreach (JsonNode? cardNode in cardsArray)
                {
                    if (cardNode is not JsonObject existing || existing["kind"]?.GetValue<string>() is not string cardKind) continue;
                    bool turnOn = existing["on"]?.GetValue<bool>() != true;
                    string cardLabel = Strings.Render(existing["label"]) ?? cardKind;
                    double? amount = existing["amount"]?.GetValue<double>();
                    double? cents = existing["cents"]?.GetValue<double>();
                    double? shiftMs = existing["shift_ms"]?.GetValue<double>();
                    bool? formant = existing["formant"]?.GetValue<bool>();
                    panel.Children.Add(Button((turnOn ? "" : "✓ ") + cardLabel, async () =>
                    {
                        _core.SetCard(markId, cardKind, on: turnOn, amount: amount, cents: cents, shiftMs: shiftMs, formant: formant);
                        await RefreshStateAsync();
                    }));
                }
            }

            JsonObject? pitchCard = cardsArray?.OfType<JsonObject>().FirstOrDefault(c => c["kind"]?.GetValue<string>() == "pitch");
            panel.Children.Add(new TextBlock { Text = T("음정/박자"), FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, Margin = new Thickness(0, 6, 0, 0) });
            var centsBox = new NumberBox
            {
                Header = T("음정") + " (¢)",
                Minimum = -200,
                Maximum = 200,
                SmallChange = 5,
                Width = 120,
                SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact,
                Value = pitchCard?["cents"]?.GetValue<double>() ?? 0,
            };
            var shiftBox = new NumberBox
            {
                Header = T("박자") + " (ms)",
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
            var formantCheck = new CheckBox { Content = T("목소리 톤 유지 (포먼트)"), IsChecked = pitchCard?["formant"]?.GetValue<bool>() ?? true };
            panel.Children.Add(formantCheck);
            panel.Children.Add(Button("적용하기", async () =>
            {
                double cents = double.IsNaN(centsBox.Value) ? 0 : Math.Clamp(centsBox.Value, -200, 200);
                double shiftMs = double.IsNaN(shiftBox.Value) ? 0 : Math.Clamp(shiftBox.Value, -120, 120);
                _core.SetCard(markId, "pitch", on: true, cents: cents, shiftMs: shiftMs, formant: formantCheck.IsChecked == true);
                await RefreshStateAsync();
            }));

            string? harmonics = openMark?["harmonics"]?.GetValue<string>();
            bool partialsAvailable = openMark?["partials_available"]?.GetValue<bool>() == true;
            var harmRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
            harmRow.Children.Add(Button((harmonics is null ? "✓ " : "") + T("전체 대역 재생"), async () => { _core.SetHarmonics(markId, null); await RefreshStateAsync(); }));
            var partialsBtn = Button((harmonics == "partials" ? "✓ " : "") + T("배음만"), async () => { _core.SetHarmonics(markId, "partials"); await RefreshStateAsync(); });
            partialsBtn.IsEnabled = partialsAvailable || harmonics == "partials";
            harmRow.Children.Add(partialsBtn);
            harmRow.Children.Add(Button((harmonics == "gaps" ? "✓ " : "") + T("배음 사이"), async () => { _core.SetHarmonics(markId, "gaps"); await RefreshStateAsync(); }));
            panel.Children.Add(Horizontal(harmRow));

            JsonObject? attCard = cardsArray?.OfType<JsonObject>().FirstOrDefault(c => c["kind"]?.GetValue<string>() == "attenuate");
            string currentRef = attCard?["ref"]?.GetValue<string>() ?? "near";
            var refRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
            refRow.Children.Add(Button((currentRef == "near" ? "✓ " : "") + T("앞뒤"), async () => { _core.SetCardReference(markId, "near"); await RefreshStateAsync(); }));
            refRow.Children.Add(Button((currentRef == "repeat" ? "✓ " : "") + T("다른 반복"), async () => { _core.SetCardReference(markId, "repeat"); await RefreshStateAsync(); }));
            bool searchingDonors = openMark?["searching_donors"]?.GetValue<bool>() == true;
            var donorsBtn = Button(searchingDonors ? "다른 반복 찾는 중…" : "다른 반복 찾기", async () => { _core.FindDonors(markId); await RefreshStateAsync(); });
            donorsBtn.IsEnabled = !searchingDonors;
            refRow.Children.Add(donorsBtn);
            panel.Children.Add(Horizontal(refRow));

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
                    string dLabel = Strings.Render(dn["label"]) ?? Ui.Time(dStart);
                    if (dn["flagged"]?.GetValue<bool>() == true) dLabel += " ⚠";
                    panel.Children.Add(new TextBlock { Text = active ? $"✓ {dLabel}" : dLabel, FontSize = 12, Foreground = Ui.Brush("AfterTakeSubBrush") });
                    var dRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
                    dRow.Children.Add(Button(dn["hearing"]?.GetValue<bool>() == true ? "재생 중" : "듣기", async () => { _core.ListenAt(dStart, dEnd); await RefreshStateAsync(); }));
                    dRow.Children.Add(Button("기준으로", async () => { _core.UseDonor(markId, dId); await RefreshStateAsync(); }));
                    panel.Children.Add(Horizontal(dRow));
                }
            }

            bool searchingSimilar = openMark?["searching_similar"]?.GetValue<bool>() == true;
            bool canFindSimilar = openMark?["can_find_similar"]?.GetValue<bool>() == true;
            var findSimilarButton = Button(searchingSimilar ? "비슷한 곳 찾는 중…" : "비슷한 곳 찾기", async () => { _core.FindSimilar(markId); await RefreshStateAsync(); });
            findSimilarButton.IsEnabled = !searchingSimilar && canFindSimilar;
            panel.Children.Add(findSimilarButton);
            if (openMark?["similar_search"]?["suggestions"] is JsonArray simRows && simRows.Count > 0)
            {
                var simActions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
                simActions.Children.Add(Button("모두 마커 추가", async () => { _core.AcceptAllSuggestions(markId); await RefreshStateAsync(); }));
                if (_state?["can_undo_accept_all"]?.GetValue<bool>() == true)
                    simActions.Children.Add(Button(Ui.T("되돌리기", "되돌리기"), async () => { _core.UndoAcceptAll(); await RefreshStateAsync(); }));
                panel.Children.Add(Horizontal(simActions));
                foreach (JsonNode? sNode in simRows)
                {
                    if (sNode is not JsonObject sg || sg["id"]?.GetValue<string>() is not string sgId) continue;
                    double sStart = sg["start"]?.GetValue<double>() ?? 0, sEnd = sg["end"]?.GetValue<double>() ?? sStart;
                    string place = Strings.Render(sg["place"]) ?? Ui.Time(sStart);
                    panel.Children.Add(new TextBlock { Text = $"{place} ({Ui.Time(sStart)})", FontSize = 12, Foreground = Ui.Brush("AfterTakeSubBrush") });
                    var sgRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
                    sgRow.Children.Add(Button(sg["hearing"]?.GetValue<bool>() == true ? "재생 중" : "듣기", async () => { _core.ListenAt(sStart, sEnd); await RefreshStateAsync(); }));
                    sgRow.Children.Add(Button(Ui.T("마커 추가", "마커 추가"), async () => { _core.AcceptSuggestion(markId, sgId); await RefreshStateAsync(); }));
                    sgRow.Children.Add(Button("제외", async () => { _core.DismissSuggestion(sgId); await RefreshStateAsync(); }));
                    panel.Children.Add(Horizontal(sgRow));
                }
            }
            else if (_state?["can_undo_accept_all"]?.GetValue<bool>() == true)
            {
                panel.Children.Add(Button("되돌리기", async () => { _core.UndoAcceptAll(); await RefreshStateAsync(); }));
            }

            panel.Children.Add(Button("이펙트 초기화", async () => { _core.ResetCards(markId); await RefreshStateAsync(); }));
            panel.Children.Add(Button("요청문 복사", async () => await CopyRequestAsync(markId)));
            var deleteRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
            deleteRow.Children.Add(Button("마커 삭제", async () => { _core.DeleteMark(markId); await RefreshStateAsync(); }));
            deleteRow.Children.Add(Button("되돌리기", async () => { _core.UndoDelete(); await RefreshStateAsync(); }));
            panel.Children.Add(deleteRow);
        }
    }
}
