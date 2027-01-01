using AfterTake.Core;
using Microsoft.UI.Xaml;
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
    private sealed record Hint(FrameworkElement? Anchor, string Badge, string Title, string Body, Func<Rect?>? Part = null);
    private StackPanel? _tourCard;

    private void ObserveGuides()
    {
        bool spectrum = _detailStage && _state?["folds"]?["show_spectrum"]?.GetValue<bool>() == true;
        bool stems = _state?["folds"]?["has_stems"]?.GetValue<bool>() == true;
        if (_selectedMark != null && _selectedMark != _previousMark) Guide(ContextualGuide.MarkerDetail);
        else if (_previousDetail != null && _previousDetail != _detailStage)
            Guide(_detailStage ? ContextualGuide.DetailOpened : ContextualGuide.DetailClosed);
        else if (_previousSpectrum == false && spectrum) Guide(ContextualGuide.Spectrogram);
        else if (_previousStems == false && stems) Guide(ContextualGuide.Stems);
        _previousStems = stems;
        _previousMark = _selectedMark;
        _previousDetail = _detailStage;
        _previousSpectrum = spectrum;
    }

    private void StartTour(bool library, bool replay = false)
    {
        if (!library && !replay && _state?["marks_unreadable"]?.GetValue<bool>() == true) return;
        if (!_tour.Start(library, replay)) return;
        DrawTour();
    }

    private void Guide(ContextualGuide guide)
    {
        if (_tour.Trigger(guide)) DrawTour();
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
            ContextualGuide.MarkerDetail => new(_songSidePanelHost, "마커 안내", "마커에서 수정본을 만들고 골라요",
                "거슬리는 소리 종류를 고르면 수정본이 자동으로 만들어져요. 원본과 수정본을 번갈아 들어 본 뒤, 아래에서 ‘이걸로 선택’ 또는 ‘원본 유지’를 누르세요."),
            ContextualGuide.CheckupTab => new(_songSidePanelHost, "곡 점검 안내", "곡 점검이 잡음·끊김 후보를 먼저 찾아요",
                "앱이 곡 전체를 훑어 튀는 소리나 끊김을 정리해 둬요. 항목을 눌러 바로 들어 보고, 고칠 곳만 ‘수정본 만들기’나 ‘마커로 남기기’로 넘기세요."),
            ContextualGuide.MasterTab => new(_songSidePanelHost, "완성본 안내", "고른 수정본을 한 곡으로 합치고 마무리해요",
                "선택한 마커들을 원곡에 자연스럽게 이어 붙이고, 음량·고음 다듬기와 스트리밍 코덱 미리듣기까지 여기서 확인한 뒤 저장할 수 있어요."),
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
                "위 탭으로 마커·곡 점검·완성본을 바로 전환하고, 왼쪽 경계선을 끌어 패널 너비를 조절할 수 있어요. 각 탭이나 버튼을 처음 누르면 그 화면에 맞는 짧은 안내도 한 번씩 보여 드려요."),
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
        string count = guide ? "" : $"  {_tour.Index + 1} / {_tour.Count}";
        var header = Across(8, (Row(6, PillBadge(T(hint.Badge) + count)), -1),
            (QuietButton(T(guide ? "모든 안내 끄기" : "건너뛰기"), () =>
            {
                if (guide) _tour.DisableAll(); else _tour.Skip();
                DrawTour();
            }), 0));
        var dots = Row(0);
        if (!guide)
            for (int i = 0; i < _tour.Count; i++)
            {
                int step = i;
                var dot = QuietButton("", () => { _tour.GoTo(step); DrawTour(); });
                dot.Content = new Border { Width = 8, Height = 8, CornerRadius = new CornerRadius(4),
                    Background = Ui.Brush(i == _tour.Index ? "AfterTakeWaveNowBrush" : "AfterTakeRailBrush") };
                dot.Padding = new Thickness(0);
                dot.MinWidth = dot.MinHeight = 24;
                Named(dot, $"{i + 1} / {_tour.Count}", "TourStep." + (i + 1));
                dots.Children.Add(dot);
            }
        var back = QuietButton(T("이전"), () => { _tour.Previous(); DrawTour(); });
        if (_tour.Index == 0) back.Visibility = Visibility.Collapsed;
        var next = PrimaryButton(T(guide ? "알겠어요" : _tour.Index == _tour.Count - 1 ? "시작하기" : "다음"),
            () => { _tour.Next(); DrawTour(); });
        var body = Label(Ui.Keys(T(hint.Body)), 14, color: "AfterTakeSoftBrush");
        body.LineHeight = 21;
        _tourCard = Column(12, header, Label(Ui.Keys(T(hint.Title)), 18, true), body, Across(10, (dots, -1), (back, 0), (next, 0)));
        var card = StudioCard(_tourCard, 20);
        card.Background = Ui.Brush("AfterTakeCardBgBrush");
        card.BorderBrush = Ui.Brush("AfterTakeCardEdgeBrush");
        var layer = new Canvas { Background = Ui.Brush("AfterTakeClearBrush"), TabFocusNavigation = KeyboardNavigationMode.Cycle };
        var shade = Ui.Color("AfterTakeHudColor");
        shade.A = 163;
        var scrim = new Microsoft.UI.Xaml.Shapes.Path { Fill = new SolidColorBrush(shade) };
        var glow = new Border { BorderBrush = Ui.Brush("AfterTakeWaveNowBrush"), BorderThickness = new Thickness(6), Opacity = .28, CornerRadius = new CornerRadius(15) };
        var ring = new Border { BorderBrush = Ui.Brush("AfterTakeWaveNowBrush"), BorderThickness = new Thickness(2), CornerRadius = new CornerRadius(12) };
        layer.Children.Add(scrim);
        layer.Children.Add(glow);
        layer.Children.Add(ring);
        layer.Children.Add(card);
        _root.Children.Add(_overlay = layer);

        void Position()
        {
            double w = layer.ActualWidth, h = layer.ActualHeight;
            if (layer != _overlay || w < 100 || h < 100) return;
            var target = CurrentHint().Anchor;
            if (target?.XamlRoot == null) return;
            // A part of the timeline is where the timeline says it draws it.
            var part = hint.Part?.Invoke();
            var rect = target.TransformToVisual(_root).TransformBounds(part ?? new Rect(0, 0, target.ActualWidth, target.ActualHeight));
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
            Frame(glow, 4);
            Frame(ring, 0);
            card.Width = Math.Min(396, w - 24);
            card.Measure(new Size(card.Width, double.PositiveInfinity));
            double ch = card.DesiredSize.Height;
            double left = (x + right - card.Width) / 2;
            double top = bottom + 14;
            bool leftRailTarget = target == _railHost || target == _detailButton || target == _stemsButton;
            if (leftRailTarget && right <= 80 && right + card.Width + 28 < w)
            {
                left = right + 16;
                top = y;
            }
            else if (top + ch > h - 12)
            {
                if (x > card.Width + 28) { left = x - card.Width - 16; top = (y + bottom - ch) / 2; }
                else if (right + card.Width + 28 < w) { left = right + 16; top = y; }
                else top = y - ch - 14;
            }
            Canvas.SetLeft(card, Math.Clamp(left, 12, Math.Max(12, w - card.Width - 12)));
            Canvas.SetTop(card, Math.Clamp(top, 12, Math.Max(12, h - ch - 12)));
        }
        layer.SizeChanged += (_, _) => Position();
        hint.Anchor?.StartBringIntoView();
        layer.Loaded += (_, _) => { Position(); next.Focus(FocusState.Programmatic); };
    }

    private static PathGeometry Cutout(double w, double h, double x, double y, double r, double b)
    {
        var geometry = new PathGeometry { FillRule = FillRule.EvenOdd };
        var outer = new PathFigure { StartPoint = new Point(), IsClosed = true };
        foreach (var p in new[] { new Point(w, 0), new Point(w, h), new Point(0, h) })
            outer.Segments.Add(new LineSegment { Point = p });
        geometry.Figures.Add(outer);
        const int radius = 12;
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
