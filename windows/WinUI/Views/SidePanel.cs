// SidePanel.cs: the song workbench's right side (the markers, and the open marker's fixes and tools).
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
        var panel = new StackPanel { Padding = new Thickness(16), Spacing = 9, Background = Ui.Brush("AfterTakeSurfaceBrush", 255, 255, 255) };
        var modes = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        modes.Children.Add(Button("쉽게 다듬기", async () => { _easy = true; _core.SetSongEasy(true); await RefreshStateAsync(); }));
        modes.Children.Add(Button("자세히 고치기", async () => { _easy = false; _core.SetSongEasy(false); await RefreshStateAsync(); }));
        panel.Children.Add(modes);
        panel.Children.Add(new TextBlock { Text = _easy ? "확인할 곳" : "마커", FontSize = 20, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });
        if (!_easy)
        {
            JsonObject? counts = _state?["counts"] as JsonObject;
            if (counts is not null) panel.Children.Add(new TextBlock { Text = counts.ToJsonString(), TextWrapping = TextWrapping.Wrap, Foreground = Ui.Brush("AfterTakeSubBrush", 105, 105, 110) });
            panel.Children.Add(Button("다음 고를 곳", async () => { _selectedMark = _core.OpenNextToChoose(); await RefreshStateAsync(); }));
            panel.Children.Add(Button("+ 마커 추가", async () => { _selectedMark = _core.AddMark(); await RefreshStateAsync(); }));
        }
        var marks = _state?["marks"] as JsonArray;
        if (marks is not null)
        {
            foreach (JsonNode? node in marks)
            {
                if (node is not JsonObject mark || mark["id"]?.GetValue<string>() is not string id) continue;
                string label = $"{Ui.Time(mark["start"]?.GetValue<double>() ?? 0)}  {Strings.Render(mark["place"]) ?? Strings.Render(mark["name"]) ?? "마커"}";
                panel.Children.Add(Button(label, async () => { _selectedMark = await _core.SelectMarkAsync(id); await RefreshStateAsync(); }));
            }
        }
        JsonArray? easyPlaces = _state?["easy_places"] as JsonArray;
        if (_easy && easyPlaces is not null)
        {
            foreach (JsonNode? place in easyPlaces)
            {
                if (place is not JsonObject item) continue;
                string? markId = item["mark_id"]?.GetValue<string>();
                string? findingId = item["finding_id"]?.GetValue<string>();
                string label = Strings.Render(item["label"]) ?? Strings.Render(item["title"]) ?? markId ?? findingId ?? "확인할 곳";
                panel.Children.Add(Button(label, async () =>
                {
                    if (markId is not null) { _selectedMark = markId; _core.EasyOpen(markId); }
                    else if (findingId is not null) _selectedMark = _core.EasyAccept(findingId);
                    await RefreshStateAsync();
                }));
            }
        }
        JsonObject? selected = marks?.OfType<JsonObject>().FirstOrDefault(m => m["id"]?.GetValue<string>() == _selectedMark);
        if (selected is not null)
        {
            panel.Children.Add(new Border { Height = 1, Background = Ui.Brush("AfterTakeHairlineBrush", 225, 225, 229), Margin = new Thickness(0, 4, 0, 4) });
            panel.Children.Add(new TextBlock { Text = Strings.Render(selected["place"]) ?? Strings.Render(selected["name"]) ?? "선택한 마커", FontSize = 17, TextWrapping = TextWrapping.Wrap });
            panel.Children.Add(Button(Ui.T("직접 다시 부르기…", "직접 다시 부르기…"), () => ShowVocalRetakeAsync(_selectedMark!, selected)));
            if (_easy)
            {
                if (_state?["easy_sounds"] is JsonArray sounds)
                    foreach (JsonNode? soundNode in sounds)
                    {
                        if (soundNode is not JsonObject soundInfo || soundInfo["raw"]?.GetValue<string>() is not string sound) continue;
                        string title = Strings.Render(soundInfo["label"]) ?? sound;
                        panel.Children.Add(Button(title, async () => { _core.EasyFix(_selectedMark!, sound); await RefreshStateAsync(); }));
                    }
                var level = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
                foreach ((string code, string title) in new[] { ("soft", "약하게"), ("normal", "보통"), ("hard", "강하게") })
                    level.Children.Add(Button(title, async () => { _core.SetEasyLevel(_selectedMark!, code); await RefreshStateAsync(); }));
                panel.Children.Add(level);
                panel.Children.Add(Button("A / B", async () => { _core.ToggleAB(); await Task.CompletedTask; }));
                panel.Children.Add(Button("차이 듣기", async () => { _core.ToggleRemoved(); await Task.CompletedTask; }));
                panel.Children.Add(Button("고치기 적용", async () => { string? candidate = _state?["open_mark"]?["card_candidate"]?.GetValue<string>(); _core.Choose(candidate, _selectedMark); await RefreshStateAsync(); }));
                panel.Children.Add(Button("원본 유지", async () => { _core.KeepOriginal(_selectedMark); await RefreshStateAsync(); }));
                var nudge = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
                nudge.Children.Add(Button("← 조금", async () => { _core.EasyNudge(_selectedMark!, true); await RefreshStateAsync(); }));
                nudge.Children.Add(Button("조금 →", async () => { _core.EasyNudge(_selectedMark!, false); await RefreshStateAsync(); })); panel.Children.Add(nudge);
                panel.Children.Add(Button("마커 삭제", async () => { _core.DeleteMark(_selectedMark!); await RefreshStateAsync(); }));
                panel.Children.Add(Button("삭제 취소", async () => { _core.UndoDelete(); await RefreshStateAsync(); }));
            }
            else
            {
                var kind = new ComboBox { ItemsSource = new[] { "noise", "beat", "melody", "ending", "other" }, SelectedItem = selected["kind"]?.GetValue<string>() ?? "noise" };
                kind.SelectionChanged += (_, _) => { if (kind.SelectedItem is string v) _core.SetKind(_selectedMark!, v); }; panel.Children.Add(kind);
                var note = new TextBox { Text = Strings.Render(selected["note"]) ?? "", PlaceholderText = "메모" };
                note.LostFocus += (_, _) => _core.SetNote(_selectedMark!, note.Text); panel.Children.Add(note);
                if (_state?["open_mark"]?["rows"] is JsonArray fixRows)
                {
                    int digit = 0;
                    foreach (JsonNode? rowNode in fixRows)
                    {
                        if (rowNode?["members"] is not JsonArray members) continue;
                        foreach (JsonNode? fixNode in members)
                        {
                            if (fixNode is not JsonObject fix) continue;
                            string? candidate = fix["id"]?.GetValue<string>();
                            if (candidate is null) continue;
                            string label = $"{digit % 10} · {Strings.Render(fix["title"]) ?? Strings.Render(fix["label"]) ?? candidate}";
                            var fixActions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 3 };
                            fixActions.Children.Add(Button(label, async () => { await _core.ListenToAsync(candidate, _selectedMark); _core.Choose(candidate, _selectedMark); await RefreshStateAsync(); }));
                            fixActions.Children.Add(Button("보관", async () => { _core.Archive(new[] { candidate }); await RefreshStateAsync(); }));
                            panel.Children.Add(fixActions); digit++;
                        }
                    }
                }
                panel.Children.Add(Button("A / B", async () => { _core.ToggleAB(); await Task.CompletedTask; }));
                panel.Children.Add(Button("원본 유지", async () => { _core.KeepOriginal(_selectedMark); await RefreshStateAsync(); }));
                foreach (string card in new[] { "declick", "tonal", "attenuate", "denoise", "deess", "deshimmer", "eq", "pitch" })
                {
                    JsonObject? existing = (_state?["open_mark"]?["cards"] as JsonArray)?.OfType<JsonObject>().FirstOrDefault(c => c["kind"]?.GetValue<string>() == card);
                    bool turnOn = existing?["on"]?.GetValue<bool>() != true;
                    panel.Children.Add(Button($"{card} 도구 · {(turnOn ? "켜기" : "끄기")}", async () =>
                    {
                        _core.SetCard(_selectedMark!, card, on: turnOn,
                            amount: existing?["amount"]?.GetValue<double>(), cents: existing?["cents"]?.GetValue<double>(),
                            shiftMs: existing?["shift_ms"]?.GetValue<double>(), formant: existing?["formant"]?.GetValue<bool>());
                        await RefreshStateAsync();
                    }));
                }
                JsonObject? pitchCard = (_state?["open_mark"]?["cards"] as JsonArray)?.OfType<JsonObject>().FirstOrDefault(c => c["kind"]?.GetValue<string>() == "pitch");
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
                    _core.SetCard(_selectedMark!, "pitch", on: true, cents: cents, shiftMs: shiftMs, formant: formantCheck.IsChecked == true);
                    await RefreshStateAsync();
                }));
                JsonObject? openMark = _state?["open_mark"] as JsonObject;
                string? harmonics = openMark?["harmonics"]?.GetValue<string>();
                bool partialsAvailable = openMark?["partials_available"]?.GetValue<bool>() == true;
                var harmRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
                harmRow.Children.Add(Button(harmonics is null ? "배음: 전체 (선택)" : "배음: 전체", async () => { _core.SetHarmonics(_selectedMark!, null); await RefreshStateAsync(); }));
                var partialsBtn = Button(harmonics == "partials" ? "배음만 (선택)" : "배음만", async () => { _core.SetHarmonics(_selectedMark!, "partials"); await RefreshStateAsync(); });
                partialsBtn.IsEnabled = partialsAvailable || harmonics == "partials";
                harmRow.Children.Add(partialsBtn);
                harmRow.Children.Add(Button(harmonics == "gaps" ? "배음 사이만 (선택)" : "배음 사이만", async () => { _core.SetHarmonics(_selectedMark!, "gaps"); await RefreshStateAsync(); }));
                panel.Children.Add(harmRow);

                JsonObject? attCard = (openMark?["cards"] as JsonArray)?.OfType<JsonObject>().FirstOrDefault(c => c["kind"]?.GetValue<string>() == "attenuate");
                string currentRef = attCard?["ref"]?.GetValue<string>() ?? "near";
                var refRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
                refRow.Children.Add(Button(currentRef == "near" ? "기준: 앞뒤 (선택)" : "기준: 앞뒤", async () => { _core.SetCardReference(_selectedMark!, "near"); await RefreshStateAsync(); }));
                refRow.Children.Add(Button(currentRef == "repeat" ? "다른 반복 (선택)" : "다른 반복", async () => { _core.SetCardReference(_selectedMark!, "repeat"); await RefreshStateAsync(); }));
                bool searchingDonors = openMark?["searching_donors"]?.GetValue<bool>() == true;
                var donorsBtn = Button(searchingDonors ? "다른 반복 찾는 중…" : "다른 반복 찾기", async () => { _core.FindDonors(_selectedMark!); await RefreshStateAsync(); });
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
                        panel.Children.Add(new TextBlock { Text = active ? $"[사용 중] {dLabel}" : dLabel, FontSize = 12, Foreground = Ui.Brush("AfterTakeSubBrush", 105, 105, 110) });
                        var dRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
                        dRow.Children.Add(Button(dn["hearing"]?.GetValue<bool>() == true ? "재생 중" : "듣기", async () => { _core.ListenAt(dStart, dEnd); await RefreshStateAsync(); }));
                        dRow.Children.Add(Button("기준으로", async () => { _core.UseDonor(_selectedMark!, dId); await RefreshStateAsync(); }));
                        panel.Children.Add(dRow);
                    }
                }

                bool searchingSimilar = openMark?["searching_similar"]?.GetValue<bool>() == true;
                bool canFindSimilar = openMark?["can_find_similar"]?.GetValue<bool>() == true;
                var findSimilarButton = Button(searchingSimilar ? "비슷한 곳 찾는 중…" : "비슷한 곳 찾기", async () => { _core.FindSimilar(_selectedMark!); await RefreshStateAsync(); });
                findSimilarButton.IsEnabled = !searchingSimilar && canFindSimilar;
                panel.Children.Add(findSimilarButton);
                if (openMark?["similar_search"]?["suggestions"] is JsonArray simRows && simRows.Count > 0)
                {
                    var simActions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
                    simActions.Children.Add(Button("모두 마커 추가", async () => { _core.AcceptAllSuggestions(_selectedMark!); await RefreshStateAsync(); }));
                    if (_state?["can_undo_accept_all"]?.GetValue<bool>() == true)
                        simActions.Children.Add(Button("되돌리기", async () => { _core.UndoAcceptAll(); await RefreshStateAsync(); }));
                    panel.Children.Add(simActions);
                    foreach (JsonNode? sNode in simRows)
                    {
                        if (sNode is not JsonObject sg || sg["id"]?.GetValue<string>() is not string sgId) continue;
                        double sStart = sg["start"]?.GetValue<double>() ?? 0, sEnd = sg["end"]?.GetValue<double>() ?? sStart;
                        string place = Strings.Render(sg["place"]) ?? Ui.Time(sStart);
                        panel.Children.Add(new TextBlock { Text = $"{place} ({Ui.Time(sStart)})", FontSize = 12, Foreground = Ui.Brush("AfterTakeSubBrush", 105, 105, 110) });
                        var sgRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
                        sgRow.Children.Add(Button(sg["hearing"]?.GetValue<bool>() == true ? "재생 중" : "듣기", async () => { _core.ListenAt(sStart, sEnd); await RefreshStateAsync(); }));
                        sgRow.Children.Add(Button("마커 추가", async () => { _core.AcceptSuggestion(_selectedMark!, sgId); await RefreshStateAsync(); }));
                        sgRow.Children.Add(Button("제외", async () => { _core.DismissSuggestion(sgId); await RefreshStateAsync(); }));
                        panel.Children.Add(sgRow);
                    }
                }
                else if (_state?["can_undo_accept_all"]?.GetValue<bool>() == true)
                {
                    panel.Children.Add(Button("모두 마커 추가 되돌리기", async () => { _core.UndoAcceptAll(); await RefreshStateAsync(); }));
                }

                panel.Children.Add(Button("도구 초기화", async () => { _core.ResetCards(_selectedMark!); await RefreshStateAsync(); }));
                panel.Children.Add(Button("AI에게 요청 · 복사", async () => await CopyRequestAsync(_selectedMark!)));
            }
        }
        panel.Children.Add(Button("실행 취소", async () => { _core.Undo(); await RefreshStateAsync(); }));
        if (!_easy) panel.Children.Add(Button("다시 실행", async () => { _core.Redo(); await RefreshStateAsync(); }));
        return new ScrollViewer { Content = panel, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, Background = Ui.Brush("AfterTakeSurfaceBrush", 255, 255, 255) };
    }
}
