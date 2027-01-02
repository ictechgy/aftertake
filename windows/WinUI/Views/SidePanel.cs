// SidePanel.cs: the song workbench's right side: the markers, the check-up and the finished song.
//
// A part of MainWindow. The panel itself stays while a page is open; a refresh changes what is in it. So the
// scroll position is kept, and nothing is taken away from under something being typed (Redraw.cs). The open
// marker's page is Views/MarkerDetail.cs.

using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using AfterTake.Core;
using static AfterTake.Core.Strings;
using static AfterTake.StudioUi;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace AfterTake;

public sealed partial class MainWindow
{
    private enum Pane { Marks, Checkup, Master }
    private Pane _pane;

    private Grid? _side;
    private Border _sideTabs = null!, _sideTop = null!, _sideFoot = null!;
    private ScrollViewer _sideScroll = null!;
    private Control? _sideFirst;
    private (int Version, Pane Pane, string? Mark) _sidePage;
    private double _listOffset;
    private bool _sideOwed, _looseOpen;
    private ulong? _deletedToken;
    private DateTime _deletedUntil;
    private bool _selectingMarks;
    private readonly Dictionary<string, string> _selectedMarkIds = new(StringComparer.Ordinal);

    private void SwitchPane(Pane pane)
    {
        _pane = pane;
        _selectingMarks = false;
        _selectedMarkIds.Clear();
        ShowWorkbench();
        if (pane != Pane.Marks) Guide(pane == Pane.Checkup ? ContextualGuide.CheckupTab : ContextualGuide.MasterTab);
    }

    private void ResetSidePanel()
    {
        if (_side is not null)
        {
            _side.Children.Clear();
            _side = null;
        }
        if (_sideTabs is not null) _sideTabs.Child = null;
        if (_sideTop is not null) _sideTop.Child = null;
        if (_sideFoot is not null) _sideFoot.Child = null;
        _sideFirst = null;
        _sideOwed = _looseOpen = false;
        _listOffset = 0;
        _note = null;
        _pitchDraft = null;
        _deletedToken = null;
        _selectingMarks = false;
        _selectedMarkIds.Clear();
        _directEditSubpageMarkId = null;
        _editingNoteMarkId = null;
        _compareAiOpen = _compareDirectOpen = _workingDirectOpen = false;
    }

    private JsonObject[] Marks() => (_state?["marks"] as JsonArray)?.OfType<JsonObject>().ToArray() ?? [];

    /// <summary>The panel as the last state read has it. On the page being typed in it waits until that is done.</summary>
    private void RefreshSidePanel()
    {
        if (_songSidePanelHost is null) return;
        var marks = Marks();
        var open = _pane == Pane.Marks ? marks.FirstOrDefault(m => m["id"]?.GetValue<string>() == _selectedMark) : null;
        var page = (_projectVersion, _pane, open is null ? null : _selectedMark);
        bool same = _side is not null && page == _sidePage;
        if (same && TypingIn(_side!))
        {
            _sideOwed = true;
            return;
        }
        _sideOwed = false;
        if (!same) CommitNoteDraft();
        if (_side is null) BuildSide();

        double offset = _sideScroll.VerticalOffset;
        if (!same)
        {
            if (_sidePage is { Pane: Pane.Marks, Mark: null }) _listOffset = offset;
            offset = page is (_, Pane.Marks, null) ? _listOffset : 0;
        }
        _sidePage = page;
        bool byKey = !same && Focused() is Control { FocusState: FocusState.Keyboard } focused && Inside(_side!, focused);
        if (same) KeepFocus(_side!, () => FillSide(marks, open));
        else FillSide(marks, open);
        _sideScroll.UpdateLayout();
        _sideScroll.ChangeView(null, offset, null, true);
        if (byKey) _sideFirst?.Focus(FocusState.Keyboard);
    }

    private void BuildSide()
    {
        _side = new Grid { Background = Ui.Brush("AfterTakePanelBrush") };
        foreach (var height in new[] { new GridLength(46), GridLength.Auto, new GridLength(1, GridUnitType.Star), GridLength.Auto })
            _side.RowDefinitions.Add(new RowDefinition { Height = height });
        _sideTabs = new Border();
        _sideTop = new Border();
        _sideScroll = new ScrollViewer { VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        _sideFoot = new Border();
        FrameworkElement[] rows = [_sideTabs, _sideTop, _sideScroll, _sideFoot];
        for (int i = 0; i < rows.Length; i++)
        {
            Grid.SetRow(rows[i], i);
            _side.Children.Add(rows[i]);
        }
        _songSidePanelHost!.Child = _side;
    }

    private void FillSide(JsonObject[] marks, JsonObject? open)
    {
        Button Tab(Pane pane, string name)
        {
            bool active = _pane == pane;
            var tab = Named(QuietButton(name, () => SwitchPane(pane)), name, "Pane." + pane);
            tab.HorizontalAlignment = HorizontalAlignment.Stretch;
            tab.Height = 28;
            tab.MinHeight = 0;
            tab.Padding = new Thickness(6, 4, 6, 5);
            tab.CornerRadius = new CornerRadius(7);
            tab.BorderThickness = new Thickness(0);
            tab.Background = Ui.Brush(active ? "AfterTakeSegOnBrush" : "AfterTakeClearBrush");
            tab.Foreground = Ui.Brush(active ? "AfterTakeInkBrush" : "AfterTakeSubBrush");
            tab.FontSize = 12.5;
            tab.FontWeight = active ? Microsoft.UI.Text.FontWeights.SemiBold : Microsoft.UI.Text.FontWeights.Normal;
            return tab;
        }
        var pillTrack = new Border
        {
            Background = Ui.Brush("AfterTakeWellBrush"),
            CornerRadius = new CornerRadius(9),
            Padding = new Thickness(3),
            Child = Across(2,
                (Tab(Pane.Marks, T("마커 %lld", marks.Length)), -1),
                (Tab(Pane.Checkup, T("곡 점검")), -1),
                (Tab(Pane.Master, T("완성본")), -1)),
        };
        _sideTabs.Padding = new Thickness(14, 9, 14, 9);
        _sideTabs.BorderBrush = Ui.Brush("AfterTakeHairlineBrush");
        _sideTabs.BorderThickness = new Thickness(0, 0, 0, 1);
        _sideTabs.Child = pillTrack;

        _sideFirst = null;
        _markerAiCard = _markerQuickFixSection = _checkupIntroCard = _masterPolishSection = _masterHeroCard = null;
        if (_pane == Pane.Marks && open is null)
        {
            var liveRevs = SyncSelectedMarkRevisions(marks);
            var top = Column(0, BuildMarksHeader(marks, liveRevs));
            if (StaleBanner() is { } stale) top.Children.Add(stale);
            _sideTop.Child = top;
        }
        else if (_pane == Pane.Marks && open is not null)
        {
            string openId = open["id"]?.GetValue<string>() ?? _selectedMark ?? "";
            _sideTop.Child = BuildMarkerNavHeader(open, openId, _directEditSubpageMarkId == openId);
        }
        else
        {
            _sideTop.Child = StaleBanner();
        }
        var panel = Column(10);
        panel.Padding = new Thickness(14);
        FrameworkElement? foot = null;
        if (_pane == Pane.Master) MasterPane(panel, marks);
        else if (_pane == Pane.Checkup) CheckupPane(panel);
        else if (open is null) MarkList(panel, marks);
        else foot = MarkerPage(panel, open);
        _sideScroll.Content = panel;
        var under = Column(0);
        if (DeletedBar() is { } deleted) under.Children.Add(deleted);
        if (foot is not null) under.Children.Add(foot);
        _sideFoot.Child = under;
    }

    /// <summary>A small heading over a group.</summary>
    private static TextBlock Heading(string text)
    {
        var heading = Label(text, 12, true, "AfterTakeSubBrush");
        heading.Margin = new Thickness(0, 6, 0, 0);
        return heading;
    }

    private static TextBlock Caption(string text, string color = "AfterTakeSubBrush") => Label(text, 12, color: color);

    /// <summary>A core command sent while a control is still being moved: refused, it is a bar, not a crash.</summary>
    private void Send(Action command)
    {
        try { command(); }
        catch (CoreException e) { Notify(EngineJobs.ErrorMessage(e)); }
    }

    // MARK: what stays above and below the page

    /// <summary>Chosen fixes that no longer fit their marker, or whose file is gone. A click opens the first.</summary>
    private Button? StaleBanner()
    {
        string stale = _state is null ? "" : MarkNumbers(_state, "stale_chosen_marks"), missing = _state is null ? "" : MarkNumbers(_state, "missing_chosen_marks");
        if (stale.Length == 0 && missing.Length == 0) return null;
        bool gone = missing.Length > 0;
        string numbers = gone ? missing : stale;
        string text = gone ? T("마커 %@의 수정본 파일이 없어요. 다시 만들거나 원본으로 대체해야 저장할 수 있어요.", numbers)
            : T("마커 %@의 위치나 설정이 바뀌어 고른 이펙트 수정본을 다시 만들어야 해요", numbers);
        int first = (_state![gone ? "missing_chosen_marks" : "stale_chosen_marks"] as JsonArray)![0]!.GetValue<int>();
        var banner = QuietButton("", () => _ = Safe(() => ChangeSong(() =>
        {
            if (Marks().FirstOrDefault(m => m["number"]?.GetValue<int>() == first)?["id"]?.GetValue<string>() is string id) OpenMark(id);
        })));
        banner.Content = Across(8, (new FontIcon { Glyph = "\uE7BA", FontSize = 13, Foreground = Ui.Brush("AfterTakeCautionBrush") }, 0),
            (Label(text, 12), -1), (new FontIcon { Glyph = "\uE76C", FontSize = 10 }, 0));
        banner.HorizontalAlignment = HorizontalAlignment.Stretch;
        banner.HorizontalContentAlignment = HorizontalAlignment.Stretch;
        banner.CornerRadius = new CornerRadius(0);
        banner.Padding = new Thickness(14, 9, 14, 10);
        banner.Background = Ui.Brush("AfterTakeMarkSoftBrush");
        AutomationProperties.SetName(banner, text);
        AutomationProperties.SetAutomationId(banner, "StaleBanner");
        return banner;
    }

    private void OpenMark(string id)
    {
        _pane = Pane.Marks;
        SetSelectedMark(_core.SelectMark(id));
    }

    /// <summary>The marker just deleted, with its way back, for eight seconds (the Mac's DeletedBar).</summary>
    private Border? DeletedBar()
    {
        if (_state?["deleted_mark"] is not JsonObject deleted || deleted["token"]?.GetValue<ulong>() is not ulong token)
        {
            _deletedToken = null;
            return null;
        }
        if (_deletedToken != token)
        {
            _deletedToken = token;
            _deletedUntil = DateTime.UtcNow.AddSeconds(8);
        }
        var title = Label(Strings.Render(deleted["title"]) ?? "", 11, color: "AfterTakeHudInkBrush");
        title.TextWrapping = TextWrapping.NoWrap;
        var undo = QuietButton(T("되돌리기"), () => _ = Safe(() => ChangeSong(_core.UndoDelete)));
        undo.Foreground = Ui.Brush("AfterTakeHudInkBrush");
        undo.BorderBrush = Ui.Brush("AfterTakeHudInkBrush");
        undo.BorderThickness = new Thickness(1);
        AutomationProperties.SetAutomationId(undo, "UndoDelete");
        int count = deleted["count"]?.GetValue<int>() ?? 1;
        string heading = count > 1
            ? T("마커 %lld개 삭제됨", count)
            : T("마커 %lld 삭제됨", deleted["number"]?.GetValue<int>() ?? 0);
        var bar = new Border
        {
            Child = Across(10, (Column(1, Label(heading, 12, true, "AfterTakeHudInkBrush"), title), -1), (undo, 0)),
            Background = Ui.Brush("AfterTakeHudBrush"), CornerRadius = Ui.Radius("AfterTakeRadiusControl"),
            Padding = new Thickness(12, 8, 10, 9), Margin = new Thickness(12),
        };
        AutomationProperties.SetLiveSetting(title, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Polite);
        return bar;
    }

    /// <summary>Every tick: the bar goes once its time is over.</summary>
    private void LetDeletedGo()
    {
        if (_deletedToken is not ulong token || DateTime.UtcNow < _deletedUntil || _projectDir is null || _viewKind != WorkbenchView.Song || _blockingCommand) return;
        _deletedToken = null;
        Send(() => _core.DismissDeleted(token));
        _ = RefreshStateAsync();
    }

    // MARK: the markers

    private async Task ConfirmDeleteMarksAsync(IReadOnlyList<string> ids, IReadOnlyDictionary<string, string>? selectedRevisions = null)
    {
        int version = _projectVersion;
        string? committedNoteMark = CommitNoteDraft();
        await RefreshStateAsync();
        if (_disposed || version != _projectVersion) return;
        string[] requested = ids.Where(id => !string.IsNullOrEmpty(id)).Distinct(StringComparer.Ordinal).ToArray();
        if (requested.Length == 0) return;
        var requestedSet = requested.ToHashSet(StringComparer.Ordinal);
        var grouped = Marks()
            .Where(m => m["id"]?.GetValue<string>() is string id && requestedSet.Contains(id))
            .GroupBy(m => m["id"]!.GetValue<string>(), StringComparer.Ordinal)
            .ToArray();
        if (grouped.Length != requested.Length || grouped.Any(g => g.Count() > 1))
        {
            if (selectedRevisions is not null)
            {
                var validIds = grouped.Where(g => g.Count() == 1).Select(g => g.Key).ToHashSet(StringComparer.Ordinal);
                foreach (string id in requested)
                    if (!validIds.Contains(id)) _selectedMarkIds.Remove(id);
                RefreshSidePanel();
            }
            Notify(T("마커 목록이 바뀌어서 삭제를 취소했어요. 다시 확인해 주세요."));
            return;
        }
        var targets = grouped.Select(g => g.First()).ToArray();
        var expectedRevisions = new Dictionary<string, string>(StringComparer.Ordinal);
        var changedIds = new List<string>();
        foreach (var target in targets)
        {
            string id = target["id"]!.GetValue<string>();
            string? rev = target["revision"]?.GetValue<string>();
            if (string.IsNullOrEmpty(rev))
            {
                changedIds.Add(id);
                continue;
            }
            if (selectedRevisions is not null
                && (!selectedRevisions.TryGetValue(id, out string? pickedRev)
                    || string.IsNullOrEmpty(pickedRev)
                    || (rev != pickedRev && id != committedNoteMark)))
            {
                changedIds.Add(id);
                continue;
            }
            expectedRevisions[id] = rev;
        }
        if (changedIds.Count > 0)
        {
            if (selectedRevisions is not null)
            {
                foreach (string id in changedIds) _selectedMarkIds.Remove(id);
                RefreshSidePanel();
            }
            Notify(T("마커 목록이 바뀌어서 삭제를 취소했어요. 다시 확인해 주세요."));
            return;
        }
        string title;
        string message;
        string primary;
        if (targets.Length == 1)
        {
            var single = targets[0];
            int num = single["number"]?.GetValue<int>() ?? 1;
            string name = Strings.Render(single["name"]) ?? Strings.Render(single["place"]) ?? T("마커");
            title = T("마커 %lld번을 삭제할까요?", num);
            message = Ui.Keys(T("‘%@’ 마커를 삭제해요. 삭제한 뒤에도 ‘되돌리기’나 ⌘Z로 복구할 수 있어요.", name));
            primary = T("마커 삭제");
        }
        else
        {
            title = T("선택한 마커 %lld개를 삭제할까요?", targets.Length);
            message = Ui.Keys(T("선택한 마커 %lld개를 한 번에 삭제해요. 삭제한 뒤에도 ‘되돌리기’나 ⌘Z로 한꺼번에 복구할 수 있어요.", targets.Length));
            primary = T("마커 %lld개 삭제", targets.Length);
        }
        var dialog = new ContentDialog
        {
            Title = title,
            Content = new TextBlock { Text = message, TextWrapping = TextWrapping.Wrap },
            PrimaryButtonText = primary,
            CloseButtonText = T("취소"),
            DefaultButton = ContentDialogButton.Close,
        };
        if (await ShowDialogAsync(dialog) != ContentDialogResult.Primary) return;
        if (_disposed || version != _projectVersion) return;
        string[] removeIds = expectedRevisions.Keys.ToArray();
        try
        {
            await ChangeSong(() =>
            {
                CommitNoteDraft();
                _directEditSubpageMarkId = null;
                _editingNoteMarkId = null;
                _core.DeleteMarks(removeIds, expectedRevisions);
                _selectingMarks = false;
                _selectedMarkIds.Clear();
            });
        }
        catch (CoreException e) when (e.Code == "invalid_argument" && e.Message.Contains("marks_changed", StringComparison.Ordinal))
        {
            await RefreshStateAsync();
            Notify(T("마커 목록이 바뀌어서 삭제를 취소했어요. 다시 확인해 주세요."));
        }
    }

    private Dictionary<string, string> SyncSelectedMarkRevisions(JsonObject[] marks)
    {
        if (marks.Length == 0)
        {
            _selectingMarks = false;
            _selectedMarkIds.Clear();
        }
        var liveRevs = marks
            .Select(m => (Id: m["id"]?.GetValue<string>(), Rev: m["revision"]?.GetValue<string>()))
            .Where(x => !string.IsNullOrEmpty(x.Id))
            .GroupBy(x => x.Id!, StringComparer.Ordinal)
            .Where(g => g.Count() == 1)
            .ToDictionary(g => g.Key, g => g.First().Rev ?? string.Empty, StringComparer.Ordinal);
        foreach (var pair in _selectedMarkIds.ToArray())
        {
            if (!liveRevs.TryGetValue(pair.Key, out string? curRev) || string.IsNullOrEmpty(curRev) || curRev != pair.Value)
                _selectedMarkIds.Remove(pair.Key);
        }
        return liveRevs;
    }

    private Border BuildMarksHeader(JsonObject[] marks, Dictionary<string, string> liveRevs)
    {
        FrameworkElement bar;
        if (_selectingMarks && marks.Length > 0)
        {
            bool allSelected = liveRevs.Count > 0 && _selectedMarkIds.Count == liveRevs.Count;
            var selectAll = OutlineButton(T(allSelected ? "전체 해제" : "전체 선택"), () =>
            {
                if (allSelected) _selectedMarkIds.Clear();
                else
                {
                    _selectedMarkIds.Clear();
                    foreach (var (mid, mrev) in liveRevs)
                        if (!string.IsNullOrEmpty(mrev)) _selectedMarkIds[mid] = mrev;
                }
                RefreshSidePanel();
            });
            AutomationProperties.SetAutomationId(selectAll, "SelectAllMarks");
            var del = OutlineButton(_selectedMarkIds.Count > 0 ? T("삭제 (%lld)", _selectedMarkIds.Count) : T("삭제"),
                () => _ = Safe(() => ConfirmDeleteMarksAsync(_selectedMarkIds.Keys.ToArray(), new Dictionary<string, string>(_selectedMarkIds, StringComparer.Ordinal))));
            del.IsEnabled = _selectedMarkIds.Count > 0;
            del.Foreground = Ui.Brush("AfterTakeAccentTextBrush");
            AutomationProperties.SetAutomationId(del, "DeleteSelectedMarks");
            var done = OutlineButton(T("완료"), () =>
            {
                _selectingMarks = false;
                _selectedMarkIds.Clear();
                RefreshSidePanel();
            });
            AutomationProperties.SetAutomationId(done, "DoneEditMarks");
            ToolTipService.SetToolTip(done, T("마커 편집 끝내기 (Esc)"));
            bar = Across(8, (selectAll, 0), (new Border(), -1), (Row(8, del, done), 0));
        }
        else
        {
            var left = Row(6, Label(T("마커 %lld", marks.Length), 14.5, true));
            int choices = _state?["counts"]?["to_choose"]?.GetValue<int>() ?? 0;
            if (choices > 0)
                left.Children.Add(Button(T("선택 필요 %lld", choices), () => ChangeSong(() => SetSelectedMark(_core.OpenNextToChoose()))));
            var right = Row(8);
            if (marks.Length > 0)
            {
                var edit = OutlineButton(T("편집"), () =>
                {
                    _selectingMarks = true;
                    _selectedMarkIds.Clear();
                    RefreshSidePanel();
                });
                AutomationProperties.SetAutomationId(edit, "EditMarks");
                ToolTipService.SetToolTip(edit, T("마커를 여러 개 골라 한 번에 삭제해요"));
                right.Children.Add(edit);
            }
            var add = Button("+ " + T("마커 추가"), () => ChangeSong(() => SetSelectedMark(_core.AddMark())));
            AutomationProperties.SetAutomationId(add, "AddMark");
            ToolTipService.SetToolTip(add, "M");
            right.Children.Add(add);
            bar = Across(6, (left, -1), (right, 0));
        }
        return new Border
        {
            Height = 44,
            Padding = new Thickness(14, 0, 14, 0),
            BorderBrush = Ui.Brush("AfterTakeHairlineBrush"),
            BorderThickness = new Thickness(0, 0, 0, 1),
            Child = bar,
        };
    }

    private void MarkList(StackPanel panel, JsonObject[] marks)
    {
        if (marks.Length == 0)
        {
            panel.Children.Add(StudioCard(Column(12, Label(T("파형에서 거슬리는 부분을 끌어 표시하세요."), 15, true),
                Button("곡 점검 시작", CheckupAsync))));
        }

        var rows = Column(8);
        foreach (JsonObject mark in marks)
            if (mark["id"]?.GetValue<string>() is string id) rows.Children.Add(MarkRow(mark, id));
        panel.Children.Add(rows);
        LooseFixes(panel);
    }

    private FrameworkElement MarkRow(JsonObject mark, string id)
    {
        int opened = _projectVersion;
        string name = Strings.Render(mark["name"]) ?? Strings.Render(mark["place"]) ?? T("마커");
        string time = Ui.Time(mark["start"]?.GetValue<double>() ?? 0);
        var (status, tone) = MarkStatus(mark, id);
        var title = Label(name, 13, true);
        title.TextWrapping = TextWrapping.NoWrap;
        var at = Caption(time);
        at.FontFamily = new FontFamily("Consolas");
        var words = Row(6, at);
        if (mark["source"]?.GetValue<string>() == "ai") words.Children.Add(Caption("AI"));
        bool checkedForDelete = _selectingMarks && _selectedMarkIds.ContainsKey(id);

        void OnRowClick()
        {
            if (_selectingMarks)
            {
                if (!_selectedMarkIds.Remove(id) && mark["revision"]?.GetValue<string>() is { Length: > 0 } rev)
                    _selectedMarkIds[id] = rev;
                RefreshSidePanel();
                return;
            }
            _ = Safe(async () =>
            {
                string? next = await _core.SelectMarkAsync(id);
                if (_projectVersion != opened) return;
                SetSelectedMark(next);
                await RefreshStateAsync();
            });
        }

        var row = QuietButton("", OnRowClick);
        var lead = _selectingMarks
            ? (FrameworkElement)Row(7,
                new FontIcon
                {
                    Glyph = checkedForDelete ? "\uE73A" : "\uE739",
                    FontSize = 14,
                    Foreground = Ui.Brush(checkedForDelete ? "AfterTakeInkBrush" : "AfterTakeSubBrush"),
                    VerticalAlignment = VerticalAlignment.Center,
                },
                NumberChip(mark))
            : NumberChip(mark);
        row.Content = Across(9, (lead, 0), (Column(3, title, words), -1), (status is null ? new Border() : StatusPill(status, tone), 0));
        row.HorizontalAlignment = HorizontalAlignment.Stretch;
        row.HorizontalContentAlignment = HorizontalAlignment.Stretch;
        row.Padding = new Thickness(12, 10, 12, 10);
        row.MinHeight = 56;
        row.CornerRadius = new CornerRadius(12);
        row.BorderThickness = new Thickness(1);
        row.BorderBrush = Ui.Brush(checkedForDelete ? "AfterTakeEdgeBrush" : "AfterTakeCardEdgeBrush");
        row.Background = Ui.Brush(checkedForDelete ? "AfterTakeSelectedBrush" : "AfterTakeCardBgBrush");
        AutomationProperties.SetName(row, string.Join(", ", new[] { T("마커 %lld", mark["number"]?.GetValue<int>() ?? 0), name, time, status }.Where(s => !string.IsNullOrEmpty(s))));

        var flyout = new MenuFlyout();
        if (_selectingMarks)
        {
            flyout.Items.Add(MenuItem(T(checkedForDelete ? "선택 해제" : "선택"), () => { OnRowClick(); return Task.CompletedTask; }));
            if (_selectedMarkIds.Count > 0)
            {
                flyout.Items.Add(new MenuFlyoutSeparator());
                flyout.Items.Add(MenuItem(
                    _selectedMarkIds.Count == 1 ? T("선택한 마커 삭제…") : T("선택한 마커 %lld개 삭제…", _selectedMarkIds.Count),
                    () => ConfirmDeleteMarksAsync(_selectedMarkIds.Keys.ToArray(), new Dictionary<string, string>(_selectedMarkIds, StringComparer.Ordinal))));
            }
        }
        else
        {
            flyout.Items.Add(MenuItem(T("마커 열기"), () => { OnRowClick(); return Task.CompletedTask; }));
            if (Marks().Length > 1)
                flyout.Items.Add(MenuItem(T("여러 개 선택…"), () =>
                {
                    _selectingMarks = true;
                    _selectedMarkIds.Clear();
                    if (mark["revision"]?.GetValue<string>() is { Length: > 0 } rev) _selectedMarkIds[id] = rev;
                    RefreshSidePanel();
                    return Task.CompletedTask;
                }));
            flyout.Items.Add(new MenuFlyoutSeparator());
            flyout.Items.Add(MenuItem(T("마커 삭제…"), () => ConfirmDeleteMarksAsync([id])));
        }
        row.ContextFlyout = flyout;
        _sideFirst ??= row;

        if (_selectingMarks) return row;
        var trash = SymbolButton("\uE74D", T("마커 삭제…"), () => _ = Safe(() => ConfirmDeleteMarksAsync([id])));
        trash.Opacity = 0;
        var wrap = Across(2, (row, -1), (trash, 30));
        void ShowTrash(bool on) => trash.Opacity = on ? 0.9 : 0;
        bool rowHover = false, trashHover = false, trashFocus = false;
        void SyncTrash() => ShowTrash(rowHover || trashHover || trashFocus);
        wrap.PointerEntered += (_, _) => { rowHover = true; SyncTrash(); };
        wrap.PointerExited += (_, _) => { rowHover = false; SyncTrash(); };
        trash.PointerEntered += (_, _) => { trashHover = true; SyncTrash(); };
        trash.PointerExited += (_, _) => { trashHover = false; SyncTrash(); };
        trash.GotFocus += (_, _) => { trashFocus = true; SyncTrash(); };
        trash.LostFocus += (_, _) => { trashFocus = false; SyncTrash(); };
        return wrap;
    }

    /// <summary>Where a marker stands, in a word, and the colour of the word.</summary>
    private (string? Text, string Tone) MarkStatus(JsonObject mark, string id)
    {
        if (_state?["rendering_mark"]?.GetValue<string>() == id) return (T("만드는 중…"), "AfterTakeSubBrush");
        if (mark["stale"]?.GetValue<bool>() == true) return (T("다시 만들기 필요"), "AfterTakeCautionBrush");
        return mark["state"]?.GetValue<string>() switch
        {
            "fixes" => (T("수정본 %lld개", mark["fixes"]?.GetValue<int>() ?? 0), "AfterTakeInkBrush"),
            "chosen_missing" => (T("지워짐"), "AfterTakeAccentTextBrush"),
            "requested" => (T(mark["request_seen"]?.GetValue<bool>() == true ? "AI가 확인했어요" : "요청 대기"), "AfterTakeSubBrush"),
            "chosen" => ("✓ " + T("선택됨"), "AfterTakeHeardTextBrush"),
            "kept_original" => (T("원본 유지"), "AfterTakeSubBrush"),
            _ => (null, "AfterTakeSubBrush"),
        };
    }

    private static Border StatusPill(string text, string tone)
    {
        var words = Label(text, 11, true, tone);
        words.TextWrapping = TextWrapping.NoWrap;
        var pill = StudioWell(words, 0);
        pill.Padding = new Thickness(8, 2, 8, 3);
        pill.CornerRadius = new CornerRadius(20);
        return pill;
    }

    /// <summary>A marker's number as on the timeline's flags: red while it waits on the user, grey once done.</summary>
    private static Border NumberChip(JsonObject mark)
    {
        bool done = mark["status"]?.GetValue<string>() == "resolved";
        var number = Label((mark["number"]?.GetValue<int>() ?? 0).ToString(), 12, true, done ? "AfterTakeSubBrush" : "AfterTakeMarkToneBrush");
        number.HorizontalAlignment = HorizontalAlignment.Center;
        return new Border
        {
            Child = number, MinWidth = 24, Height = 22, Padding = new Thickness(5, 0, 5, 1), CornerRadius = Ui.Radius("AfterTakeRadiusCell"),
            BorderThickness = new Thickness(done ? 0 : 1), BorderBrush = Ui.Brush("AfterTakeMarkToneBrush"), VerticalAlignment = VerticalAlignment.Center,
            Background = Ui.Brush(done ? "AfterTakeWellBrush" : mark["fixes"]?.GetValue<int>() > 0 ? "AfterTakeMarkSoftBrush" : "AfterTakePanelBrush"),
        };
    }

    /// <summary>Fixes that belong to no marker: to be heard only, folded under one line.</summary>
    private void LooseFixes(StackPanel panel)
    {
        if (_state?["loose_candidates"] is not JsonArray { Count: > 0 } loose) return;
        var head = QuietButton((_looseOpen ? "▾ " : "▸ ") + T("비교용 수정본 %lld", loose.Count), () => { _looseOpen = !_looseOpen; RefreshSidePanel(); });
        panel.Children.Add(head);
        if (!_looseOpen) return;
        panel.Children.Add(Caption(T("마커에 연결되지 않은 수정본이에요. 들어 볼 수만 있고 저장하는 곡에는 들어가지 않아요.")));
        foreach (JsonObject fix in loose.OfType<JsonObject>())
            if (fix["id"]?.GetValue<string>() is string id)
                panel.Children.Add(ListenButton(fix, id, null, null));
    }

    // MARK: the check-up

    private async Task CheckupAsync()
    {
        if (_checkupJobId is not null && _checkupJobProjectVersion == _projectVersion && _manualCheckupRequested)
            return;
        _checkupDismissTimer?.Stop();
        _checkupRunSerial++;
        _pendingCheckupResult = false;
        _checkupResultEpoch++;
        int version = _projectVersion;
        var job = _core.Command(new { type = "RunCheckup" });
        if (EngineJobs.JobOf(job) is not long jobId)
        {
            if (_checkupJobId is null)
            {
                _manualCheckupRequested = false;
                _manualCheckupState = ManualCheckupState.None;
                UpdateCheckupHud();
            }
            return;
        }
        _checkupJobId = jobId;
        _checkupJobProjectVersion = version;
        _manualCheckupRequested = true;
        _manualCheckupState = ManualCheckupState.Running;
        _jobs.TrackLive(jobId);
        if (!_jobs.Busy)
        {
            _jobs.Begin(T("곡 점검 중…"));
            _jobs.Track(jobId);
        }
        UpdateCheckupHud();
        await RefreshStateAsync();
        Guide(ContextualGuide.CheckupTab);
    }

    private void CheckupPane(StackPanel panel)
    {
        var checkup = _state?["checkup"];
        bool running = checkup?["running"]?.GetValue<bool>() == true, ran = checkup?["ran"]?.GetValue<bool>() == true;
        var run = ran && !running ? OutlineButton(T("곡 점검 시작"), () => _ = Safe(CheckupAsync)) : PrimaryButton(T(running ? "곡 점검 중…" : "곡 점검 시작"), () => _ = Safe(CheckupAsync));
        run.IsEnabled = !running;
        _sideFirst = run;
        if (!ran && !running)
        {
            var badge = new Border
            {
                Width = 34, Height = 34,
                CornerRadius = Ui.Radius("AfterTakeRadiusControl"),
                Background = Ui.Brush("AfterTakeWellBrush"),
                Child = new FontIcon
                {
                    Glyph = "\uE721", FontSize = 15, Foreground = Ui.Brush("AfterTakeInkBrush"),
                    HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center,
                },
            };
            run.HorizontalAlignment = HorizontalAlignment.Stretch;
            var introCard = StudioCard(Column(12,
                Across(10,
                    (badge, 0),
                    (Column(2, Label(T("곡 전체 자동 점검"), 14.5, true), Caption(T("소리는 바꾸지 않고 문제 구간만 찾아요"))), -1)),
                run), 14);
            _checkupIntroCard = introCard;
            panel.Children.Add(introCard);
        }
        else
        {
            panel.Children.Add(run);
        }
        var shown = (checkup?["findings"] as JsonArray)?.OfType<JsonObject>().ToArray() ?? [];
        int hidden = checkup?["dismissed"]?.GetValue<int>() ?? 0;
        if (ran && !running && shown.Length == 0)
        {
            // Nothing found and everything put aside are two different answers.
            bool nothing = checkup?["found"]?.GetValue<int>() is null or 0;
            var card = StudioCard(Column(4, Label(T(nothing ? "발견된 문제가 없어요" : "모든 항목을 확인하거나 숨겼어요"), 14, true),
                Caption(T("거슬리는 곳이 있다면 파형을 끌어 표시하세요."))), 14);
            AutomationProperties.SetAutomationId(card, "CheckupEmpty");
            panel.Children.Add(card);
        }
        foreach (var item in shown)
        {
            if (item["id"]?.GetValue<string>() is not string id) continue;
            var actions = Row(4);
            if (item["start"]?.GetValue<double>() is double start)
            {
                double end = item["end"]?.GetValue<double>() ?? start;
                actions.Children.Add(Button("들어 보기", () => ChangeSong(() => _core.ListenAt(start, end))));
                actions.Children.Add(Button(item["fixable"]?.GetValue<bool>() == true ? "수정본 만들기" : "마커로 남기기",
                    () => ChangeSong(() => SetSelectedMark(_core.EasyAccept(id)))));
            }
            actions.Children.Add(QuietButton(T("괜찮아요"), () => _ = Safe(() => ChangeSong(() => _core.DismissFinding(id)))));
            panel.Children.Add(StudioCard(Column(5, Label(Strings.Render(item["easy_title"]) ?? Strings.Render(item["title"]) ?? id, 14, true),
                Label(Strings.Render(item["easy_detail"]) ?? Strings.Render(item["detail"]) ?? ""), Horizontal(actions)), 10));
        }
        if (hidden > 0)
            panel.Children.Add(Button(T("숨긴 항목 %lld곳 다시 보기", hidden), () => ChangeSong(() => _core.ResetDismissedFindings())));
    }

    // MARK: the finished song

    private static string Lufs(double value) => string.Create(System.Globalization.CultureInfo.InvariantCulture, $"{value:0.0} LUFS");
    private static string Peak(double value) => string.Create(System.Globalization.CultureInfo.InvariantCulture, $"{value:0.0} dBTP");

    private void MasterPane(StackPanel panel, JsonObject[] marks)
    {
        var master = _state?["master"] as JsonObject;
        bool stale = master?["out_of_date"]?.GetValue<bool>() == true, busy = _jobs.Busy;
        int chosen = marks.Count(m => m["state"]?.GetValue<string>() == "chosen");

        // The finished song: whether it is as the choices are now, hearing it, making it, saving it.
        var head = Across(8, (Label(T("완성본"), 17, true), -1));
        if (master is not null)
        {
            var status = StatusPill(T(stale ? "다시 만들기 필요" : "최신"), stale ? "AfterTakeCautionBrush" : "AfterTakeHeardTextBrush");
            AutomationProperties.SetAutomationId(status, "MasterStatus");
            head = Across(8, (Label(T("완성본"), 17, true), -1), (status, 0));
        }
        var hero = Column(10, head, Caption(chosen > 0 ? T("선택한 수정본 %lld개를 한 곡으로 합쳐요", chosen) : T("원본에 전체 다듬기와 음량을 적용해요")));
        if (master?["loaded"]?.GetValue<bool>() == true)
        {
            var listen = Button("완성본 듣기", () => ChangeSong(() => _core.ListenMaster()));
            listen.HorizontalAlignment = HorizontalAlignment.Stretch;
            hero.Children.Add(listen);
        }
        if (master?["loudness"] is JsonObject loud)
        {
            double maxDur = master["duration"]?.GetValue<double>()
                ?? _state?["project"]?["duration"]?.GetValue<double>()
                ?? 0.0;
            bool SafeTime(double t) => double.IsFinite(t) && t >= 0.0 && (maxDur <= 0.0 || t <= maxDur + 1.0);
            bool on = loud["on"]?.GetValue<bool>() == true;
            string? eff = loud["effective_mode"]?.GetValue<string>();
            bool usedLimited = eff == "true_peak_limit";
            bool usedDynamic = eff == "loudnorm_dynamic";
            bool peakStopped = on && !usedLimited && !usedDynamic && loud["stopped_by_peak"]?.GetValue<bool>() == true;
            bool missedTarget = on && (usedLimited || usedDynamic) && loud["target_met"]?.GetValue<bool>() == false;
            if (on && !string.IsNullOrEmpty(eff))
            {
                string modeName = eff switch
                {
                    "loudnorm_dynamic" => T("다이내믹 (2-pass EBU R128)"),
                    "true_peak_limit" => T("투명 리미터 (트루피크)"),
                    _ => T("음량 맞춤 (리미터 없음)"),
                };
                string diag = usedLimited && loud["max_gr_db"]?.GetValue<double>() is double gr
                    ? modeName + " · " + T("최대 감쇠 −%.1f dB", gr)
                    : modeName;
                hero.Children.Add(Caption(diag));
            }
            if (missedTarget && loud["after_i"]?.GetValue<double>() is double ai)
                hero.Children.Add(Caption(T("목표 음량에 닿지 못하고 %@로 만들었어요.", Lufs(ai))));
            else if (peakStopped && loud["ceiling"]?.GetValue<double>() is double ceil && loud["after_i"]?.GetValue<double>() is double pai)
            {
                hero.Children.Add(Caption(T("피크가 %@에 닿아 %@에서 멈췄어요. 리미터는 쓰지 않아요.", Peak(ceil), Lufs(pai))));
                if (loud["peak_time_s"]?.GetValue<double>() is double pt && SafeTime(pt))
                {
                    var jump = QuietButton(Ui.Time(pt), () => _ = Safe(() => ChangeSong(() => _core.ListenMaster(Math.Max(0, pt - 1.0), pt + 1.0))));
                    AutomationProperties.SetAutomationId(jump, "Master.PlainPeak");
                    ToolTipService.SetToolTip(jump, T("이곳을 완성본으로 반복해 들어요"));
                    hero.Children.Add(Row(6, Caption(T("가장 높은 곳")), jump));
                }
            }
            if (usedLimited)
            {
                var grTimes = (loud["gr_peaks"] as JsonArray)?.OfType<JsonObject>()
                    .Select(p => p["at"]?.GetValue<double>() ?? double.NaN)
                    .Where(SafeTime)
                    .Take(3)
                    .ToArray() ?? [];
                if (grTimes.Length == 0 && loud["max_gr_time_s"]?.GetValue<double>() is double mt && SafeTime(mt))
                    grTimes = [mt];
                if (grTimes.Length > 0)
                {
                    var row = Row(6, Caption(T("가장 많이 눌린 곳")));
                    int grIdx = 0;
                    foreach (double at in grTimes)
                    {
                        double capturedAt = at;
                        var jump = QuietButton(Ui.Time(capturedAt), () => _ = Safe(() => ChangeSong(() => _core.ListenMaster(Math.Max(0, capturedAt - 1.0), capturedAt + 1.0))));
                        AutomationProperties.SetAutomationId(jump, "Master.GrPeak." + grIdx++);
                        ToolTipService.SetToolTip(jump, T("이곳을 완성본으로 반복해 들어요"));
                        row.Children.Add(jump);
                    }
                    hero.Children.Add(row);
                }
            }
        }
        string makeName = T(master is null ? "완성본 만들기" : "다시 만들기");
        void Make() => _ = Safe(() => MasterAsync(false));
        var make = master is null || stale ? PrimaryButton(makeName, Make) : OutlineButton(makeName, Make);
        make.IsEnabled = !busy;
        make.HorizontalAlignment = HorizontalAlignment.Stretch;
        AutomationProperties.SetAutomationId(make, "MakeMaster");
        hero.Children.Add(make);
        var save = Button("완성본 저장…", () => MasterAsync(true));
        save.IsEnabled = !busy;
        save.HorizontalAlignment = HorizontalAlignment.Stretch;
        hero.Children.Add(save);
        var heroCard = StudioCard(hero, 14);
        _masterHeroCard = heroCard;
        panel.Children.Add(heroCard);
        _sideFirst = make;

        string unchosen = string.Join(", ", marks.Where(m => m["state"]?.GetValue<string>() == "fixes").Select(m => m["number"]?.GetValue<int>()));
        if (unchosen.Length > 0) panel.Children.Add(Caption("⚠ " + T("수정본이 있지만 선택하지 않은 마커 %@: 원본 그대로 들어가요", unchosen), "AfterTakeCautionBrush"));

        if (_state?["master_settings"] is JsonObject settings) MasterSettings(panel, settings);
        CodecPane(panel, master, stale, busy, _state?["master_settings"] as JsonObject);

        var checkRow = QuietButton("", () => _ = Safe(ShowChecklistAsync));
        AutomationProperties.SetName(checkRow, T("발매 전 점검표…"));
        checkRow.HorizontalAlignment = HorizontalAlignment.Stretch;
        checkRow.HorizontalContentAlignment = HorizontalAlignment.Stretch;
        checkRow.Padding = new Thickness(4, 2, 4, 2);
        checkRow.Content = Across(10,
            (new FontIcon { Glyph = "\uE762", FontSize = 15, Foreground = Ui.Brush("AfterTakeSubBrush") }, 0),
            (Column(2, Label(T("발매 전 점검표…"), 13.5, true), Caption(T("음량·라이선스·클리핑 최종 확인"))), -1),
            (new FontIcon { Glyph = "\uE76C", FontSize = 10, Foreground = Ui.Brush("AfterTakeSubBrush") }, 0));
        var openFolder = OutlineButton(T("폴더 열기"), () => _ = Safe(OpenOutputFolderAsync));
        openFolder.HorizontalAlignment = HorizontalAlignment.Stretch;
        panel.Children.Add(StudioCard(Column(10, checkRow, openFolder), 12));
    }

    /// <summary>What the finished song is made with. A change makes the one there is out of date, and says so.</summary>
    private void MasterSettings(StackPanel panel, JsonObject settings)
    {
        void Set(string field, JsonNode value) => _ = Safe(async () =>
        {
            var prev = (JsonObject)settings.DeepClone();
            var next = (JsonObject)settings.DeepClone();
            next[field] = value.DeepClone();
            try
            {
                await ChangeSong(() =>
                {
                    _core.SetMasterSettings(next, prev);
                    // Only update displayed JSON after persistence succeeds so failed writes never diverge.
                    settings[field] = value;
                });
            }
            catch (CoreException e) when (e.Code == "invalid_argument" && e.Message.Contains("master_settings_changed", StringComparison.Ordinal))
            {
                await RefreshStateAsync();
                Notify(T("마스터 설정이 바뀌어 저장을 취소했어요. 설정을 확인한 뒤 다시 저장해 주세요."));
            }
            catch (CoreException)
            {
                await RefreshStateAsync();
                throw;
            }
        });
        bool On(string field) => settings[field]?.GetValue<bool>() == true;
        FrameworkElement Switch(string field, string title, string about)
        {
            var toggle = new ToggleSwitch { IsOn = On(field), OnContent = "", OffContent = "", MinWidth = 0, VerticalAlignment = VerticalAlignment.Center };
            AutomationProperties.SetName(toggle, title);
            AutomationProperties.SetAutomationId(toggle, "Master." + field);
            toggle.Toggled += (_, _) => Set(field, toggle.IsOn);
            return Across(10, (Column(1, Label(title, 13, true), Caption(about)), -1), (toggle, 0));
        }
        var section = Column(10);
        section.Children.Add(Heading(T("곡 전체 다듬기")));
        section.Children.Add(StudioCard(Column(10,
            Switch("denoise", T("전체 배경 잡음 정리"), T("미세한 배경 잡음을 줄여요")),
            Switch("soften", T("날카로운 고음 부드럽게"), T("자극적인 고음을 부드럽게 낮춰요")),
            Switch("polish", T("차가운 쇠맛·기계음 다듬기"), T("거친 고역과 스테레오 지글거림을 정돈해요"))), 12));

        string ceiling = Peak(settings["ceiling"]?.GetValue<double>() ?? -1);
        (string Mode, string Name, string About)[] modes =
        [
            ("gain", T("크기만 조절"), T("원곡 느낌 그대로 크기만 맞춤 · 최고 %@", ceiling)),
            ("true_peak_limit", T("피크 넘침 방지"), T("자연스럽게 크기 키움 · 최고 %@에서 찢어지지 않게 막아줘요", ceiling)),
            ("loudnorm_dynamic", T("스트리밍 표준"), T("음원·방송 표준 방식 · 최고 %@를 넘지 않게 맞춰요", ceiling)),
        ];
        int mode = Math.Max(0, Array.FindIndex(modes, m => m.Mode == settings["loudness_mode"]?.GetValue<string>()));
        var loudness = Column(10, Switch("loudness", T("목표 음량 %@로 맞추기", Lufs(settings["target"]?.GetValue<double>() ?? -14)), modes[mode].About));
        if (On("loudness"))
        {
            var choice = new ComboBox { ItemsSource = modes.Select(m => m.Name).ToArray(), SelectedIndex = mode, HorizontalAlignment = HorizontalAlignment.Stretch };
            AutomationProperties.SetName(choice, T("전체 음량 맞추기"));
            choice.SelectionChanged += (_, _) => { if (choice.SelectedIndex >= 0 && choice.SelectedIndex != mode) Set("loudness_mode", modes[choice.SelectedIndex].Mode); };
            loudness.Children.Add(choice);
        }
        section.Children.Add(Heading(T("전체 음량 맞추기")));
        section.Children.Add(StudioCard(loudness, 12));
        _masterPolishSection = section;
        panel.Children.Add(section);
    }

    private void CodecPane(StackPanel panel, JsonObject? master, bool stale, bool busy, JsonObject? settings)
    {
        if (master is null) return;
        var codecs = (_state?["codec"] as JsonArray)?.OfType<JsonObject>().ToArray() ?? [];
        var summary = _state?["codec_summary"] as JsonObject;
        double currentCeiling = settings?["ceiling"]?.GetValue<double>()
            ?? master["loudness"]?["ceiling"]?.GetValue<double>()
            ?? -1.0;
        bool making = _codecJob is not null;
        var make = OutlineButton(T(making ? "코덱 미리듣기 만드는 중…" : codecs.Length == 0 ? "만들기" : "다시 만들기"), () => _ = Safe(MakeCodecsAsync));
        make.IsEnabled = !making && !busy && !stale;
        ToolTipService.SetToolTip(make, T("완성본을 AAC, Opus, Vorbis로 압축했다 풀어요. 몇 초 걸리고, 완성본은 그대로예요"));
        AutomationProperties.SetAutomationId(make, "MakeCodecs");
        var body = Column(8, Caption(T(stale ? "완성본을 먼저 다시 만든 뒤 비교할 수 있어요" : "음원 사이트 압축 후 찢어지지 않는지 들어 봐요")), make);
        int active = _state?["audio"]?["active_slot"]?.GetValue<int>() ?? 0;
        double maxDur = master["duration"]?.GetValue<double>()
            ?? _state?["project"]?["duration"]?.GetValue<double>()
            ?? 0.0;
        bool SafeTime(double t) => double.IsFinite(t) && t >= 0.0 && (maxDur <= 0.0 || t <= maxDur + 1.0);
        double? nowWorst = null;
        foreach (var codec in codecs)
        {
            if (codec["tp"]?.GetValue<double>() is double t && double.IsFinite(t))
                nowWorst = nowWorst is double cur ? Math.Max(cur, t) : t;
        }
        foreach (var codec in codecs)
        {
            if (codec["ready"]?.GetValue<bool>() != true || codec["preset"]?.GetValue<string>() is not string preset) continue;
            var listen = Button(Strings.Render(codec["name"]) ?? preset, () => ChangeSong(() => _core.ListenCodec(preset)));
            if (codec["slot"]?.GetValue<int>() == active) listen.Background = Ui.Brush("AfterTakeSelectedBrush");
            bool over = codec["over"]?.GetValue<bool>() == true;
            double? tpVal = codec["tp"]?.GetValue<double>();
            var peak = Caption(tpVal is double tp ? Peak(tp) : "", over ? "AfterTakeAccentTextBrush" : "AfterTakeSubBrush");
            var row = Across(8, (listen, 0), (peak, -1));
            if (Strings.Render(codec["note"]) is { Length: > 0 } note) ToolTipService.SetToolTip(row, note);
            body.Children.Add(row);

            if (codec["peak_margin"]?.GetValue<double>() is double pm && double.IsFinite(pm))
            {
                string pmText = string.Create(CultureInfo.InvariantCulture, $"{pm:+0.0;-0.0;0.0} dB");
                body.Children.Add(Caption(T("목표 최대치까지 여유 %@", pmText), pm < 0 ? "AfterTakeAccentTextBrush" : "AfterTakeSubBrush"));
            }

            int overCount = codec["overs"]?["count"]?.GetValue<int>() ?? 0;
            int peakIdx = 0;
            if (overCount > 0)
            {
                var places = (codec["overs"]?["places"] as JsonArray)?.OfType<JsonArray>()
                    .Where(p => p.Count > 0 && p[0]?.GetValue<double>() is double ps && SafeTime(ps))
                    .Take(3)
                    .ToArray() ?? [];
                var overRow = Row(6, Caption(T("0 dBFS를 넘는 곳 %d곳", overCount), "AfterTakeAccentTextBrush"));
                foreach (var p in places)
                {
                    if (p.Count == 0 || p[0]?.GetValue<double>() is not double pStart || !SafeTime(pStart)) continue;
                    double pEnd = p.Count > 1 && p[1]?.GetValue<double>() is double pe && SafeTime(pe) ? pe : pStart;
                    string capturedPreset = preset;
                    var jump = QuietButton(Ui.Time(pStart), () => _ = Safe(() => ChangeSong(() => _core.ListenCodec(capturedPreset, pStart, pEnd))));
                    string peakKey = $"{preset}_{peakIdx++}";
                    AutomationProperties.SetAutomationId(jump, "Codec.Peak." + peakKey);
                    ToolTipService.SetToolTip(jump, T("이곳을 이 압축본으로 반복해 들어요"));
                    overRow.Children.Add(jump);
                }
                body.Children.Add(overRow);
            }
            else if (codec["tp_peaks"] is JsonArray { Count: > 0 } tps)
            {
                var peaks = tps.OfType<JsonObject>()
                    .Select(p => p["at"]?.GetValue<double>() ?? double.NaN)
                    .Where(SafeTime)
                    .Take(3)
                    .ToArray();
                if (peaks.Length > 0)
                {
                    var tpRow = Row(6, Caption(T("목표 최대치를 넘는 곳 %d곳", tps.Count), "AfterTakeAccentTextBrush"));
                    foreach (double at in peaks)
                    {
                        double capturedAt = at;
                        string capturedPreset = preset;
                        var jump = QuietButton(Ui.Time(capturedAt), () => _ = Safe(() => ChangeSong(() => _core.ListenCodec(capturedPreset, capturedAt, capturedAt))));
                        string peakKey = $"{preset}_{peakIdx++}";
                        AutomationProperties.SetAutomationId(jump, "Codec.Peak." + peakKey);
                        ToolTipService.SetToolTip(jump, T("이곳을 이 압축본으로 반복해 들어요"));
                        tpRow.Children.Add(jump);
                    }
                    body.Children.Add(tpRow);
                }
            }
        }

        if (summary?["previous_summary"] is JsonObject prev)
        {
            double builtCeiling = master["loudness"]?["ceiling"]?.GetValue<double>() ?? currentCeiling;
            var parts = new List<string>();
            if (prev["ceiling"]?.GetValue<double>() is double oldCeil && double.IsFinite(oldCeil) && Math.Abs(oldCeil - builtCeiling) > 0.05)
                parts.Add(T("최대치 %@ → %@", Peak(oldCeil), Peak(builtCeiling)));
            if (prev["worst_tp"]?.GetValue<double>() is double oldWorst && double.IsFinite(oldWorst) && nowWorst is double curWorst)
                parts.Add(T("코덱 최고 %@ → %@", Peak(oldWorst), Peak(curWorst)));
            if (parts.Count > 0)
            {
                var prevCaption = Caption(T("이전 비교: %@", string.Join(" · ", parts)));
                AutomationProperties.SetAutomationId(prevCaption, "Codec.PreviousSummary");
                body.Children.Add(prevCaption);
            }
        }

        if (summary?["suggested_ceiling"]?.GetValue<double>() is double suggested
            && double.IsFinite(suggested)
            && suggested < currentCeiling - 0.05
            && settings is not null)
        {
            var lower = OutlineButton(T("목표 최대치 %@로 낮추기", Peak(suggested)), () => _ = Safe(async () =>
            {
                var prevSettings = (JsonObject)settings.DeepClone();
                var nextSettings = (JsonObject)settings.DeepClone();
                nextSettings["ceiling"] = suggested;
                try
                {
                    await ChangeSong(() =>
                    {
                        _core.SetMasterSettings(nextSettings, prevSettings);
                        settings["ceiling"] = suggested;
                    });
                }
                catch (CoreException e) when (e.Code == "invalid_argument" && e.Message.Contains("master_settings_changed", StringComparison.Ordinal))
                {
                    await RefreshStateAsync();
                    Notify(T("마스터 설정이 바뀌어 저장을 취소했어요. 설정을 확인한 뒤 다시 저장해 주세요."));
                }
                catch (CoreException)
                {
                    await RefreshStateAsync();
                    throw;
                }
            }));
            lower.IsEnabled = !busy && !making;
            AutomationProperties.SetAutomationId(lower, "Codec.LowerCeiling");
            ToolTipService.SetToolTip(lower, T("완성본 음량의 최대치를 낮춰 압축본에서 0 dBFS를 넘지 않게 해요. 바꾼 뒤 완성본을 다시 만들어요"));
            body.Children.Add(Column(4, lower, Caption(T("압축본의 피크가 목표 최대치를 넘어요."))));
        }

        panel.Children.Add(Heading(T("코덱 미리듣기")));
        panel.Children.Add(StudioCard(body, 12));
    }

    /// <summary>The finished song through the streaming services' codecs, to hear against it.</summary>
    private async Task MakeCodecsAsync()
    {
        if (_projectDir is null || _jobs.Busy) return;
        var job = _core.Command(new { type = "RunEngine", args = new[] { "codec", _projectDir } });
        _codecJob = EngineJobs.JobOf(job);
        _jobs.Begin(T("코덱 미리듣기 만드는 중…"));
        _jobs.Track(_codecJob);
        UpdateFooter();
        await RefreshStateAsync();
    }
}
