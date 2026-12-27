// EngineJobs.cs: the engine job the window follows, and who waits for one to end.

using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json.Nodes;
using AfterTake.Core;

namespace AfterTake;

/// <summary>The one engine job the footer shows: its number, whether it is still running and its last
/// progress line. The core's events carry a job number each; only the followed job's lines are shown and
/// only its end makes the footer quiet, so a job that ended meanwhile cannot speak for the one running.
/// A retake commit is waited for by its dialog: the dialog closes when that job's <c>engine_done</c> comes.</summary>
internal sealed class EngineJobs
{
    private readonly AfterTakeCoreClient _core;
    private readonly object _sync = new();
    private readonly HashSet<long> _liveJobs = [];
    private readonly HashSet<long> _cancelledJobs = [];
    private readonly Dictionary<long, (Action<string>? OnProgress, Action<JsonObject> OnDone)> _subscribers = new();
    private Action<JsonObject>? _retakeDone;

    public event Action<long>? JobCancelled;

    public StemProgressTracker ProgressTracker { get; } = new();

    public EngineJobs(AfterTakeCoreClient core)
    {
        _core = core;
        _core.JobStarted += OnCoreJobStarted;
    }

    public void Detach() => _core.JobStarted -= OnCoreJobStarted;

    private void OnCoreJobStarted(long jobId) => TrackLive(jobId);

    /// <summary>The job followed, or null: none, or one started whose number is not known yet.</summary>
    public long? Job { get; private set; }

    public bool Busy { get; private set; }

    /// <summary>True whenever any engine job is active on this core session (even if not shown in the footer).</summary>
    public bool HasLiveJobs
    {
        get
        {
            lock (_sync)
                return _liveJobs.Count > 0 || Busy;
        }
    }

    /// <summary>The last progress line, or what the window said when it started or ended the job.</summary>
    public string Progress { get; private set; } = "";

    /// <summary>The job number in a command's reply (<c>{"job": 7}</c>), when it has one.</summary>
    public static long? JobOf(JsonObject reply) => reply["job"]?.GetValue<long>();

    /// <summary>A job the window is starting: busy from now on, with this as the progress text.</summary>
    public void Begin(string progress)
    {
        Progress = progress;
        Busy = true;
        ProgressTracker.Reset(DateTimeOffset.UtcNow);
    }

    /// <summary>Registers a job ID as live on this core session without replacing the footer selection.</summary>
    public void TrackLive(long? job)
    {
        if (job is long id)
        {
            lock (_sync)
                _liveJobs.Add(id);
        }
    }

    /// <summary>Subscribes a background job whose progress and completion stay out of the song footer.</summary>
    public void SubscribeJob(long jobId, Action<string>? onProgress, Action<JsonObject> onDone)
    {
        lock (_sync)
        {
            _liveJobs.Add(jobId);
            _subscribers[jobId] = (onProgress, onDone);
        }
    }

    /// <summary>The job to follow from here on (null: whichever speaks next).</summary>
    public void Track(long? job)
    {
        Job = job;
        if (job is long id)
        {
            lock (_sync)
                _liveJobs.Add(id);
            Busy = true;
        }
    }

    public bool IsCancelled(long? jobId)
    {
        if (jobId is not long id) return false;
        lock (_sync)
            return _cancelledJobs.Contains(id);
    }

    /// <summary>An <c>engine_progress</c> event. False when it is of another job than the one followed,
    /// when no job is running, or after cancellation was accepted for that job.</summary>
    public bool Progressed(JsonObject ev)
    {
        long? evJob = JobOf(ev);
        Action<string>? subProgress = null;
        bool isSubscribed = false;
        bool knownLive;
        lock (_sync)
        {
            if (evJob is long id && _subscribers.TryGetValue(id, out var sub))
            {
                if (_cancelledJobs.Contains(id)) return false;
                isSubscribed = true;
                subProgress = sub.OnProgress;
            }
            else if (evJob is long cid && _cancelledJobs.Contains(cid))
            {
                return false;
            }
            knownLive = evJob is long liveId && _liveJobs.Contains(liveId);
        }
        if (isSubscribed)
        {
            subProgress?.Invoke(ev["line"]?.GetValue<string>() ?? "");
            return false;
        }
        if (!Busy && Job is null && !knownLive) return false;
        if (Job is long active && evJob != active) return false;
        Progress = ev["line"]?.GetValue<string>() ?? "";
        Busy = true;
        if (evJob is long j)
        {
            lock (_sync)
                _liveJobs.Add(j);
            Job = j;
        }
        ProgressTracker.ObservePercent(StemProgressTracker.ParsePercent(Progress), DateTimeOffset.UtcNow);
        return true;
    }

    /// <summary>The percentage in the progress line ("… 42.5% …"), when it has one.</summary>
    public double? Percent => StemProgressTracker.ParsePercent(Progress);

    public string? RemainingHint => ProgressTracker.RemainingHint;

    /// <summary>An <c>engine_done</c> event. True when the last tracked job finishes and the footer goes quiet.
    /// If another live job remains on this core session, the footer switches to it and stays busy.</summary>
    public bool Finished(JsonObject ev) => Finished(ev, out _);

    public bool Finished(JsonObject ev, out bool owned)
    {
        long? evJob = JobOf(ev);
        Action<JsonObject>? subDone = null;
        bool isSubscribed = false;
        bool inLive = false;
        long? fallbackJob = null;
        lock (_sync)
        {
            if (evJob is long id)
            {
                if (_subscribers.Remove(id, out var sub))
                {
                    isSubscribed = true;
                    subDone = sub.OnDone;
                }
                inLive = _liveJobs.Remove(id);
                _cancelledJobs.Remove(id);
            }
            if (!isSubscribed)
            {
                long[] footerLive = _liveJobs.Where(liveId => !_subscribers.ContainsKey(liveId)).ToArray();
                if (footerLive.Length > 0)
                    fallbackJob = footerLive.Max();
            }
        }
        if (isSubscribed)
        {
            owned = false;
            subDone?.Invoke(ev);
            return false;
        }
        bool followedEnded = Job is long followed ? evJob == followed : Busy;
        owned = inLive || followedEnded;
        if (followedEnded)
        {
            if (fallbackJob is long nextJob)
            {
                Job = nextJob;
                Busy = true;
                ProgressTracker.Reset(DateTimeOffset.UtcNow);
                Progress = "";
                return false;
            }
            Busy = false;
            Job = null;
            ProgressTracker.Reset(DateTimeOffset.UtcNow);
            Progress = ev["ok"]?.GetValue<bool>() == true ? Strings.T("작업이 끝났어요") :
                ErrorMessage(ev["error"]?["code"]?.GetValue<string>());
            return true;
        }
        return false;
    }

    /// <summary>Asks the core to stop a specific job ID.</summary>
    public bool CancelJob(long jobId)
    {
        bool ok = _core.Command(new { type = "CancelEngine", job = jobId })["cancelled"]?.GetValue<bool>() == true;
        if (ok)
        {
            bool subscribed;
            lock (_sync)
            {
                _cancelledJobs.Add(jobId);
                subscribed = _subscribers.ContainsKey(jobId);
            }
            if (!subscribed || Job == jobId)
            {
                if (Job == jobId)
                {
                    Progress = Strings.T("취소하는 중…");
                    ProgressTracker.Reset(DateTimeOffset.UtcNow);
                }
                JobCancelled?.Invoke(jobId);
            }
        }
        return ok;
    }

    /// <summary>Asks the core to stop the job followed.</summary>
    public void Cancel()
    {
        if (Job is long jobId) CancelJob(jobId);
    }

    public static string ErrorMessage(Exception error) => error switch
    {
        CoreException core => ErrorMessage(core.Code),
        IOException or UnauthorizedAccessException => ErrorMessage("io"),
        System.Text.Json.JsonException => ErrorMessage("decode"),
        _ => ErrorMessage("internal"),
    };

    public static string ErrorMessage(string? code) => Strings.T(code switch
    {
        "io" or "encode" or "invalid_name" => "파일 위치와 쓰기 권한, 남은 저장 공간을 확인해 주세요.",
        "decode" or "unsupported_schema_version" => "프로젝트를 읽지 못했어요. 파일과 앱 버전을 확인해 주세요.",
        "engine_not_found" or "engine_spawn" => "엔진을 시작하지 못했어요. ZIP 파일 전체를 다시 풀어 주세요.",
        "engine_cancelled" => "작업을 취소했어요",
        "engine_timed_out" => "처리 시간이 초과됐어요. 다시 시도해 주세요.",
        "no_project" => "곡을 먼저 열어 주세요.",
        "mac_beat_audio" => "이 비트에는 Windows에서 재생할 수 없는 오디오 클립이나 Audio Unit이 있어요. 모든 소리를 포함하려면 Mac에서 WAV나 곡으로 내보내세요.",
        "output_error" => "오디오 출력 장치를 확인한 뒤 다시 재생해 주세요.",
        _ => "작업을 마치지 못했어요. 입력 파일을 확인한 뒤 다시 시도해 주세요.",
    });

    /// <summary>What the engine said last of a job that failed (its own words, in the session's language), or what the code means.</summary>
    public static string Says(JsonObject ev)
    {
        string said = ev["error"]?["message"]?.GetValue<string>() ?? "";
        int at = said.LastIndexOf('✗');
        string line = at < 0 ? "" : said[(at + 1)..].Split('\n')[0].Trim();
        if (line == "master_settings_changed")
            return Strings.T("마스터 설정이 바뀌어 저장을 취소했어요. 설정을 확인한 뒤 다시 저장해 주세요.");
        return line.Length == 0 ? ErrorMessage(ev["error"]?["code"]?.GetValue<string>()) : line;
    }

    /// <summary>The retake dialog waits for its commit: every retake's <c>engine_done</c> is handed to it.</summary>
    public void AwaitRetake(Action<JsonObject> done) => _retakeDone = done;

    /// <summary>The dialog is gone; a commit still running is reported on the song screen only.</summary>
    public void ForgetRetake() => _retakeDone = null;

    /// <summary>An <c>engine_done</c> event, after <see cref="Finished"/>: a retake's goes to the one waiting.</summary>
    public void RetakeFinished(JsonObject ev)
    {
        if (ev["app"]?.GetValue<string>() == "retake") _retakeDone?.Invoke(ev);
    }
}
