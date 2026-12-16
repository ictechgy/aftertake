// EngineJobs.cs: the engine job the window follows, and who waits for one to end.

using System;
using System.Globalization;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using AfterTake.Core;

namespace AfterTake;

/// <summary>The one engine job the footer shows: its number, whether it is still running and its last
/// progress line. The core's events carry a job number each; only the followed job's lines are shown and
/// only its end makes the footer quiet, so a job that ended meanwhile cannot speak for the one running.
/// A retake commit is waited for by its dialog: the dialog closes when that job's <c>engine_done</c> comes.</summary>
internal sealed class EngineJobs
{
    private readonly AfterTakeCoreClient _core;
    private Action<JsonObject>? _retakeDone;

    public EngineJobs(AfterTakeCoreClient core)
    {
        _core = core;
    }

    /// <summary>The job followed, or null: none, or one started whose number is not known yet.</summary>
    public long? Job { get; private set; }

    public bool Busy { get; private set; }

    /// <summary>The last progress line, or what the window said when it started or ended the job.</summary>
    public string Progress { get; private set; } = "";

    /// <summary>The job number in a command's reply (<c>{"job": 7}</c>), when it has one.</summary>
    public static long? JobOf(JsonObject reply) => reply["job"]?.GetValue<long>();

    /// <summary>A job the window is starting: busy from now on, with this as the progress text.</summary>
    public void Begin(string progress)
    {
        Progress = progress;
        Busy = true;
    }

    /// <summary>The job to follow from here on (null: whichever speaks next).</summary>
    public void Track(long? job) => Job = job;

    /// <summary>An <c>engine_progress</c> event. False when it is of another job than the one followed.</summary>
    public bool Progressed(JsonObject ev)
    {
        if (Job is long active && ev["job"]?.GetValue<long>() != active) return false;
        Progress = ev["line"]?.GetValue<string>() ?? "";
        Busy = true;
        Job = ev["job"]?.GetValue<long>() ?? Job;
        return true;
    }

    /// <summary>The percentage in the progress line ("… 42.5% …"), when it has one.</summary>
    public double? Percent
    {
        get
        {
            Match percent = Regex.Match(Progress, @"(?<value>\d+(?:\.\d+)?)%");
            if (percent.Success && double.TryParse(percent.Groups["value"].Value, CultureInfo.InvariantCulture, out double value))
                return Math.Clamp(value, 0, 100);
            return null;
        }
    }

    /// <summary>An <c>engine_done</c> event. True when it ends the job followed (or none was followed): the
    /// footer goes quiet. Another job's end leaves the followed one as it is.</summary>
    public bool Finished(JsonObject ev)
    {
        bool active = Job is null || ev["job"]?.GetValue<long>() == Job;
        if (active)
        {
            Busy = false;
            Job = null;
            Progress = ev["ok"]?.GetValue<bool>() == true ? "작업이 끝났어요" : ev["error"]?.ToJsonString() ?? "작업을 마치지 못했어요";
        }
        return active;
    }

    /// <summary>Asks the core to stop the job followed.</summary>
    public void Cancel()
    {
        if (Job is long jobId) _core.Command(new { type = "CancelEngine", job = jobId });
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
