using AfterTake.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using static AfterTake.StudioUi;

namespace AfterTake;

internal static class FirstLaunchLanguageDialog
{
    internal static readonly (string Code, string Native, string Locale)[] Languages =
        [("ko", "한국어", "ko-KR"), ("en", "English", "en-US"), ("ja", "日本語", "ja-JP"), ("zh-Hans", "简体中文", "zh-Hans")];

    public static async Task<string> ShowAsync(FrameworkElement root)
    {
        var caption = Label("", 13, color: "AfterTakeSubBrush");
        var cards = Column(8);
        string selected = App.LanguageTag();
        var dialog = new ContentDialog
        {
            XamlRoot = root.XamlRoot, RequestedTheme = Ui.Theme,
            Content = Column(18, Row(12, AppIconView(40), Column(2, Label("AfterTake", 18, true),
                Label("언어 선택 · Language · 言語 · 语言", 13, color: "AfterTakeSubBrush"))), cards, caption),
            DefaultButton = ContentDialogButton.Primary
        };
        void Select(string code)
        {
            selected = code;
            App.Loader.Use(Languages.First(l => l.Code == code).Locale);
            caption.Text = Strings.T("시작 화면의 지구본 메뉴에서 언제든 언어를 바꿀 수 있어요.");
            dialog.PrimaryButtonText = Strings.T(code == "en" ? "계속하기" : "시작하기");
            for (int i = 0; i < Languages.Length; i++)
            {
                var b = (Button)cards.Children[i];
                bool active = Languages[i].Code == code;
                b.BorderBrush = Ui.Brush(active ? "AfterTakeWaveNowBrush" : "AfterTakeEdgeBrush");
                b.Background = Ui.Brush(active ? "AfterTakeWellBrush" : "AfterTakeElevatedBrush");
                b.Content = Across(12, (Label(Languages[i].Native, 15, active), -1), (Label(active ? "✓" : "", 16, true), 22));
            }
        }
        foreach (var language in Languages)
        {
            var b = Named(OutlineButton("", () => Select(language.Code)), language.Native);
            b.HorizontalAlignment = HorizontalAlignment.Stretch;
            b.HorizontalContentAlignment = HorizontalAlignment.Stretch;
            b.Height = 48;
            cards.Children.Add(b);
        }
        Select(selected);
        dialog.Closing += (_, e) => e.Cancel = e.Result != ContentDialogResult.Primary;
        await dialog.ShowAsync();
        return selected;
    }
}
