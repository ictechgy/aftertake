// WorkbenchRail.cs: 64px left workbench rail (Hybrid v3, Option C).
// Top group toggles timeline layers (never duplicating right-panel tabs).
// Bottom group hosts app utilities (AI connection, feedback, settings).

using System.Linq;
using System.Text.Json.Nodes;
using AfterTake.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using static AfterTake.StudioUi;
using static AfterTake.Core.Strings;

namespace AfterTake;

public sealed partial class MainWindow
{
    private Border? _railHost;
    private Button? _detailButton;
    private Border? _aiDotBorder;
    private Button? _railAiButton;

    private void UpdateRailAiDot()
    {
        bool connected = _aiStatus == Connection.Connected;
        string statusText = T(connected ? "AI 연결됨" : "AI · 엔진 연결");
        if (_aiDotBorder is not null)
        {
            _aiDotBorder.Visibility = connected ? Visibility.Visible : Visibility.Collapsed;
            if (connected) _aiDotBorder.Background = Ui.Brush("AfterTakePositiveBrush");
        }
        if (_railAiButton is not null)
        {
            AutomationProperties.SetItemStatus(_railAiButton, statusText);
            ToolTipService.SetToolTip(_railAiButton, statusText);
        }
    }

    private FrameworkElement BuildWorkbenchRail()
    {
        var folds = _state?["folds"];
        bool showSpectrum = folds?["show_spectrum"]?.GetValue<bool>() == true;
        bool showStems = folds?["show_stems"]?.GetValue<bool>() == true;
        bool hasLyrics = folds?["has_lyrics"]?.GetValue<bool>() == true;
        int stemCount = (_state?["stems"]?["parts"] as JsonArray)?.Count ?? 0;

        bool spectrumActive = _detailStage && showSpectrum;
        bool lyricsActive = _detailStage && _prefs.ShowLyrics && hasLyrics;

        Button RailBtn(string glyph, string label, bool active, string tip,
            Action click, string? badge = null, string? dotBrush = null, bool enabled = true,
            Action<Border>? onDot = null, string? itemStatus = null)
        {
            var icon = new FontIcon
            {
                Glyph = glyph,
                FontSize = 14,
                Foreground = Ui.Brush(active ? "AfterTakeWaveNowBrush" : "AfterTakeSubBrush"),
                HorizontalAlignment = HorizontalAlignment.Center,
            };
            var text = new TextBlock
            {
                Text = label,
                FontSize = 10.5,
                FontWeight = active ? Microsoft.UI.Text.FontWeights.SemiBold : Microsoft.UI.Text.FontWeights.Normal,
                Foreground = Ui.Brush(active ? "AfterTakeWaveNowBrush" : "AfterTakeSubBrush"),
                HorizontalAlignment = HorizontalAlignment.Center,
                TextTrimming = TextTrimming.CharacterEllipsis,
            };
            var stack = new StackPanel { Spacing = 3, HorizontalAlignment = HorizontalAlignment.Center };
            stack.Children.Add(icon);
            stack.Children.Add(text);

            var host = new Grid();
            host.Children.Add(stack);
            if (badge is { Length: > 0 })
            {
                var pill = new Border
                {
                    Background = Ui.Brush("AfterTakeWaveNowBrush"),
                    CornerRadius = new CornerRadius(8),
                    Padding = new Thickness(4, 0, 4, 0),
                    MinWidth = 15,
                    Height = 15,
                    HorizontalAlignment = HorizontalAlignment.Right,
                    VerticalAlignment = VerticalAlignment.Top,
                    Margin = new Thickness(0, -4, -6, 0),
                    Child = new TextBlock
                    {
                        Text = badge,
                        FontSize = 9.5,
                        FontWeight = Microsoft.UI.Text.FontWeights.Bold,
                        Foreground = Ui.Brush("AfterTakePrimaryInkBrush"),
                        HorizontalAlignment = HorizontalAlignment.Center,
                        VerticalAlignment = VerticalAlignment.Center,
                    },
                };
                host.Children.Add(pill);
            }
            else if (dotBrush is not null || onDot is not null)
            {
                var dot = new Border
                {
                    Width = 7,
                    Height = 7,
                    CornerRadius = new CornerRadius(4),
                    Background = Ui.Brush(dotBrush ?? "AfterTakePositiveBrush"),
                    BorderBrush = Ui.Brush("AfterTakeRailBgBrush"),
                    BorderThickness = new Thickness(1.5),
                    HorizontalAlignment = HorizontalAlignment.Right,
                    VerticalAlignment = VerticalAlignment.Top,
                    Margin = new Thickness(0, -2, 2, 0),
                    Visibility = dotBrush is not null ? Visibility.Visible : Visibility.Collapsed,
                };
                onDot?.Invoke(dot);
                host.Children.Add(dot);
            }

            var b = new Button
            {
                Content = host,
                HorizontalAlignment = HorizontalAlignment.Stretch,
                Padding = new Thickness(2, 7, 2, 6),
                CornerRadius = new CornerRadius(9),
                Background = Ui.Brush(active ? "AfterTakeCardBgBrush" : "AfterTakeClearBrush"),
                BorderBrush = Ui.Brush(active ? "AfterTakeCardEdgeBrush" : "AfterTakeClearBrush"),
                BorderThickness = new Thickness(active ? 1 : 0),
                IsEnabled = enabled,
            };
            b.Resources["ButtonBackgroundPointerOver"] = Ui.Brush(active ? "AfterTakeCardBgBrush" : "AfterTakeSelectedBrush");
            b.Resources["ButtonBackgroundPressed"] = Ui.Brush("AfterTakeSelectedBrush");
            b.Click += (_, _) => click();
            AutomationProperties.SetName(b, label);
            AutomationProperties.SetHelpText(b, Ui.Keys(tip));
            if (itemStatus is not null) AutomationProperties.SetItemStatus(b, itemStatus);
            ToolTipService.SetToolTip(b, Ui.Keys(tip));
            return b;
        }

        var topGroup = new StackPanel { Spacing = 5 };
        var detailBtn = RailBtn(
            _detailStage ? "\uE923" : "\uE922",
            T("정밀"),
            _detailStage,
            T(_detailStage ? "정밀 보기를 닫고 곡 전체 파형만 크게 봐요 (⌘0)" : "확대 파형, 수정본 비교 줄, 스펙트로그램과 스템을 아래에 열어요 (⌘0)"),
            () => _ = Safe(ToggleDetailStageAsync),
            itemStatus: T(_detailStage ? "켜짐" : "꺼짐"));
        AutomationProperties.SetAutomationId(detailBtn, "DetailToggle");
        _detailButton = detailBtn;
        topGroup.Children.Add(detailBtn);

        var spectrumBtn = RailBtn(
            "\uE9D9",
            T("스펙트럼"),
            spectrumActive,
            T(spectrumActive ? "스펙트로그램 레인 숨기기 (⌘2)" : "스펙트로그램 레인 표시 (⌘2)"),
            () => _ = Safe(async () =>
            {
                bool want = !(_detailStage && showSpectrum);
                if (want && !_detailStage) await ToggleDetailStageAsync();
                _core.SetShowSpectrum(want);
                await RefreshStateAsync();
            }),
            itemStatus: T(spectrumActive ? "켜짐" : "꺼짐"));
        AutomationProperties.SetAutomationId(spectrumBtn, "SpectrumToggle");
        topGroup.Children.Add(spectrumBtn);

        var stemsFlyout = new Flyout { Placement = Microsoft.UI.Xaml.Controls.Primitives.FlyoutPlacementMode.RightEdgeAlignedTop };
        stemsFlyout.Opening += (_, _) => stemsFlyout.Content = BuildStemsQuickContent(stemsFlyout);
        var stemsBtn = RailBtn(
            "\uE81E",
            T("스템"),
            _detailStage && showStems && stemCount > 0,
            T("보컬·악기 스템 분리 및 관리"),
            () => { },
            badge: stemCount > 0 ? stemCount.ToString() : null,
            itemStatus: stemCount > 0 ? stemCount.ToString() : T("꺼짐"));
        stemsBtn.Flyout = stemsFlyout;
        AutomationProperties.SetAutomationId(stemsBtn, "StemsButton");
        _stemsButton = stemsBtn;
        topGroup.Children.Add(stemsBtn);

        var lyricsBtn = RailBtn(
            "\uE8EC",
            T("가사"),
            lyricsActive,
            T(hasLyrics ? (lyricsActive ? "가사 레인 숨기기" : "가사 레인 표시") : "불러온 가사가 없어요"),
            () =>
            {
                bool want = !(_detailStage && _prefs.ShowLyrics);
                _prefs.ShowLyrics = want;
                SavePreferences();
                if (want && !_detailStage) _ = Safe(ToggleDetailStageAsync);
                _timeline.Invalidate();
                if (_railHost is not null) KeepFocus(_railHost, () => _railHost.Child = BuildWorkbenchRail());
            },
            enabled: hasLyrics,
            itemStatus: hasLyrics ? T(lyricsActive ? "켜짐" : "꺼짐") : T("불러온 가사가 없어요"));
        AutomationProperties.SetAutomationId(lyricsBtn, "LyricsToggle");
        topGroup.Children.Add(lyricsBtn);

        string? aiDot = _aiStatus switch
        {
            Connection.Connected => "AfterTakePositiveBrush",
            _ => null,
        };
        string aiStatusText = T(_aiStatus == Connection.Connected ? "AI 연결됨" : "AI · 엔진 연결");
        var bottomGroup = new StackPanel { Spacing = 5 };
        bottomGroup.Children.Add(new Border
        {
            Width = 28, Height = 1,
            Background = Ui.Brush("AfterTakeEdgeBrush"),
            HorizontalAlignment = HorizontalAlignment.Center,
            Margin = new Thickness(0, 0, 0, 4),
        });
        _aiDotBorder = null;
        var aiBtn = RailBtn(
            "\uE99A", T("AI"), false, aiStatusText,
            () => _ = Safe(ShowSetupAsync), dotBrush: aiDot,
            onDot: dot => _aiDotBorder = dot,
            itemStatus: aiStatusText);
        AutomationProperties.SetAutomationId(aiBtn, "AiSetup");
        _railAiButton = aiBtn;
        bottomGroup.Children.Add(aiBtn);

        var feedbackBtn = RailBtn(
            "\uE8F2", T("문의"), false, T("문의 · 버그 제보…"),
            () => _ = Safe(ShowFeedbackAsync));
        AutomationProperties.SetAutomationId(feedbackBtn, "FeedbackButton");
        _feedbackButton = feedbackBtn;
        feedbackBtn.Loaded += (_, _) => UpdateFeedbackTip();
        feedbackBtn.SizeChanged += (_, _) => PositionFeedbackTip();
        bottomGroup.Children.Add(feedbackBtn);

        var settingsBtn = RailBtn(
            "\uE713", T("설정"), false, T("설정"),
            () => _ = Safe(ShowSettingsDialogAsync));
        AutomationProperties.SetAutomationId(settingsBtn, "Settings");
        bottomGroup.Children.Add(settingsBtn);

        var root = new Grid
        {
            Width = 64,
            Padding = new Thickness(6, 10, 6, 12),
            Background = Ui.Brush("AfterTakeRailBgBrush"),
            BorderBrush = Ui.Brush("AfterTakeHairlineBrush"),
            BorderThickness = new Thickness(0, 0, 1, 0),
        };
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.Children.Add(topGroup);
        Grid.SetRow(bottomGroup, 2);
        root.Children.Add(bottomGroup);
        return root;
    }

    private void ResetWorkbenchLayout()
    {
        _prefs.GutterWidth = null;
        _prefs.InspectorWidth = null;
        _prefs.OverviewHeight = null;
        _prefs.WaveHeight = null;
        _prefs.SpectroHeight = null;
        _prefs.StemRowHeight = null;
        SavePreferences();
        if (_sideColumn is not null) _sideColumn.Width = new GridLength(TimelineLayout.InspectorDefault);
        _timeline.Invalidate();
    }
}
