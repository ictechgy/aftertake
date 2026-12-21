// StemsDialog.cs: 스템 분리 (on this computer) and 외부 스템 가져오기.

using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using AfterTake.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Storage.Pickers;
using WinRT.Interop;

namespace AfterTake;

/// <summary>The two ways a song gets its stems. A local split asks which model, then for the person's
/// agreement to that model's weights and dataset notice before the engine is started; an import takes
/// files, a folder or a ZIP from a DAW or another tool, with what the person says about their terms.</summary>
internal sealed class StemsDialog
{
    private readonly IWorkbench _host;
    private readonly AfterTakeCoreClient _core;
    private readonly FrameworkElement _root;
    private readonly EngineJobs _jobs;

    public StemsDialog(IWorkbench host)
    {
        _host = host;
        _core = host.Core;
        _root = host.Root;
        _jobs = host.Jobs;
    }

    public async Task SeparateAsync()
    {
        var panel = new StackPanel { Spacing = 10 };
        var mode = new ComboBox { ItemsSource = new[] { "vocals", "4stems" }, SelectedIndex = 0 };
        var quality = new ComboBox { ItemsSource = new[] { "fast", "precise" }, SelectedIndex = 0 };
        var fourModel = new ComboBox
        {
            ItemsSource = new[]
            {
                "SubRoformer 48k (고품질 · 207 MB)",
                "SCNet Base (빠름 · 13 MB)",
                "Kim + SCNet-large (하이브리드 · 509 MB)",
            },
            SelectedIndex = 0,
            IsEnabled = false,
        };
        var fourModelLabel = new TextBlock { Text = "4스템 모델", Visibility = Visibility.Collapsed };
        fourModel.Visibility = Visibility.Collapsed;
        mode.SelectionChanged += (_, _) =>
        {
            bool showFour = mode.SelectedIndex == 1;
            fourModel.IsEnabled = showFour;
            fourModel.Visibility = showFour ? Visibility.Visible : Visibility.Collapsed;
            fourModelLabel.Visibility = showFour ? Visibility.Visible : Visibility.Collapsed;
        };
        panel.Children.Add(new TextBlock { Text = "분리 방식" }); panel.Children.Add(mode);
        panel.Children.Add(new TextBlock { Text = "품질" }); panel.Children.Add(quality);
        panel.Children.Add(fourModelLabel); panel.Children.Add(fourModel);
        var choose = new ContentDialog { RequestedTheme = Ui.Theme, Title = "스템 분리", Content = panel, PrimaryButtonText = "계속", CloseButtonText = "취소", XamlRoot = _root.XamlRoot };
        if (await choose.ShowAsync() != ContentDialogResult.Primary) return;
        bool isFour = mode.SelectedIndex == 1;
        string? chosenModel = !isFour ? null : fourModel.SelectedIndex switch
        {
            0 => "subroformer",
            1 => "scnet",
            _ => "hybrid",
        };
        var notice = new StackPanel { Spacing = 8 };
        string consentLead = !isFour
            ? "로컬 보컬 분리(Kim MelBand RoFormer)는 MIT 가중치(2026-04-22 재라이선스)이지만 원저자가 MUSDB18·MoisesDB(비상업·연구용) 포함 학습을 밝혔습니다. 상업 발매 전 이용 조건을 확인하세요."
            : chosenModel switch
            {
                "subroformer" => "SubRoformer(arXiv:2611.08130 · 48 kHz 네이티브)는 MIT 가중치이지만, 학습 데이터에 MUSDB18-HQ 100곡과 내부 500곡이 포함되어 있습니다. 상업 발매 전 이용 조건을 확인하세요.",
                "scnet" => "SCNet Base ONNX는 MIT 가중치(starrytong/SCNet#35)이지만 MUSDB18-HQ(교육·비상업 데이터셋)로만 학습되었습니다. 상업 발매 전 이용 조건을 확인하세요.",
                _ => "4개 스템(Kim + SCNet-large)은 MIT 가중치이지만 학습 데이터에 연구용·비상업용 음원(MUSDB18·MoisesDB·MUSDB18-HQ)이 포함되어 있습니다. 상업 발매 전 이용 조건을 확인하세요.",
            };
        string downloadNote = !isFour
            ? "모델 가중치는 제3자 저장소(Hugging Face, 약 464 MB)에서 사용자 선택으로 %LOCALAPPDATA%\\AfterTake\\models\\에 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다."
            : chosenModel switch
            {
                "subroformer" => "모델 가중치는 제3자 저장소(Hugging Face, 약 207 MB)에서 사용자 선택으로 %LOCALAPPDATA%\\AfterTake\\models\\에 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다.",
                "scnet" => "모델 가중치는 제3자 저장소(Hugging Face, 약 13 MB)에서 사용자 선택으로 %LOCALAPPDATA%\\AfterTake\\models\\에 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다.",
                _ => "모델 가중치는 제3자 저장소(Hugging Face, 약 509 MB)에서 사용자 선택으로 %LOCALAPPDATA%\\AfterTake\\models\\에 내려받으며, 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다.",
            };
        notice.Children.Add(new TextBlock { Text = consentLead, TextWrapping = TextWrapping.Wrap });
        var check = new CheckBox { Content = "안내를 확인했고 계속합니다" };
        notice.Children.Add(check);
        notice.Children.Add(new TextBlock
        {
            Text = downloadNote,
            TextWrapping = TextWrapping.Wrap,
            Foreground = Ui.Brush("AfterTakeSubBrush"),
        });
        var links = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        if (!isFour)
        {
            links.Children.Add(new HyperlinkButton { Content = "Kim #18 (MIT)", NavigateUri = new Uri("https://huggingface.co/mlx-community/mel-roformer-kim-vocal-2-mlx"), Padding = new Thickness(0) });
            links.Children.Add(new HyperlinkButton { Content = "Kim #3 (데이터셋 공지)", NavigateUri = new Uri("https://github.com/KimberleyJensen/Mel-Band-Roformer-Vocal-Model/issues/3"), Padding = new Thickness(0) });
        }
        else if (chosenModel == "subroformer")
        {
            links.Children.Add(new HyperlinkButton { Content = "SubRoformer 카드", NavigateUri = new Uri("https://huggingface.co/archimickey/SubRoformer"), Padding = new Thickness(0) });
            links.Children.Add(new HyperlinkButton { Content = "라이선스 · 체크포인트 고지", NavigateUri = new Uri("https://github.com/ArchiMickey/SubRoformer/blob/main/docs/checkpoints.md"), Padding = new Thickness(0) });
        }
        else if (chosenModel == "scnet")
        {
            links.Children.Add(new HyperlinkButton { Content = "SCNet Base 카드", NavigateUri = new Uri("https://huggingface.co/audiojs/scnet"), Padding = new Thickness(0) });
            links.Children.Add(new HyperlinkButton { Content = "SCNet #35 (라이선스)", NavigateUri = new Uri("https://github.com/starrytong/SCNet/issues/35"), Padding = new Thickness(0) });
        }
        else
        {
            links.Children.Add(new HyperlinkButton { Content = "Kim #18 (MIT)", NavigateUri = new Uri("https://huggingface.co/mlx-community/mel-roformer-kim-vocal-2-mlx"), Padding = new Thickness(0) });
            links.Children.Add(new HyperlinkButton { Content = "Kim #3 (데이터셋 공지)", NavigateUri = new Uri("https://github.com/KimberleyJensen/Mel-Band-Roformer-Vocal-Model/issues/3"), Padding = new Thickness(0) });
            links.Children.Add(new HyperlinkButton { Content = "SCNet #35 (라이선스)", NavigateUri = new Uri("https://github.com/starrytong/SCNet/issues/35"), Padding = new Thickness(0) });
        }
        notice.Children.Add(links);
        bool accept = false;
        while (true)
        {
            var confirm = new ContentDialog
            {
                RequestedTheme = Ui.Theme,
                Title = isFour ? "연구용·데이터셋 안내" : "데이터셋 라이선스 안내",
                Content = notice,
                PrimaryButtonText = "확인하고 분리",
                SecondaryButtonText = Ui.T("이용 안내 · 고지", "이용 안내 · 고지"),
                CloseButtonText = "취소",
                XamlRoot = _root.XamlRoot
            };
            ContentDialogResult outcome = await confirm.ShowAsync();
            if (outcome == ContentDialogResult.Secondary)
            {
                await NoticesDialog.ShowAsync(_root);
                continue;
            }
            accept = outcome == ContentDialogResult.Primary && check.IsChecked == true;
            break;
        }
        if (!accept) return;
        await _host.Safe(async () =>
        {
            string modeValue = isFour ? "4stems" : "vocals";
            JsonObject job = chosenModel is null
                ? _core.Command(new { type = "SeparateLocalStems", mode = modeValue, quality = quality.SelectedIndex == 1 ? "precise" : "fast", accept_research_weights = accept })
                : _core.Command(new { type = "SeparateLocalStems", mode = modeValue, quality = quality.SelectedIndex == 1 ? "precise" : "fast", model = chosenModel, accept_research_weights = accept });
            _jobs.Begin(Strings.T("로컬에서 스템 나누는 중…"));
            _jobs.Track(EngineJobs.JobOf(job) ?? _jobs.Job);
            await _host.RefreshStateAsync();
        });
    }

    public async Task ImportAsync()
    {
        var picked = new List<string>();
        var selectedText = new TextBlock { Text = "선택한 파일·폴더가 없어요", TextWrapping = TextWrapping.Wrap, Foreground = Ui.Brush("AfterTakeSubBrush") };
        var sampleLockedCheck = new CheckBox { Content = "무손실 샘플 동기화 WAV로 검증", IsChecked = true };
        var toolBox = new TextBox { PlaceholderText = "분리 도구 / DAW 이름 (예: Logic Pro, Moises, LALAL.AI)" };
        var termsBox = new TextBox { PlaceholderText = "이용 약관 URL (선택)" };
        var clearedCheck = new CheckBox { Content = "상업 사용 조건이 확인된 외부 스템으로 표시" };

        var dialog = new ContentDialog
        {
            RequestedTheme = Ui.Theme,
            Title = Ui.T("외부 스템 가져오기", "외부 스템 가져오기"),
            PrimaryButtonText = Ui.T("가져오기", "가져오기"),
            CloseButtonText = Ui.T("취소", "취소"),
            IsPrimaryButtonEnabled = false,
            XamlRoot = _root.XamlRoot,
        };

        void UpdateSelectedLabel()
        {
            dialog.IsPrimaryButtonEnabled = picked.Count > 0;
            if (picked.Count == 0) selectedText.Text = "선택한 파일·폴더가 없어요";
            else selectedText.Text = $"선택한 항목 {picked.Count}개: " + string.Join(", ", picked.Select(Path.GetFileName).Take(4)) + (picked.Count > 4 ? " …" : "");
        }

        var pickFilesBtn = new Button { Content = "파일 고르기…" };
        pickFilesBtn.Click += async (_, _) =>
        {
            var picker = new FileOpenPicker();
            foreach (string ext in new[] { ".wav", ".flac", ".aif", ".aiff", ".mp3", ".m4a", ".zip", ".mid", ".midi" }) picker.FileTypeFilter.Add(ext);
            InitializeWithWindow.Initialize(picker, _host.WindowHandle);
            var files = await picker.PickMultipleFilesAsync();
            if (files is not null && files.Count > 0)
            {
                picked.Clear();
                foreach (var f in files) picked.Add(f.Path);
                UpdateSelectedLabel();
            }
        };

        var pickFolderBtn = new Button { Content = "폴더 고르기…" };
        pickFolderBtn.Click += async (_, _) =>
        {
            var picker = new FolderPicker();
            picker.FileTypeFilter.Add("*");
            InitializeWithWindow.Initialize(picker, _host.WindowHandle);
            var folder = await picker.PickSingleFolderAsync();
            if (folder is not null)
            {
                picked.Clear();
                picked.Add(folder.Path);
                UpdateSelectedLabel();
            }
        };

        var pickButtons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        pickButtons.Children.Add(pickFilesBtn);
        pickButtons.Children.Add(pickFolderBtn);

        var content = new StackPanel { Spacing = 10 };
        content.Children.Add(new TextBlock
        {
            Text = "DAW나 상용 도구에서 내보낸 스템 WAV·폴더·ZIP을 가져와요. 무손실 WAV 합산 검증을 통과하면 음정/박자 수정과 직접 다시 부르기를 바로 쓸 수 있어요.",
            TextWrapping = TextWrapping.Wrap,
            Foreground = Ui.Brush("AfterTakeSubBrush"),
        });
        content.Children.Add(pickButtons);
        content.Children.Add(selectedText);
        content.Children.Add(sampleLockedCheck);
        content.Children.Add(new TextBlock { Text = "분리 도구 / DAW (선택)" });
        content.Children.Add(toolBox);
        content.Children.Add(new TextBlock { Text = "이용 약관 URL (선택)" });
        content.Children.Add(termsBox);
        content.Children.Add(clearedCheck);
        dialog.Content = new ScrollViewer { Content = content, MaxHeight = 520 };

        if (await dialog.ShowAsync() != ContentDialogResult.Primary || picked.Count == 0) return;
        await _host.Safe(async () =>
        {
            _jobs.Begin("외부 스템 가져오는 중…");
            JsonObject job = _core.ImportStems(
                picked,
                tool: string.IsNullOrWhiteSpace(toolBox.Text) ? null : toolBox.Text.Trim(),
                termsUrl: string.IsNullOrWhiteSpace(termsBox.Text) ? null : termsBox.Text.Trim(),
                commercialCleared: clearedCheck.IsChecked == true,
                sampleLocked: sampleLockedCheck.IsChecked == true);
            _jobs.Track(EngineJobs.JobOf(job) ?? _jobs.Job);
            await _host.RefreshStateAsync();
        });
    }

    public async Task CustomRunnersAsync()
    {
        var runners = new List<JsonObject>();
        string? currentId = null;
        bool updatingList = false;

        var selector = new ComboBox { HorizontalAlignment = HorizontalAlignment.Stretch };
        var deleteBtn = new Button { Content = "삭제", IsEnabled = false };
        var selectorRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        selectorRow.Children.Add(selector);
        selectorRow.Children.Add(deleteBtn);

        var nameBox = new TextBox { PlaceholderText = "표시 이름 (예: audio-separator RoFormer)" };
        var exeBox = new TextBox { PlaceholderText = "실행 파일 또는 명령 (예: audio-separator, demucs, python)" };
        var browseBtn = new Button { Content = "찾아보기…" };
        var exeRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        exeRow.Children.Add(exeBox);
        exeRow.Children.Add(browseBtn);

        var argsBox = new TextBox
        {
            AcceptsReturn = true,
            TextWrapping = TextWrapping.NoWrap,
            MinHeight = 96,
            PlaceholderText = "한 줄에 인자 하나씩 ({input}, {output_dir} 필수)",
        };
        var sampleLockModes = new[] { "auto", "require", "off" };
        var sampleLockBox = new ComboBox
        {
            ItemsSource = new[]
            {
                "자동 감지 (auto: 무손실 합산 일치 시 검증)",
                "무손실 샘플 일치 필수 (require)",
                "검증 끄기 (off: 정렬만 확인)",
            },
            SelectedIndex = 0,
        };
        var termsBox = new TextBox { PlaceholderText = "이용 약관 / 모델 카드 URL (선택, https://...)" };
        var timeoutBox = new TextBox { PlaceholderText = "1800", Text = "1800" };
        var clearedCheck = new CheckBox { Content = "상업 사용 조건이 직접 확인된 러너로 표시" };
        var statusText = new TextBlock
        {
            TextWrapping = TextWrapping.Wrap,
            Foreground = Ui.Brush("AfterTakeAccentTextBrush"),
            Visibility = Visibility.Collapsed,
        };

        void ClearFields()
        {
            currentId = null;
            nameBox.Text = "";
            exeBox.Text = "";
            argsBox.Text = "--output_dir\n{output_dir}\n{input}";
            sampleLockBox.SelectedIndex = 0;
            termsBox.Text = "";
            timeoutBox.Text = "1800";
            clearedCheck.IsChecked = false;
            deleteBtn.IsEnabled = false;
        }

        void LoadRunnerIntoFields(JsonObject r)
        {
            currentId = r["id"]?.GetValue<string>();
            nameBox.Text = r["name"]?.GetValue<string>() ?? "";
            exeBox.Text = r["executable"]?.GetValue<string>() ?? "";
            var argLines = (r["args"] as JsonArray)?.Select(n => n?.GetValue<string>() ?? "") ?? Array.Empty<string>();
            argsBox.Text = string.Join("\n", argLines);
            string sl = (r["sample_locked"]?.GetValue<string>() ?? "auto").ToLowerInvariant();
            int slIdx = Array.IndexOf(sampleLockModes, sl);
            sampleLockBox.SelectedIndex = slIdx >= 0 ? slIdx : 0;
            termsBox.Text = r["terms_url"]?.GetValue<string>() ?? "";
            long timeoutVal = r["timeout_seconds"]?.GetValue<long>() ?? 1800;
            timeoutBox.Text = timeoutVal.ToString(System.Globalization.CultureInfo.InvariantCulture);
            clearedCheck.IsChecked = r["commercial_cleared"]?.GetValue<bool>() == true;
            deleteBtn.IsEnabled = !string.IsNullOrEmpty(currentId);
        }

        void ReloadRunners(string? selectId = null)
        {
            updatingList = true;
            try
            {
                runners.Clear();
                if (_core.ListStemRunners()["runners"] is JsonArray arr)
                {
                    foreach (JsonNode? node in arr)
                    {
                        if (node is JsonObject obj) runners.Add(obj);
                    }
                }
                var labels = new List<string> { "새 러너…" };
                foreach (var r in runners)
                {
                    string name = r["name"]?.GetValue<string>() ?? r["id"]?.GetValue<string>() ?? "(이름 없음)";
                    string id = r["id"]?.GetValue<string>() ?? "";
                    labels.Add(string.IsNullOrEmpty(id) ? name : $"{name} ({id})");
                }
                selector.ItemsSource = labels;
                int idx = 0;
                if (!string.IsNullOrEmpty(selectId))
                {
                    int found = runners.FindIndex(r => r["id"]?.GetValue<string>() == selectId);
                    if (found >= 0) idx = found + 1;
                }
                selector.SelectedIndex = idx;
                if (idx > 0) LoadRunnerIntoFields(runners[idx - 1]);
                else ClearFields();
            }
            finally
            {
                updatingList = false;
            }
        }

        selector.SelectionChanged += (_, _) =>
        {
            if (updatingList) return;
            statusText.Visibility = Visibility.Collapsed;
            int idx = selector.SelectedIndex;
            if (idx > 0 && idx - 1 < runners.Count) LoadRunnerIntoFields(runners[idx - 1]);
            else ClearFields();
        };

        deleteBtn.Click += (_, _) =>
        {
            if (string.IsNullOrEmpty(currentId)) return;
            try
            {
                _core.DeleteStemRunner(currentId);
                statusText.Visibility = Visibility.Collapsed;
                ReloadRunners(null);
            }
            catch (Exception ex)
            {
                statusText.Text = ex.Message;
                statusText.Visibility = Visibility.Visible;
            }
        };

        browseBtn.Click += async (_, _) =>
        {
            var picker = new FileOpenPicker();
            picker.FileTypeFilter.Add("*");
            InitializeWithWindow.Initialize(picker, _host.WindowHandle);
            var file = await picker.PickSingleFileAsync();
            if (file is not null) exeBox.Text = file.Path;
        };

        void ApplyPreset(string name, string exe, string[] args, string sl = "auto", string termsUrl = "")
        {
            currentId = null;
            updatingList = true;
            try { selector.SelectedIndex = 0; }
            finally { updatingList = false; }
            deleteBtn.IsEnabled = false;
            nameBox.Text = name;
            exeBox.Text = exe;
            argsBox.Text = string.Join("\n", args);
            int slIdx = Array.IndexOf(sampleLockModes, sl);
            sampleLockBox.SelectedIndex = slIdx >= 0 ? slIdx : 0;
            termsBox.Text = termsUrl;
            timeoutBox.Text = "1800";
            clearedCheck.IsChecked = false;
            statusText.Visibility = Visibility.Collapsed;
        }

        var presetRow1 = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        var pSep = new Button { Content = "audio-separator" };
        pSep.Click += (_, _) => ApplyPreset("audio-separator", "audio-separator", new[] { "--output_format", "WAV", "--output_dir", "{output_dir}", "{input}" });
        var pDemucs = new Button { Content = "Demucs CLI" };
        pDemucs.Click += (_, _) => ApplyPreset("Demucs CLI", "demucs", new[] { "-o", "{output_dir}", "{input}" });
        var pPy = new Button { Content = "Python 스크립트" };
        pPy.Click += (_, _) => ApplyPreset("Python 스크립트", "python", new[] { @"C:\path\to\my_split.py", "{input}", "{output_dir}" });
        presetRow1.Children.Add(pSep);
        presetRow1.Children.Add(pDemucs);
        presetRow1.Children.Add(pPy);

        var presetRow2 = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        var pDeformer = new Button { Content = "DeFormer CLI (비상업)" };
        pDeformer.Click += (_, _) => ApplyPreset(
            "DeFormer CLI (비상업·연구용)",
            "pixi",
            new[] { "run", "--manifest-path", @"C:\path\to\DeFormer\pixi.toml", "separate", "--ckpt", @"C:\path\to\deformer_m.pt", "{input}", "-o", "{output_dir}" },
            "auto",
            "https://huggingface.co/facebook/DeFormer"
        );
        ToolTipService.SetToolTip(pDeformer, "facebookresearch/DeFormer 12스템 외부 CLI (CC BY-NC 4.0 비상업·연구용). DeFormer 저장소 경로와 체크포인트 경로를 본인 환경에 맞게 바꿔 쓰세요.");
        presetRow2.Children.Add(pDeformer);

        var presetRow = new StackPanel { Spacing = 6 };
        presetRow.Children.Add(presetRow1);
        presetRow.Children.Add(presetRow2);

        string? SaveCurrent(bool showSavedNote)
        {
            if (!int.TryParse(timeoutBox.Text.Trim(), System.Globalization.NumberStyles.Integer, System.Globalization.CultureInfo.InvariantCulture, out int timeoutSeconds)
                || timeoutSeconds < 10 || timeoutSeconds > 7200)
            {
                statusText.Foreground = Ui.Brush("AfterTakeAccentTextBrush");
                statusText.Text = "제한 시간은 10~7200초 사이의 정수여야 해요.";
                statusText.Visibility = Visibility.Visible;
                return null;
            }
            var argArray = new JsonArray();
            foreach (string rawLine in argsBox.Text.Replace("\r\n", "\n").Split('\n'))
            {
                string line = rawLine.Trim();
                if (!string.IsNullOrEmpty(line)) argArray.Add(line);
            }
            var payload = new JsonObject
            {
                ["name"] = nameBox.Text.Trim(),
                ["executable"] = exeBox.Text.Trim(),
                ["args"] = argArray,
                ["sample_locked"] = sampleLockModes[Math.Clamp(sampleLockBox.SelectedIndex, 0, sampleLockModes.Length - 1)],
                ["terms_url"] = termsBox.Text.Trim(),
                ["commercial_cleared"] = clearedCheck.IsChecked == true,
                ["timeout_seconds"] = timeoutSeconds,
            };
            if (!string.IsNullOrEmpty(currentId)) payload["id"] = currentId;

            try
            {
                JsonObject saved = _core.SaveStemRunner(payload)["runner"]!.AsObject();
                string? savedId = saved["id"]?.GetValue<string>();
                ReloadRunners(savedId);
                if (showSavedNote)
                {
                    statusText.Foreground = Ui.Brush("AfterTakeSubBrush");
                    statusText.Text = $"저장했어요: {savedId}";
                    statusText.Visibility = Visibility.Visible;
                }
                else
                {
                    statusText.Visibility = Visibility.Collapsed;
                }
                return savedId;
            }
            catch (Exception ex)
            {
                statusText.Foreground = Ui.Brush("AfterTakeAccentTextBrush");
                statusText.Text = ex.Message;
                statusText.Visibility = Visibility.Visible;
                return null;
            }
        }

        ReloadRunners(null);

        var content = new StackPanel { Spacing = 8 };
        content.Children.Add(new TextBlock
        {
            Text = "사용자가 직접 설치한 로컬 스템 분리 CLI·스크립트를 실행해 스템을 가져와요. 셸 없이 인자 배열(argv)로 실행되며, 외부 도구·모델 라이선스 확인 책임은 사용자에게 있어요.",
            TextWrapping = TextWrapping.Wrap,
            Foreground = Ui.Brush("AfterTakeSubBrush"),
        });
        content.Children.Add(new TextBlock { Text = "등록된 러너" });
        content.Children.Add(selectorRow);
        content.Children.Add(new TextBlock { Text = "템플릿 채우기" });
        content.Children.Add(presetRow);
        content.Children.Add(new TextBlock { Text = "이름" });
        content.Children.Add(nameBox);
        content.Children.Add(new TextBlock { Text = "실행 파일 / 명령" });
        content.Children.Add(exeRow);
        content.Children.Add(new TextBlock { Text = "인자 목록 (한 줄에 하나 · {input}, {output_dir} 필수 · {sample_rate}, {channels} 선택)" });
        content.Children.Add(argsBox);
        content.Children.Add(new TextBlock { Text = "무손실 샘플 동기화 검증" });
        content.Children.Add(sampleLockBox);
        content.Children.Add(new TextBlock { Text = "이용 약관 URL (선택)" });
        content.Children.Add(termsBox);
        content.Children.Add(new TextBlock { Text = "제한 시간 (초, 10~7200)" });
        content.Children.Add(timeoutBox);
        content.Children.Add(clearedCheck);
        content.Children.Add(statusText);

        var dialog = new ContentDialog
        {
            RequestedTheme = Ui.Theme,
            Title = "커스텀 스템 러너",
            Content = new ScrollViewer { Content = content, MaxHeight = 560 },
            PrimaryButtonText = "저장 후 실행",
            SecondaryButtonText = "저장",
            CloseButtonText = "닫기",
            XamlRoot = _root.XamlRoot,
        };

        string? runId = null;
        dialog.SecondaryButtonClick += (_, args) =>
        {
            args.Cancel = true;
            SaveCurrent(showSavedNote: true);
        };
        dialog.PrimaryButtonClick += (_, args) =>
        {
            string? savedId = SaveCurrent(showSavedNote: false);
            if (string.IsNullOrEmpty(savedId))
            {
                args.Cancel = true;
                return;
            }
            runId = savedId;
        };

        if (await dialog.ShowAsync() != ContentDialogResult.Primary || string.IsNullOrEmpty(runId)) return;
        await _host.Safe(async () =>
        {
            _jobs.Begin("커스텀 스템 러너 실행 중…");
            JsonObject job = _core.RunCustomStemRunner(runId);
            _jobs.Track(EngineJobs.JobOf(job) ?? _jobs.Job);
            await _host.RefreshStateAsync();
        });
    }
}
