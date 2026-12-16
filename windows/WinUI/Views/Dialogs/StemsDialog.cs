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
        var choose = new ContentDialog { Title = "스템 분리", Content = panel, PrimaryButtonText = "계속", CloseButtonText = "취소", XamlRoot = _root.XamlRoot };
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
            Foreground = Ui.Brush("AfterTakeSubBrush", 105, 105, 110),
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
            _jobs.Track(EngineJobs.JobOf(job) ?? _jobs.Job);
            await _host.RefreshStateAsync();
        });
    }

    public async Task ImportAsync()
    {
        var picked = new List<string>();
        var selectedText = new TextBlock { Text = "선택한 파일·폴더가 없어요", TextWrapping = TextWrapping.Wrap, Foreground = Ui.Brush("AfterTakeSubBrush", 105, 105, 110) };
        var sampleLockedCheck = new CheckBox { Content = "무손실 샘플 동기화 WAV로 검증", IsChecked = true };
        var toolBox = new TextBox { PlaceholderText = "분리 도구 / DAW 이름 (예: Logic Pro, Moises, LALAL.AI)" };
        var termsBox = new TextBox { PlaceholderText = "이용 약관 URL (선택)" };
        var clearedCheck = new CheckBox { Content = "상업 사용 조건이 확인된 외부 스템으로 표시" };

        var dialog = new ContentDialog
        {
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
            Foreground = Ui.Brush("AfterTakeSubBrush", 105, 105, 110),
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
            _core.ImportStems(
                picked,
                tool: string.IsNullOrWhiteSpace(toolBox.Text) ? null : toolBox.Text.Trim(),
                termsUrl: string.IsNullOrWhiteSpace(termsBox.Text) ? null : termsBox.Text.Trim(),
                commercialCleared: clearedCheck.IsChecked == true,
                sampleLocked: sampleLockedCheck.IsChecked == true);
            await _host.RefreshStateAsync();
        });
    }
}
