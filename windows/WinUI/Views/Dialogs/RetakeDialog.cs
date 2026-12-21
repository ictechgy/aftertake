// RetakeDialog.cs: 직접 다시 부르기 (Vocal Retake) on one range marker.

using System;
using System.Collections.Generic;
using System.IO;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using AfterTake.Core;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Storage.Pickers;
using WinRT.Interop;

namespace AfterTake;

/// <summary>A retake session of the core's, as a dialog: takes recorded or imported, heard with the song or
/// alone, and one of them committed as a fix. The commit is an engine job: the dialog stays, disabled,
/// until that job's <c>engine_done</c> comes (<see cref="EngineJobs.AwaitRetake"/>), then closes, or on a
/// failure gives the take and its settings back for another try. However it is left, the session is closed.</summary>
internal sealed class RetakeDialog
{
    private readonly IWorkbench _host;
    private readonly AfterTakeCoreClient _core;
    private readonly FrameworkElement _root;
    private readonly EngineJobs _jobs;

    public RetakeDialog(IWorkbench host)
    {
        _host = host;
        _core = host.Core;
        _root = host.Root;
        _jobs = host.Jobs;
    }

    public async Task ShowAsync(string markId, JsonObject selected)
    {
        if (selected["is_point"]?.GetValue<bool>() == true)
        {
            await _host.Alert("직접 다시 부르기", "구간 마커에서만 직접 다시 부르기를 쓸 수 있어요. 타임라인을 드래그해 구간을 지정해 주세요.");
            return;
        }
        if (_host.State?["open_mark"]?["can_retake"]?.GetValue<bool>() != true)
        {
            var guide = new ContentDialog
            {
                RequestedTheme = Ui.Theme,
                Title = Ui.T("직접 다시 부르기", "직접 다시 부르기"),
                Content = new TextBlock
                {
                    Text = "직접 다시 부르기를 쓰려면 원곡과 샘플 단위로 일치하는 스템(로컬 분리 또는 무손실 외부 스템)이 필요하며, 비상업·연구 제한 가중치 스템에서는 비활성화됩니다.",
                    TextWrapping = TextWrapping.Wrap,
                },
                PrimaryButtonText = "스템 분리…",
                SecondaryButtonText = "외부 스템 가져오기…",
                CloseButtonText = "취소",
                XamlRoot = _root.XamlRoot,
            };
            ContentDialogResult choice = await guide.ShowAsync();
            if (choice == ContentDialogResult.Primary) await new StemsDialog(_host).SeparateAsync();
            else if (choice == ContentDialogResult.Secondary) await new StemsDialog(_host).ImportAsync();
            return;
        }

        JsonObject rs = await _host.BlockingCommandAsync(() => _core.StartRetakeSession(markId));
        DispatcherQueueTimer? pollTimer = null;
        try
        {
            bool updating = false;
            long? pendingJob = null;
            double targetStart = rs["target_start_s"]?.GetValue<double>() ?? selected["start"]?.GetValue<double>() ?? 0;
            double targetEnd = rs["target_end_s"]?.GetValue<double>() ?? selected["end"]?.GetValue<double>() ?? targetStart;
            string tier = rs["license_tier"]?.GetValue<string>() ?? "unverified";

            var statusLabel = new TextBlock { Text = "준비됨", FontWeight = Microsoft.UI.Text.FontWeights.SemiBold };
            var peakBar = new ProgressBar { Minimum = 0, Maximum = 1, Value = 0, Height = 8 };
            var errorLabel = new TextBlock { Visibility = Visibility.Collapsed, TextWrapping = TextWrapping.Wrap, Foreground = Ui.Brush("AfterTakeAccentTextBrush") };
            var recordBtn = new Button { Content = "녹음" };
            var importBtn = new Button { Content = "WAV 테이크 가져오기…" };
            var takePicker = new ComboBox { MinWidth = 240, Header = "녹음한 테이크" };
            var deleteTakeBtn = new Button { Content = "테이크 삭제", VerticalAlignment = VerticalAlignment.Bottom };

            var gainBox = new NumberBox { Header = "목소리 크기 (dB)", Minimum = -12, Maximum = 12, SmallChange = 0.5, Width = 140, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact, Value = rs["gain_db"]?.GetValue<double>() ?? 0 };
            var latencyBox = new NumberBox { Header = "지연 보정 (ms)", Minimum = -500, Maximum = 500, SmallChange = 5, Width = 140, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact, Value = 0 };
            var roomBox = new NumberBox { Header = "공간감 맞추기", Minimum = 0, Maximum = 0.4, SmallChange = 0.05, Width = 140, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Compact, Value = rs["room_blend"]?.GetValue<double>() ?? 0 };

            var tail10Btn = new Button { Content = "10 ms" };
            var tail80Btn = new Button { Content = "80 ms" };
            var tail150Btn = new Button { Content = "150 ms" };
            var applyMixBtn = new Button { Content = "적용", VerticalAlignment = VerticalAlignment.Bottom };
            var previewMixBtn = new Button { Content = "미리듣기 (합성)" };
            var previewSoloBtn = new Button { Content = "목소리만 듣기" };
            var commitBtn = new Button { Content = "수정본으로 넣기" };

            var takeIds = new List<string>();

            void ShowError(string message)
            {
                errorLabel.Text = message;
                errorLabel.Visibility = Visibility.Visible;
            }

            void RefreshUi(JsonObject state, bool syncNumbers)
            {
                rs = state;
                bool recording = rs["recording"]?.GetValue<bool>() == true;
                bool playing = rs["playing"]?.GetValue<bool>() == true;
                double peak = rs["input_peak"]?.GetValue<double>() ?? 0;
                double tailMs = rs["tail_fade_ms"]?.GetValue<double>() ?? 80;
                string? activeId = rs["active_take_id"]?.GetValue<string>();
                JsonArray? takes = rs["takes"] as JsonArray;

                statusLabel.Text = recording ? "녹음 중… 마커 끝까지 불러 주세요" : playing ? "미리듣기 재생 중…" : (takes?.Count ?? 0) > 0 ? $"테이크 {takes!.Count}개" : "녹음하거나 WAV 테이크를 가져오세요";
                peakBar.Value = Math.Clamp(peak, 0, 1);
                recordBtn.Content = recording ? "정지" : "녹음";
                importBtn.IsEnabled = !recording;

                updating = true;
                try
                {
                    takeIds.Clear();
                    var labels = new List<string>();
                    int idx = 0;
                    if (takes is not null)
                    {
                        foreach (JsonNode? t in takes)
                        {
                            if (t is not JsonObject to || to["id"]?.GetValue<string>() is not string tid) continue;
                            double dur = to["duration_s"]?.GetValue<double>() ?? 0;
                            double pk = to["peak"]?.GetValue<double>() ?? 0;
                            takeIds.Add(tid);
                            labels.Add($"테이크 {idx + 1} ({dur:0.0}초 · 피크 {pk:0.00})");
                            idx++;
                        }
                    }
                    takePicker.ItemsSource = labels;
                    int selIdx = activeId is null ? -1 : takeIds.IndexOf(activeId);
                    if (selIdx >= 0) takePicker.SelectedIndex = selIdx;

                    if (syncNumbers)
                    {
                        gainBox.Value = rs["gain_db"]?.GetValue<double>() ?? 0;
                        roomBox.Value = rs["room_blend"]?.GetValue<double>() ?? 0;
                        if (selIdx >= 0 && takes?[selIdx] is JsonObject activeTake)
                            latencyBox.Value = activeTake["latency_comp_ms"]?.GetValue<double>() ?? 0;
                    }
                }
                finally { updating = false; }

                bool hasTake = takeIds.Count > 0 && !recording;
                takePicker.IsEnabled = takeIds.Count > 0 && !recording;
                deleteTakeBtn.IsEnabled = hasTake;
                applyMixBtn.IsEnabled = hasTake;
                previewMixBtn.IsEnabled = hasTake;
                previewSoloBtn.IsEnabled = hasTake;
                commitBtn.IsEnabled = hasTake;
                tail10Btn.Content = Math.Abs(tailMs - 10) < 1 ? "10 ms (선택)" : "10 ms";
                tail80Btn.Content = Math.Abs(tailMs - 80) < 1 ? "80 ms (선택)" : "80 ms";
                tail150Btn.Content = Math.Abs(tailMs - 150) < 1 ? "150 ms (선택)" : "150 ms";
            }

            void RunInline(Action body)
            {
                if (_host.IsBusy || pendingJob is not null) return;
                try
                {
                    errorLabel.Visibility = Visibility.Collapsed;
                    body();
                }
                catch (Exception e) when (e is CoreException or IOException or UnauthorizedAccessException or InvalidOperationException or JsonException)
                {
                    ShowError(e.Message);
                }
            }

            var dialog = new ContentDialog
            {
                RequestedTheme = Ui.Theme,
                Title = Ui.T("직접 다시 부르기", "직접 다시 부르기"),
                CloseButtonText = "닫기",
                XamlRoot = _root.XamlRoot,
            };

            var content = new StackPanel { Spacing = 8, MinWidth = 480 };
            var editor = new ScrollViewer { Content = content, MaxHeight = 560 };
            bool editing = false;
            dialog.Closing += (_, e) => { if (editing) e.Cancel = true; };

            async Task RunRetakeAsync(Func<Task> action)
            {
                if (_host.IsClosed || editing || _host.IsBusy || pendingJob is not null) return;
                editing = true;
                editor.IsEnabled = false;
                try
                {
                    errorLabel.Visibility = Visibility.Collapsed;
                    await action();
                }
                catch (Exception e) when (e is CoreException or IOException or UnauthorizedAccessException or InvalidOperationException or JsonException)
                {
                    // RecordStop may have stopped the device even if no take could be kept.
                    try { RefreshUi(_core.RetakeGetState(), syncNumbers: false); } catch (CoreException) { }
                    ShowError(e.Message);
                }
                finally
                {
                    editing = false;
                    editor.IsEnabled = pendingJob is null;
                }
            }

            Task StopRecordingAsync() => RunRetakeAsync(async () =>
            {
                JsonObject state = await _host.BlockingCommandAsync(_core.RetakeRecordStop);
                RefreshUi(state, syncNumbers: true);
                if (state["capture_limit_reached"]?.GetValue<bool>() == true) ShowError("Recording reached the capture limit.");
            });

            recordBtn.Click += async (_, _) =>
            {
                if (rs["recording"]?.GetValue<bool>() == true) await StopRecordingAsync();
                else await RunRetakeAsync(async () =>
                    RefreshUi(await _host.BlockingCommandAsync(() => _core.RetakeRecordStart(0)), syncNumbers: false));
            };

            importBtn.Click += async (_, _) => await RunRetakeAsync(async () =>
            {
                var picker = new FileOpenPicker();
                foreach (string ext in new[] { ".wav", ".flac", ".aif", ".aiff", ".mp3", ".m4a" }) picker.FileTypeFilter.Add(ext);
                InitializeWithWindow.Initialize(picker, _host.WindowHandle);
                var file = await picker.PickSingleFileAsync();
                if (file is null) return;
                string path = file.Path;
                RefreshUi(await _host.BlockingCommandAsync(() => _core.RetakeImportTake(path)), syncNumbers: true);
            });

            takePicker.SelectionChanged += (_, _) =>
            {
                if (updating || takePicker.SelectedIndex < 0 || takePicker.SelectedIndex >= takeIds.Count) return;
                string tid = takeIds[takePicker.SelectedIndex];
                RunInline(() => RefreshUi(_core.RetakeUpdate(activeTakeId: tid), syncNumbers: true));
            };

            deleteTakeBtn.Click += (_, _) =>
            {
                if (takePicker.SelectedIndex < 0 || takePicker.SelectedIndex >= takeIds.Count) return;
                string tid = takeIds[takePicker.SelectedIndex];
                RunInline(() => RefreshUi(_core.RetakeDeleteTake(tid), syncNumbers: true));
            };

            applyMixBtn.Click += (_, _) => RunInline(() =>
            {
                double gain = double.IsNaN(gainBox.Value) ? 0 : Math.Clamp(gainBox.Value, -12, 12);
                double lat = double.IsNaN(latencyBox.Value) ? 0 : Math.Clamp(latencyBox.Value, -500, 500);
                double room = double.IsNaN(roomBox.Value) ? 0 : Math.Clamp(roomBox.Value, 0, 0.4);
                RefreshUi(_core.RetakeUpdate(gainDb: gain, latencyCompMs: lat, roomBlend: room), syncNumbers: true);
            });

            tail10Btn.Click += (_, _) => RunInline(() => RefreshUi(_core.RetakeUpdate(tailFadeMs: 10), syncNumbers: false));
            tail80Btn.Click += (_, _) => RunInline(() => RefreshUi(_core.RetakeUpdate(tailFadeMs: 80), syncNumbers: false));
            tail150Btn.Click += (_, _) => RunInline(() => RefreshUi(_core.RetakeUpdate(tailFadeMs: 150), syncNumbers: false));
            previewMixBtn.Click += async (_, _) => await RunRetakeAsync(async () =>
                RefreshUi(await _host.BlockingCommandAsync(() => _core.RetakePreview(false)), syncNumbers: false));
            previewSoloBtn.Click += async (_, _) => await RunRetakeAsync(async () =>
                RefreshUi(await _host.BlockingCommandAsync(() => _core.RetakePreview(true)), syncNumbers: false));

            _jobs.AwaitRetake(ev =>
            {
                if (pendingJob is null || ev["job"]?.GetValue<long>() != pendingJob) return;
                pendingJob = null;
                if (ev["ok"]?.GetValue<bool>() == true) dialog.Hide();
                else
                {
                    // Leave the selected take and settings available for retry.
                    editor.IsEnabled = true;
                    RefreshUi(rs, syncNumbers: false);
                    ShowError(ev["error"]?["message"]?.GetValue<string>() ?? _jobs.Progress);
                }
            });
            commitBtn.Click += async (_, _) => await RunRetakeAsync(async () =>
            {
                double gain = double.IsNaN(gainBox.Value) ? 0 : Math.Clamp(gainBox.Value, -12, 12);
                double lat = double.IsNaN(latencyBox.Value) ? 0 : Math.Clamp(latencyBox.Value, -500, 500);
                double room = double.IsNaN(roomBox.Value) ? 0 : Math.Clamp(roomBox.Value, 0, 0.4);
                _core.RetakeUpdate(gainDb: gain, latencyCompMs: lat, roomBlend: room);
                JsonObject started = await _host.BlockingCommandAsync(_core.RetakeCommit);
                pendingJob = started["job"]!.GetValue<long>();
                _jobs.Track(pendingJob);
                _jobs.Begin(statusLabel.Text = "수정본 만드는 중…");
                editor.IsEnabled = false;
            });

            content.Children.Add(new TextBlock { Text = $"구간: {Ui.Time(targetStart)} ~ {Ui.Time(targetEnd)} (앞 2초·뒤 1초 포함 합성)", Foreground = Ui.Brush("AfterTakeSubBrush") });
            if (tier != "cleared")
            {
                content.Children.Add(new TextBlock
                {
                    Text = "참고: 현재 스템은 데이터셋·미확인 등급입니다. 상업 음원 발매 전 이용 조건을 확인하세요.",
                    TextWrapping = TextWrapping.Wrap,
                    Foreground = Ui.Brush("AfterTakeSubBrush"),
                    FontSize = 12,
                });
            }
            content.Children.Add(statusLabel);
            content.Children.Add(peakBar);
            var recRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            recRow.Children.Add(recordBtn);
            recRow.Children.Add(importBtn);
            content.Children.Add(recRow);

            var takeRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            takeRow.Children.Add(takePicker);
            takeRow.Children.Add(deleteTakeBtn);
            content.Children.Add(takeRow);

            var mixNums = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            mixNums.Children.Add(gainBox);
            mixNums.Children.Add(latencyBox);
            mixNums.Children.Add(roomBox);
            mixNums.Children.Add(applyMixBtn);
            content.Children.Add(mixNums);

            var tailRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, VerticalAlignment = VerticalAlignment.Center };
            tailRow.Children.Add(new TextBlock { Text = "경계 페이드:", VerticalAlignment = VerticalAlignment.Center });
            tailRow.Children.Add(tail10Btn);
            tailRow.Children.Add(tail80Btn);
            tailRow.Children.Add(tail150Btn);
            content.Children.Add(tailRow);

            var bottomRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, Margin = new Thickness(0, 4, 0, 0) };
            bottomRow.Children.Add(previewMixBtn);
            bottomRow.Children.Add(previewSoloBtn);
            bottomRow.Children.Add(commitBtn);
            content.Children.Add(bottomRow);
            content.Children.Add(errorLabel);

            dialog.Content = editor;
            RefreshUi(rs, syncNumbers: true);

            pollTimer = _host.Dispatcher.CreateTimer();
            pollTimer.Interval = TimeSpan.FromMilliseconds(100);
            pollTimer.Tick += async (_, _) =>
            {
                try
                {
                    if (pendingJob is not null || editing || _host.IsBusy) return;
                    JsonObject cur = _core.RetakeGetState();
                    if (cur["active"]?.GetValue<bool>() != true) return;
                    bool recNow = cur["recording"]?.GetValue<bool>() == true;
                    bool playNow = cur["playing"]?.GetValue<bool>() == true;
                    bool recBefore = rs["recording"]?.GetValue<bool>() == true;
                    if (recBefore && !recNow && (cur["capture_error"] is not null || cur["capture_limit_reached"]?.GetValue<bool>() == true))
                    {
                        await StopRecordingAsync();
                        return;
                    }
                    bool playBefore = rs["playing"]?.GetValue<bool>() == true;
                    peakBar.Value = Math.Clamp(cur["input_peak"]?.GetValue<double>() ?? 0, 0, 1);
                    if (recNow != recBefore || playNow != playBefore) RefreshUi(cur, syncNumbers: false);
                }
                catch { }
            };
            pollTimer.Start();

            await dialog.ShowAsync();
        }
        finally
        {
            // Closing manually detaches the dialog. OnTick still reports the job on the song screen.
            _jobs.ForgetRetake();
            pollTimer?.Stop();
            try { await _host.BlockingCommandAsync(_core.RetakeClose); } catch (Exception e) when (e is CoreException or InvalidOperationException) { _host.Report(e.Message); }
        }
    }
}
