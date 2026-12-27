// SaveSongDialog.cs: clean save/export dialog matching Mac v0.2.0 SaveSongSheet.

using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using AfterTake.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Storage.Pickers;
using WinRT.Interop;
using static AfterTake.Core.Strings;
using static AfterTake.StudioUi;

namespace AfterTake;

internal sealed record SaveSongOutcome(
    bool SaveToFolder,
    bool PreviewInApp,
    string? Destination,
    bool AllowStale,
    JsonObject InitialSettings,
    JsonObject ApprovedSettings,
    bool SettingsEdited,
    IReadOnlyList<JsonObject>? ApprovedStaleMarks = null,
    IReadOnlyList<JsonObject>? ApprovedChoices = null);

internal static class SaveSongDialog
{
    public static async Task<SaveSongOutcome?> ShowAsync(IWorkbench host, JsonObject state)
    {
        var marks = (state["marks"] as JsonArray)?.OfType<JsonObject>().ToArray() ?? [];
        int chosenCount = marks.Count(m => m["chosen"]?.GetValue<string>() is { Length: > 0 } c && c != "original");
        string missingNums = string.Join(", ", (state["missing_chosen_marks"] as JsonArray ?? []).Select(n => n!.GetValue<int>()));
        string staleNums = string.Join(", ", (state["stale_chosen_marks"] as JsonArray ?? []).Select(n => n!.GetValue<int>()));
        var approvedStaleItems = ExtractStaleIdentities(state);
        var approvedChoices = ExtractChosenFixes(state);
        string unchosenNums = string.Join(", ", marks.Where(m => m["state"]?.GetValue<string>() == "fixes").Select(m => m["number"]?.GetValue<int>()));
        string songTitle = Strings.Render(state["project"]?["title"]) ?? "AfterTake";

        var draft = (state["master_settings"] as JsonObject)?.DeepClone().AsObject() ?? new JsonObject
        {
            ["loudness"] = true,
            ["target"] = -14.0,
            ["ceiling"] = -1.0,
            ["loudness_mode"] = "gain",
            ["lra"] = 11.0,
            ["denoise"] = false,
            ["soften"] = false,
            ["polish"] = false,
        };
        var initialSettings = (JsonObject)draft.DeepClone();
        bool originalDiffers = false;

        string defaultFolder = Environment.GetFolderPath(Environment.SpecialFolder.MyMusic);
        if (string.IsNullOrWhiteSpace(defaultFolder) || !Directory.Exists(defaultFolder))
            defaultFolder = Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments);
        if (string.IsNullOrWhiteSpace(defaultFolder) || !Directory.Exists(defaultFolder))
            defaultFolder = UserFolders.Roaming;
        string selectedFolder = defaultFolder;

        bool allowStale = false;
        bool missingBlocked = missingNums.Length > 0;
        bool staleBlocked = staleNums.Length > 0;

        var checklistHost = new Border { Visibility = Visibility.Collapsed };
        bool checklistLoading = false;
        Button? checklistBtn = null;
        checklistBtn = OutlineButton(T("발매 전 점검표…"));
        checklistBtn.Click += async (_, _) =>
        {
            if (checklistHost.Visibility == Visibility.Visible)
            {
                checklistHost.Visibility = Visibility.Collapsed;
                return;
            }
            if (checklistLoading) return;
            checklistLoading = true;
            if (checklistBtn is not null) checklistBtn.IsEnabled = false;
            try
            {
                JsonObject sheet = await Task.Run(() => host.Core.ReleaseChecklist());
                var rows = new StackPanel { Spacing = 6 };
                foreach (JsonNode? row in sheet["rows"]?.AsArray() ?? [])
                {
                    rows.Children.Add(Label($"{Strings.Render(row?["title"])} · {Strings.Render(row?["state_label"] ?? row?["state"])}", 12, true));
                    if (Strings.Render(row?["detail"]) is string detail)
                        rows.Children.Add(Label(detail, 11.5, color: "AfterTakeSubBrush"));
                    if (Strings.Render(row?["caution"]) is string caution)
                        rows.Children.Add(Label(caution, 11.5, color: "AfterTakeAccentTextBrush"));
                }
                checklistHost.Child = StudioCard(rows, 10);
                checklistHost.Visibility = Visibility.Visible;
            }
            catch (Exception ex)
            {
                checklistHost.Child = StudioCard(Label(EngineJobs.ErrorMessage(ex), 11.5, color: "AfterTakeAccentTextBrush"), 10);
                checklistHost.Visibility = Visibility.Visible;
            }
            finally
            {
                checklistLoading = false;
                if (checklistBtn is not null) checklistBtn.IsEnabled = true;
            }
        };
        var intro = Label(chosenCount > 0
            ? T("마커에서 고른 수정 %lld곳을 원곡과 자연스럽게 합친 뒤 새 파일로 저장해요. 원본 오디오는 바뀌지 않아요.", chosenCount)
            : T("원곡에 아래 전체 다듬기와 음량을 적용해 새 파일로 저장해요. 원본 오디오는 바뀌지 않아요."), 12.5, color: "AfterTakeSubBrush");
        checklistBtn.VerticalAlignment = VerticalAlignment.Top;
        var head = Across(12, (intro, -1), (checklistBtn, 0));

        var content = Column(12, head, checklistHost);

        if (missingBlocked)
        {
            content.Children.Add(StudioCard(Label(
                T("마커 %@의 수정본 파일이 없어요. 다시 만들거나 원본으로 대체해야 저장할 수 있어요.", missingNums),
                12, true, "AfterTakeAccentTextBrush"), 10));
        }

        ContentDialog? dialog = null;
        int chosen = 0;
        Button cancelBtn = OutlineButton(T("취소"), () => { chosen = 0; dialog?.Hide(); });
        Button previewBtn = OutlineButton(T("앱 안에서 먼저 들어보기"), () => { chosen = 2; dialog?.Hide(); });
        Button saveBtn = PrimaryButton(T("이 폴더에 저장"), () => { chosen = 1; dialog?.Hide(); });
        cancelBtn.MinHeight = previewBtn.MinHeight = saveBtn.MinHeight = 34;

        void RefreshButtons()
        {
            bool blocked = missingBlocked || (staleBlocked && !allowStale);
            saveBtn.IsEnabled = !blocked;
            previewBtn.IsEnabled = !blocked;
        }

        if (staleBlocked)
        {
            var allowCheck = new CheckBox
            {
                Content = Label(T("예전 위치/설정으로 만든 수정본 그대로 저장"), 12),
                IsChecked = false,
            };
            allowCheck.Checked += (_, _) => { allowStale = true; RefreshButtons(); };
            allowCheck.Unchecked += (_, _) => { allowStale = false; RefreshButtons(); };
            content.Children.Add(StudioCard(Column(8,
                Label(T("마커 %@의 위치나 설정이 바뀐 뒤 이펙트 수정본을 다시 만들지 않았어요. 지금 저장하면 예전 위치·설정의 소리가 들어가요. 다시 만들거나, 예전 수정본 그대로 저장한다고 골라야 저장할 수 있어요.", staleNums),
                    12, true, "AfterTakeAccentTextBrush"),
                allowCheck), 10));
        }

        if (unchosenNums.Length > 0)
        {
            content.Children.Add(Label(T("수정본을 아직 고르지 않은 마커(%@)는 원본 그대로 저장돼요.", unchosenNums), 12, color: "AfterTakeAccentTextBrush"));
        }

        // Loudness & polish card
        var hintText = Label("", 11.5, color: "AfterTakeSubBrush");
        int CurrentPreset()
        {
            if (draft["loudness"]?.GetValue<bool>() != true) return 2;
            double target = draft["target"]?.GetValue<double>() ?? -14.0;
            double ceiling = draft["ceiling"]?.GetValue<double>() ?? -1.0;
            string mode = draft["loudness_mode"]?.GetValue<string>() ?? "gain";
            if (mode == "gain" && Math.Abs(ceiling - (-1.0)) < 0.05)
            {
                if (Math.Abs(target - (-14.0)) < 0.05) return 0;
                if (Math.Abs(target - (-11.0)) < 0.05) return 1;
            }
            return 3;
        }
        void UpdateLoudnessHint()
        {
            hintText.Text = CurrentPreset() switch
            {
                0 => T("YouTube·Spotify·Apple Music에 알맞은 크기(-14 LUFS)로 맞춰요"),
                1 => T("소리를 조금 더 또렷하고 크게(-11 LUFS) 키워요"),
                2 => T("음량 크기는 건드리지 않고 원래 볼륨 그대로 저장해요"),
                _ => string.Create(CultureInfo.InvariantCulture, $"{draft["target"]?.GetValue<double>() ?? -14.0:0.0} LUFS · {draft["ceiling"]?.GetValue<double>() ?? -1.0:0.0} dBTP"),
            };
        }

        var presetHost = new Border();
        void RebuildPresets()
        {
            int idx = CurrentPreset();
            string[] items = idx == 3
                ? [T("음원 사이트 표준"), T("조금 크게"), T("원곡 크기 유지"), T("직접 설정됨")]
                : [T("음원 사이트 표준"), T("조금 크게"), T("원곡 크기 유지")];
            presetHost.Child = SegmentedControl(items, idx, chosen =>
            {
                switch (chosen)
                {
                    case 0:
                        draft["loudness"] = true;
                        draft["target"] = -14.0;
                        draft["ceiling"] = -1.0;
                        draft["loudness_mode"] = "gain";
                        break;
                    case 1:
                        draft["loudness"] = true;
                        draft["target"] = -11.0;
                        draft["ceiling"] = -1.0;
                        draft["loudness_mode"] = "gain";
                        break;
                    case 2:
                        draft["loudness"] = false;
                        break;
                    default:
                        return;
                }
                originalDiffers = true;
                UpdateLoudnessHint();
                RebuildPresets();
            });
        }
        UpdateLoudnessHint();
        RebuildPresets();

        CheckBox PolishBox(string field, string label)
        {
            var cb = new CheckBox { Content = T(label), IsChecked = draft[field]?.GetValue<bool>() == true };
            cb.Checked += (_, _) => { draft[field] = true; originalDiffers = true; };
            cb.Unchecked += (_, _) => { draft[field] = false; originalDiffers = true; };
            return cb;
        }
        content.Children.Add(StudioCard(Column(10,
            Label(T("음량 크기"), 12.5, true),
            Horizontal(presetHost),
            hintText,
            new Border { Height = 1, Background = Ui.Brush("AfterTakeHairlineBrush") },
            Column(4,
                PolishBox("denoise", "전체 배경 잡음 정리"),
                PolishBox("soften", "날카로운 고음 부드럽게"),
                PolishBox("polish", "차가운 쇠맛·기계음 다듬기"))), 12));

        // Format & destination folder card
        var folderTitle = Label(T("저장 위치: %@", Path.GetFileName(selectedFolder) is { Length: > 0 } n ? n : selectedFolder), 12, true);
        var folderPath = Label(selectedFolder, 11, color: "AfterTakeSubBrush");
        folderPath.TextWrapping = TextWrapping.NoWrap;
        var changeFolder = OutlineButton(T("폴더 바꾸기…"));
        changeFolder.Click += async (_, _) =>
        {
            var picker = new FolderPicker();
            picker.FileTypeFilter.Add("*");
            InitializeWithWindow.Initialize(picker, host.WindowHandle);
            if (await picker.PickSingleFolderAsync() is { Path.Length: > 0 } picked)
            {
                selectedFolder = picked.Path;
                folderTitle.Text = T("저장 위치: %@", Path.GetFileName(selectedFolder) is { Length: > 0 } fn ? fn : selectedFolder);
                folderPath.Text = selectedFolder;
            }
        };
        content.Children.Add(StudioCard(Column(10,
            Across(8, (Label(T("기본 파일: 고음질 WAV (24비트)"), 12.5, true), -1), (PillBadge(T("항상 저장")), 0)),
            new Border { Height = 1, Background = Ui.Brush("AfterTakeHairlineBrush") },
            Across(8, (Column(2, folderTitle, folderPath), -1), (changeFolder, 0)),
            Label(T("고른 폴더 안에 새 폴더(%@-날짜)를 만들어 오디오, 가사, 작업 기록을 함께 저장해요.", songTitle), 11.5, color: "AfterTakeSubBrush")), 12));

        var footer = new Border
        {
            BorderBrush = Ui.Brush("AfterTakeHairlineBrush"),
            BorderThickness = new Thickness(0, 1, 0, 0),
            Padding = new Thickness(0, 14, 0, 0),
            Margin = new Thickness(0, 12, 0, 0),
            Child = Across(8, (cancelBtn, 0), (new Border(), -1), (Row(8, previewBtn, saveBtn), 0)),
        };
        var outer = new Grid { MinWidth = 480 };
        outer.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        outer.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        var scroll = new ScrollViewer { Content = content, MaxHeight = 500, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        Grid.SetRow(scroll, 0);
        Grid.SetRow(footer, 1);
        outer.Children.Add(scroll);
        outer.Children.Add(footer);

        dialog = new ContentDialog
        {
            Title = T("고친 곡 저장하기"),
            Content = outer,
        };
        dialog.Resources["ContentDialogMaxWidth"] = 620.0;
        dialog.Opened += (_, _) => { if (saveBtn.IsEnabled) saveBtn.Focus(FocusState.Programmatic); };
        RefreshButtons();

        await host.ShowDialogAsync(dialog);
        IReadOnlyList<JsonObject>? approvedStale = allowStale ? approvedStaleItems : null;
        if (chosen == 1)
            return new SaveSongOutcome(true, false, selectedFolder, allowStale, initialSettings, draft, originalDiffers, approvedStale, approvedChoices);
        if (chosen == 2)
            return new SaveSongOutcome(false, true, null, allowStale, initialSettings, draft, originalDiffers, approvedStale, approvedChoices);
        return null;
    }

    internal static List<JsonObject> ExtractChosenFixes(JsonObject state)
    {
        var items = new List<JsonObject>();
        foreach (JsonObject entry in (state["chosen_fixes"] as JsonArray)?.OfType<JsonObject>() ?? [])
        {
            string? mid = entry["mark_id"]?.GetValue<string>();
            string? cid = entry["candidate_id"]?.GetValue<string>();
            if (string.IsNullOrEmpty(mid) || string.IsNullOrEmpty(cid)) continue;
            var obj = new JsonObject
            {
                ["mark_id"] = mid,
                ["candidate_id"] = cid,
            };
            if (entry["candidate_file"]?.GetValue<string>() is { } cfile)
                obj["candidate_file"] = cfile;
            else
                obj["candidate_file"] = null;
            items.Add(obj);
        }
        return items;
    }

    internal static List<JsonObject> ExtractStaleIdentities(JsonObject state)
    {
        var items = new List<JsonObject>();
        if (state["stale_chosen_items"] is JsonArray arr && arr.Count > 0)
        {
            foreach (JsonObject entry in arr.OfType<JsonObject>())
            {
                string? mid = entry["mark_id"]?.GetValue<string>();
                string? cid = entry["candidate_id"]?.GetValue<string>();
                string? cfile = entry["candidate_file"]?.GetValue<string>();
                if (!string.IsNullOrEmpty(mid) && !string.IsNullOrEmpty(cid) && !string.IsNullOrEmpty(cfile))
                {
                    items.Add(new JsonObject
                    {
                        ["mark_id"] = mid,
                        ["candidate_id"] = cid,
                        ["candidate_file"] = cfile,
                    });
                }
            }
            return items;
        }
        foreach (JsonObject mark in (state["marks"] as JsonArray)?.OfType<JsonObject>() ?? [])
        {
            if (mark["stale"]?.GetValue<bool>() != true) continue;
            string? mid = mark["id"]?.GetValue<string>();
            string? cid = mark["chosen"]?.GetValue<string>();
            string? cfile = (mark["fixes"] as JsonArray)?.OfType<JsonObject>()
                .FirstOrDefault(f => f["id"]?.GetValue<string>() == cid)?["file"]?.GetValue<string>();
            if (!string.IsNullOrEmpty(mid) && !string.IsNullOrEmpty(cid) && cid != "original" && !string.IsNullOrEmpty(cfile))
            {
                items.Add(new JsonObject
                {
                    ["mark_id"] = mid,
                    ["candidate_id"] = cid,
                    ["candidate_file"] = cfile,
                });
            }
        }
        return items;
    }
}
