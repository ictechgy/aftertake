// BeatWorkbenchView.cs: the beat workbench: the transport, the sections, the drum grid with the chords, the mixer
// and what the AI proposes. The piano roll is in Views/BeatPianoRoll.cs.
//
// A part of MainWindow. The hosts stay for as long as the beat is open and only what is in them is built again,
// so a refresh keeps every scroll position; a host that is being typed in waits until that is done.

using System.Text.Json.Nodes;
using AfterTake.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.Storage.Pickers;
using WinRT.Interop;
using static AfterTake.StudioUi;
using static AfterTake.Core.Strings;

namespace AfterTake;

public sealed partial class MainWindow
{
    private string? _beatSectionId;
    private int _beatBar;   // in the section: the drum grid, the chord and the piano roll all show this one
    private bool _beatLooping, _beatMetronome, _beatExporting, _beatOwed, _beatNoticeShown;
    private (double Start, double End)? _beatLoop;
    private Grid? _beatPage;
    private Border _beatHeader = null!, _beatFooter = null!;
    private ScrollViewer _beatSections = null!, _beatEditor = null!, _beatMixer = null!;

    // The Mac's lists (BeatVoices.swift, BeatPresets.swift), with the words it has for them.
    private static readonly string[] KeysSounds = ["ep", "piano", "rhodes", "pad", "acoustic-guitar"];
    private static readonly string[] BassSounds = ["808", "sub-bass", "finger-bass", "synth-bass", "upright-bass"];
    private static readonly string[] LeadSounds =
        ["lead", "pluck", "pad-synth", "bell", "ep", "808", "sub-bass", "piano", "rhodes", "pad", "acoustic-guitar", "electric-guitar",
         "strings", "flute", "brass", "organ", "marimba", "synth-lead", "synth-pad", "finger-bass", "synth-bass", "upright-bass"];
    private static readonly string[] DrumPresets =
        ["boombap", "boombap-full", "lofi", "lofi-full", "trap", "trap-full", "four", "pop", "ballad", "kick-hat", "hats", "none"];
    private static readonly string[] SectionNames = ["전주", "1절", "2절", "후렴", "브릿지", "간주", "후주"];

    private static string SoundName(string sound) => sound switch
    {
        "lead" => T("신스 리드"), "pluck" => T("플럭 신스"), "pad-synth" => T("신스 패드"), "bell" => T("벨"),
        "ep" => T("일렉 피아노"), "piano" => T("그랜드 피아노"), "rhodes" => T("로즈 피아노"), "pad" => T("웜 패드"),
        "acoustic-guitar" => T("어쿠스틱 기타"), "electric-guitar" => T("일렉 기타"), "strings" => T("스트링"),
        "flute" => T("플루트"), "brass" => T("브라스"), "organ" => T("오르간"), "marimba" => T("마림바"),
        "synth-lead" => T("GM 리드"), "synth-pad" => T("GM 패드"), "808" => T("808 베이스"), "sub-bass" => T("서브 베이스"),
        "finger-bass" => T("핑거 베이스"), "synth-bass" => T("신스 베이스"), "upright-bass" => T("업라이트 베이스"),
        _ => sound,
    };

    private static string PresetName(string preset) => T(preset switch
    {
        "boombap" => "붐뱁", "boombap-full" => "붐뱁 꽉 차게", "lofi" => "로파이", "lofi-full" => "로파이 꽉 차게",
        "trap" => "트랩", "trap-full" => "트랩 꽉 차게", "four" => "네 박 킥", "pop" => "팝 기본", "ballad" => "잔잔하게",
        "kick-hat" => "킥과 하이햇", "hats" => "하이햇만", _ => "드럼 없음",
    });

    private bool IsBeatProject => _state?["project"]?["kind"]?.GetValue<string>() == "beat";

    /// <summary>The controls go; what is chosen in the beat stays (a new theme or language builds them again).</summary>
    private void ResetBeatShell()
    {
        _beatPage = null;
        _beatOwed = false;
    }

    /// <summary>Another beat: nothing chosen, and the core's player starts without a loop or a metronome.</summary>
    private void StartBeatView()
    {
        _beatSectionId = _beatClipId = _beatNoteId = _beatNewClipTrack = null;
        _beatClipUnselected = false;
        _beatBar = 0;
        _beatLooping = _beatMetronome = false;
        _beatLoop = null;
        _beatOctave = 4;
        if (_beatNoticeShown) return;
        _beatNoticeShown = true;
        Notify(T("비트 만들기 기능은 현재 베타 모드여서 일부 기능이 완벽하지 않을 수 있어요."), T("비트 만들기 (베타)"), InfoBarSeverity.Informational);
    }

    // MARK: a new beat

    private async Task CreateBeatAsync()
    {
        if (_importJob != null || _opening) return;
        var notice = new ContentDialog
        {
            Title = T("비트 만들기 (베타)"),
            Content = new TextBlock { Text = T("비트 만들기 기능은 현재 베타 모드여서 일부 기능이 완벽하지 않을 수 있어요."), TextWrapping = TextWrapping.Wrap },
            PrimaryButtonText = T("계속하기"),
            CloseButtonText = T("취소"),
            DefaultButton = ContentDialogButton.Primary,
        };
        if (await ShowDialogAsync(notice) != ContentDialogResult.Primary) return;
        _beatNoticeShown = true;

        string[] templates = ["boombap", "lofi", "trap"];
        var title = new TextBox { PlaceholderText = T("새 비트"), MaxLength = 120 };
        AutomationProperties.SetName(title, T("이름"));
        AutomationProperties.SetAutomationId(title, "Beat.Title");
        var template = new ComboBox { ItemsSource = templates.Select(PresetName).ToArray(), SelectedIndex = 0, HorizontalAlignment = HorizontalAlignment.Stretch };
        AutomationProperties.SetName(template, T("스타일"));
        var content = Column(6, Label(T("이름"), 12, color: "AfterTakeSubBrush"), title,
            Label(T("스타일"), 12, color: "AfterTakeSubBrush"), template);
        content.MinWidth = 360;
        var dialog = new ContentDialog
        {
            Title = T("새 반주 만들기"),
            Content = content,
            PrimaryButtonText = T("만들기"),
            CloseButtonText = T("취소"),
            DefaultButton = ContentDialogButton.Primary,
            IsPrimaryButtonEnabled = false,   // a beat is made only with a name, so nothing typed is ever lost to an empty one
        };
        title.TextChanged += (_, _) => dialog.IsPrimaryButtonEnabled = !string.IsNullOrWhiteSpace(title.Text);
        dialog.Opened += (_, _) => title.Focus(FocusState.Programmatic);
        if (await ShowDialogAsync(dialog) != ContentDialogResult.Primary || _importJob != null || _opening || _disposed) return;
        JsonObject created = _core.CreateBeat(title.Text.Trim(), templates[Math.Max(0, template.SelectedIndex)]);
        string? dir = created["dir"]?.GetValue<string>();
        if (string.IsNullOrWhiteSpace(dir)) throw new CoreException("internal", "The core did not return the new project folder.");
        await OpenProjectAsync(dir);
    }

    // MARK: the shell

    private void ShowBeatWorkbench()
    {
        if (_state?["beat"] is not JsonObject beat) { _status = EngineJobs.ErrorMessage("decode"); Notify(_status); ShowLibrary(); return; }
        if (SectionOf(beat) is null)
        {
            _beatSectionId = Sections(beat).FirstOrDefault()?["id"]?.GetValue<string>();
            _beatBar = 0;
        }
        FollowLoop(beat);

        if (_viewKind != WorkbenchView.Beat || _beatPage is null) BuildBeatPage();
        else if (Held()) { _drawOwed = true; return; }
        _drawOwed = _beatOwed = false;

        Fill(_beatHeader, () => _beatHeader.Child = BuildBeatHeader(beat));
        Scroll(_beatSections, () => BuildBeatSections(beat));
        Scroll(_beatEditor, () => BuildBeatEditor(beat));
        Scroll(_beatMixer, () => BuildBeatMixer(beat));
        Fill(_beatFooter, () => _beatFooter.Child = BuildBeatFooter(beat));

        void Fill(FrameworkElement host, Action build)
        {
            if (TypingIn(host)) _beatOwed = true;
            else KeepFocus(host, build);
        }
        void Scroll(ScrollViewer host, Func<FrameworkElement> build) => Fill(host, () =>
        {
            double offset = host.VerticalOffset;
            host.Content = build();
            host.UpdateLayout();
            host.ChangeView(null, offset, null, true);
        });
    }

    private void BuildBeatPage()
    {
        ResetSongShell();
        _timeline.Detach();
        _contentHost.Children.Clear();
        _slotLabel = null; _meterL = null; _meterR = null; _statusLabel = null; _footerPanel = null;
        var page = new Grid { RowSpacing = 1, Background = Ui.Brush("AfterTakeHairlineBrush") };
        foreach (var height in new[] { GridLength.Auto, new GridLength(1, GridUnitType.Star), GridLength.Auto })
            page.RowDefinitions.Add(new RowDefinition { Height = height });
        static ScrollViewer Host(string ground) => new() { VerticalScrollBarVisibility = ScrollBarVisibility.Auto, Background = Ui.Brush(ground) };
        _beatHeader = new Border();
        _beatFooter = new Border();
        _beatSections = Host("AfterTakeSurfaceBrush");
        _beatEditor = Host("AfterTakeCanvasBrush");
        _beatMixer = Host("AfterTakeSurfaceBrush");
        var body = Across(1, (_beatSections, 210), (_beatEditor, -1), (_beatMixer, 290));
        Grid.SetRow(body, 1);
        Grid.SetRow(_beatFooter, 2);
        page.Children.Add(_beatHeader);
        page.Children.Add(body);
        page.Children.Add(_beatFooter);
        _beatPage = page;
        _contentHost.Children.Add(page);
        _viewKind = WorkbenchView.Beat;
        UpdateFeedbackButtonLayout();
    }

    private Task BeatEditAsync(Action edit) => Safe(() => ChangeSong(edit));

    private Task ShowBeatAsync(Action change)
    {
        change();
        ShowBeatWorkbench();
        return Task.CompletedTask;
    }

    // MARK: the header

    private FrameworkElement BuildBeatHeader(JsonObject beat)
    {
        var back = QuietButton("", () => _ = CloseProjectAsync());
        back.Content = IconText("\uE76B", T("곡 목록"));
        Named(back, T("곡 목록"), "BackToLibrary");
        var title = Label(_state?["project"]?["title"]?.GetValue<string>() ?? T("비트"), 15, true);
        title.TextWrapping = TextWrapping.NoWrap;
        var home = SymbolButton("\uE892", T("처음으로"), () => _ = Safe(() => ChangeSong(() => _core.BeatSeek(0))));
        _playButton = PlayButton(() => _ = Safe(() => ChangeSong(() => _core.BeatTogglePlay())));
        ShowPlaying(_core.TrySnapshot(out var snap) && snap.IsPlaying, always: true);
        _timeLabel = Label($"{Ui.Time(snap.Time)} / {Ui.Time(snap.Duration)}", 13, true);
        _timeLabel.FontFamily = new FontFamily("Consolas");
        _timeLabel.TextWrapping = TextWrapping.NoWrap;
        _timeLabel.Width = 130;
        var loop = Switch("\uE8EE", T("구간 반복"), T(_beatLooping ? "구간 반복, 켜짐" : "구간 반복, 꺼짐"), _beatLooping,
            () => _ = Safe(() => ShowBeatAsync(() => _beatLooping = !_beatLooping)));
        var metronome = Switch(null, T("메트로놈"), T("메트로놈"), _beatMetronome, () => _ = Safe(() => ShowBeatAsync(() =>
        {
            _core.BeatSetMetronome(!_beatMetronome);
            _beatMetronome = !_beatMetronome;
        })));
        var undo = SymbolButton("\uE7A7", T("되돌리기"), () => _ = BeatEditAsync(() => _core.BeatUndo()), "Ctrl+Z");
        undo.IsEnabled = _state?["can_undo"]?.GetValue<bool>() == true;
        var redo = SymbolButton("\uE7A6", T("다시 실행"), () => _ = BeatEditAsync(() => _core.BeatRedo()), "Ctrl+Shift+Z");
        redo.IsEnabled = _state?["can_redo"]?.GetValue<bool>() == true;
        var bar = StudioBar(Across(10, (back, 0), (title, -1), (Row(6, home, _playButton, _timeLabel, loop, metronome), 0),
            (Row(2, undo, redo, OverflowButton()), 0)), 56);

        var tempo = Number(T("빠르기"), 50, 200, 1, beat["tempo"]?.GetValue<double>() ?? 92, v => _core.BeatSetTempo(v));
        var swing = Number(T("스윙 바꾸기"), 0.5, 0.75, 0.01, beat["swing"]?.GetValue<double>() ?? 0.5, v => _core.BeatSetSwing(v));
        ToolTipService.SetToolTip(swing, T("스윙: 박 사이 음을 뒤로 밀어 통통 튀게 해요"));
        int root = (int)(beat["key"]?["root"]?.GetValue<double>() ?? 0) % 12;
        bool minor = beat["key"]?["mode"]?.GetValue<string>() == "minor";
        var roots = Choice(T("키"), Enumerable.Range(0, 12).Select(n => BeatProposal.NoteName(n, minor)).ToArray(), root,
            n => _ = BeatEditAsync(() => _core.BeatSetKey(n, minor ? "minor" : "major")));
        var mode = Choice(T("키 바꾸기"), [T("장조"), T("단조")], minor ? 1 : 0,
            n => _ = BeatEditAsync(() => _core.BeatSetKey(root, n == 1 ? "minor" : "major")));
        var settings = Horizontal(Row(16, Field(T("빠르기"), tempo), Field(T("키"), Row(4, roots, mode)), Field(T("스윙 바꾸기"), swing)));
        settings.Padding = new Thickness(14, 6, 14, 6);
        settings.Background = Ui.Brush("AfterTakeSurfaceBrush");

        var header = Column(0, bar, settings);
        if (_state?["needs_mac_audio"]?.GetValue<bool>() == true)
            header.Children.Add(new InfoBar { Severity = InfoBarSeverity.Warning, IsClosable = false, IsOpen = true, Message = EngineJobs.ErrorMessage("mac_beat_audio") });
        if (ProposalBar(beat) is { } proposals) header.Children.Add(proposals);
        return header;

        static Button Switch(string? glyph, string word, string name, bool on, Action toggle)
        {
            var button = OutlineButton("", toggle);
            button.Content = glyph is null ? Label(word, 13) : IconText(glyph, word);
            Named(button, name);
            if (on)
            {
                button.Background = Ui.Brush("AfterTakeSelectedBrush");
                button.BorderBrush = Ui.Brush("AfterTakeInkBrush");
            }
            return button;
        }
    }

    private static StackPanel Field(string name, FrameworkElement control) => Row(6, Label(name, 12, color: "AfterTakeSubBrush"), control);

    /// <summary>A number that is put into the beat as soon as it is entered.</summary>
    private NumberBox Number(string name, double low, double high, double step, double value, Action<double> set,
        Func<CoreException, bool>? onRefused = null)
    {
        var box = new NumberBox { Minimum = low, Maximum = high, SmallChange = step, Value = value, Width = 92,
            SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact, VerticalAlignment = VerticalAlignment.Center };
        AutomationProperties.SetName(box, name);
        int opened = _projectVersion;
        box.ValueChanged += (sender, e) =>
        {
            if (opened != _projectVersion) return;
            if (_blockingCommand || _disposed) { sender.Value = value; return; }
            if (!double.IsFinite(e.NewValue)) sender.Value = value;   // emptied: what was there
            else if (Math.Abs(e.NewValue - value) > 1e-9)
            {
                double prev = value;
                double next = e.NewValue;
                value = next;
                _ = Safe(async () =>
                {
                    try
                    {
                        await ChangeSong(() => set(next));
                    }
                    catch (Exception ex)
                    {
                        value = prev;
                        if (opened == _projectVersion) sender.Value = prev;
                        await RefreshStateAsync();
                        if (ex is CoreException ce && onRefused?.Invoke(ce) == true) return;
                        throw;
                    }
                });
            }
        };
        return box;
    }

    private static ComboBox Choice(string name, string[] items, int selected, Action<int> chosen)
    {
        var box = new ComboBox { ItemsSource = items, SelectedIndex = selected, VerticalAlignment = VerticalAlignment.Center };
        AutomationProperties.SetName(box, name);
        box.SelectionChanged += (_, _) =>
        {
            if (box.SelectedIndex < 0 || box.SelectedIndex == selected) return;
            selected = box.SelectedIndex;
            chosen(selected);
        };
        return box;
    }

    /// <summary>The sounds a row can have; one from the Mac or an older beat that is not in the list is kept as it is.</summary>
    private ComboBox SoundChoice(string name, string[] sounds, string sound, Action<string> set)
    {
        string[] all = sounds.Contains(sound) ? sounds : [sound, .. sounds];
        return Choice(name, all.Select(SoundName).ToArray(), Array.IndexOf(all, sound), n => _ = BeatEditAsync(() => set(all[n])));
    }

    /// <summary>The loop is the chosen section's: it moves with the section, its length and the tempo.</summary>
    private void FollowLoop(JsonObject beat)
    {
        (double, double)? wanted = null;
        if (_beatLooping && BeatGrid.SectionStart(SectionBars(beat), _beatSectionId) is int start)
        {
            double bar = 240 / Math.Max(1, beat["tempo"]?.GetValue<double>() ?? 92);
            wanted = (start * bar, (start + BarsOf(SectionOf(beat)!)) * bar);
        }
        if (wanted == _beatLoop) return;
        _beatLoop = wanted;
        _core.BeatSetLoop(wanted?.Item1, wanted?.Item2, wanted is not null);
    }

    // MARK: AI proposals

    private FrameworkElement? ProposalBar(JsonObject beat)
    {
        var proposals = (_state?["proposals"] as JsonArray)?.OfType<JsonObject>().ToArray() ?? [];
        if (proposals.Length == 0) return null;
        var rows = Column(10);
        foreach (var proposal in proposals)
        {
            string id = proposal["id"]?.GetValue<string>() ?? "", title = BeatProposal.Title(proposal);
            bool stale = BeatProposal.IsStale(proposal, beat);
            var words = Row(8, Label(title, 13, true));
            if (stale) words.Children.Add(PillBadge(T("제안 뒤 비트 수정됨"), accent: true));
            var text = Column(2, words);
            string about = string.Join(" · ", new[] { BeatProposal.Note(proposal), string.Join(", ", BeatProposal.Changes(proposal, beat).Take(4)) }.Where(s => s.Length > 0));
            if (about.Length > 0) text.Children.Add(Label(about, 12, color: "AfterTakeSubBrush"));
            rows.Children.Add(Across(8, (text, -1),
                (Named(PrimaryButton(T(stale ? "그래도 적용" : "적용하기"), () => _ = Safe(() => ApplyProposalAsync(id))), $"{T(stale ? "그래도 적용" : "적용하기")}: {title}", "Beat.Apply"), 0),
                (Named(OutlineButton(T("버리기"), () => _ = BeatEditAsync(() =>
                {
                    _core.BeatDismissProposal(id);
                    Notify(T("AI 제안 닫음: %@", title), severity: InfoBarSeverity.Informational);
                })), $"{T("버리기")}: {title}"), 0)));
        }
        var head = Label(proposals.Length > 1 ? T("AI 제안 (%lld개)", proposals.Length) : T("AI 제안"), 12, true, "AfterTakeSubBrush");
        return new Border
        {
            Child = Column(6, head, new ScrollViewer { Content = rows, MaxHeight = 150, VerticalScrollBarVisibility = ScrollBarVisibility.Auto }),
            Padding = new Thickness(14, 8, 14, 10), Background = Ui.Brush("AfterTakePanelBrush"),
            BorderBrush = Ui.Brush("AfterTakeHairlineBrush"), BorderThickness = new Thickness(0, 1, 0, 0),
        };
    }

    /// <summary>What the proposal changes is read first, against the beat as it is now and not as the bar showed it.</summary>
    private async Task ApplyProposalAsync(string id)
    {
        int opened = _projectVersion;
        JsonObject state = _core.GetBeatState();
        if (state["beat"] is not JsonObject beat) return;
        var proposal = (state["proposals"] as JsonArray)?.OfType<JsonObject>().FirstOrDefault(p => p["id"]?.GetValue<string>() == id);
        if (proposal is null) { await RefreshStateAsync(); return; }
        string seen = beat["updated"]?.GetValue<string>() ?? "";
        bool stale = BeatProposal.IsStale(proposal, beat);
        string title = BeatProposal.Title(proposal), note = BeatProposal.Note(proposal);
        var body = Column(8, Label(title, 14, true));
        if (note.Length > 0) body.Children.Add(Label(note, 13));
        var changes = BeatProposal.Changes(proposal, beat);
        foreach (string change in changes) body.Children.Add(Label("· " + change, 13, color: "AfterTakeSoftBrush"));
        if (stale) body.Children.Add(Label(Ui.Keys(T("지금 적용하면 제안 뒤에 고친 내용이 사라져요. 적용한 뒤에도 ⌘Z로 되돌릴 수 있어요.")), 13));
        if (!await ConfirmAsync(T(stale ? "제안 뒤에 비트를 수정했어요" : "AI 제안 적용"),
                new ScrollViewer { Content = body, MaxHeight = 360 }, T(stale ? "그래도 적용" : "적용하기")) || opened != _projectVersion) return;
        // Edited meanwhile (from another app, or an edit still on its way): what was read is not what would be applied.
        if (_core.GetBeatState()["beat"]?["updated"]?.GetValue<string>() != seen)
        {
            await RefreshStateAsync();
            Notify(T("제안 뒤에 비트를 수정했어요"), severity: InfoBarSeverity.Warning);
            return;
        }
        await ChangeSong(() => _core.BeatApplyProposal(id));
        Notify(Ui.Keys(T("AI 제안을 적용했어요 (⌘Z로 되돌릴 수 있어요)")), severity: InfoBarSeverity.Success);
    }

    // MARK: sections

    private FrameworkElement BuildBeatSections(JsonObject beat)
    {
        var sections = Sections(beat).ToArray();
        var panel = Column(6, Label(T("구간과 패턴"), 14, true));
        panel.Padding = new Thickness(14);
        for (int i = 0; i < sections.Length; i++)
        {
            var section = sections[i];
            int idx = i;
            string id = section["id"]?.GetValue<string>() ?? "", name = NameOf(section);
            var row = QuietButton("", () => _ = Safe(() => ShowBeatAsync(() => ChooseSection(id, 0))));
            row.Content = Across(6, (Label(name, 13, id == _beatSectionId), -1), (Label(T("%lld마디", BarsOf(section)), 12, color: "AfterTakeSubBrush"), 0));
            row.HorizontalAlignment = HorizontalAlignment.Stretch;
            row.HorizontalContentAlignment = HorizontalAlignment.Stretch;
            row.MinHeight = 34;
            Named(row, $"{name} · {T("%lld마디", BarsOf(section))}");
            if (id == _beatSectionId) row.Background = Ui.Brush("AfterTakeSelectedBrush");
            var secMenu = new MenuFlyout();
            var up = MenuItem(T("위로 이동"), () => ChangeSong(() => _core.BeatMoveSection(id, -1)));
            up.IsEnabled = idx > 0;
            var down = MenuItem(T("아래로 이동"), () => ChangeSong(() => _core.BeatMoveSection(id, 1)));
            down.IsEnabled = idx < sections.Length - 1;
            var dup = MenuItem(T("구간 복제"), () => DuplicateSectionAsync(id));
            dup.IsEnabled = sections.Length < 32;
            var remove = MenuItem(T("구간 삭제"), () => ChangeSong(() => _core.BeatRemoveSection(id)));
            remove.IsEnabled = sections.Length > 1;
            secMenu.Items.Add(up);
            secMenu.Items.Add(down);
            secMenu.Items.Add(dup);
            secMenu.Items.Add(new MenuFlyoutSeparator());
            secMenu.Items.Add(remove);
            var more = MenuButton("⋯", secMenu, quiet: true);
            AutomationProperties.SetName(more, $"{T("구간 옮기기")}: {name}");
            panel.Children.Add(Across(4, (row, -1), (more, 0)));
        }
        var menu = new MenuFlyout();
        foreach (string name in SectionNames)
            menu.Items.Add(MenuItem(T(name), () => ChangeSong(() =>
                ChooseSection(_core.BeatAddSection(T(name), 4, "boombap")["id"]?.GetValue<string>(), 0))));
        panel.Children.Add(MenuButton(T("구간 추가"), menu));
        return panel;
    }

    private Task DuplicateSectionAsync(string id) => Safe(async () =>
    {
        try
        {
            await ChangeSong(() => SelectDuplicatedSection(_core.BeatDuplicateSection(id)));
        }
        catch (CoreException ex) when (ex.Code == "invalid_argument" && ex.Message.Contains("128 MIDI clips", StringComparison.Ordinal))
        {
            await RefreshStateAsync();
            Notify(T("MIDI 클립은 최대 %lld개까지 넣을 수 있어요", 128), T("구간 복제"), InfoBarSeverity.Warning);
        }
    });

    private void SelectDuplicatedSection(JsonObject reply)
    {
        string? newId = reply["id"]?.GetValue<string>();
        var clonedMap = reply["cloned_clips"] as JsonObject;
        string? nextClipId = null;
        if (_beatClipId is string curClip && clonedMap?[curClip]?.GetValue<string>() is string mapped)
            nextClipId = mapped;
        else if (_beatNewClipTrack is string newTrack && reply["beat"] is JsonObject updatedBeat && clonedMap is not null)
        {
            var clonedIds = clonedMap.Select(kv => kv.Value?.GetValue<string>()).Where(v => v is not null).ToHashSet();
            nextClipId = Clips(updatedBeat).FirstOrDefault(c => clonedIds.Contains(c["id"]?.GetValue<string>()) && c["track_id"]?.GetValue<string>() == newTrack)?["id"]?.GetValue<string>();
        }
        if (nextClipId is null && clonedMap is not null)
            nextClipId = clonedMap.Select(kv => kv.Value?.GetValue<string>()).FirstOrDefault(v => !string.IsNullOrEmpty(v));

        int targetBar = 0;
        if (nextClipId is not null && reply["beat"] is JsonObject beatAfter && newId is not null)
        {
            var sections = SectionBars(beatAfter);
            var newSec = Sections(beatAfter).FirstOrDefault(s => s["id"]?.GetValue<string>() == newId);
            var clonedClip = Clips(beatAfter).FirstOrDefault(c => c["id"]?.GetValue<string>() == nextClipId);
            if (newSec is not null && clonedClip is not null && BeatGrid.SectionStart(sections, newId) is int newStart)
            {
                int rel = Span(clonedClip).Start - newStart;
                if (rel >= 0 && rel < BarsOf(newSec)) targetBar = rel;
            }
        }
        ChooseSection(newId, targetBar);
        if (nextClipId is not null)
        {
            _beatClipId = nextClipId;
            _beatNewClipTrack = null;
            _beatClipUnselected = false;
        }
        else
        {
            JsonObject? beatAfterEmpty = reply["beat"] as JsonObject;
            string? prevClip = _beatClipId;
            string? prevTrack = _beatNewClipTrack
                ?? (prevClip is not null && beatAfterEmpty is not null
                    ? Clips(beatAfterEmpty).FirstOrDefault(c => c["id"]?.GetValue<string>() == prevClip)?["track_id"]?.GetValue<string>()
                    : null);
            var instruments = beatAfterEmpty is not null ? Instruments(beatAfterEmpty) : [];
            int clipCount = beatAfterEmpty is not null ? Clips(beatAfterEmpty).Length : 0;
            string? newTrack = prevTrack is not null && instruments.Any(t => t["id"]?.GetValue<string>() == prevTrack)
                ? prevTrack
                : instruments.FirstOrDefault()?["id"]?.GetValue<string>();
            _beatClipId = null;
            if (newTrack is not null && clipCount < 128)
            {
                _beatNewClipTrack = newTrack;
                _beatClipUnselected = false;
            }
            else
            {
                _beatNewClipTrack = null;
                _beatClipUnselected = true;
            }
        }
    }

    private void ChooseSection(string? id, int bar)
    {
        _beatSectionId = id;
        _beatBar = bar;
        _beatNoteId = null;
    }

    private static IEnumerable<JsonObject> Sections(JsonObject beat) => (beat["sections"] as JsonArray)?.OfType<JsonObject>() ?? [];
    private JsonObject? SectionOf(JsonObject beat) => Sections(beat).FirstOrDefault(s => s["id"]?.GetValue<string>() == _beatSectionId);
    private static int BarsOf(JsonObject section) => Math.Max(1, (int)(section["bars"]?.GetValue<double>() ?? 4));
    private static string NameOf(JsonObject section) => BeatProposal.RowName(section["name"]?.GetValue<string>() ?? "");
    private static (string Id, int Bars)[] SectionBars(JsonObject beat) =>
        Sections(beat).Select(s => (s["id"]?.GetValue<string>() ?? "", BarsOf(s))).ToArray();

    // MARK: the section's bar: drums and chord

    private FrameworkElement BuildBeatEditor(JsonObject beat)
    {
        var panel = Column(14);
        panel.Padding = new Thickness(16);
        if (SectionOf(beat) is not { } section) return panel;
        string sectionId = _beatSectionId!;
        int bars = BarsOf(section);
        _beatBar = Math.Clamp(_beatBar, 0, bars - 1);
        var bar = Choice(T("마디"), Enumerable.Range(1, bars).Select(n => T("%lld번째 마디", n)).ToArray(), _beatBar,
            n => _ = Safe(() => ShowBeatAsync(() => ChooseSection(sectionId, n))));
        var before = SymbolButton("\uE76B", T("%lld번째 마디", _beatBar), () => _ = Safe(() => ShowBeatAsync(() => ChooseSection(sectionId, _beatBar - 1))));
        var after = SymbolButton("\uE76C", T("%lld번째 마디", _beatBar + 2), () => _ = Safe(() => ShowBeatAsync(() => ChooseSection(sectionId, _beatBar + 1))));
        before.IsEnabled = _beatBar > 0;
        after.IsEnabled = _beatBar < bars - 1;
        var allSections = Sections(beat).ToArray();
        int secIdx = Array.FindIndex(allSections, s => s["id"]?.GetValue<string>() == sectionId);
        string nameNow = NameOf(section);
        int nameOpened = _projectVersion;
        var nameBox = new TextBox { Text = nameNow, Width = 140, MaxLength = 40, VerticalAlignment = VerticalAlignment.Center };
        AutomationProperties.SetName(nameBox, T("구간 이름 바꾸기"));
        void SaveName()
        {
            string typed = nameBox.Text.Trim();
            if (typed.Length == 0) { nameBox.Text = nameNow; return; }
            if (typed == nameNow || nameOpened != _projectVersion) return;
            nameNow = typed;
            _ = BeatEditAsync(() => _core.BeatSetSection(sectionId, name: typed));
        }
        nameBox.LostFocus += (_, _) => SaveName();
        nameBox.KeyDown += (_, e) => { if (e.Key == Windows.System.VirtualKey.Enter) { e.Handled = true; SaveName(); } };
        var barsBox = Number(T("마디 수 바꾸기"), 1, 64, 1, bars, v => _core.BeatSetSection(sectionId, bars: (long)Math.Round(v)), ex =>
        {
            if (ex.Code != "invalid_argument" || !ex.Message.Contains("section_shrink_clips_in_removed_bars", StringComparison.Ordinal))
                return false;
            Notify(T("줄어드는 마디에서 시작하는 MIDI 클립에 음표가 있어 마디 수를 줄일 수 없어요. 피아노 롤에서 해당 클립의 음표를 모두 지운 뒤 다시 줄여 주세요(빈 클립은 함께 정리돼요)."),
                T("마디 수 바꾸기"), InfoBarSeverity.Warning);
            return true;
        });
        var moveUp = SymbolButton("\uE74A", T("위로 이동"), () => _ = BeatEditAsync(() => _core.BeatMoveSection(sectionId, -1)));
        moveUp.IsEnabled = secIdx > 0;
        var moveDown = SymbolButton("\uE74B", T("아래로 이동"), () => _ = BeatEditAsync(() => _core.BeatMoveSection(sectionId, 1)));
        moveDown.IsEnabled = secIdx >= 0 && secIdx < allSections.Length - 1;
        var duplicate = SymbolButton("\uE8C8", T("구간 복제"), () => _ = DuplicateSectionAsync(sectionId));
        duplicate.IsEnabled = allSections.Length < 32;
        panel.Children.Add(Horizontal(Row(8, nameBox, Field(T("마디"), barsBox), moveUp, moveDown, duplicate, before, bar, after)));

        int patternBars = Math.Clamp((int)(section["pattern"]?["bars"]?.GetValue<double>() ?? 1), 1, 4);
        int[] patternChoices = [1, 2, 4];
        int pIdx = Math.Max(0, Array.IndexOf(patternChoices, patternBars));
        var patternBox = Choice(T("패턴 길이 바꾸기"), [T("1마디"), T("2마디"), T("4마디")], pIdx,
            idx => _ = BeatEditAsync(() => _core.BeatSetSection(sectionId, patternBars: patternChoices[idx])));
        var presets = new MenuFlyout();
        foreach (string preset in DrumPresets)
            presets.Items.Add(MenuItem(PresetName(preset), () => ChangeSong(() => _core.BeatApplyDrumPreset(sectionId, preset))));
        panel.Children.Add(Row(10, Label(T("드럼"), 14, true), patternBox, MenuButton(T("드럼 바꾸기"), presets)));
        panel.Children.Add(DrumGrid(beat, section, sectionId, _beatBar % patternBars));

        var chords = (section["chords"] as JsonArray)?.Select(c => c?.GetValue<string>()).ToArray() ?? [];
        string chordNow = chords.Length == 0 ? "" : chords[_beatBar % chords.Length] ?? "";
        int chordBar = _beatBar, opened = _projectVersion;
        var chord = new TextBox { Text = chordNow, Width = 120, MaxLength = 12, VerticalAlignment = VerticalAlignment.Center };
        AutomationProperties.SetName(chord, T("%lld번째 마디의 코드 바꾸기", chordBar + 1));
        void SaveChord()
        {
            string typed = chord.Text.Trim();
            if (typed == chordNow || opened != _projectVersion) return;
            chordNow = typed;
            _ = BeatEditAsync(() => _core.BeatSetSection(sectionId, chords: AfterTakeCoreClient.WithChord(chords, chordBar, typed)));
        }
        chord.LostFocus += (_, _) => SaveChord();
        chord.KeyDown += (_, e) => { if (e.Key == Windows.System.VirtualKey.Enter) { e.Handled = true; SaveChord(); } };
        panel.Children.Add(Row(10, Label(T("코드"), 14, true), chord, Label(string.Join(" – ", chords.Select(c => string.IsNullOrEmpty(c) ? "—" : c)), 12, color: "AfterTakeSubBrush")));

        AddPianoRoll(panel, beat);
        return panel;
    }

    private FrameworkElement DrumGrid(JsonObject beat, JsonObject section, string sectionId, int patternBar)
    {
        var grid = StepGrid(96);
        var hits = section["pattern"]?["hits"] as JsonObject;
        int row = 0;
        foreach (var track in (beat["tracks"] as JsonArray)?.OfType<JsonObject>() ?? [])
        {
            string id = track["id"]?.GetValue<string>() ?? "", name = BeatProposal.RowName(track["name"]?.GetValue<string>() ?? id);
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            PlaceInGrid(grid, Label(name, 12), 0, ++row);
            var steps = (hits?[id] as JsonArray)?.OfType<JsonObject>().Select(h => (int)(h["step"]?.GetValue<double>() ?? -1)).ToHashSet() ?? [];
            for (int column = 0; column < BeatGrid.StepsPerBar; column++)
            {
                int step = patternBar * BeatGrid.StepsPerBar + column;
                bool on = steps.Contains(step);
                var cell = GridCell(on ? "●" : "·", $"{name} {column + 1}{(on ? " ●" : "")}", 32,
                    on ? "AfterTakeWaveNowBrush" : column % 4 == 0 ? "AfterTakeSelectedBrush" : "AfterTakeButtonBrush", on ? "AfterTakePrimaryInkBrush" : "AfterTakeInkBrush");
                cell.Click += (_, _) => _ = BeatEditAsync(() => _core.BeatToggleHit(sectionId, id, step));
                PlaceInGrid(grid, cell, column + 1, row);
            }
        }
        return Horizontal(grid);
    }

    /// <summary>A bar of sixteen steps behind the names of its rows, with the steps counted over it.</summary>
    private static Grid StepGrid(double names)
    {
        var grid = new Grid { ColumnSpacing = 2, RowSpacing = 2, Padding = new Thickness(0, 0, 0, 12) };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(names) });
        grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        for (int column = 0; column < BeatGrid.StepsPerBar; column++)
        {
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            var number = Label((column + 1).ToString(), 11, column % 4 == 0, "AfterTakeSubBrush");
            number.HorizontalAlignment = HorizontalAlignment.Center;
            PlaceInGrid(grid, number, column + 1, 0);
        }
        return grid;
    }

    private static Button GridCell(string mark, string name, double height, string ground, string ink)
    {
        var cell = new Button
        {
            Content = mark, Width = 34, Height = height, MinWidth = 0, MinHeight = 0, Padding = new Thickness(0), FontSize = 11,
            BorderThickness = new Thickness(0), CornerRadius = Ui.Radius("AfterTakeRadiusCell"), Background = Ui.Brush(ground), Foreground = Ui.Brush(ink),
        };
        AutomationProperties.SetName(cell, name);
        return cell;
    }

    private static void PlaceInGrid(Grid grid, FrameworkElement element, int column, int row)
    {
        Grid.SetColumn(element, column);
        Grid.SetRow(element, row);
        grid.Children.Add(element);
    }

    // MARK: the mixer

    private FrameworkElement BuildBeatMixer(JsonObject beat)
    {
        var panel = Column(10, Label(T("믹서"), 14, true));
        panel.Padding = new Thickness(14);
        var strips = beat["mixer"] as JsonObject;
        var keys = beat["keys"] as JsonObject;
        var bass = beat["bass"] as JsonObject;
        foreach (var track in (beat["tracks"] as JsonArray)?.OfType<JsonObject>() ?? [])
            MixerRow(track["id"]?.GetValue<string>(), BeatProposal.RowName(track["name"]?.GetValue<string>() ?? T("드럼")), track);
        MixerRow("keys", T("건반"), keys,
            SoundChoice(T("건반 음색"), KeysSounds, keys?["sound"]?.GetValue<string>() ?? "ep", s => _core.BeatSetKeys(sound: s)));
        MixerRow("bass", T("베이스"), bass,
            SoundChoice(T("베이스 음색"), BassSounds, bass?["sound"]?.GetValue<string>() ?? "808", s => _core.BeatSetBass(sound: s)));

        panel.Children.Add(Label(T("악기"), 14, true));
        foreach (var track in Instruments(beat))
        {
            string id = track["id"]?.GetValue<string>() ?? "", name = BeatProposal.RowName(track["name"]?.GetValue<string>() ?? id);
            var sound = SoundChoice(T("악기 음색"), LeadSounds, track["sound"]?.GetValue<string>() ?? "lead", s => _core.BeatSetTrackSound(id, s));
            MixerRow(id, name, track, Row(6, sound, Named(OutlineButton(T("피아노 롤"), () => _ = Safe(() => ShowBeatAsync(() => ChooseTrack(beat, id)))), $"{T("피아노 롤")}: {name}")));
        }
        var add = new MenuFlyout();
        foreach (string sound in LeadSounds)
            add.Items.Add(MenuItem(SoundName(sound), () => ChangeSong(() =>
            {
                string? id = _core.BeatAddInstrument(SoundName(sound), sound)["id"]?.GetValue<string>();
                (_beatClipId, _beatNoteId, _beatNewClipTrack, _beatClipUnselected) = (null, null, id, false);
            })));
        panel.Children.Add(MenuButton(T("악기 트랙 추가"), add));
        return panel;

        void MixerRow(string? id, string name, JsonObject? part, FrameworkElement? sound = null)
        {
            if (string.IsNullOrEmpty(id)) return;
            var strip = strips?[id];
            bool mute = strip?["mute"]?.GetValue<bool>() == true, solo = strip?["solo"]?.GetValue<bool>() == true;
            var listen = SymbolButton("\uE767", $"{T("들어 보기")}: {name}", () => _ = Safe(() => { _core.BeatAuditionRow(id); return Task.CompletedTask; }));
            var gain = Number($"{name} · {T("음량")}", -24, 12, 1, part?["gain_db"]?.GetValue<double>() ?? 0, v => _core.BeatSetTrackMix(id, gainDb: v));
            var pan = Number($"{name} · {T("팬")}", -1, 1, 0.1, part?["pan"]?.GetValue<double>() ?? 0, v => _core.BeatSetTrackMix(id, pan: v));
            var row = Column(5, Across(4, (Label(name, 13, true), -1), (listen, 0),
                (Latch("M", T(mute ? "뮤트 해제" : "뮤트"), mute, () => _core.BeatSetTrackMix(id, mute: !mute)), 0),
                (Latch("S", T("솔로"), solo, () => _core.BeatSetTrackMix(id, solo: !solo)), 0)),
                Row(10, Field(T("음량"), gain), Field(T("팬"), pan)));
            if (sound is not null) row.Children.Add(sound);
            panel.Children.Add(new Border { Child = row, BorderBrush = Ui.Brush("AfterTakeHairlineBrush"), BorderThickness = new Thickness(0, 0, 0, 1), Padding = new Thickness(0, 0, 0, 10) });

            Button Latch(string letter, string word, bool on, Action toggle)
            {
                var button = Named(OutlineButton(letter, () => _ = BeatEditAsync(toggle)), $"{word}: {name}{(on ? " ●" : "")}");
                button.MinWidth = 32;
                button.Padding = new Thickness(0);
                if (on)
                {
                    button.Background = Ui.Brush("AfterTakeInkBrush");
                    button.Foreground = Ui.Brush("AfterTakePrimaryInkBrush");
                }
                return button;
            }
        }
    }

    private static JsonObject[] Instruments(JsonObject beat) => (beat["instruments"] as JsonArray)?.OfType<JsonObject>().ToArray() ?? [];

    // MARK: the footer: files in and out

    private FrameworkElement BuildBeatFooter(JsonObject beat)
    {
        bool human = beat["humanize"]?.GetValue<bool>() == true;
        double room = beat["room"]?.GetValue<double>() ?? 0;
        var humanize = Named(OutlineButton(T("손맛"), () => _ = BeatEditAsync(() => _core.BeatSetHumanize(!human))), T("손맛"));
        if (human)
        {
            humanize.Background = Ui.Brush("AfterTakeSelectedBrush");
            humanize.BorderBrush = Ui.Brush("AfterTakeInkBrush");
        }
        var amount = new Slider { Width = 120, Minimum = 0, Maximum = 1, StepFrequency = 0.01, Value = room, VerticalAlignment = VerticalAlignment.Center };
        AutomationProperties.SetName(amount, T("공간감"));
        var settle = DispatcherQueue.CreateTimer();
        settle.Interval = TimeSpan.FromMilliseconds(300);
        settle.IsRepeating = false;
        settle.Tick += (_, _) => { if (amount.IsLoaded && Math.Abs(amount.Value - room) > 1e-6) _ = BeatEditAsync(() => _core.BeatSetRoom(room = amount.Value)); };
        amount.ValueChanged += (_, _) => { settle.Stop(); settle.Start(); };
        amount.Unloaded += (_, _) => settle.Stop();

        var files = Row(8, FileButton("MIDI 가져오기…", ImportMidiAsync), FileButton("MIDI 내보내기", () => Follow(_core.BeatExportMidi(), "MIDI 파일 만드는 중…")),
            FileButton("반주 파일 만들기", BounceAsync), FileButton("곡으로 내보내기", ExportToSongAsync, primary: true));
        var line = Row(8, humanize, Field(T("공간감"), amount), files);
        (_progressLabel, _progressBar, _cancelButton) = (null, null, null);
        if (_jobs.Busy || _beatExporting)
        {
            line.Children.Add(_progressBar = new ProgressBar { Width = 90, IsIndeterminate = true, VerticalAlignment = VerticalAlignment.Center });
            line.Children.Add(_progressLabel = Label(_beatExporting ? T("비트 파일 만드는 중…") : _jobs.Progress, 12, color: "AfterTakeSubBrush"));
            _progressLabel.TextWrapping = TextWrapping.NoWrap;
        }
        if (_jobs.Busy)
        {
            line.Children.Add(_cancelButton = OutlineButton(T("취소"), () =>
            {
                _jobs.Cancel();
                if (_progressLabel is not null) _progressLabel.Text = _jobs.Progress;
            }));
            _cancelButton.Visibility = Seen(_jobs.Job is not null);
        }
        var bar = Horizontal(line);
        bar.Padding = new Thickness(14, 7, 14, 7);
        bar.Background = Ui.Brush("AfterTakeSurfaceBrush");
        return bar;

        Button FileButton(string key, Func<Task> action, bool primary = false)
        {
            var button = primary ? PrimaryButton(T(key), () => _ = Safe(action)) : OutlineButton(T(key), () => _ = Safe(action));
            button.IsEnabled = !_beatExporting && !_jobs.Busy;
            return button;
        }
    }

    /// <summary>An engine job the footer follows from here on.</summary>
    private Task Follow(JsonObject job, string progress)
    {
        _jobs.Track(EngineJobs.JobOf(job));
        _jobs.Begin(T(progress));
        return RefreshStateAsync();
    }

    private async Task ImportMidiAsync()
    {
        int opened = _projectVersion;
        var picker = new FileOpenPicker();
        foreach (string type in DropPlan.MidiTypes) picker.FileTypeFilter.Add(type);
        InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(this));
        var files = await picker.PickMultipleFilesAsync();
        if (files.Count == 0 || opened != _projectVersion) return;
        await Follow(_core.BeatImportMidi(files.Select(file => file.Path)), "MIDI 가져오는 중…");
    }

    private Task BounceAsync() => ExportingAsync(async opened =>
    {
        JsonObject result = await _core.CommandAsync(new { type = "BeatBounceWav" });
        if (_disposed || opened != _projectVersion) return;
        Notify(T("비트 파일 저장됨: %@", Path.GetFileName(result["path"]?.GetValue<string>()) ?? ""), severity: InfoBarSeverity.Success);
    });

    private Task ExportToSongAsync() => ExportingAsync(async opened =>
    {
        JsonObject result = await _core.CommandAsync(new { type = "BeatExportToSong" });
        if (_disposed || opened != _projectVersion) return;
        if (result["project"]?.GetValue<string>() is { Length: > 0 } project) await OpenProjectAsync(project);
    });

    private async Task ExportingAsync(Func<int, Task> export)
    {
        if (_beatExporting) return;
        int opened = _projectVersion;
        _beatExporting = true;
        ShowBeatWorkbench();
        try { await export(opened); }
        finally
        {
            _beatExporting = false;
            if (!_disposed && _viewKind == WorkbenchView.Beat) ShowBeatWorkbench();
        }
    }
}
