// NoticesDialog.cs: 이용 안내 · 고지 (the terms, the third-party notices, the licence).

using System;
using AfterTake.Core;
using System.IO;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace AfterTake;

/// <summary>Four pages in one dialog: what the app says about itself and the models it downloads, then
/// THIRD_PARTY_NOTICES.md and LICENSE as they are beside the program.</summary>
internal static class NoticesDialog
{
    private static string? LoadNoticeText(string fileName)
    {
        try
        {
            string? dir = AppContext.BaseDirectory;
            for (int depth = 0; depth < 6 && !string.IsNullOrEmpty(dir); depth++)
            {
                string candidate = Path.Combine(dir, fileName);
                if (File.Exists(candidate)) return File.ReadAllText(candidate);
                dir = Path.GetDirectoryName(dir.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar));
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        return null;
    }

    public static async Task ShowAsync(FrameworkElement owner)
    {
        var bodyPanel = new StackPanel { Spacing = 10 };
        var sectionPicker = new ComboBox
        {
            ItemsSource = new[] { Strings.T("이용 안내 · 면책"), Strings.T("오픈소스 · 서드파티 고지"), Strings.T("내장 엔진 패키지 목록"), Strings.T("AfterTake 라이선스") },
            SelectedIndex = 0,
            HorizontalAlignment = HorizontalAlignment.Stretch,
        };

        void RenderTab(int index)
        {
            bodyPanel.Children.Clear();
            if (index == 0)
            {
                bodyPanel.Children.Add(new TextBlock { Text = "1. 소프트웨어 라이선스 및 무보증(AS IS)", FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });
                bodyPanel.Children.Add(new TextBlock
                {
                    Text = "AfterTake 앱과 오디오 엔진은 MIT 라이선스 오픈소스로 제공되며, 법령이 허용하는 범위 내에서 어떠한 명시적·묵시적 보증 없이 현 상태 그대로(AS IS) 제공됩니다.",
                    TextWrapping = TextWrapping.Wrap,
                    Foreground = Ui.Brush("AfterTakeSubBrush"),
                });
                bodyPanel.Children.Add(new TextBlock { Text = "2. AI 모델 온디맨드 다운로드 고지", FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, Margin = new Thickness(0, 4, 0, 0) });
                bodyPanel.Children.Add(new TextBlock
                {
                    Text = Strings.T("Windows 번들에는 swift-f0 음정 분석용 ONNX 모델(약 135 KB, MIT)이 포함돼요. 스템 분리 모델은 해당 기능을 처음 사용할 때 별도로 내려받아요."),
                    TextWrapping = TextWrapping.Wrap,
                    Foreground = Ui.Brush("AfterTakeSubBrush"),
                });
                bodyPanel.Children.Add(new TextBlock
                {
                    Text = "• Kim MelBand RoFormer (ONNX 보컬 분리 · 약 464 MB): 가중치는 2026-04-22 MIT 재라이선스(#18)이나, 원저자가 MUSDB18·MoisesDB(비상업·연구용) 포함 학습을 밝혔습니다(#3). 최초 실행 전 동의가 필요합니다.\n• SubRoformer 48k (DirectML / CPU 4스템 · 약 207 MB): 코드·가중치 MIT(arXiv:2611.08130)이나 MUSDB18-HQ 100곡과 내부 500곡 학습 데이터 안내 동의가 필요합니다.\n• SCNet Base / SCNet-large (ONNX 4스템 · 약 13 MB / 45 MB): 가중치는 MIT(#35)이나 MUSDB18-HQ(교육·비상업 데이터셋)로 학습되었습니다.\n• 기타 온디맨드 모델: RMVPE(MIT · 약 177 MB), Basic Pitch(Apache-2.0 · 약 0.23 MB), Beat This!(MIT · 약 182 MB), LAION CLAP(Apache-2.0 · 약 590 MB) — 해당 기능 실행 시 자동 다운로드됩니다.",
                    TextWrapping = TextWrapping.Wrap,
                    Foreground = Ui.Brush("AfterTakeSubBrush"),
                });
                var links = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
                links.Children.Add(new HyperlinkButton { Content = "Kim 모델 카드", NavigateUri = new Uri("https://huggingface.co/mlx-community/mel-roformer-kim-vocal-2-mlx"), Padding = new Thickness(0) });
                links.Children.Add(new HyperlinkButton { Content = "Kim #3 공지", NavigateUri = new Uri("https://github.com/KimberleyJensen/Mel-Band-Roformer-Vocal-Model/issues/3"), Padding = new Thickness(0) });
                links.Children.Add(new HyperlinkButton { Content = "SubRoformer 카드", NavigateUri = new Uri("https://huggingface.co/archimickey/SubRoformer"), Padding = new Thickness(0) });
                links.Children.Add(new HyperlinkButton { Content = "SCNet Base 카드", NavigateUri = new Uri("https://huggingface.co/audiojs/scnet"), Padding = new Thickness(0) });
                links.Children.Add(new HyperlinkButton { Content = "SCNet #35 라이선스", NavigateUri = new Uri("https://github.com/starrytong/SCNet/issues/35"), Padding = new Thickness(0) });
                bodyPanel.Children.Add(links);
                bodyPanel.Children.Add(new TextBlock { Text = "3. 사용자 책임 및 상업 발매 안내", FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, Margin = new Thickness(0, 4, 0, 0) });
                bodyPanel.Children.Add(new TextBlock
                {
                    Text = "원곡·스템·가사·MIDI의 저작권, 외부 AI 서비스 약관, 다운로드한 모델 가중치의 이용 조건 준수 및 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다. 상업 음원 발매용으로는 DAW나 상용 스템 도구에서 만든 무손실 WAV 스템(‘외부 스템 가져오기’) 사용을 권장합니다.",
                    TextWrapping = TextWrapping.Wrap,
                    Foreground = Ui.Brush("AfterTakeSubBrush"),
                });
            }
            else
            {
                string fileName = index switch { 1 => "THIRD_PARTY_NOTICES.md", 2 => "engine/THIRD_PARTY_PYTHON.md", _ => "LICENSE" };
                string text = LoadNoticeText(fileName) ?? Strings.T("라이선스 문서를 찾지 못했어요. ZIP 파일 전체를 다시 풀어 주세요.");
                bodyPanel.Children.Add(new TextBlock
                {
                    Text = text,
                    FontFamily = new Microsoft.UI.Xaml.Media.FontFamily("Consolas"),
                    FontSize = 11.5,
                    IsTextSelectionEnabled = true,
                    TextWrapping = TextWrapping.Wrap,
                });
            }
        }

        sectionPicker.SelectionChanged += (_, _) => RenderTab(Math.Clamp(sectionPicker.SelectedIndex, 0, 3));
        RenderTab(0);

        var root = new StackPanel { Spacing = 10, Width = 580 };
        root.Children.Add(sectionPicker);
        root.Children.Add(new ScrollViewer { Content = bodyPanel, MaxHeight = 460, VerticalScrollBarVisibility = ScrollBarVisibility.Auto });
        await new ContentDialog
        {
            Title = Ui.T("이용 안내 · 라이선스 및 모델 고지", "이용 안내 · 라이선스 및 모델 고지"),
            Content = root,
            CloseButtonText = Strings.T("닫기"),
            XamlRoot = owner.XamlRoot,
        }.ShowAsync();
    }
}
