using System.Text.Json.Nodes;
using AfterTake.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.Foundation;
using Windows.System;
using static AfterTake.StudioUi;
using static AfterTake.Core.Strings;

namespace AfterTake;

public sealed partial class MainWindow
{
    private Canvas? _overlay;
    private string? _previousMark;
    private bool? _previousDetail, _previousSpectrum, _previousStems;
    private FrameworkElement? _markerAiCard, _markerQuickFixSection, _checkupIntroCard, _masterPolishSection, _masterHeroCard;
    private sealed record CoachItem(string Glyph, string Label, string Detail);
    private sealed record CoachChip(string Label, string Detail);
    private sealed record Hint(
        FrameworkElement? Anchor,
        string Badge,
        string Title,
        string Body,
        Func<Rect?>? Part = null,
        CoachItem[]? Items = null,
        CoachChip[]? Chips = null,
        CoachItem? Footnote = null,
        bool SidePanelTarget = false);
    private StackPanel? _tourCard;

    private void ObserveGuides()
    {
        bool spectrum = _detailStage && _state?["folds"]?["show_spectrum"]?.GetValue<bool>() == true;
        bool stems = _state?["folds"]?["has_stems"]?.GetValue<bool>() == true;
        if (_selectedMark != null && _selectedMark != _previousMark)
        {
            if (OnboardingLogic.CanShowMarkerDetailGuide(HasMarkerAskAnchors, IsSelectedMarkComparable())) Guide(ContextualGuide.MarkerDetail);
        }
        else if (_previousDetail != null && _previousDetail != _detailStage)
            Guide(_detailStage ? ContextualGuide.DetailOpened : ContextualGuide.DetailClosed);
        else if (_previousSpectrum == false && spectrum) Guide(ContextualGuide.Spectrogram);
        else if (_previousStems == false && stems) Guide(ContextualGuide.Stems);
        _previousStems = stems;
        _previousMark = _selectedMark;
        _previousDetail = _detailStage;
        _previousSpectrum = spectrum;
    }

    private bool HasMarkerAskAnchors => _markerAiCard != null || _markerQuickFixSection != null;

    /// <summary>As <see cref="ShouldHideDecisionBar"/> has it: a fix, shown or put away, or a choice made.</summary>
    private bool IsSelectedMarkComparable()
    {
        int shown = Fixes().Count(), shelved = (_state?["open_mark"]?["archived"] as JsonArray)?.Count ?? 0;
        string? chosen = Marks().FirstOrDefault(m => m["id"]?.GetValue<string>() == _selectedMark)?["chosen"]?.GetValue<string>();
        return shown > 0 || shelved > 0 || chosen != null;
    }

    private void StartTour(bool library, bool replay = false)
    {
        if (!library && !replay && _state?["marks_unreadable"]?.GetValue<bool>() == true) return;
        if (!_tour.Start(library, replay)) return;
        DrawTour();
    }

    private void Guide(ContextualGuide guide)
    {
        int steps = guide switch
        {
            ContextualGuide.MarkerDetail => HasMarkerAskAnchors ? 2 : 1,
            ContextualGuide.MasterTab => 2,
            _ => 1,
        };
        if (_tour.Trigger(guide, steps)) DrawTour();
    }

    private Hint CurrentHint()
    {
        if (_tour.Guide is { } guide) return guide switch
        {
            ContextualGuide.DetailClosed => new(_detailButton ?? (FrameworkElement?)_railHost, "정밀 보기 안내", "정밀 보기를 접어 곡 전체만 크게 봐요",
                "마커·수정본·스템 작업은 사라지지 않고 그대로 유지돼요. 왼쪽 레일의 ‘정밀’ 버튼이나 ⌘0을 다시 누르면 바로 되돌아와요."),
            ContextualGuide.DetailOpened => new(_detailButton ?? (FrameworkElement?)_railHost, "정밀 보기 안내", "정밀 보기가 열렸어요",
                "아래에서 확대 파형·비교 줄·스펙트로그램을 다뤄요. 왼쪽 레일의 ‘정밀(⌘0)’을 다시 누르면 작업은 유지한 채 곡 전체 화면으로 접혀요."),
            ContextualGuide.Stems => new(_stemsButton ?? (FrameworkElement?)_railHost, "스템 분리 안내", "보컬과 악기를 나눠 두었어요",
                "나눈 스템은 마커의 ‘직접 수정’에서 음정을 고치거나 직접 다시 부를 때 쓰여요. 왼쪽 레일 ‘스템’ 메뉴에서 다른 모델로 다시 나누거나 외부 스템을 가져올 수 있어요."),
            ContextualGuide.StemsDownload => new(_stemsButton ?? (FrameworkElement?)_railHost, "스템 다운로드 안내", "처음 한 번만 모델을 받아 이 PC에서 나눠요",
                "처음 분리할 때 AI 모델(약 13~480 MB)을 한 번 내려받고, 다음부터는 저장된 모델로 바로 나눠요. 진행 상황은 창 아래에 나오고, 끝나면 왼쪽 레일 ‘스템’ 버튼에 개수가 표시돼요."),
            ContextualGuide.MarkerDetail => _tour.Count > 1
                ? (_tour.Index == 0
                    ? new(_markerAiCard ?? _songSidePanelHost, "마커 안내", "AI에게 수정을 맡기거나 목록에 담아요",
                        "Claude Code·Codex를 연결하면 메모를 적어 이 마커 수정을 바로 맡길 수 있어요.",
                        Items:
                        [
                            new("\uE71B", "연결 방법", "AI 도구를 한 번 연결하면 대화로 구간을 다듬어요."),
                            new("\uE8C8", "목록에 먼저 담기 · 요청문 복사", "여러 마커를 모아 한꺼번에 맡기거나 요청문을 복사해요."),
                        ],
                        SidePanelTarget: true)
                    : new(_markerQuickFixSection ?? _songSidePanelHost, "마커 안내", "AI 없이도 6가지 소리를 누르면 바로 고쳐요",
                        "거슬리는 소리를 하나 고르면 앱이 즉시 수정본을 만들어요. 원본과 번갈아 들어 본 뒤 ‘이걸로 선택’ 또는 ‘원본 유지’를 누르세요.",
                        Chips:
                        [
                            new("쉬— 하는 잡음", "배경 잡음 제거"),
                            new("톡, 틱 튀는 소리", "클릭·팝 제거"),
                            new("삐— 하고 울리는 소리", "공진·삐 소리 제거"),
                            new("ㅅ 소리가 따가워요", "치찰음 완화"),
                            new("차갑고 쇳소리 같아요", "쇠맛·고역 완화"),
                            new("잘 모르겠어요", "기본 정리로 시험"),
                        ],
                        Footnote: new("\uE9E9", "이펙트로 직접 고치기", "세부 이펙트와 강도를 직접 조절할 수도 있어요."),
                        SidePanelTarget: true))
                : new(_songSidePanelHost, "마커 안내", "마커에서 수정본을 비교하고 골라요",
                    "원본과 수정본을 번갈아 들어 본 뒤 아래에서 ‘이걸로 선택’이나 ‘원본 유지’를 누르세요.",
                    Items:
                    [
                        new("\uE9D9", "다른 소리 다시 고르기", "6가지 소리 선택지로 새 수정본을 바로 만들 수 있어요."),
                        new("\uE9E9", "이펙트로 직접 고치기", "세부 이펙트와 강도를 직접 조절해 비교해요."),
                    ],
                    SidePanelTarget: true),
            ContextualGuide.CheckupTab => new(_checkupIntroCard ?? _songSidePanelHost, "곡 점검 안내", "곡 전체에서 문제 구간을 먼저 찾아요",
                "오디오를 바꾸지 않고 튀는 소리나 끊김 후보만 찾아 정리해 둬요.",
                Items:
                [
                    new("\uE721", "점검 시작", "치찰음·공진음·음량 차이·클리핑·엔딩 5가지를 자동으로 훑어요."),
                    new("\uE768", "항목 눌러 바로 듣기", "발견된 항목을 누르면 그 구간으로 바로 이동해 들어 봐요."),
                    new("\uE73E", "고쳐 보기 · 괜찮아요", "고칠 곳만 마커와 수정본으로 넘기고, 괜찮은 곳은 숨겨요."),
                ],
                SidePanelTarget: true),
            ContextualGuide.MasterTab => _tour.Index == 0
                ? new(_masterPolishSection ?? _songSidePanelHost, "완성본 안내", "곡 전체 다듬기와 목표 음량을 맞춰요",
                    "마커 수정본을 합칠 때 곡 전체에 함께 적용할 마무리를 여기서 켜고 골라요.",
                    Items:
                    [
                        new("\uE771", "곡 전체 다듬기 (스위치 3개)", "배경 잡음·날카로운 고음·쇠맛·기계음 정리를 필요에 맞게 켜요."),
                        new("\uE767", "전체 음량 맞추기 (-14.0 LUFS)", "크기만 조절·피크 넘침 방지·스트리밍 표준 중 원하는 방식을 골라요."),
                    ],
                    SidePanelTarget: true)
                : new(_masterHeroCard ?? _songSidePanelHost, "완성본 안내", "미리듣기로 확인한 뒤 새 파일로 저장해요",
                    "고른 마커들과 위 설정을 한 곡으로 합쳐 들어 본 뒤 최종 저장하세요.",
                    Items:
                    [
                        new("\uE768", "미리듣기 만들기", "완성본을 만들고 ` 키로 원본과 비교하며 스트리밍 코덱 미리듣기까지 확인해요."),
                        new("\uE762", "발매 전 점검표…", "음량·라이선스·클리핑을 저장 전에 마지막으로 확인해요."),
                        new("\uE74E", "고친 곡 저장…", "원본 파일은 그대로 두고 완성된 새 파일로 저장해요."),
                    ],
                    SidePanelTarget: true),
            ContextualGuide.Spectrogram => new(_waveform, "스펙트로그램 안내", "스펙트로그램에서는 특정 주파수 대역만 골라요",
                "가로로 끌면 시간 구간, 위아래로 네모 박스를 끌면 삐 소리·치찰음 같은 특정 주파수 대역만 콕 집어 마킹해요. 대역이 필요 없으면 위쪽 파형에서 끌어도 돼요.",
                () => _timeline.SpectrumArea),
            _ => throw new ArgumentOutOfRangeException()
        };
        if (_tour.Library) return (LibrarySpotlightStep)_tour.Index switch
        {
            LibrarySpotlightStep.ImportSong => new(_libraryStart, "곡 목록", "노래를 불러오거나 새 비트로 시작해요",
                "‘노래 파일 가져오기…’로 .mp3·.wav·ZIP이나 곡 폴더를 열거나 창에 바로 끌어다 놓으세요. 원본은 건드리지 않고 사본으로 작업하며, 새 반주(비트)를 만들어 곡을 뽑을 수도 있어요."),
            LibrarySpotlightStep.ProjectList => new(_libraryHero ?? _libraryList, "곡 목록", "작업하던 곡과 남은 선택을 한눈에 봐요",
                "목록에서 각 곡의 진행 상태(고를 것·마커·끝남)를 확인하고 눌러 이어서 작업해요. 곡이 많아지면 검색으로 찾고, ‘다른 프로젝트 열기…’로 폴더를 고를 수도 있어요."),
            LibrarySpotlightStep.AiStatus => new(_aiPill, "곡 목록", "AI 연결은 선택 사항 · 오른쪽 위에서 확인해요",
                "AI를 연결하지 않아도 직접 수정·스템 분리·완성본 저장을 모두 쓸 수 있어요. Claude Code·Codex 같은 AI를 연결하면 대화로 곡을 다듬고 Suno 반주 작업도 함께할 수 있어요."),
            _ => throw new ArgumentOutOfRangeException()
        };
        return (SongSpotlightStep)_tour.Index switch
        {
            SongSpotlightStep.Mark => new(_waveform, "AfterTake", "어느 파형이든 끌어 마커를 표시해요",
                "곡 전체·확대 파형·스펙트로그램 어디든 거슬리는 구간을 마우스로 끌면 마커가 만들어져요. 스펙트로그램에서는 위아래로 네모 박스를 끌어 특정 주파수 대역만 콕 집을 수도 있어요.",
                () => _timeline.OverviewArea),
            SongSpotlightStep.Stage => new(_railHost, "AfterTake", "왼쪽 레일에서 화면 구성과 도구를 켜고 꺼요",
                "왼쪽 레일 위쪽에서 정밀(⌘0)·스펙트럼(⌘2)·스템·가사 레인을 바로 켜고 끄고, 아래쪽에서 AI 연결·문의·설정을 열어요. 각 레인 경계선을 끌면 너비와 높이를 조절하고, 더블클릭하면 원래 크기로 돌아와요."),
            SongSpotlightStep.Panel => new(_songSidePanelHost, "AfterTake", "오른쪽에서 마커·곡 점검·완성본을 오가요",
                "왼쪽 경계선을 끌어 패널 너비를 조절할 수 있어요. 각 탭이나 마커를 처음 열면 화면에 맞는 안내가 이어져요.",
                Items:
                [
                    new("\uE7C1", "마커", "표시한 구간을 눌러 AI에게 맡기거나, 6가지 소리를 골라 바로 수정본을 만들어요."),
                    new("\uE721", "곡 점검", "곡 전체에서 치찰음·공진음·음량 차이·클리핑·엔딩 후보를 먼저 찾아요."),
                    new("\uE93C", "완성본", "고른 수정본을 합치고 전체 다듬기·음량 맞추기·점검 후 저장해요."),
                ],
                SidePanelTarget: true),
            SongSpotlightStep.Save => new(_saveButton, "AfterTake", "다 골랐으면 여기서 새 파일로 저장해요",
                "마커를 고르기만 해서는 파일이 바뀌지 않아요. 마지막에 ‘고친 곡 저장…’을 누르면 원본은 그대로 두고 새 파일이 만들어져요."),
            _ => throw new ArgumentOutOfRangeException()
        };
    }

    private void OnTourKey(object sender, KeyRoutedEventArgs e)
    {
        if (!_tour.IsOpen) return;
        // Space and Enter press the button that has the focus (skip, back, a dot), as they do everywhere else.
        if (e.Key is VirtualKey.Space or VirtualKey.Enter && _tourCard is { } card && Focused() is Button pressed && Inside(card, pressed)) return;
        switch (e.Key)
        {
            case VirtualKey.Right:
            case VirtualKey.Space:
            case VirtualKey.Enter: _tour.Next(); break;
            case VirtualKey.Left: _tour.Previous(); break;
            case VirtualKey.Escape: _tour.Skip(); break;
            default: return;
        }
        e.Handled = true;
        DrawTour();
    }

    private void DrawTour()
    {
        if (_overlay != null) _root.Children.Remove(_overlay);
        _overlay = null;
        _tourCard = null;
        _contentHost.IsHitTestVisible = _updateBadgeHost.IsHitTestVisible = !_tour.IsOpen;
        _contentHost.TabFocusNavigation = _tour.IsOpen ? KeyboardNavigationMode.Once : KeyboardNavigationMode.Local;
        if (!_tour.IsOpen)
        {
            SavePreferences();
            if (_tour.TakeWelcomeThankYouReady())
                _ = Safe(ShowWelcomeThankYouAsync);
            UpdateFeedbackTip();
            return;
        }
        UpdateFeedbackTip();
        var hint = CurrentHint();
        bool guide = _tour.Guide != null;
        var (glyph, mark) = TourLook();
        string accent = mark ? "AfterTakeMarkToneBrush" : "AfterTakeWaveNowBrush";
        Button quiet = guide
            ? SymbolButton("\uE711", T("닫기"), () => { _tour.Skip(); DrawTour(); }, "Esc")
            : QuietButton("", () => { _tour.Skip(); DrawTour(); });
        if (!guide)
        {
            quiet.Content = Row(8, Label(T("건너뛰기"), 13, color: "AfterTakeSoftBrush"), KeyCap("Esc"));
            AutomationProperties.SetName(quiet, T("건너뛰기"));
        }
        // The button's own padding hangs over the card's, so its words end where the lines below them do.
        quiet.Margin = new Thickness(0, -4, -7, -4);
        var badge = TourBadge(glyph, T(hint.Badge), mark);
        FrameworkElement badgeGroup = guide && _tour.Count > 1
            ? Row(8, badge, Label($"{_tour.Index + 1} / {_tour.Count}", 12, true, "AfterTakeSubBrush"))
            : badge;
        var header = Across(8, (badgeGroup, -1), (quiet, 0));
        FrameworkElement lead;
        if (guide && _tour.Count <= 1) lead = QuietButton(T("모든 안내 끄기"), () => { _tour.DisableAll(); DrawTour(); });
        else
        {
            var steps = Row(0);
            for (int i = 0; i < _tour.Count; i++)
            {
                int step = i;
                bool current = i == _tour.Index;
                var pill = QuietButton("", () => { _tour.GoTo(step); DrawTour(); });
                pill.Content = new Border { Width = current ? 20 : 6, Height = 6, CornerRadius = new CornerRadius(3),
                    Background = Ui.Brush(current ? accent : "AfterTakeFaintBrush") };
                pill.Padding = new Thickness(0);
                pill.MinWidth = pill.MinHeight = 24;
                Named(pill, $"{i + 1} / {_tour.Count}", "TourStep." + (i + 1));
                steps.Children.Add(pill);
            }
            if (!guide)
            {
                var keys = Row(4, KeyCap("←"), KeyCap("→"));
                keys.Margin = new Thickness(8, 0, 0, 0);
                steps.Children.Add(keys);
            }
            lead = steps;
        }
        lead.HorizontalAlignment = HorizontalAlignment.Left;
        // A step's 24px target is wider than the pill in it: its first pill starts under the words.
        lead.Margin = new Thickness(guide && _tour.Count <= 1 ? -7 : _tour.Index == 0 ? -2 : -9, 0, 0, 0);
        var back = OutlineButton(T("이전"), () => { _tour.Previous(); DrawTour(); });
        back.MinHeight = 34;
        if (_tour.Index == 0) back.Visibility = Visibility.Collapsed;
        bool last = _tour.Index >= _tour.Count - 1;
        var next = PrimaryButton(T(guide ? (last ? "알겠어요" : "다음") : (last ? "시작하기" : "다음")),
            () => { _tour.Next(); DrawTour(); });
        next.MinWidth = 64;
        var title = Label(Ui.Keys(T(hint.Title)), 17, true);
        title.LineHeight = 24;
        var body = Label(Ui.Keys(T(hint.Body)), 13, color: "AfterTakeSoftBrush");
        body.LineHeight = 20;
        var content = Column(12, header, Column(5, title, body));
        if (hint.Items is { Length: > 0 } items)
            content.Children.Add(BuildCoachItems(items, mark));
        if (hint.Chips is { Length: > 0 } chips)
            content.Children.Add(BuildCoachChips(chips, hint.Footnote, mark));
        content.Children.Add(Across(8, (lead, -1), (back, 0), (next, 0)));
        _tourCard = content;
        _tourCard.Margin = new Thickness(18, 16, 18, 16);
        var card = TourCard(_tourCard);
        var layer = new Canvas { Background = Ui.Brush("AfterTakeClearBrush"), TabFocusNavigation = KeyboardNavigationMode.Cycle };
        // The shadow's ink: dark in both themes, so the window goes down behind the card and not up to a grey.
        var shade = Ui.Color("AfterTakeShadowColor");
        shade.A = (byte)(Ui.Theme == ElementTheme.Dark ? 168 : 133);
        var scrim = new Microsoft.UI.Xaml.Shapes.Path { Fill = new SolidColorBrush(shade) };
        // A thin line around what is lit, and two bands that fade out from it over the scrim.
        Border Ring(int outset, double thickness, double opacity) => new()
        {
            BorderBrush = Ui.Brush(accent), BorderThickness = new Thickness(thickness), Opacity = opacity,
            CornerRadius = new CornerRadius(CutoutRadius + outset), IsHitTestVisible = false
        };
        var halo = Ring(8, 4, .14);
        var glow = Ring(4, 4, .34);
        var ring = Ring(0, 1.5, 1);
        layer.Children.Add(scrim);
        layer.Children.Add(halo);
        layer.Children.Add(glow);
        layer.Children.Add(ring);
        layer.Children.Add(card);
        _root.Children.Add(_overlay = layer);

        void Position()
        {
            double w = layer.ActualWidth, h = layer.ActualHeight;
            if (layer != _overlay || w < 100 || h < 100) return;
            var target = CurrentHint().Anchor;
            if (hint.SidePanelTarget && (target?.XamlRoot == null || target.ActualHeight < 24))
                target = _songSidePanelHost;
            if (target?.XamlRoot == null) return;
            // A part of the timeline is where the timeline says it draws it.
            var part = hint.Part?.Invoke();
            var rect = target.TransformToVisual(_root).TransformBounds(part ?? new Rect(0, 0, target.ActualWidth, target.ActualHeight));
            Rect? panelBounds = hint.SidePanelTarget && _songSidePanelHost?.XamlRoot != null
                ? _songSidePanelHost.TransformToVisual(_root).TransformBounds(new Rect(0, 0, _songSidePanelHost.ActualWidth, _songSidePanelHost.ActualHeight))
                : null;
            if (panelBounds is { } pb && target != _songSidePanelHost)
            {
                double ix0 = Math.Max(pb.Left + 4, rect.Left - 5);
                double iy0 = Math.Max(pb.Top + 4, rect.Top - 5);
                double ix1 = Math.Min(pb.Right - 4, rect.Right + 5);
                double iy1 = Math.Min(pb.Bottom - 4, rect.Bottom + 5);
                rect = (ix1 - ix0 >= 120 && iy1 - iy0 >= 48)
                    ? new Rect(ix0, iy0, ix1 - ix0, iy1 - iy0)
                    : pb;
            }
            if (rect.Top > h - 32 || rect.Bottom < 32) target.StartBringIntoView();
            double x = Math.Clamp(rect.X - 5, 4, w - 50), y = Math.Clamp(rect.Y - 5, 4, h - 50);
            double right = Math.Clamp(rect.Right + 5, x + 32, w - 4), bottom = Math.Clamp(rect.Bottom + 5, y + 32, h - 4);
            if (target == _libraryList || target == _waveform && part is null) bottom = Math.Min(bottom, y + h * .42);
            scrim.Data = Cutout(w, h, x, y, right, bottom);
            void Frame(Border border, int outset)
            {
                Canvas.SetLeft(border, x - outset);
                Canvas.SetTop(border, y - outset);
                border.Width = right - x + 2 * outset;
                border.Height = bottom - y + 2 * outset;
            }
            Frame(halo, 8);
            Frame(glow, 4);
            Frame(ring, 0);
            card.Width = Math.Min(396, w - 24);
            card.Measure(new Size(card.Width, double.PositiveInfinity));
            double ch = card.DesiredSize.Height;
            double left = (x + right - card.Width) / 2;
            double top = bottom + 16;
            bool leftRailTarget = target == _railHost || target == _detailButton || target == _stemsButton;
            if (hint.SidePanelTarget && panelBounds is { } sideRect && sideRect.Left > card.Width + 28)
            {
                left = sideRect.Left - card.Width - 16;
                top = Math.Clamp(y, 68, Math.Max(68, h - ch - 12));
            }
            else if (leftRailTarget && right <= 80 && right + card.Width + 28 < w)
            {
                left = right + 16;
                top = y;
            }
            else if (top + ch > h - 12)
            {
                if (x > card.Width + 28) { left = x - card.Width - 16; top = (y + bottom - ch) / 2; }
                else if (right + card.Width + 28 < w) { left = right + 16; top = y; }
                else top = y - ch - 16;
            }
            Canvas.SetLeft(card, Math.Clamp(left, 12, Math.Max(12, w - card.Width - 12)));
            Canvas.SetTop(card, Math.Clamp(top, 12, Math.Max(12, h - ch - 12)));
        }
        layer.SizeChanged += (_, _) => Position();
        hint.Anchor?.StartBringIntoView();
        layer.Loaded += (_, _) => { Position(); next.Focus(FocusState.Programmatic); };
    }

    /// <summary>The picture of what the card is about (the rail's own where it has one), and whether it is about marking.</summary>
    private (string Glyph, bool Mark) TourLook()
    {
        if (_tour.Guide is { } guide) return guide switch
        {
            ContextualGuide.Stems => ("\uE81E", false),
            ContextualGuide.StemsDownload => ("\uE896", false),
            ContextualGuide.MarkerDetail => ("\uE7C1", true),
            ContextualGuide.CheckupTab => ("\uE721", true),
            ContextualGuide.MasterTab => ("\uE93C", false),
            ContextualGuide.Spectrogram => ("\uE9D9", true),
            _ => ("\uE923", false)
        };
        if (_tour.Library) return (LibrarySpotlightStep)_tour.Index switch
        {
            LibrarySpotlightStep.ProjectList => ("\uE8FD", true),
            LibrarySpotlightStep.AiStatus => ("\uE99A", false),
            _ => ("\uE8D6", false)
        };
        return (SongSpotlightStep)_tour.Index switch
        {
            SongSpotlightStep.Mark => ("\uE7C1", true),
            SongSpotlightStep.Stage => ("\uE90C", false),
            SongSpotlightStep.Panel => ("\uE90D", false),
            _ => ("\uE74E", false)
        };
    }

    /// <summary>A guide's name, or how far the tour is, beside its picture.</summary>
    private Border TourBadge(string glyph, string name, bool mark)
    {
        string count = $"{_tour.Index + 1} / {_tour.Count}", ink = mark ? "AfterTakeAccentTextBrush" : "AfterTakeWaveNowBrush";
        var words = Label(_tour.Guide != null ? name : count, 12, true, ink);
        if (_tour.Guide == null) AutomationProperties.SetName(words, $"{name} {count}");
        return new Border
        {
            Child = Row(6, new FontIcon { Glyph = glyph, FontSize = 12, Foreground = Ui.Brush(ink) }, words),
            Background = Ui.Brush(mark ? "AfterTakeMarkSoftBrush" : "AfterTakeWaveFillBrush"),
            Padding = new Thickness(10, 4, 10, 5), CornerRadius = new CornerRadius(13),
            HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Center
        };
    }

    /// <summary>A key that does the same as the button by it. Narrator reads the button only.</summary>
    private static Border KeyCap(string key)
    {
        var label = Label(key, 11, color: "AfterTakeSubBrush");
        label.HorizontalAlignment = HorizontalAlignment.Center;
        AutomationProperties.SetAccessibilityView(label, AccessibilityView.Raw);
        return new Border
        {
            Child = label, MinWidth = 20, Height = 18, Padding = new Thickness(5, 0, 5, 1), CornerRadius = new CornerRadius(4),
            BorderBrush = Ui.Brush("AfterTakeEdgeBrush"), BorderThickness = new Thickness(1),
            VerticalAlignment = VerticalAlignment.Center
        };
    }

    /// <summary>Recessed structured legend of real right-panel controls inside a coachmark card.</summary>
    private static Border BuildCoachItems(CoachItem[] items, bool mark)
    {
        string ink = mark ? "AfterTakeAccentTextBrush" : "AfterTakeWaveNowBrush";
        string fill = mark ? "AfterTakeMarkSoftBrush" : "AfterTakeWaveFillBrush";
        var list = Column(0);
        for (int i = 0; i < items.Length; i++)
        {
            if (i > 0)
                list.Children.Add(new Border { Height = 1, Background = Ui.Brush("AfterTakeHairlineBrush") });
            var item = items[i];
            var icon = new Border
            {
                Width = 24, Height = 24, CornerRadius = new CornerRadius(6),
                Background = Ui.Brush(fill), VerticalAlignment = VerticalAlignment.Top,
                Child = new FontIcon { Glyph = item.Glyph, FontSize = 11, Foreground = Ui.Brush(ink),
                    HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center },
            };
            var row = Across(9,
                (icon, 0),
                (Column(1, Label(T(item.Label), 12.5, true), Label(Ui.Keys(T(item.Detail)), 11.5, color: "AfterTakeSubBrush")), -1));
            row.Padding = new Thickness(10, 8, 10, 8);
            list.Children.Add(row);
        }
        return new Border
        {
            Child = list, CornerRadius = new CornerRadius(10),
            Background = Ui.Brush("AfterTakeCanvasBrush"),
            BorderBrush = Ui.Brush("AfterTakeHairlineBrush"), BorderThickness = new Thickness(1),
        };
    }

    /// <summary>Compact 2×3 legend matching the 6 quick-fix sound buttons.</summary>
    private static StackPanel BuildCoachChips(CoachChip[] chips, CoachItem? footnote, bool mark)
    {
        var stack = Column(7);
        var grid = new Grid { ColumnSpacing = 6, RowSpacing = 6 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        for (int i = 0; i < chips.Length; i++)
        {
            int r = i / 2, c = i % 2;
            while (grid.RowDefinitions.Count <= r) grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            var chip = chips[i];
            var tile = new Border
            {
                CornerRadius = new CornerRadius(8),
                Background = Ui.Brush("AfterTakeCanvasBrush"),
                BorderBrush = Ui.Brush("AfterTakeHairlineBrush"), BorderThickness = new Thickness(1),
                Padding = new Thickness(8, 6, 8, 6),
                Child = Column(1, Label(T(chip.Label), 11.5, true), Label(T(chip.Detail), 11, color: "AfterTakeSubBrush")),
            };
            Grid.SetRow(tile, r);
            Grid.SetColumn(tile, c);
            grid.Children.Add(tile);
        }
        stack.Children.Add(grid);
        if (footnote is not null)
        {
            string ink = mark ? "AfterTakeAccentTextBrush" : "AfterTakeWaveNowBrush";
            var foot = Row(6,
                new FontIcon { Glyph = footnote.Glyph, FontSize = 11, Foreground = Ui.Brush(ink), VerticalAlignment = VerticalAlignment.Center },
                Label($"{T(footnote.Label)} — {T(footnote.Detail)}", 11.5, color: "AfterTakeSubBrush"));
            foot.Margin = new Thickness(2, 0, 0, 0);
            stack.Children.Add(foot);
        }
        return stack;
    }

    /// <summary>The card: its edge, a light along the top inside it, and a shadow on the scrim.</summary>
    private static Border TourCard(UIElement content)
    {
        var light = new LinearGradientBrush { StartPoint = new Point(0, 0), EndPoint = new Point(0, 1) };
        light.GradientStops.Add(new GradientStop { Color = Ui.Color("AfterTakeGlowEdgeColor"), Offset = 0 });
        light.GradientStops.Add(new GradientStop { Color = Ui.Color("AfterTakeClearColor"), Offset = .4 });
        var inside = new Grid();
        inside.Children.Add(new Border { BorderBrush = light, BorderThickness = new Thickness(1), CornerRadius = new CornerRadius(15), IsHitTestVisible = false });
        inside.Children.Add(content);
        return new Border
        {
            Child = inside, CornerRadius = new CornerRadius(16), Background = Ui.Brush("AfterTakeCardBgBrush"),
            BorderBrush = Ui.Brush("AfterTakeCardEdgeBrush"), BorderThickness = new Thickness(1),
            Shadow = new ThemeShadow(), Translation = new System.Numerics.Vector3(0, 0, 48)
        };
    }

    private const int CutoutRadius = 12;

    private static PathGeometry Cutout(double w, double h, double x, double y, double r, double b)
    {
        var geometry = new PathGeometry { FillRule = FillRule.EvenOdd };
        var outer = new PathFigure { StartPoint = new Point(), IsClosed = true };
        foreach (var p in new[] { new Point(w, 0), new Point(w, h), new Point(0, h) })
            outer.Segments.Add(new LineSegment { Point = p });
        geometry.Figures.Add(outer);
        const int radius = CutoutRadius;
        var inner = new PathFigure { StartPoint = new Point(x + radius, y), IsClosed = true };
        void Edge(Point end, Point corner, Point turn)
        {
            inner.Segments.Add(new LineSegment { Point = end });
            inner.Segments.Add(new QuadraticBezierSegment { Point1 = corner, Point2 = turn });
        }
        Edge(new(r - radius, y), new(r, y), new(r, y + radius));
        Edge(new(r, b - radius), new(r, b), new(r - radius, b));
        Edge(new(x + radius, b), new(x, b), new(x, b - radius));
        Edge(new(x, y + radius), new(x, y), new(x + radius, y));
        geometry.Figures.Add(inner);
        return geometry;
    }
}
