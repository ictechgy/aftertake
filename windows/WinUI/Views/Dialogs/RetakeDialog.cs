// RetakeDialog.cs: 직접 다시 부르기 (Vocal Retake) on one range marker.

using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using AfterTake.Core;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Windows.Storage.Pickers;
using WinRT.Interop;
using static AfterTake.Core.Strings;
using static AfterTake.StudioUi;

namespace AfterTake;

/// <summary>A retake session of the core's, as a dialog: takes recorded or imported, heard with the song or
/// alone, and one of them committed as a fix. The commit is an engine job: the dialog stays, disabled,
/// until that job's <c>engine_done</c> comes (<see cref="EngineJobs.AwaitRetake"/>), then closes, or on a
/// failure gives the take and its settings back for another try. However it is left, the session is closed.
///
/// The takes live only as long as the session. Every way out of the dialog (its button, Esc) goes through
/// <c>LeaveAsync</c>: a recording under way is stopped first, and with a take that is not a fix yet the
/// dialog asks, inside itself, before it goes. Deleting a take asks the same way.</summary>
internal sealed class RetakeDialog
{
    private readonly IWorkbench _host;
    private readonly AfterTakeCoreClient _core;
    private readonly EngineJobs _jobs;

    public RetakeDialog(IWorkbench host)
    {
        _host = host;
        _core = host.Core;
        _jobs = host.Jobs;
    }

    public async Task ShowAsync(string markId, JsonObject selected)
    {
        if (selected["is_point"]?.GetValue<bool>() == true)
        {
            await _host.Alert(T("직접 다시 부르기"), T("파형에서 다시 부를 부분을 끌어 구간으로 표시해 주세요."));
            return;
        }
        if (_host.State?["open_mark"]?["can_retake"]?.GetValue<bool>() != true)
        {
            await OfferStemsAsync();
            return;
        }

        JsonObject rs = await _host.BlockingCommandAsync(() => _core.StartRetakeSession(markId));
        DispatcherQueueTimer? pollTimer = null;
        try
        {
            bool updating = false, editing = false, leaving = false;
            long? pendingJob = null;
            TaskCompletionSource<bool>? question = null;
            double targetStart = rs["target_start_s"]?.GetValue<double>() ?? selected["start"]?.GetValue<double>() ?? 0;
            double targetEnd = rs["target_end_s"]?.GetValue<double>() ?? selected["end"]?.GetValue<double>() ?? targetStart;
            var takeIds = new List<string>();

            var status = Label(T("준비됨"), 14, true);
            var level = new ProgressBar { Minimum = 0, Maximum = 1, Height = 8 };
            AutomationProperties.SetName(level, T("입력 레벨"));
            var error = Label("", 13, color: "AfterTakeAccentTextBrush");
            error.Visibility = Visibility.Collapsed;

            Button Act(Button button, string id)
            {
                AutomationProperties.SetAutomationId(button, "Retake." + id);
                return button;
            }
            var record = Act(PrimaryButton(T("녹음")), "Record");
            var import = Act(OutlineButton(T("WAV 테이크 가져오기…")), "Import");
            var takes = new ComboBox { HorizontalAlignment = HorizontalAlignment.Stretch };
            AutomationProperties.SetName(takes, T("테이크 선택"));
            var delete = Act(OutlineButton(T("테이크 삭제")), "Delete");
            var preview = Act(OutlineButton(T("반주 + 내 목소리 미리듣기")), "Preview");
            var solo = Act(OutlineButton(T("목소리만 듣기")), "PreviewVoice");
            var commit = Act(PrimaryButton(T("수정본으로 넣기")), "Commit");

            NumberBox Number(string name, double least, double most, double step)
            {
                var box = new NumberBox { Minimum = least, Maximum = most, SmallChange = step, Width = 130, SpinButtonPlacementMode = NumberBoxSpinButtonPlacementMode.Inline };
                AutomationProperties.SetName(box, name);
                return box;
            }
            var gain = Number(T("목소리 크기"), -12, 12, 0.5);
            var latency = Number(T("선택한 테이크 지연 보정"), -500, 500, 5);
            var room = Number(T("공간감 맞추기"), 0, 0.4, 0.05);
            var tail = new Border();

            void ShowError(string message)
            {
                error.Text = message;
                error.Visibility = Visibility.Visible;
            }

            void RefreshUi(JsonObject state, bool syncNumbers)
            {
                rs = state;
                bool recording = rs["recording"]?.GetValue<bool>() == true;
                bool playing = rs["playing"]?.GetValue<bool>() == true;
                string? activeId = rs["active_take_id"]?.GetValue<string>();
                var list = (rs["takes"] as JsonArray ?? []).OfType<JsonObject>().Where(t => t["id"] is not null).ToArray();

                status.Text = recording ? T("녹음 중… 마커 끝까지 불러 주세요") : playing ? T("미리듣기 재생 중…")
                    : list.Length > 0 ? T("%lld 테이크", list.Length) : T("녹음하거나 WAV 테이크를 가져오세요");
                level.Value = Math.Clamp(rs["input_peak"]?.GetValue<double>() ?? 0, 0, 1);
                record.Content = T(recording ? "녹음 정지" : "녹음");
                import.IsEnabled = !recording;

                updating = true;
                try
                {
                    takeIds.Clear();
                    takeIds.AddRange(list.Select(t => t["id"]!.GetValue<string>()));
                    takes.ItemsSource = list.Select((t, i) => T("테이크 %lld, %.1f초", i + 1, t["duration_s"]?.GetValue<double>() ?? 0)).ToArray();
                    int active = activeId is null ? -1 : takeIds.IndexOf(activeId);
                    if (active >= 0) takes.SelectedIndex = active;
                    if (syncNumbers)
                    {
                        gain.Value = rs["gain_db"]?.GetValue<double>() ?? 0;
                        room.Value = rs["room_blend"]?.GetValue<double>() ?? 0;
                        latency.Value = active >= 0 ? list[active]["latency_comp_ms"]?.GetValue<double>() ?? 0 : 0;
                    }
                }
                finally { updating = false; }

                double[] tails = [10, 80, 150];
                double tailMs = rs["tail_fade_ms"]?.GetValue<double>() ?? 80;
                tail.Child = SegmentedControl(["10 ms", "80 ms", "150 ms"], Array.FindIndex(tails, t => Math.Abs(t - tailMs) < 1),
                    i => RunInline(() => RefreshUi(_core.RetakeUpdate(tailFadeMs: tails[i]), syncNumbers: false)));

                bool ready = takeIds.Count > 0 && !recording;
                foreach (var control in new Control[] { takes, delete, preview, solo, commit, gain, latency, room }) control.IsEnabled = ready;
            }

            void RunInline(Action body)
            {
                if (_host.IsBusy || editing || pendingJob is not null) return;
                try
                {
                    error.Visibility = Visibility.Collapsed;
                    body();
                }
                catch (Exception e) when (Expected(e)) { ShowError(Says(e)); }
            }

            JsonObject SendMix() => _core.RetakeUpdate(
                gainDb: double.IsNaN(gain.Value) ? null : Math.Clamp(gain.Value, -12, 12),
                latencyCompMs: double.IsNaN(latency.Value) ? null : Math.Clamp(latency.Value, -500, 500),
                roomBlend: double.IsNaN(room.Value) ? null : Math.Clamp(room.Value, 0, 0.4));

            // Emptied, or typed into nonsense: the value that is in use comes back.
            foreach (var number in new[] { gain, latency, room })
                number.ValueChanged += (_, e) =>
                {
                    if (updating) return;
                    if (double.IsNaN(e.NewValue)) RefreshUi(rs, syncNumbers: true);
                    else RunInline(() => RefreshUi(SendMix(), syncNumbers: true));
                };

            var content = Column(12);
            content.MinWidth = 460;
            var editor = new ScrollViewer { Content = content, MaxHeight = 560 };
            var asking = new Border { Visibility = Visibility.Collapsed };
            var dialog = new ContentDialog { Title = T("직접 다시 부르기"), CloseButtonText = T("닫기"), Content = Column(12, asking, editor) };

            void Unlock() => editor.IsEnabled = !editing && pendingJob is null && question is null;

            async Task RunRetakeAsync(Func<Task> action)
            {
                if (_host.IsClosed || editing || _host.IsBusy || pendingJob is not null) return;
                editing = true;
                Unlock();
                try
                {
                    error.Visibility = Visibility.Collapsed;
                    await action();
                }
                catch (Exception e) when (Expected(e))
                {
                    // RecordStop may have stopped the device even if no take could be kept.
                    try { RefreshUi(_core.RetakeGetState(), syncNumbers: false); } catch (CoreException) { }
                    ShowError(Says(e));
                }
                finally
                {
                    editing = false;
                    Unlock();
                }
            }

            // Inside a RunRetakeAsync: one within another does nothing.
            async Task StopRecordingCoreAsync()
            {
                JsonObject state = await _host.BlockingCommandAsync(_core.RetakeRecordStop);
                RefreshUi(state, syncNumbers: true);
                if (state["capture_limit_reached"]?.GetValue<bool>() == true) ShowError(T("녹음 시간이 한도에 닿아 멈췄어요. 여기까지는 테이크로 남겼어요."));
            }

            Task StopRecordingAsync() => RunRetakeAsync(StopRecordingCoreAsync);

            // A second ContentDialog cannot open over this one, so the question is asked in it. Staying is the
            // answer that has the focus, and the one Esc gives.
            async Task<bool> AskAsync(string title, string detail, string go, string stay)
            {
                var answer = question = new TaskCompletionSource<bool>();
                var keep = Act(PrimaryButton(stay, () => answer.TrySetResult(false)), "Keep");
                var give = Act(OutlineButton(go, () => answer.TrySetResult(true)), "Discard");
                var card = StudioCard(Column(10, Label(title, 14, true), Label(detail, 13, color: "AfterTakeSubBrush"), Row(8, keep, give)), 14);
                card.BorderBrush = Ui.Brush("AfterTakeCautionBrush");
                asking.Child = card;
                asking.Visibility = Visibility.Visible;
                Unlock();
                keep.Loaded += (_, _) => keep.Focus(FocusState.Programmatic);
                bool yes = await answer.Task;
                question = null;
                asking.Child = null;
                asking.Visibility = Visibility.Collapsed;
                Unlock();
                return yes;
            }

            void Close()
            {
                leaving = true;
                question?.TrySetResult(false);
                dialog.Hide();
            }

            async Task LeaveAsync()
            {
                if (question is not null)
                {
                    question.TrySetResult(false);
                    return;
                }
                if (rs["recording"]?.GetValue<bool>() == true)
                {
                    await StopRecordingAsync();
                    if (rs["recording"]?.GetValue<bool>() == true) return;
                }
                if (editing || leaving) return;
                if (takeIds.Count == 0 || await AskAsync(T("녹음한 테이크를 지우고 닫을까요?"), T("지운 테이크는 되돌릴 수 없어요."), T("지우고 닫기"), T("계속 작업"))) Close();
            }

            dialog.Closing += (sender, e) =>
            {
                if (leaving || _host.IsClosed) return;
                if (question is null && !editing && rs["recording"]?.GetValue<bool>() != true && takeIds.Count == 0)
                {
                    leaving = true;
                    return;
                }
                e.Cancel = true;
                if (!editing) _ = LeaveAsync();
            };

            record.Click += async (_, _) =>
            {
                if (rs["recording"]?.GetValue<bool>() == true) await StopRecordingAsync();
                else await RunRetakeAsync(() => RetakeState.RecordAsync(
                    () => _host.BlockingCommandAsync(() => _core.RetakeRecordStart(0)),
                    started => RefreshUi(started, syncNumbers: false),
                    StopRecordingCoreAsync));
            };
            import.Click += async (_, _) => await RunRetakeAsync(async () =>
            {
                var picker = new FileOpenPicker();
                foreach (string type in DropPlan.AudioTypes) picker.FileTypeFilter.Add(type);
                InitializeWithWindow.Initialize(picker, _host.WindowHandle);
                if (await picker.PickSingleFileAsync() is not { } file) return;
                string path = file.Path;
                RefreshUi(await _host.BlockingCommandAsync(() => _core.RetakeImportTake(path)), syncNumbers: true);
            });
            takes.SelectionChanged += (_, _) =>
            {
                if (updating || takes.SelectedIndex < 0 || takes.SelectedIndex >= takeIds.Count) return;
                string id = takeIds[takes.SelectedIndex];
                RunInline(() => RefreshUi(_core.RetakeUpdate(activeTakeId: id), syncNumbers: true));
            };
            delete.Click += async (_, _) =>
            {
                int at = takes.SelectedIndex;
                if (question is not null || at < 0 || at >= takeIds.Count) return;
                string id = takeIds[at];
                if (await AskAsync(T("테이크 %lld을(를) 지울까요?", at + 1), T("지운 테이크는 되돌릴 수 없어요."), T("삭제"), T("취소")))
                    RunInline(() => RefreshUi(_core.RetakeDeleteTake(id), syncNumbers: true));
            };
            preview.Click += async (_, _) => await RunRetakeAsync(async () =>
                RefreshUi(await _host.BlockingCommandAsync(() => _core.RetakePreview(false)), syncNumbers: false));
            solo.Click += async (_, _) => await RunRetakeAsync(async () =>
                RefreshUi(await _host.BlockingCommandAsync(() => _core.RetakePreview(true)), syncNumbers: false));

            _jobs.AwaitRetake(ev =>
            {
                if (pendingJob is null || ev["job"]?.GetValue<long>() != pendingJob) return;
                pendingJob = null;
                // The take is a fix now: nothing is lost by closing.
                if (ev["ok"]?.GetValue<bool>() == true)
                {
                    Close();
                    return;
                }
                // Leave the selected take and settings available for retry.
                Unlock();
                RefreshUi(rs, syncNumbers: false);
                ShowError(EngineJobs.Says(ev));
            });
            commit.Click += async (_, _) => await RunRetakeAsync(async () =>
            {
                SendMix();
                JsonObject started = await _host.BlockingCommandAsync(_core.RetakeCommit);
                pendingJob = started["job"]!.GetValue<long>();
                _jobs.Track(pendingJob);
                _jobs.Begin(status.Text = T("수정본 만드는 중…"));
            });

            content.Children.Add(Label($"{T("구간")} · {Ui.Time(targetStart)} – {Ui.Time(targetEnd)}", 13, color: "AfterTakeSubBrush"));
            if (rs["license_tier"]?.GetValue<string>() != "cleared")
                content.Children.Add(Label(T("지금 스템은 상업 이용 조건이 확인되지 않았어요. 발매 전에 이용 조건을 확인하세요."), 12, color: "AfterTakeSubBrush"));
            content.Children.Add(StudioCard(Column(10, status, level, Row(8, record, import), Label(T("헤드폰을 끼고 녹음하세요."), 12, color: "AfterTakeSubBrush")), 14));
            content.Children.Add(Across(8, (takes, -1), (delete, 0)));
            content.Children.Add(Across(12, (Label(T("목소리 크기") + " (dB)"), -1), (gain, 0)));
            content.Children.Add(Across(12, (Label(T("선택한 테이크 지연 보정") + " (ms)"), -1), (latency, 0)));
            content.Children.Add(Across(12, (Label(T("공간감 맞추기")), -1), (room, 0)));
            content.Children.Add(Across(12, (Label(T("경계 페이드")), -1), (tail, 0)));
            content.Children.Add(Row(8, preview, solo));
            content.Children.Add(error);
            content.Children.Add(commit);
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
                    bool recNow = cur["recording"]?.GetValue<bool>() == true, recBefore = rs["recording"]?.GetValue<bool>() == true;
                    if (recBefore && RetakeState.NeedsImmediateStop(cur))
                    {
                        await StopRecordingAsync();
                        return;
                    }
                    level.Value = Math.Clamp(cur["input_peak"]?.GetValue<double>() ?? 0, 0, 1);
                    if (recNow != recBefore || cur["playing"]?.GetValue<bool>() != rs["playing"]?.GetValue<bool>()) RefreshUi(cur, syncNumbers: false);
                }
                catch (CoreException) { } // the session went with its project; the dialog's own actions say so
            };
            pollTimer.Start();

            await _host.ShowDialogAsync(dialog);
        }
        finally
        {
            // Closing manually detaches the dialog. OnTick still reports the job on the song screen.
            _jobs.ForgetRetake();
            pollTimer?.Stop();
            try { await _host.BlockingCommandAsync(_core.RetakeClose); } catch (Exception e) when (e is CoreException or InvalidOperationException) { _host.Report(EngineJobs.ErrorMessage(e)); }
        }
    }

    /// <summary>A retake is heard against the backing, so it needs stems that add up to the song.</summary>
    private async Task OfferStemsAsync()
    {
        var texts = Column(10, Label(T("녹음 전에 로컬 보컬 분리나 무손실 스템 준비가 필요해요."), 14, true),
            Label(T("로컬 보컬 분리(Kim MelBand RoFormer · MIT, 학습 데이터에 MUSDB18·MoisesDB 포함)로 나누거나, 외부 DAW 무손실 WAV 스템을 가져와 쓸 수 있어요. 기존 스템은 보관해 두어 되돌릴 수 있어요.")));
        if (_host.State?["stems"]?["is_research_weights"]?.GetValue<bool>() == true)
            texts.Children.Add(Label(T("연구용 가중치로 나눈 스템으로는 직접 다시 부르기를 쓸 수 없어요."), 13, color: "AfterTakeSubBrush"));
        ContentDialogResult choice = await _host.ShowDialogAsync(new ContentDialog
        {
            Title = T("직접 다시 부르기"),
            Content = texts,
            PrimaryButtonText = T("로컬 보컬 분리 시작…"),
            SecondaryButtonText = T("외부 스템 가져오기…"),
            CloseButtonText = T("취소"),
        });
        if (choice == ContentDialogResult.Primary) await new StemsDialog(_host).SeparateAsync();
        else if (choice == ContentDialogResult.Secondary) await new StemsDialog(_host).ImportAsync();
    }

    private static bool Expected(Exception e) => e is CoreException or IOException or UnauthorizedAccessException or InvalidOperationException or JsonException;

    /// <summary>The core's refusals of a take are the catalogue's own sentences, after the words every refusal starts with.</summary>
    private static string Says(Exception e)
    {
        string said = e.Message;
        foreach (string known in new[] { "마커 끝까지 불러야 테이크가 남아요.", "녹음한 마커가 바뀌었어요. 구간을 다시 확인해 주세요." })
            if (said.Contains(known, StringComparison.Ordinal)) return T(known);
        if (said.Contains("녹음을 시작하지 못했어요", StringComparison.Ordinal))
            return T("녹음을 시작하지 못했어요. 마이크가 연결돼 있는지, Windows 설정의 ‘개인 정보 및 보안’에서 데스크톱 앱의 마이크 사용을 허용했는지 확인해 주세요.");
        if (said.Contains("take limit", StringComparison.Ordinal)) return T("더 녹음하려면 클립이나 테이크를 지워 주세요");
        return e is CoreException { Code: "invalid_audio" } ? T("녹음을 저장하지 못했어요") : EngineJobs.ErrorMessage(e);
    }
}
