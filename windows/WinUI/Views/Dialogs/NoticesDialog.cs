// NoticesDialog.cs: 이용 안내 · 고지 (the terms, the third-party notices, the licence).

using System;
using System.IO;
using System.Linq;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using static AfterTake.Core.Strings;
using static AfterTake.StudioUi;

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

    public static async Task ShowAsync(IWorkbench host)
    {
        var body = Column(10);
        var sections = new ComboBox
        {
            ItemsSource = new[] { T("이용 안내 · 면책"), T("오픈소스 · 서드파티 고지"), T("내장 엔진 패키지 목록"), T("AfterTake 라이선스") },
            SelectedIndex = 0,
            HorizontalAlignment = HorizontalAlignment.Stretch,
        };
        AutomationProperties.SetName(sections, T("이용 안내 · 고지"));

        void Paragraph(string text) => body.Children.Add(Label(text, 13, color: "AfterTakeSubBrush"));
        void Heading(string text)
        {
            var heading = Label(text, 14, true);
            heading.Margin = new Thickness(0, body.Children.Count == 0 ? 0 : 6, 0, 0);
            body.Children.Add(heading);
        }
        void Render(int index)
        {
            body.Children.Clear();
            if (index == 0)
            {
                Heading(T("1. 소프트웨어 라이선스 및 무보증(AS IS)"));
                Paragraph(T("AfterTake 앱과 오디오 엔진은 MIT 라이선스 오픈소스로 제공되며, 법령이 허용하는 범위 내에서 어떠한 명시적·묵시적 보증 없이 현 상태 그대로(AS IS) 제공됩니다."));
                Heading(T("2. AI 모델 온디맨드 다운로드 고지"));
                Paragraph(ModelNotice(AppContext.BaseDirectory));
                Paragraph(T("• Kim MelBand RoFormer (보컬 분리 · 약 435 MB MLX / 464 MB ONNX): 가중치는 2026-04-22 MIT 재라이선스(#18)이나, 원저자가 MUSDB18·MoisesDB(비상업·연구용) 포함 학습을 밝혔습니다(#3). 최초 실행 전 동의가 필요합니다."));
                Paragraph(T("• SubRoformer 48k (4스템 고품질 · 약 207 MB MLX / ONNX): 코드·가중치 MIT(arXiv:2611.08130)이나 MUSDB18-HQ 100곡과 내부 500곡 학습 데이터 조건 안내 동의가 필요합니다."));
                Paragraph(T("• SCNet Base / SCNet-large (4스템 · 약 13 MB / 45 MB): 가중치는 MIT(#35)이나 MUSDB18-HQ(교육·비상업 데이터셋)로 학습되었습니다."));
                Paragraph(T("• Meta Stem Fission v1-Small · v1-Large (4스템 · 보컬 2스템, 외부 러너): 코드·가중치는 MIT이고 함께 쓰인 PupuM2D도 MIT입니다. 설치 파일에는 포함되지 않으며, 동의 시 공식 출처에서 고정된 버전을 SHA-256으로 확인해 두 라이선스 고지와 함께 격리 폴더에 설치합니다. 학습에 쓴 음원은 공개되지 않아 결과 스템은 ‘상업 사용 미확인’으로 표시됩니다. Meta의 공식 제품이 아니며 Meta가 제휴·보증하지 않습니다."));
                Paragraph(T("• 기타 온디맨드 모델: RMVPE(MIT · 약 177 MB), Basic Pitch(Apache-2.0 · 약 0.23 MB), Beat This!(MIT · 약 182 MB), LAION CLAP(Apache-2.0 · 약 590 MB) — 해당 분석/검색 기능 실행 시 자동 다운로드됩니다."));
                foreach (var row in new (string Text, string Url)[][]
                {
                    [("Kim 모델 카드", "https://huggingface.co/mlx-community/mel-roformer-kim-vocal-2-mlx"), ("Kim #3 데이터셋 공지", "https://github.com/KimberleyJensen/Mel-Band-Roformer-Vocal-Model/issues/3")],
                    [("SubRoformer 카드", "https://huggingface.co/archimickey/SubRoformer"), ("SCNet Base 카드", "https://huggingface.co/audiojs/scnet"), ("SCNet #35 라이선스", "https://github.com/starrytong/SCNet/issues/35")],
                    [("Stem Fission 카드", "https://huggingface.co/facebook/stem-fission"), ("Stem Fission GitHub", "https://github.com/facebookresearch/stem-fission")],
                })
                    body.Children.Add(Row(14, row.Select(link => new HyperlinkButton { Content = T(link.Text), NavigateUri = new Uri(link.Url), Padding = new Thickness(0) }).ToArray()));
                Heading(T("3. 사용자 책임 및 상업 발매 안내"));
                Paragraph(T("원곡·스템·가사·MIDI의 저작권, 외부 AI 서비스 약관, 다운로드한 모델 가중치의 이용 조건 준수 및 결과물의 상업적 이용 적법성 확인 책임은 사용자에게 있습니다. 상업 음원 발매용으로는 DAW나 상용 스템 도구에서 만든 무손실 WAV 스템(‘외부 스템 가져오기’) 사용을 권장합니다."));
                return;
            }
            string fileName = index switch { 1 => "THIRD_PARTY_NOTICES.md", 2 => "engine/THIRD_PARTY_PYTHON.md", _ => "LICENSE" };
            var text = Label(LoadNoticeText(fileName) ?? T("라이선스 문서를 찾지 못했어요. ZIP 파일 전체를 다시 풀어 주세요."), 11.5);
            text.FontFamily = new FontFamily("Consolas");
            text.IsTextSelectionEnabled = true;
            body.Children.Add(text);
        }
        sections.SelectionChanged += (_, _) => Render(Math.Clamp(sections.SelectedIndex, 0, 3));
        Render(0);

        var page = Column(10, sections, new ScrollViewer { Content = body, MaxHeight = 460, VerticalScrollBarVisibility = ScrollBarVisibility.Auto });
        page.Width = 480;
        await host.ShowDialogAsync(new ContentDialog
        {
            Title = T("이용 안내 · 라이선스 및 모델 고지"),
            Content = page,
            CloseButtonText = T("닫기"),
        });
    }
}
