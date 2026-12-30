// ReleaseNotesDialog.cs: clean post-update "What's New" dialog (also opened from the ⋯ menu).

using System;
using System.Diagnostics;
using System.Threading.Tasks;
using AfterTake.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using static AfterTake.Core.Strings;
using static AfterTake.StudioUi;

namespace AfterTake;

internal static class ReleaseNotesDialog
{
    public static async Task ShowAsync(IWorkbench host, bool openedFromUpdate = false)
    {
        var (currentVersion, _) = UpdateChecker.ReadAssemblyVersion();
        var (primary, previous) = ReleaseNotesCatalog.Entries(currentVersion);

        var badges = Row(6, PillBadge($"v{primary.Version}"));
        if (openedFromUpdate) badges.Children.Add(PillBadge(T("업데이트됨"), accent: true));

        var header = Across(12,
            (AppIconView(40), 0),
            (Column(4,
                Row(8, Label(T(openedFromUpdate ? "AfterTake의 새로운 기능" : "릴리즈 노트"), 17, true), badges),
                Label(primary.Summary, 12.5, color: "AfterTakeSubBrush")), -1));

        var list = Column(10);
        var primaryItems = Column(10);
        for (int i = 0; i < primary.Items.Count; i++)
        {
            var item = primary.Items[i];
            if (i > 0) primaryItems.Children.Add(new Border { Height = 1, Background = Ui.Brush("AfterTakeHairlineBrush") });
            primaryItems.Children.Add(BuildRow(item, compact: false));
        }
        list.Children.Add(StudioCard(primaryItems, 14));

        foreach (var prev in previous)
        {
            var prevItems = Column(8);
            for (int i = 0; i < prev.Items.Count; i++)
            {
                var item = prev.Items[i];
                if (i > 0) prevItems.Children.Add(new Border { Height = 1, Background = Ui.Brush("AfterTakeHairlineBrush") });
                prevItems.Children.Add(BuildRow(item, compact: true));
            }
            var expander = new Expander
            {
                Header = Row(8, Label(T("이전 버전"), 13, true), PillBadge($"v{prev.Version}")),
                Content = prevItems,
                HorizontalAlignment = HorizontalAlignment.Stretch,
                HorizontalContentAlignment = HorizontalAlignment.Stretch,
                IsExpanded = false,
            };
            list.Children.Add(expander);
        }

        var thankYou = StudioWell(
            Across(8,
                (new FontIcon
                {
                    Glyph = "\uEB52",
                    FontSize = 14,
                    Foreground = Ui.Brush("AfterTakeWaveNowBrush"),
                    VerticalAlignment = VerticalAlignment.Center,
                }, 0),
                (Label(T("AfterTake를 사용해 주셔서 고마워요. 보내 주신 의견 덕분에 이번 업데이트도 만들 수 있었어요."), 12.5), -1)),
            10);
        thankYou.BorderBrush = Ui.Brush("AfterTakeEdgeBrush");
        thankYou.BorderThickness = new Thickness(1);

        var body = Column(14,
            thankYou,
            header,
            new ScrollViewer
            {
                Content = list,
                MaxHeight = 360,
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            });
        body.MinWidth = 440;

        var dialog = new ContentDialog
        {
            Title = T(openedFromUpdate ? "AfterTake의 새로운 기능" : "릴리즈 노트"),
            Content = body,
            PrimaryButtonText = T("확인"),
            SecondaryButtonText = T("전체 릴리스 노트 (GitHub)…"),
            DefaultButton = ContentDialogButton.Primary,
        };
        if (await host.ShowDialogAsync(dialog) == ContentDialogResult.Secondary)
            UpdateDialog.OpenAllowedUrl(UpdateChecker.DefaultReleasesUrl);
    }

    private static Grid BuildRow(ReleaseNoteItem item, bool compact)
    {
        var icon = new Border
        {
            Width = 30,
            Height = 30,
            CornerRadius = Ui.Radius("AfterTakeRadiusControl"),
            Background = Ui.Brush("AfterTakeWellBrush"),
            VerticalAlignment = VerticalAlignment.Top,
            Child = new FontIcon
            {
                Glyph = item.Glyph,
                FontSize = 14,
                Foreground = Ui.Brush("AfterTakeInkBrush"),
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            },
        };
        var texts = Column(2,
            Label(item.Title, compact ? 13 : 13.5, true),
            Label(item.Detail, compact ? 12 : 12.5, color: "AfterTakeSubBrush"));
        return Across(12, (icon, 0), (texts, -1));
    }
}
