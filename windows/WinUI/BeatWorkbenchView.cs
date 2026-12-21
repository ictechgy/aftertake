using System.Text.Json;
using System.Text.Json.Nodes;
using AfterTake.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.Storage.Pickers;
using WinRT.Interop;

namespace AfterTake;

public sealed partial class MainWindow
{
    private string? _beatSectionId;
    private int _beatPatternBar;
    private bool _beatLooping;
    private bool _beatMetronome;
    private bool _beatExporting;
    private string? _beatPianoTrackId;
    private int _beatPianoOctave = 4;
    private int _beatPianoLen = 2;
    private Grid? _beatPage;
    private Border? _beatHeaderHost;
    private Border? _beatSectionsHost;
    private ScrollViewer? _beatEditorScroll;
    private ScrollViewer? _beatInstrumentsScroll;
    private Border? _beatFooterHost;
    private SolidColorBrush? _beatActiveFillBrush;
    private SolidColorBrush? _beatDrumInactiveFillBrush;
    private SolidColorBrush? _beatBlackKeyFillBrush;
    private SolidColorBrush? _beatWhiteKeyFillBrush;
    private SolidColorBrush? _beatActiveInkBrush;
    private SolidColorBrush? _beatInactiveInkBrush;
    private SolidColorBrush? _beatRollInactiveInkBrush;

    private void EnsureBeatBrushes()
    {
        _beatActiveFillBrush ??= new SolidColorBrush(Windows.UI.Color.FromArgb(255, 63, 122, 207));
        _beatDrumInactiveFillBrush ??= new SolidColorBrush(Windows.UI.Color.FromArgb(255, 240, 240, 243));
        _beatBlackKeyFillBrush ??= new SolidColorBrush(Windows.UI.Color.FromArgb(255, 224, 224, 229));
        _beatWhiteKeyFillBrush ??= new SolidColorBrush(Windows.UI.Color.FromArgb(255, 243, 243, 246));
        _beatActiveInkBrush ??= new SolidColorBrush(Windows.UI.Color.FromArgb(255, 255, 255, 255));
        _beatInactiveInkBrush ??= new SolidColorBrush(Windows.UI.Color.FromArgb(255, 70, 70, 74));
        _beatRollInactiveInkBrush ??= new SolidColorBrush(Windows.UI.Color.FromArgb(255, 80, 80, 84));
    }

    private void ResetBeatShell()
    {
        _beatPage = null;
        _beatHeaderHost = null;
        _beatSectionsHost = null;
        _beatEditorScroll = null;
        _beatInstrumentsScroll = null;
        _beatFooterHost = null;
    }

    private bool IsBeatProject => _state?["project"]?["kind"]?.GetValue<string>() == "beat";

    private string ProjectLabel(string folder)
    {
        string title = Path.GetFileName(folder);
        string kind = "Song";
        string projectFile = Path.Combine(folder, "project.json");
        try
        {
            if (File.Exists(projectFile))
            {
                using JsonDocument document = JsonDocument.Parse(File.ReadAllText(projectFile));
                JsonElement root = document.RootElement;
                if (root.TryGetProperty("title", out JsonElement titleNode) && titleNode.ValueKind == JsonValueKind.String)
                    title = titleNode.GetString() ?? title;
                if (root.TryGetProperty("kind", out JsonElement kindNode) && kindNode.ValueKind == JsonValueKind.String && kindNode.GetString() == "beat")
                    kind = "Beat";
            }
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException) { }
        return $"{kind} · {title}";
    }

    private async Task CreateBeatAsync()
    {
        var titleInput = new TextBox { PlaceholderText = "Beat title", Width = 360 };
        var template = new ComboBox { Width = 180, SelectedIndex = 0, ItemsSource = new[] { "boombap", "lofi", "trap" } };
        var content = new StackPanel { Spacing = 10 };
        content.Children.Add(titleInput);
        content.Children.Add(template);
        var dialog = new ContentDialog
        {
            Title = "Create a Beat",
            Content = content,
            PrimaryButtonText = "Create",
            CloseButtonText = "Cancel",
            DefaultButton = ContentDialogButton.Primary,
            XamlRoot = _root.XamlRoot,
        };
        if (await dialog.ShowAsync() != ContentDialogResult.Primary || string.IsNullOrWhiteSpace(titleInput.Text)) return;
        await Safe(async () =>
        {
            JsonObject created = _core.CreateBeat(titleInput.Text.Trim(), template.SelectedItem?.ToString());
            string? dir = created["dir"]?.GetValue<string>();
            if (string.IsNullOrWhiteSpace(dir)) throw new CoreException("internal", "The core did not return the new project folder.");
            await OpenProjectAsync(dir);
        });
    }

    private void ShowBeatWorkbench()
    {
        JsonObject? beat = _state?["beat"] as JsonObject;
        if (beat is null) { _status = "Beat state is missing."; ShowLibrary(); return; }
        if (_beatSectionId is null || !Sections(beat).Any(s => s?["id"]?.GetValue<string>() == _beatSectionId))
            _beatSectionId = Sections(beat).FirstOrDefault()?["id"]?.GetValue<string>();

        EnsureBeatBrushes();
        if (_viewKind != WorkbenchView.Beat || _beatPage is null || _beatHeaderHost is null || _beatSectionsHost is null
            || _beatEditorScroll is null || _beatInstrumentsScroll is null || _beatFooterHost is null)
        {
            ResetSongShell();
            _timeline.Detach();
            _contentHost.Children.Clear();
            var page = new Grid { RowSpacing = 1, Background = Ui.Brush("AfterTakeHairlineBrush") };
            page.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            page.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            page.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

            _beatHeaderHost = new Border();
            Grid.SetRow(_beatHeaderHost, 0);
            page.Children.Add(_beatHeaderHost);

            var body = new Grid { ColumnSpacing = 1, Background = Ui.Brush("AfterTakeHairlineBrush") };
            body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(220) });
            body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(310) });

            _beatSectionsHost = new Border();
            body.Children.Add(_beatSectionsHost);

            _beatEditorScroll = new ScrollViewer { VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
            Grid.SetColumn(_beatEditorScroll, 1);
            body.Children.Add(_beatEditorScroll);

            _beatInstrumentsScroll = new ScrollViewer { VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
            Grid.SetColumn(_beatInstrumentsScroll, 2);
            body.Children.Add(_beatInstrumentsScroll);

            Grid.SetRow(body, 1);
            page.Children.Add(body);

            _beatFooterHost = new Border();
            Grid.SetRow(_beatFooterHost, 2);
            page.Children.Add(_beatFooterHost);

            _beatPage = page;
            _contentHost.Children.Add(page);
            _viewKind = WorkbenchView.Beat;
        }

        var header = new StackPanel();
        header.Children.Add(BuildBeatHeader(beat));
        if (_state?["needs_mac_audio"]?.GetValue<bool>() == true)
            header.Children.Add(new InfoBar { Severity = InfoBarSeverity.Warning, IsClosable = false,
                IsOpen = true, Message = EngineJobs.ErrorMessage("mac_beat_audio") });
        _beatHeaderHost.Child = header;
        _beatSectionsHost.Child = BuildBeatSections(beat);
        _beatEditorScroll.Content = BuildBeatEditor(beat);
        _beatInstrumentsScroll.Content = BuildBeatInstruments(beat);
        _beatFooterHost.Child = BuildBeatFooter(beat);
    }

    private FrameworkElement BuildBeatHeader(JsonObject beat)
    {
        var header = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Padding = new Thickness(16, 10, 16, 10), Background = Ui.Brush("AfterTakeSurfaceBrush"), VerticalAlignment = VerticalAlignment.Center };
        header.Children.Add(Button(Ui.T("곡 목록", "곡 목록"), CloseProjectAsync));
        header.Children.Add(new TextBlock { Text = _state?["project"]?["title"]?.GetValue<string>() ?? "Beat", FontSize = 19, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(4, 0, 12, 0) });
        header.Children.Add(Button("|<", () => { _core.BeatSeek(0); return Task.CompletedTask; }));
        _playButton = Button("Play", () => { _core.BeatTogglePlay(); return Task.CompletedTask; });
        header.Children.Add(_playButton);
        _timeLabel = new TextBlock { Text = "00:00 / 00:00", FontFamily = new Microsoft.UI.Xaml.Media.FontFamily("Consolas"), VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(2, 0, 8, 0) };
        header.Children.Add(_timeLabel);
        header.Children.Add(Button("Undo", async () => { _core.BeatUndo(); await RefreshStateAsync(); }));
        header.Children.Add(Button("Redo", async () => { _core.BeatRedo(); await RefreshStateAsync(); }));
        var tempo = new NumberBox { Header = "Tempo", Width = 106, Minimum = 50, Maximum = 200, SmallChange = 1, Value = beat["tempo"]?.GetValue<double>() ?? 120 };
        tempo.ValueChanged += (sender, e) => { if (double.IsFinite(e.NewValue)) _ = BeatEditAsync(() => _core.BeatSetTempo(e.NewValue)); };
        header.Children.Add(tempo);
        var swing = new NumberBox { Header = "Swing", Width = 96, Minimum = 0.5, Maximum = 0.75, SmallChange = 0.01, Value = beat["swing"]?.GetValue<double>() ?? 0.5 };
        swing.ValueChanged += (sender, e) => { if (double.IsFinite(e.NewValue)) _ = BeatEditAsync(() => _core.BeatSetSwing(e.NewValue)); };
        header.Children.Add(swing);
        var key = beat["key"] as JsonObject;
        var root = new ComboBox { Header = "Key", Width = 92, SelectedIndex = (int)((key?["root"]?.GetValue<int>() ?? 0) % 12), ItemsSource = new[] { "C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B" } };
        var mode = new ComboBox { Header = "Mode", Width = 92, SelectedIndex = key?["mode"]?.GetValue<string>() == "minor" ? 1 : 0, ItemsSource = new[] { "major", "minor" } };
        void SetKey() => _ = BeatEditAsync(() => _core.BeatSetKey(Math.Clamp(root.SelectedIndex, 0, 11), mode.SelectedItem?.ToString() ?? "major"));
        root.SelectionChanged += (_, _) => SetKey(); mode.SelectionChanged += (_, _) => SetKey();
        header.Children.Add(root); header.Children.Add(mode);
        header.Children.Add(Button(_beatMetronome ? "Metronome on" : "Metronome off", () =>
        {
            _beatMetronome = !_beatMetronome; _core.BeatSetMetronome(_beatMetronome); ShowBeatWorkbench(); return Task.CompletedTask;
        }));
        header.Children.Add(Button("Loop", () =>
        {
            _beatLooping = !_beatLooping;
            _core.BeatSetLoop(0, Math.Max(0.1, _timeline.Duration), _beatLooping);
            return Task.CompletedTask;
        }));
        return header;
    }

    private FrameworkElement BuildBeatFooter(JsonObject beat)
    {
        var footer = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Padding = new Thickness(14, 8, 14, 8), Background = Ui.Brush("AfterTakeSurfaceBrush") };
        footer.Children.Add(Button("Bounce WAV", async () =>
        {
            if (_beatExporting) return;
            _beatExporting = true;
            try
            {
                JsonObject result = await _core.CommandAsync(new { type = "BeatBounceWav" });
                if (_disposed) return;
                await Alert("Beat bounce", result["path"]?.GetValue<string>() ?? "WAV created.");
            }
            finally
            {
                _beatExporting = false;
            }
        }));
        footer.Children.Add(Button("Export to Song", async () =>
        {
            if (_beatExporting) return;
            _beatExporting = true;
            string? exportedFrom = _projectDir;
            try
            {
                JsonObject result = await _core.CommandAsync(new { type = "BeatExportToSong" });
                string? project = result["project"]?.GetValue<string>();
                if (!_disposed && string.Equals(_projectDir, exportedFrom, StringComparison.OrdinalIgnoreCase)
                    && !string.IsNullOrWhiteSpace(project))
                {
                    await OpenProjectAsync(project);
                }
            }
            finally
            {
                _beatExporting = false;
            }
        }));
        footer.Children.Add(Button("Export MIDI", () =>
        {
            JsonObject job = _core.BeatExportMidi();
            _jobs.Track(EngineJobs.JobOf(job)); _jobs.Begin("Exporting MIDI…");
            ShowBeatWorkbench();
            return Task.CompletedTask;
        }));
        if (beat["humanize"]?.GetValue<bool>() == true) footer.Children.Add(new TextBlock { Text = "Humanize on", VerticalAlignment = VerticalAlignment.Center });
        footer.Children.Add(Button("Toggle humanize", () => BeatEditAsync(() => _core.BeatSetHumanize(beat["humanize"]?.GetValue<bool>() != true))));
        footer.Children.Add(new TextBlock { Text = $"Room {beat["room"]?.GetValue<double>() ?? 0:0.00}", VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(10, 0, 2, 0) });
        var room = new Slider { Width = 140, Minimum = 0, Maximum = 1, Value = beat["room"]?.GetValue<double>() ?? 0 };
        var roomTimer = DispatcherQueue.CreateTimer();
        roomTimer.Interval = TimeSpan.FromMilliseconds(300);
        roomTimer.IsRepeating = false;
        roomTimer.Tick += (_, _) =>
        {
            if (room.IsLoaded && room.Value != (beat["room"]?.GetValue<double>() ?? 0))
                _ = BeatEditAsync(() => _core.BeatSetRoom(room.Value));
        };
        room.ValueChanged += (_, _) => { roomTimer.Stop(); roomTimer.Start(); };
        room.Unloaded += (_, _) => roomTimer.Stop();
        footer.Children.Add(room);
        footer.Children.Add(Button(Ui.T("이용 안내 · 고지", "이용 안내 · 고지"), ShowNoticesAsync));
        if (_jobs.Busy)
        {
            _progressLabel = new TextBlock { Text = _jobs.Progress, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(6, 0, 0, 0) };
            _progressBar = new ProgressBar { Width = 110, IsIndeterminate = true, Visibility = Visibility.Visible };
            _cancelButton = Button("Cancel", () =>
            {
                _jobs.Cancel();
                return Task.CompletedTask;
            });
            _cancelButton.Visibility = _jobs.Job is null ? Visibility.Collapsed : Visibility.Visible;
            footer.Children.Add(_progressLabel); footer.Children.Add(_progressBar); footer.Children.Add(_cancelButton);
        }
        else { _progressLabel = null; _progressBar = null; _cancelButton = null; }
        return footer;
    }

    private FrameworkElement BuildBeatSections(JsonObject beat)
    {
        var panel = new StackPanel { Spacing = 8, Padding = new Thickness(14), Background = Ui.Brush("AfterTakeSurfaceBrush") };
        panel.Children.Add(new TextBlock { Text = "Sections", FontSize = 16, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });
        panel.Children.Add(Button("+ Add section", async () => { JsonObject added = _core.BeatAddSection("Section", 4, "boombap"); _beatSectionId = added["id"]?.GetValue<string>(); await RefreshStateAsync(); }));
        foreach (JsonObject? section in Sections(beat))
        {
            if (section is null) continue;
            string id = section["id"]?.GetValue<string>() ?? "";
            string name = section["name"]?.GetValue<string>() ?? id;
            var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
            row.Children.Add(Button($"{name} · {section["bars"]?.GetValue<int>() ?? 4} bars", () => { _beatSectionId = id; ShowBeatWorkbench(); return Task.CompletedTask; }));
            if (Sections(beat).Count() > 1)
                row.Children.Add(Button("×", async () => { _core.BeatRemoveSection(id); if (_beatSectionId == id) _beatSectionId = null; await RefreshStateAsync(); }));
            panel.Children.Add(row);
        }
        return new ScrollViewer { Content = panel, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    }

    private FrameworkElement BuildBeatEditor(JsonObject beat)
    {
        var panel = new StackPanel { Spacing = 12, Padding = new Thickness(16), Background = Ui.Brush("AfterTakeCanvasBrush") };
        JsonObject? section = Sections(beat).FirstOrDefault(s => s?["id"]?.GetValue<string>() == _beatSectionId);
        if (section is null) return panel;
        panel.Children.Add(new TextBlock { Text = section["name"]?.GetValue<string>() ?? "Section", FontSize = 20, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });
        var preset = new ComboBox { Header = "Drum preset", Width = 180, SelectedIndex = 0, ItemsSource = new[] { "boombap", "trap", "lofi", "four", "pop", "ballad", "none" } };
        preset.SelectionChanged += (_, _) => _ = BeatEditAsync(() => _core.BeatApplyDrumPreset(_beatSectionId ?? "", preset.SelectedItem?.ToString() ?? "boombap"));
        panel.Children.Add(preset);
        var hits = section["pattern"]?["hits"] as JsonObject;
        var tracks = beat["tracks"] as JsonArray ?? new JsonArray();
        int patternBars = Math.Clamp(section["pattern"]?["bars"]?.GetValue<int>() ?? 1, 1, 4);
        _beatPatternBar = Math.Clamp(_beatPatternBar, 0, patternBars - 1);
        var patternBar = new ComboBox { Header = "Pattern bar", Width = 150, SelectedIndex = _beatPatternBar, ItemsSource = Enumerable.Range(1, patternBars).Select(n => $"Bar {n}").ToArray() };
        patternBar.SelectionChanged += (_, _) =>
        {
            _beatPatternBar = Math.Clamp(patternBar.SelectedIndex, 0, patternBars - 1);
            ShowBeatWorkbench();
        };
        panel.Children.Add(patternBar);
        var grid = new Grid { ColumnSpacing = 3, RowSpacing = 4 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(110) });
        for (int i = 0; i < 16; i++) grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        AddStepLabel(grid, "Track", 0, 0);
        for (int i = 0; i < 16; i++) AddStepLabel(grid, (i + 1).ToString(), i + 1, 0);
        for (int r = 0; r < tracks.Count; r++)
        {
            if (tracks[r] is not JsonObject track) continue;
            string id = track["id"]?.GetValue<string>() ?? "";
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            AddStepLabel(grid, track["name"]?.GetValue<string>() ?? id, 0, r + 1);
            var trackHitSteps = new HashSet<int>();
            if (hits?[id] is JsonArray hitArray)
                foreach (JsonNode? hitNode in hitArray)
                    if (hitNode?["step"]?.GetValue<int>() is int s)
                        trackHitSteps.Add(s);
            for (int step = 0; step < 16; step++)
            {
                int selectedStep = step;
                int patternStep = _beatPatternBar * 16 + selectedStep;
                bool active = trackHitSteps.Contains(patternStep);
                var button = new Button { Content = active ? "●" : "·", Padding = new Thickness(2), MinWidth = 24, MinHeight = 34,
                    Background = active ? _beatActiveFillBrush : _beatDrumInactiveFillBrush,
                    Foreground = active ? _beatActiveInkBrush : _beatInactiveInkBrush };
                button.Click += (_, _) => _ = BeatEditAsync(() => _core.BeatToggleHit(_beatSectionId ?? "", id, patternStep));
                Grid.SetColumn(button, step + 1); Grid.SetRow(button, r + 1); grid.Children.Add(button);
            }
        }
        var gridScroll = new ScrollViewer { Content = grid, HorizontalScrollBarVisibility = ScrollBarVisibility.Auto };
        panel.Children.Add(gridScroll);
        var chordRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        chordRow.Children.Add(new TextBlock { Text = "Chord", VerticalAlignment = VerticalAlignment.Center });
        var chords = (section["chords"] as JsonArray)?.Select(c => c?.GetValue<string>()).ToArray() ?? [];
        int chordBars = Math.Clamp(Math.Max(chords.Length, section["bars"]?.GetValue<int>() ?? 1), 1, 8);
        int chordIndex = Math.Min(_beatPatternBar, chordBars - 1);
        string ChordAt(int i) => chords.Length == 0 ? "C" : chords[i % chords.Length] ?? "";
        var chord = new TextBox { Width = 110, Text = ChordAt(chordIndex) };
        var chordBar = new ComboBox { ItemsSource = Enumerable.Range(1, chordBars).Select(n => $"Bar {n}").ToArray(), SelectedIndex = chordIndex };
        chordBar.SelectionChanged += (_, _) =>
        {
            if (chordBar.SelectedIndex < 0) return;
            chordIndex = chordBar.SelectedIndex;
            chord.Text = ChordAt(chordIndex);
        };
        chordRow.Children.Add(chordBar);
        chordRow.Children.Add(chord);
        chordRow.Children.Add(Button("Save chord", () => BeatEditAsync(() =>
        {
            var updated = AfterTakeCoreClient.WithChord(chords, chordIndex, chord.Text);
            _core.BeatSetSection(_beatSectionId ?? "", chords: updated);
        })));
        panel.Children.Add(chordRow);
        var parts = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        var keys = beat["keys"] as JsonObject;
        var keySound = new ComboBox { Header = "Keys sound", Width = 130, SelectedItem = keys?["sound"]?.GetValue<string>() ?? "ep", ItemsSource = new[] { "ep", "piano", "organ", "pad", "pluck" } };
        keySound.SelectionChanged += (_, _) => _ = BeatEditAsync(() => _core.BeatSetKeys(sound: keySound.SelectedItem?.ToString()));
        var bass = beat["bass"] as JsonObject;
        var bassSound = new ComboBox { Header = "Bass sound", Width = 130, SelectedItem = bass?["sound"]?.GetValue<string>() ?? "808", ItemsSource = new[] { "808", "sub", "bass", "pluck" } };
        bassSound.SelectionChanged += (_, _) => _ = BeatEditAsync(() => _core.BeatSetBass(sound: bassSound.SelectedItem?.ToString()));
        parts.Children.Add(keySound); parts.Children.Add(bassSound); panel.Children.Add(parts);
        BuildBeatPianoRoll(beat, panel);
        return panel;
    }

    private void BuildBeatPianoRoll(JsonObject beat, StackPanel panel)
    {
        var trackList = (beat["instruments"] as JsonArray ?? new JsonArray()).OfType<JsonObject>().ToList();
        if (trackList.Count == 0) return;

        string? firstId = trackList[0]["id"]?.GetValue<string>();
        if (string.IsNullOrWhiteSpace(_beatPianoTrackId) || !trackList.Any(t => t["id"]?.GetValue<string>() == _beatPianoTrackId))
            _beatPianoTrackId = firstId;
        if (string.IsNullOrWhiteSpace(_beatPianoTrackId)) return;
        string activeTrackId = _beatPianoTrackId!;

        panel.Children.Add(new Border { Height = 1, Background = Ui.Brush("AfterTakeHairlineBrush"), Margin = new Thickness(0, 6, 0, 2) });
        panel.Children.Add(new TextBlock { Text = "Piano Roll", FontSize = 16, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });

        var controls = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        foreach (JsonObject track in trackList)
        {
            string tid = track["id"]?.GetValue<string>() ?? "";
            string tname = track["name"]?.GetValue<string>() ?? tid;
            bool selected = tid == activeTrackId;
            controls.Children.Add(Button(selected ? $"[{tname}]" : tname, () => { _beatPianoTrackId = tid; ShowBeatWorkbench(); return Task.CompletedTask; }));
        }
        controls.Children.Add(Button("Oct -", () => { _beatPianoOctave = Math.Max(1, _beatPianoOctave - 1); ShowBeatWorkbench(); return Task.CompletedTask; }));
        controls.Children.Add(new TextBlock { Text = $"C{_beatPianoOctave}", VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(2, 0, 2, 0) });
        controls.Children.Add(Button("Oct +", () => { _beatPianoOctave = Math.Min(7, _beatPianoOctave + 1); ShowBeatWorkbench(); return Task.CompletedTask; }));
        foreach ((int len, string label) in new[] { (1, "1/16"), (2, "1/8"), (4, "1/4"), (8, "1/2") })
        {
            int chosenLen = len;
            controls.Children.Add(Button(_beatPianoLen == chosenLen ? $"[{label}]" : label, () => { _beatPianoLen = chosenLen; ShowBeatWorkbench(); return Task.CompletedTask; }));
        }
        panel.Children.Add(controls);

        JsonObject? clip = (beat["clips"] as JsonArray)?.OfType<JsonObject>()
            .FirstOrDefault(c => c["track_id"]?.GetValue<string>() == activeTrackId);
        string clipId = clip?["id"]?.GetValue<string>() ?? ("clip-" + activeTrackId);
        int clipStartBar = clip?["start_bar"]?.GetValue<int>() ?? 0;
        var notes = (clip?["notes"] as JsonArray ?? new JsonArray()).OfType<JsonObject>().ToList();

        string[] noteNames = ["C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B"];
        int basePitch = (_beatPianoOctave + 1) * 12;
        int barOffset = (_beatPatternBar - clipStartBar) * 16;
        var noteCells = new Dictionary<(int Pitch, int Col), (JsonObject Note, bool IsHead)>();
        foreach (JsonObject note in notes)
        {
            if (note["pitch"]?.GetValue<int>() is not int nPitch || nPitch < basePitch || nPitch > basePitch + 12) continue;
            double nStart = note["step"]?.GetValue<double>() ?? -1;
            double nLen = Math.Max(0.25, note["len"]?.GetValue<double>() ?? 1);
            int cStart = Math.Max(0, (int)Math.Floor(nStart - 0.05) - barOffset);
            int cEnd = Math.Min(15, (int)Math.Ceiling(nStart + nLen - 0.05) - barOffset);
            for (int col = cStart; col <= cEnd; col++)
            {
                double clipStep = barOffset + col;
                if (clipStep >= nStart - 0.05 && clipStep < nStart + nLen - 0.05)
                    noteCells.TryAdd((nPitch, col), (note, Math.Abs(nStart - clipStep) < 0.05));
            }
        }

        var roll = new Grid { ColumnSpacing = 2, RowSpacing = 2 };
        roll.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(56) });
        for (int s = 0; s < 16; s++) roll.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        roll.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        AddStepLabel(roll, "Note", 0, 0);
        for (int s = 0; s < 16; s++) AddStepLabel(roll, (s + 1).ToString(), s + 1, 0);

        for (int rowIdx = 0; rowIdx < 13; rowIdx++)
        {
            int pitch = basePitch + (12 - rowIdx);
            int semi = ((pitch % 12) + 12) % 12;
            int octave = pitch / 12 - 1;
            bool black = semi is 1 or 3 or 6 or 8 or 10;
            roll.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            AddStepLabel(roll, $"{noteNames[semi]}{octave}", 0, rowIdx + 1);
            for (int col = 0; col < 16; col++)
            {
                double clipStep = barOffset + col;
                JsonObject? hitNote = noteCells.TryGetValue((pitch, col), out var hit) ? hit.Note : null;
                bool active = hitNote is not null;
                bool isHead = active && hit.IsHead;
                var cell = new Button
                {
                    Content = isHead ? "●" : active ? "─" : "·",
                    Padding = new Thickness(1),
                    MinWidth = 22,
                    MinHeight = 24,
                    Background = active ? _beatActiveFillBrush : (black ? _beatBlackKeyFillBrush : _beatWhiteKeyFillBrush),
                    Foreground = active ? _beatActiveInkBrush : _beatRollInactiveInkBrush,
                };
                int capturedPitch = pitch;
                cell.IsEnabled = clipStep >= 0;
                string? existingNoteId = hitNote?["id"]?.GetValue<string>();
                if (cell.IsEnabled) cell.Click += (_, _) => _ = BeatEditAsync(() =>
                {
                    if (existingNoteId is not null) _core.BeatRemoveMidiNote(clipId, existingNoteId);
                    else _core.BeatSetMidiNote(clipId, activeTrackId, "note-" + Guid.NewGuid().ToString("N"), capturedPitch, clipStep, _beatPianoLen, 0.85);
                });
                Grid.SetColumn(cell, col + 1); Grid.SetRow(cell, rowIdx + 1);
                roll.Children.Add(cell);
            }
        }
        panel.Children.Add(new ScrollViewer { Content = roll, HorizontalScrollBarVisibility = ScrollBarVisibility.Auto });
    }

    private FrameworkElement BuildBeatInstruments(JsonObject beat)
    {
        var panel = new StackPanel { Spacing = 8, Padding = new Thickness(14), Background = Ui.Brush("AfterTakeSurfaceBrush") };
        panel.Children.Add(new TextBlock { Text = "Mixer, instruments and MIDI", FontSize = 16, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });
        JsonObject? mixer = beat["mixer"] as JsonObject;
        if (beat["tracks"] is JsonArray tracks)
            foreach (JsonObject? track in tracks.OfType<JsonObject>())
                AddBeatMixerRow(panel, mixer, track["id"]?.GetValue<string>() ?? "", track["name"]?.GetValue<string>() ?? "Drum", track["gain_db"]?.GetValue<double>() ?? 0, track["pan"]?.GetValue<double>() ?? 0);
        AddBeatMixerRow(panel, mixer, "keys", "Keys", beat["keys"]?["gain_db"]?.GetValue<double>() ?? 0, beat["keys"]?["pan"]?.GetValue<double>() ?? 0);
        AddBeatMixerRow(panel, mixer, "bass", "Bass", beat["bass"]?["gain_db"]?.GetValue<double>() ?? 0, beat["bass"]?["pan"]?.GetValue<double>() ?? 0);
        if (beat["instruments"] is JsonArray mixerInstruments)
            foreach (JsonObject? track in mixerInstruments.OfType<JsonObject>())
                AddBeatMixerRow(panel, mixer, track["id"]?.GetValue<string>() ?? "", track["name"]?.GetValue<string>() ?? "Instrument", track["gain_db"]?.GetValue<double>() ?? 0, track["pan"]?.GetValue<double>() ?? 0);
        panel.Children.Add(Button("Import MIDI", async () =>
        {
            var picker = new FileOpenPicker();
            picker.FileTypeFilter.Add(".mid"); picker.FileTypeFilter.Add(".midi");
            InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(this));
            var files = await picker.PickMultipleFilesAsync();
            if (files.Count == 0) return;
            JsonObject job = _core.BeatImportMidi(files.Select(file => file.Path));
            _jobs.Track(EngineJobs.JobOf(job)); _jobs.Begin("Importing MIDI…");
            await RefreshStateAsync();
        }));
        panel.Children.Add(Button("+ Add instrument", async () => { _core.BeatAddInstrument("Lead", "lead"); await RefreshStateAsync(); }));
        if (beat["instruments"] is JsonArray instruments)
        {
            foreach (JsonObject? instrument in instruments.OfType<JsonObject>())
            {
                string id = instrument["id"]?.GetValue<string>() ?? "instrument";
                string name = instrument["name"]?.GetValue<string>() ?? id;
                panel.Children.Add(new TextBlock { Text = $"{name} · {instrument["sound"]?.GetValue<string>() ?? "lead"}", Margin = new Thickness(0, 4, 0, 0) });
                var instRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
                instRow.Children.Add(Button("Piano Roll", () => { _beatPianoTrackId = id; ShowBeatWorkbench(); return Task.CompletedTask; }));
                instRow.Children.Add(Button("Add C4 note", async () =>
                {
                    string noteId = "note-" + Guid.NewGuid().ToString("N");
                    _core.BeatSetMidiNote("clip-" + id, id, noteId, 60, 0, 4, 0.8);
                    await RefreshStateAsync();
                }));
                panel.Children.Add(instRow);
            }
        }
        if (_state?["proposals"] is JsonArray proposals && proposals.Count > 0)
        {
            panel.Children.Add(new TextBlock { Text = "Beat proposals", FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, Margin = new Thickness(0, 12, 0, 0) });
            foreach (JsonObject? proposal in proposals.OfType<JsonObject>())
            {
                string id = proposal["id"]?.GetValue<string>() ?? "";
                panel.Children.Add(new TextBlock { Text = proposal["label"]?.GetValue<string>() ?? proposal["title"]?.GetValue<string>() ?? id, TextWrapping = TextWrapping.Wrap });
                var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
                actions.Children.Add(Button("Apply", async () => { _core.BeatApplyProposal(id); await RefreshStateAsync(); }));
                actions.Children.Add(Button("Dismiss", async () => { _core.BeatDismissProposal(id); await RefreshStateAsync(); }));
                panel.Children.Add(actions);
            }
        }
        return panel;
    }

    private void AddBeatMixerRow(Panel panel, JsonObject? mixer, string id, string name, double defaultGain, double defaultPan)
    {
        if (string.IsNullOrWhiteSpace(id)) return;
        JsonObject? strip = mixer?[id] as JsonObject;
        var row = new StackPanel { Spacing = 4, Margin = new Thickness(0, 6, 0, 6) };
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
        actions.Children.Add(new TextBlock { Text = name, Width = 74, VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis });
        actions.Children.Add(Button("Audition", () => { _core.BeatAuditionRow(id); return Task.CompletedTask; }));
        actions.Children.Add(Button(strip?["mute"]?.GetValue<bool>() == true ? "Unmute" : "Mute", async () =>
        {
            _core.BeatSetTrackMix(id, mute: strip?["mute"]?.GetValue<bool>() != true);
            await RefreshStateAsync();
        }));
        actions.Children.Add(Button(strip?["solo"]?.GetValue<bool>() == true ? "Unsolo" : "Solo", async () =>
        {
            _core.BeatSetTrackMix(id, solo: strip?["solo"]?.GetValue<bool>() != true);
            await RefreshStateAsync();
        }));
        row.Children.Add(actions);
        var values = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 5 };
        var gain = new NumberBox { Header = "Gain dB", Width = 105, Minimum = -24, Maximum = 12, SmallChange = 1, Value = defaultGain };
        var pan = new NumberBox { Header = "Pan", Width = 90, Minimum = -1, Maximum = 1, SmallChange = 0.1, Value = defaultPan };
        values.Children.Add(gain); values.Children.Add(pan);
        values.Children.Add(Button("Set", async () => { _core.BeatSetTrackMix(id, gain.Value, pan.Value); await RefreshStateAsync(); }));
        row.Children.Add(values);
        panel.Children.Add(new Border { BorderBrush = Ui.Brush("AfterTakeHairlineBrush"), BorderThickness = new Thickness(0, 0, 0, 1), Child = row });
    }

    private Task BeatEditAsync(Action edit) => Safe(async () =>
    {
        edit();
        await RefreshStateAsync();
    });

    private static IEnumerable<JsonObject?> Sections(JsonObject beat) => (beat["sections"] as JsonArray ?? new JsonArray()).OfType<JsonObject>();

    private static void AddStepLabel(Grid grid, string text, int column, int row)
    {
        var label = new TextBlock { Text = text, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(2, 4, 2, 4), TextTrimming = TextTrimming.CharacterEllipsis };
        Grid.SetColumn(label, column); Grid.SetRow(label, row); grid.Children.Add(label);
    }
}
