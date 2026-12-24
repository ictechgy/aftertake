// RetakeState.cs: what the retake dialog reads out of a session's state (the core's state_json).
//
// No WinUI type is used here, so Core.Tests runs all of it.

using System;
using System.Text.Json.Nodes;
using System.Threading.Tasks;

namespace AfterTake.Core;

internal static class RetakeState
{
    /// <summary>The capture ended by itself, by a failure or at its time limit. The core holds its device until
    /// RetakeRecordStop and refuses another recording till then. The state goes on saying so after that stop, so this
    /// is for a state that answers a start, or follows one that was still recording.</summary>
    internal static bool NeedsImmediateStop(JsonObject state) =>
        state["recording"]?.GetValue<bool>() != true
        && (state["capture_error"] is not null || state["capture_limit_reached"]?.GetValue<bool>() == true);

    /// <summary>Starts a recording and shows it. One that is over by the time the start is answered was never seen
    /// recording, so the dialog's timer would let it lie: it is stopped here.</summary>
    internal static async Task RecordAsync(Func<Task<JsonObject>> start, Action<JsonObject> show, Func<Task> stop)
    {
        JsonObject started = await start();
        show(started);
        if (NeedsImmediateStop(started)) await stop();
    }
}
