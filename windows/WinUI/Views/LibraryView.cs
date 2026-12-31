using AfterTake.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage;
using static AfterTake.StudioUi;
using static AfterTake.Core.Strings;

namespace AfterTake;

public sealed partial class MainWindow
{
    private ProjectListSummary[] _catalog = [];
    private FrameworkElement? _libraryStart, _libraryList, _libraryHero;
    private string _query = "";

    private void BuildLibrary()
    {
        try { _catalog = LibraryCatalog.Scan(ProjectsPath); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            _catalog = [];
            _status = EngineJobs.ErrorMessage(e);
        }
        var page = new Grid { Background = Ui.Brush("AfterTakeCanvasBrush") };
        page.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        page.RowDefinitions.Add(new RowDefinition());
        page.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        var help = Named(QuietButton("?", () => StartTour(true, true)), T("곡 목록 안내 다시 보기"), "ReplayLibrary");
        help.FontSize = 17;
        var top = StudioBar(Across(10, (Row(9, AppIconView(24), Label("AfterTake", 16, true)), -1),
            (Row(7, FeedbackTopBarButton(compact: false), help, SettingButton(false), SettingButton(true), OverflowButton(library: true), AiButton()), 0)), 48);
        page.Children.Add(top);

        var center = Column(20);
        center.MaxWidth = 780;
        center.Margin = new Thickness(24, 36, 24, 30);
        _libraryHero = null;
        if (_catalog.Length == 0)
        {
            center.Children.Add(_libraryHero = EmptyHero());
            center.Children.Add(_libraryStart = Across(16, (StartCard(false, false), -1), (StartCard(true, false), -1)));
            var open = QuietButton(T("기존 프로젝트 열기…"), () => _ = Safe(PickProjectAsync));
            open.HorizontalAlignment = HorizontalAlignment.Center;
            center.Children.Add(_libraryList = open);
        }
        else
        {
            int waiting = _catalog.Sum(x => x.Waiting ?? 0);
            string detail = T("프로젝트 %lld개", _catalog.Length) + "   ·   " +
                (waiting > 0 ? T("고를 것 총 %lld곳", waiting) : T("오디오 파일이나 곡 폴더를 창에 끌어다 놓아 바로 시작하세요"));
            center.Children.Add(Row(13, AppIconView(40), Column(3, Label(T("곡 목록"), 24, true),
                Label(detail, 13, color: waiting > 0 ? "AfterTakeAccentTextBrush" : "AfterTakeSubBrush"))));
            center.Children.Add(_libraryStart = Across(14, (StartCard(false, true), -1), (StartCard(true, true), -1)));
            center.Children.Add(_libraryList = RecentProjects());
        }
        var scroll = new ScrollViewer { Content = center, HorizontalContentAlignment = HorizontalAlignment.Stretch };
        Grid.SetRow(scroll, 1);
        page.Children.Add(scroll);
        scroll.IsEnabled = top.IsHitTestVisible = _importJob == null;
        if (_waitingForSetup || _importJob != null || _status != "AfterTake") PopulateFooter(page);
        var drop = StudioCard(Label(T("또는 이 창에 파일·폴더를 끌어다 놓으세요"), 20, true), 36);
        drop.BorderBrush = Ui.Brush("AfterTakeWaveNowBrush");
        drop.BorderThickness = new Thickness(3);
        drop.HorizontalAlignment = HorizontalAlignment.Center;
        drop.VerticalAlignment = VerticalAlignment.Center;
        drop.Visibility = Visibility.Collapsed;
        drop.IsHitTestVisible = false;
        Grid.SetRow(drop, 1);
        page.Children.Add(drop);
        page.AllowDrop = _importJob == null;
        page.DragOver += (_, e) =>
        {
            if (!e.DataView.Contains(StandardDataFormats.StorageItems)) return;
            e.AcceptedOperation = DataPackageOperation.Copy;
            drop.Visibility = Visibility.Visible;
        };
        page.DragLeave += (_, _) => drop.Visibility = Visibility.Collapsed;
        page.Drop += async (_, e) =>
        {
            drop.Visibility = Visibility.Collapsed;
            if (!e.DataView.Contains(StandardDataFormats.StorageItems)) return;
            var view = e.DataView;
            DragOperationDeferral? deferral = e.GetDeferral();
            try
            {
                await Safe(async () =>
                {
                    var items = (await view.GetStorageItemsAsync()).Select(i => (i.Path, i is StorageFolder)).ToArray();
                    // The files are known: whoever dragged them need not wait for what is said or opened next.
                    deferral.Complete();
                    deferral = null;
                    if (_viewKind == WorkbenchView.Library) await TakeInAsync(items);
                });
            }
            finally { deferral?.Complete(); }
        };
        _contentHost.Children.Add(page);
    }

    private static Border EmptyHero()
    {
        static Border FlowStepPill(int n, string label)
        {
            var number = Label(n.ToString(), 11, true, "AfterTakePrimaryInkBrush");
            number.HorizontalAlignment = HorizontalAlignment.Center;
            var disc = new Border { Width = 19, Height = 19, CornerRadius = new CornerRadius(10), Background = Ui.Brush("AfterTakeInkBrush"), Child = number };
            var pill = StudioCard(Row(7, disc, Label(label, 12, true)), 7);
            pill.CornerRadius = new CornerRadius(18);
            return pill;
        }
        var hero = StudioCard(Column(16,
            Row(16, AppIconView(60), Column(2, Label("AfterTake", 15, true, "AfterTakeSubBrush"), Label(T("곡 목록"), 29, true))),
            Label(T("노래 파일을 불러와 거슬리는 부분을 다듬거나, 새 반주를 만들어 Suno로 곡을 뽑을 수 있어요."), 15, color: "AfterTakeSoftBrush"),
            Row(10, FlowStepPill(1, T("곡 불러오기")), FlowStepPill(2, T("구간 짚고 A/B 비교")), FlowStepPill(3, T("완성본 저장")))), 26);
        var gradient = new LinearGradientBrush { EndPoint = new Windows.Foundation.Point(1, 0.8) };
        gradient.GradientStops.Add(new GradientStop { Color = Ui.Color("AfterTakeWellColor") });
        gradient.GradientStops.Add(new GradientStop { Color = Ui.Color("AfterTakeSurfaceColor"), Offset = 1 });
        hero.Background = gradient;
        return hero;
    }

    private static Border KindBadge(bool beat, double size)
    {
        var icon = new FontIcon { Glyph = beat ? "\uE8D6" : "\uE8EC", FontSize = size / 2,
            Foreground = Ui.Brush(beat ? "AfterTakeSoftBrush" : "AfterTakeWaveNowBrush") };
        var badge = StudioWell(icon, 0);
        badge.Width = badge.Height = size;
        return badge;
    }

    private Border StartCard(bool beat, bool compact)
    {
        var title = Label(T(beat ? (compact ? "새 반주 만들기" : "새 반주(비트) 만들기") : "노래 다듬기"), compact ? 15 : 19, true);
        var action = beat ? OutlineButton(T(compact ? "새 비트…" : "새 비트 만들기…"), () => _ = Safe(CreateBeatAsync))
            : PrimaryButton(T(compact ? "가져오기…" : "노래 파일 가져오기…"), () => _ = Safe(ImportFileAsync));
        AutomationProperties.SetAutomationId(action, beat ? "NewBeat" : "Import");
        // A picker shows files or folders, never both: a song's folder has a button of its own.
        var folder = beat ? null : compact ? SymbolButton("\uE8B7", T("곡 폴더 고르기…"), () => _ = Safe(ImportFolderAsync))
            : OutlineButton(T("곡 폴더 고르기…"), () => _ = Safe(ImportFolderAsync));
        if (folder != null) AutomationProperties.SetAutomationId(folder, "ImportFolder");
        if (compact)
        {
            var sub = Label(T(beat ? "드럼 · 코드 · 베이스를 쌓고 Suno로 곡 만들기" : "MP3 · WAV · ZIP · 폴더 가져오기 또는 드래그앤드롭"), 12, color: "AfterTakeSubBrush");
            return StudioCard(Across(10, (KindBadge(beat, 36), 0), (Column(3, title, sub), -1), (folder is null ? action : Row(6, folder, action), 0)), 14);
        }
        var stack = Column(14, Row(11, KindBadge(beat, 36), title));
        var description = Label(T(beat ? "스타일을 들어 보고 골라 반주를 만든 뒤 AI(Suno)로 노래를 뽑을 수 있어요." :
            "Suno에서 받은 .mp3·.wav·ZIP이나 곡 폴더를 창에 끌어다 놓거나 고르세요. 원본은 그대로 두고 사본으로 작업해요."), 14, color: "AfterTakeSoftBrush");
        description.MinHeight = 64;
        stack.Children.Add(description);
        stack.Children.Add(folder is null ? action : Row(8, action, folder));
        if (!beat)
        {
            var hint = Label(T("또는 이 창에 파일·폴더를 끌어다 놓으세요"), 12, color: "AfterTakeSubBrush");
            hint.Margin = new Thickness(12, 9, 12, 9);
            var area = new Grid();
            area.Children.Add(new Rectangle { Stroke = Ui.Brush("AfterTakeEdgeBrush"), StrokeDashArray = new DoubleCollection { 4, 3 }, RadiusX = 8, RadiusY = 8 });
            area.Children.Add(hint);
            stack.Children.Add(area);
        }
        return StudioCard(stack, 22);
    }

    private FrameworkElement RecentProjects()
    {
        var rows = Column(0);
        if (_catalog.Length <= 4) _query = "";
        TextBox? search = null;
        void ClearSearch()
        {
            if (search is null) return;
            search.Text = "";
            search.Focus(FocusState.Programmatic);
        }
        void Filter()
        {
            rows.Children.Clear();
            foreach (var summary in LibraryCatalog.SortedProjects(_catalog, _prefs.LibrarySort, _query))
            {
                if (rows.Children.Count > 0) rows.Children.Add(new Border { Height = 1, Background = Ui.Brush("AfterTakeLine2Brush") });
                rows.Children.Add(RecentRow(summary));
            }
            if (rows.Children.Count > 0) return;
            var reset = OutlineButton(T("검색 지우기"), ClearSearch);
            reset.HorizontalAlignment = HorizontalAlignment.Left;
            AutomationProperties.SetAutomationId(reset, "ResetSearch");
            rows.Children.Add(StudioWell(Column(10, Label(T("‘%@’와 일치하는 곡이 없어요", _query)), reset), 16));
        }
        var sort = new Border();
        void Sort()
        {
            sort.Child = SegmentedControl([T("최신순"), T("이름순")], _prefs.LibrarySort == "recent" ? 0 : 1, index =>
            {
                _prefs.LibrarySort = index == 0 ? "recent" : "name";
                SavePreferences();
                Sort();
                Filter();
            });
        }
        if (_catalog.Length > 1) Sort();
        var header = Across(12, (Row(8, Label(T("최근 프로젝트"), 17, true), PillBadge(_catalog.Length.ToString())), -1),
            (sort, 0), (QuietButton(T("다른 프로젝트 열기…"), () => _ = Safe(PickProjectAsync)), 0));
        var list = Column(10, header);
        if (_catalog.Length > 4)
        {
            // A single-line TextBox has a clear button of its own, only while it has the focus; this one stays.
            var clear = SymbolButton("\uE711", T("검색 지우기"), ClearSearch);
            AutomationProperties.SetAutomationId(clear, "ClearSearch");
            search = new TextBox { PlaceholderText = T("곡 검색…"), Text = _query, CornerRadius = Ui.Radius("AfterTakeRadiusControl") };
            clear.Visibility = Seen(_query.Length > 0);
            search.TextChanged += (_, _) =>
            {
                _query = search.Text;
                clear.Visibility = Seen(_query.Length > 0);
                Filter();
            };
            list.Children.Add(Across(6, (search, -1), (clear, 0)));
        }
        Filter();
        list.Children.Add(StudioCard(rows, 3));
        return list;
    }

    private Button RecentRow(ProjectListSummary item)
    {
        bool beat = item.Kind == "beat";
        var title = Label(item.Title, 14, true);
        title.MaxLines = 1;
        string status = item.Status switch
        {
            LibraryStatus.Waiting => T("고를 것 %lld곳", item.Waiting),
            LibraryStatus.Done => "✓ " + T("%lld곳 끝남", item.Done),
            LibraryStatus.InProgress => T("마커 %lld개", item.MarkCount),
            LibraryStatus.Unreadable => T("상태 확인 필요"),
            _ => ""
        };
        var pill = PillBadge(status, item.Status is LibraryStatus.Waiting or LibraryStatus.Unreadable);
        if (status.Length == 0) pill.Visibility = Visibility.Collapsed;
        var open = QuietButton("", () => _ = OpenProjectAsync(item.Folder));
        open.HorizontalAlignment = HorizontalAlignment.Stretch;
        open.HorizontalContentAlignment = HorizontalAlignment.Stretch;
        open.MinHeight = 54;
        open.Padding = new Thickness(14, 5, 14, 5);
        open.Content = Across(12, (KindBadge(beat, 30), 0), (title, -1), (PillBadge(T(beat ? "반주" : "노래")), 0),
            (pill, 0), (Label("›", 19, color: "AfterTakeSubBrush"), 0));
        return Named(open, item.Title);
    }
}
