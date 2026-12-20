// SidePanel.cs: the song workbench's unified right side (markers, inline findings, and the open marker's tools).
//
// A part of MainWindow: every button here changes the marker the window has open and reads the state again.

using System;
using System.Linq;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using AfterTake.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace AfterTake;

public sealed partial class MainWindow
{
    private FrameworkElement BuildSidePanel()
    {
        int projectGen = _projectVersion;
        var panel = new StackPanel { Padding = new Thickness(16), Spacing = 9, Background = Ui.Brush("AfterTakeSurfaceBrush") };
        panel.Children.Add(new TextBlock { Text = Ui.T("마커", "마커"), FontSize = 20, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });

        if (_state?["counts"] is JsonObject counts)
        {
            int toChoose = counts["to_choose"]?.GetValue<int>() ?? 0;
            int waiting = counts["waiting"]?.GetValue<int>() ?? 0;
            int done = counts["done"]?.GetValue<int>() ?? 0;
            panel.Children.Add(new TextBlock
            {
                Text = $"고를 곳 {toChoose} · 대기 {waiting} · 끝남 {done}",
                TextWrapping = TextWrapping.Wrap,
                Foreground = Ui.Brush("AfterTakeSubBrush"),
            });
        }

        var listActions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        listActions.Children.Add(Button(Ui.T("다음 고를 곳", "다음 고를 곳"), async () => { _selectedMark = _core.OpenNextToChoose(); await RefreshStateAsync(); }));
        listActions.Children.Add(Button("+ " + Ui.T("마커 추가", "마커 추가"), async () => { _selectedMark = _core.AddMark(); await RefreshStateAsync(); }));
        panel.Children.Add(listActions);

        var marks = _state?["marks"] as JsonArray;
        if (marks is not null)
        {
            foreach (JsonNode? node in marks)
            {
                if (node is not JsonObject mark || mark["id"]?.GetValue<string>() is not string id) continue;
                string label = $"{Ui.Time(mark["start"]?.GetValue<double>() ?? 0)}  {Strings.Render(mark["place"]) ?? Strings.Render(mark["name"]) ?? Ui.T("마커", "마커")}";
                panel.Children.Add(Button(label, async () =>
                {
                    string? next = await _core.SelectMarkAsync(id);
                    if (_projectVersion != projectGen) return;
                    _selectedMark = next;
                    await RefreshStateAsync();
                }));
            }
        }

        // Inline checkup findings that do not yet have a marker.
        if (_state?["easy_places"] is JsonArray easyPlaces)
        {
            bool headerAdded = false;
            foreach (JsonNode? place in easyPlaces)
            {
                if (place is not JsonObject item) continue;
                string? markId = item["mark_id"]?.GetValue<string>();
                string? findingId = item["finding_id"]?.GetValue<string>();
                if (markId is not null || findingId is null) continue;
                if (!headerAdded)
                {
                    panel.Children.Add(new Border { Height = 1, Background = Ui.Brush("AfterTakeHairlineBrush"), Margin = new Thickness(0, 4, 0, 2) });
                    headerAdded = true;
                }
                string label = Strings.Render(item["label"]) ?? Strings.Render(item["title"]) ?? findingId;
                var findingRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
                findingRow.Children.Add(new TextBlock
                {
                    Text = label,
                    TextWrapping = TextWrapping.Wrap,
                    VerticalAlignment = VerticalAlignment.Center,
                    Foreground = Ui.Brush("AfterTakeSubBrush"),
                    MaxWidth = 210,
                });
                findingRow.Children.Add(Button(Ui.T("고쳐 보기", "고쳐 보기"), async () =>
                {
                    _selectedMark = _core.EasyAccept(findingId);
                    await RefreshStateAsync();
                }));
                panel.Children.Add(findingRow);
            }
        }

        JsonObject? selected = marks?.OfType<JsonObject>().FirstOrDefault(m => m["id"]?.GetValue<string>() == _selectedMark);
        if (selected is not null)
        {
            string markId = _selectedMark!;
            string? chosenId = selected["chosen"]?.GetValue<string>();
            JsonObject? openMark = _state?["open_mark"] as JsonObject;
            bool isOutside = selected["easy_outside"] is not null;

            panel.Children.Add(new Border { Height = 1, Background = Ui.Brush("AfterTakeHairlineBrush"), Margin = new Thickness(0, 4, 0, 4) });
            var openHeader = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            openHeader.Children.Add(new TextBlock
            {
                Text = Strings.Render(selected["place"]) ?? Strings.Render(selected["name"]) ?? "선택한 마커",
                FontSize = 17,
                TextWrapping = TextWrapping.Wrap,
                VerticalAlignment = VerticalAlignment.Center,
                MaxWidth = 230,
            });
            openHeader.Children.Add(Button(Ui.T("닫기", "닫기"), async () =>
            {
                _core.CloseMark();
                _soundPickerMarkId = null;
                await RefreshStateAsync();
            }));
            panel.Children.Add(openHeader);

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
                panel.Children.Add(level);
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
                        bool isChosen = chosenId == candidate;
                        var fixActions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 3 };
                        fixActions.Children.Add(Button(label, async () =>
                        {
                            // Listening never auto-chooses a fix.
                            await _core.ListenToAsync(candidate, markId);
                            if (_projectVersion != projectGen) return;
                            await RefreshStateAsync();
                        }));
                        var chooseBtn = Button(isChosen ? "✓ 선택됨" : Ui.T("이걸로 선택", "이걸로 선택"), async () =>
                        {
                            _core.Choose(candidate, markId);
                            await RefreshStateAsync();
                        });
                        chooseBtn.IsEnabled = !isChosen;
                        fixActions.Children.Add(chooseBtn);
                        var archiveBtn = Button(Ui.T("보관", "보관"), async () =>
                        {
                            _core.Archive(new[] { candidate });
                            await RefreshStateAsync();
                        });
                        archiveBtn.IsEnabled = !isChosen;
                        fixActions.Children.Add(archiveBtn);
                        panel.Children.Add(fixActions);
                    }
                }
            }

            var compareRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
            compareRow.Children.Add(Button("A / B", async () => { _core.ToggleAB(); await Task.CompletedTask; }));
            compareRow.Children.Add(Button(Ui.T("차이 듣기", "차이 듣기"), async () => { _core.ToggleRemoved(); await Task.CompletedTask; }));
            compareRow.Children.Add(Button(Ui.T("원본 유지", "원본 유지"), async () => { _core.KeepOriginal(markId); await RefreshStateAsync(); }));
            panel.Children.Add(compareRow);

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

            bool manualOpen = _showManualTools || strengthState == "custom";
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
                var note = new TextBox { Text = Strings.Render(selected["note"]) ?? "", PlaceholderText = "메모" };
                note.LostFocus += (_, _) =>
                {
                    if (_projectVersion != projectGen) return;
                    _core.SetNote(markId, note.Text);
                };
                panel.Children.Add(note);

                var nudge = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
                nudge.Children.Add(Button("← 조금", async () => { _core.EasyNudge(markId, true); await RefreshStateAsync(); }));
                nudge.Children.Add(Button("조금 →", async () => { _core.EasyNudge(markId, false); await RefreshStateAsync(); }));
                panel.Children.Add(nudge);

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
                        panel.Children.Add(Button($"{cardLabel} · {(turnOn ? "켜기" : "끄기")}", async () =>
                        {
                            _core.SetCard(markId, cardKind, on: turnOn, amount: amount, cents: cents, shiftMs: shiftMs, formant: formant);
                            await RefreshStateAsync();
                        }));
                    }
                }

                JsonObject? pitchCard = cardsArray?.OfType<JsonObject>().FirstOrDefault(c => c["kind"]?.GetValue<string>() == "pitch");
                panel.Children.Add(new TextBlock { Text = "음정 / 박자 (보컬·단선율)", FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, Margin = new Thickness(0, 6, 0, 0) });
                var centsBox = new NumberBox
                {
                    Header = "음정 (센트)",
                    Minimum = -200,
                    Maximum = 200,
                    SmallChange = 5,
                    Width = 120,
                    SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact,
                    Value = pitchCard?["cents"]?.GetValue<double>() ?? 0,
                };
                var shiftBox = new NumberBox
                {
                    Header = "박자 이동 (ms)",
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
                var formantCheck = new CheckBox { Content = "음색 유지 (포먼트)", IsChecked = pitchCard?["formant"]?.GetValue<bool>() ?? true };
                panel.Children.Add(formantCheck);
                panel.Children.Add(Button("음정·박자 적용", async () =>
                {
                    double cents = double.IsNaN(centsBox.Value) ? 0 : Math.Clamp(centsBox.Value, -200, 200);
                    double shiftMs = double.IsNaN(shiftBox.Value) ? 0 : Math.Clamp(shiftBox.Value, -120, 120);
                    _core.SetCard(markId, "pitch", on: true, cents: cents, shiftMs: shiftMs, formant: formantCheck.IsChecked == true);
                    await RefreshStateAsync();
                }));

                string? harmonics = openMark?["harmonics"]?.GetValue<string>();
                bool partialsAvailable = openMark?["partials_available"]?.GetValue<bool>() == true;
                var harmRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
                harmRow.Children.Add(Button(harmonics is null ? "배음: 전체 (선택)" : "배음: 전체", async () => { _core.SetHarmonics(markId, null); await RefreshStateAsync(); }));
                var partialsBtn = Button(harmonics == "partials" ? "배음만 (선택)" : "배음만", async () => { _core.SetHarmonics(markId, "partials"); await RefreshStateAsync(); });
                partialsBtn.IsEnabled = partialsAvailable || harmonics == "partials";
                harmRow.Children.Add(partialsBtn);
                harmRow.Children.Add(Button(harmonics == "gaps" ? "배음 사이만 (선택)" : "배음 사이만", async () => { _core.SetHarmonics(markId, "gaps"); await RefreshStateAsync(); }));
                panel.Children.Add(harmRow);

                JsonObject? attCard = cardsArray?.OfType<JsonObject>().FirstOrDefault(c => c["kind"]?.GetValue<string>() == "attenuate");
                string currentRef = attCard?["ref"]?.GetValue<string>() ?? "near";
                var refRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
                refRow.Children.Add(Button(currentRef == "near" ? "기준: 앞뒤 (선택)" : "기준: 앞뒤", async () => { _core.SetCardReference(markId, "near"); await RefreshStateAsync(); }));
                refRow.Children.Add(Button(currentRef == "repeat" ? "다른 반복 (선택)" : "다른 반복", async () => { _core.SetCardReference(markId, "repeat"); await RefreshStateAsync(); }));
                bool searchingDonors = openMark?["searching_donors"]?.GetValue<bool>() == true;
                var donorsBtn = Button(searchingDonors ? "다른 반복 찾는 중…" : "다른 반복 찾기", async () => { _core.FindDonors(markId); await RefreshStateAsync(); });
                donorsBtn.IsEnabled = !searchingDonors;
                refRow.Children.Add(donorsBtn);
                panel.Children.Add(refRow);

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
                        if (dn["flagged"]?.GetValue<bool>() == true) dLabel += " (참고)";
                        panel.Children.Add(new TextBlock { Text = active ? $"[사용 중] {dLabel}" : dLabel, FontSize = 12, Foreground = Ui.Brush("AfterTakeSubBrush") });
                        var dRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
                        dRow.Children.Add(Button(dn["hearing"]?.GetValue<bool>() == true ? "재생 중" : "듣기", async () => { _core.ListenAt(dStart, dEnd); await RefreshStateAsync(); }));
                        dRow.Children.Add(Button("기준으로", async () => { _core.UseDonor(markId, dId); await RefreshStateAsync(); }));
                        panel.Children.Add(dRow);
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
                    panel.Children.Add(simActions);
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
                        panel.Children.Add(sgRow);
                    }
                }
                else if (_state?["can_undo_accept_all"]?.GetValue<bool>() == true)
                {
                    panel.Children.Add(Button("모두 마커 추가 되돌리기", async () => { _core.UndoAcceptAll(); await RefreshStateAsync(); }));
                }

                panel.Children.Add(Button("도구 초기화", async () => { _core.ResetCards(markId); await RefreshStateAsync(); }));
                panel.Children.Add(Button("AI에게 요청 · 복사", async () => await CopyRequestAsync(markId)));
                var deleteRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
                deleteRow.Children.Add(Button("마커 삭제", async () => { _core.DeleteMark(markId); await RefreshStateAsync(); }));
                deleteRow.Children.Add(Button("삭제 취소", async () => { _core.UndoDelete(); await RefreshStateAsync(); }));
                panel.Children.Add(deleteRow);
            }
        }

        var historyRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, Margin = new Thickness(0, 6, 0, 0) };
        historyRow.Children.Add(Button(Ui.T("되돌리기", "되돌리기"), async () => { _core.Undo(); await RefreshStateAsync(); }));
        historyRow.Children.Add(Button("다시 실행", async () => { _core.Redo(); await RefreshStateAsync(); }));
        panel.Children.Add(historyRow);
        return new ScrollViewer { Content = panel, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, Background = Ui.Brush("AfterTakeSurfaceBrush") };
    }
}
