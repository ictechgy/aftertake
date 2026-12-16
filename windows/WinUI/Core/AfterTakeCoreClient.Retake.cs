// AfterTakeCoreClient.Retake.cs: Vocal Retake (직접 다시 부르기): a session on one marker.
//
// A part of AfterTakeCoreClient (AfterTakeCoreClient.cs has the handle, Command and the shared helpers).
// No WinUI type is used here: the file compiles in the plain test project too (Core.Tests).

using System.Text.Json.Nodes;

namespace AfterTake.Core;

public sealed partial class AfterTakeCoreClient
{
    // retake (직접 다시 부르기)

    public JsonObject StartRetakeSession(string mark) => Command(new { type = "StartRetakeSession", mark });

    public JsonObject RetakeGetState() => Command(new { type = "RetakeGetState" });

    public JsonObject RetakeRecordStart(double? latencyMs = null) => Command(new { type = "RetakeRecordStart", latency_ms = latencyMs });

    public JsonObject RetakeRecordStop() => Command(new { type = "RetakeRecordStop" });

    public JsonObject RetakeImportTake(string path) => Command(new { type = "RetakeImportTake", path });

    public JsonObject RetakeUpdate(
        string? activeTakeId = null,
        double? gainDb = null,
        double? latencyCompMs = null,
        double? tailFadeMs = null,
        double? roomBlend = null) =>
        Command(new
        {
            type = "RetakeUpdate",
            active_take_id = activeTakeId,
            gain_db = gainDb,
            latency_comp_ms = latencyCompMs,
            tail_fade_ms = tailFadeMs,
            room_blend = roomBlend,
        });

    public JsonObject RetakeDeleteTake(string id) => Command(new { type = "RetakeDeleteTake", id });

    public JsonObject RetakePreview(bool solo = false) => Command(new { type = "RetakePreview", solo });

    public JsonObject RetakeCommit() => Command(new { type = "RetakeCommit" });

    public JsonObject RetakeClose() => Command(new { type = "RetakeClose" });
}
