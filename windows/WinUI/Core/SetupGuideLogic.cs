using System;
using System.IO;
using System.Text.Json;

namespace AfterTake.Core;

public enum AiTool { ClaudeCode, Codex, Antigravity, Grok, OpenCode }
public enum Connection { NotConnected, Connected, SeenBefore }

public static class SetupGuideLogic
{
    // bundle-win-engine.py puts the launcher beside AfterTake.exe and CPython in engine/python.
    public static string? BundledLauncher(string appDirectory)
    {
        string cmd = Path.Combine(appDirectory, "aftertake-mcp.cmd");
        string python = Path.Combine(appDirectory, "engine", "python", "python.exe");
        return File.Exists(cmd) && File.Exists(python) ? cmd : null;
    }

    // PowerShell single quotes also protect $, &, parentheses and spaces in user paths.
    private static string Quote(string path) => "'" + Path.GetFullPath(path).Replace("'", "''") + "'";

    public static string RegisterCommand(AiTool tool, string? bundledMcp, string enginePath)
    {
        string server = bundledMcp is not null
            ? "cmd.exe /d /c " + Quote(bundledMcp)
            : "uv run --project " + Quote(enginePath) + " aftertake-engine mcp";
        return tool switch
        {
            AiTool.ClaudeCode => "claude mcp add -s user aftertake -- " + server,
            AiTool.Codex => "codex mcp add aftertake -- " + server,
            AiTool.Antigravity => "agy mcp add aftertake " + server,
            AiTool.Grok => "grok mcp add -s user aftertake -- " + server,
            AiTool.OpenCode => "opencode mcp add --global aftertake -- " + server,
            _ => throw new ArgumentOutOfRangeException(nameof(tool)),
        };
    }

    public static Connection Status(string path, DateTimeOffset now)
    {
        try
        {
            using var receipt = JsonDocument.Parse(File.ReadAllText(path));
            if (receipt.RootElement.TryGetProperty("last_seen", out var seen) && seen.TryGetDateTimeOffset(out var date))
                return now - date <= TimeSpan.FromMinutes(30) ? Connection.Connected : Connection.SeenBefore;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException or InvalidOperationException) { }
        return Connection.NotConnected;
    }
}
