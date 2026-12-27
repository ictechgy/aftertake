using System.Runtime.InteropServices;
using AfterTake.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.ApplicationModel.DataTransfer;
using static AfterTake.StudioUi;
using static AfterTake.Core.Strings;

namespace AfterTake;

internal static class SetupGuideDialog
{
    private static readonly string Bundle = Path.Combine(AppContext.BaseDirectory, "engine");

    private static string? DevEngine()
    {
        if (Environment.GetEnvironmentVariable("AFTERTAKE_ENGINE_DIR") is { Length: > 0 } path) return path;
        for (var dir = new DirectoryInfo(AppContext.BaseDirectory); dir != null; dir = dir.Parent)
        {
            string engine = Path.Combine(dir.FullName, "engine");
            if (File.Exists(Path.Combine(engine, "pyproject.toml"))) return engine;
        }
        return null;
    }

    internal static Connection Status()
    {
        string folder = Path.Combine(UserFolders.Local, "AfterTake");
        string path = SetupGuideLogic.ResolveStatusPath(folder, Environment.GetEnvironmentVariable("AFTERTAKE_MCP_STATE"));
        return SetupGuideLogic.Status(path, DateTimeOffset.UtcNow);
    }

    private static bool TryCopyText(string text)
    {
        Exception? last = null;
        for (int attempt = 0; attempt < 3; attempt++)
        {
            try
            {
                var data = new DataPackage();
                data.SetText(text);
                Clipboard.SetContent(data);
                return true;
            }
            catch (Exception e) when (e is COMException or UnauthorizedAccessException or InvalidOperationException)
            {
                last = e;
            }
        }
        if (last is not null) App.LogCrash("SetupGuideDialog.TryCopyText", last, last.Message);
        return false;
    }

    internal static async Task ShowAsync(IWorkbench host, Action? onRefresh = null)
    {
        var tools = new ComboBox { ItemsSource = new[] { "Claude Code", "Codex", "Antigravity", "Grok", "OpenCode" }, SelectedIndex = 0 };
        var command = Label("");
        command.FontFamily = new FontFamily("Consolas");
        command.IsTextSelectionEnabled = true;
        var status = Label("", 13, true);
        var engine = Label("", 13, true);
        var engineNote = Label(T("앱 안에 들어 있어 uv나 다른 설치 없이 바로 써요."), 12, color: "AfterTakeSubBrush");
        var local = Label("");
        var copy = OutlineButton(T("명령 복사"));
        copy.Click += (_, _) =>
        {
            if (TryCopyText(command.Text)) copy.Content = T("명령을 복사했어요");
        };
        void Refresh()
        {
            if (host.HasProject && !host.IsBeatProject)
            {
                try { host.Core.RefreshMcp(); }
                catch (Exception e) when (e is CoreException or InvalidOperationException) { }
            }
            string? launcher = SetupGuideLogic.BundledLauncher(AppContext.BaseDirectory);
            bool bundled = launcher != null;
            string? dev = bundled ? null : DevEngine();
            bool ready = bundled || dev != null && File.Exists(Path.Combine(dev, "pyproject.toml")) &&
                (Environment.GetEnvironmentVariable("PATH") ?? "").Split(';').Any(p => File.Exists(Path.Combine(p, "uv.exe")));
            engine.Text = T(bundled ? "내장 오디오 처리 엔진" : "오디오 처리 엔진 (uv)") + "  ·  " + T(ready ? "준비됨" : "설정 필요");
            engineNote.Visibility = bundled ? Visibility.Visible : Visibility.Collapsed;
            string ort = Path.Combine(bundled ? Path.Combine(Bundle, "python") : Path.Combine(dev ?? Bundle, ".venv"),
                "Lib", "site-packages", "onnxruntime");
            bool ortReady = Directory.Exists(ort);
            string dmlState = File.Exists(Path.Combine(ort, "capi", "DirectML.dll")) ? "내장됨"
                : bundled && ortReady ? "CPU 모드" : "설정 필요";
            local.Text = "ONNX Runtime  ·  " + T(ortReady ? "준비됨" : "설정 필요") + "      DirectML  ·  " + T(dmlState);
            status.Text = Status() switch { Connection.Connected => T("AI 연결됨"), Connection.SeenBefore => T("이전 연결 기록"), _ => T("아직 연결 안 됨") };
            copy.Content = T("명령 복사");
            copy.IsEnabled = ready;
            int idx = Math.Clamp(tools.SelectedIndex, 0, Enum.GetValues<AiTool>().Length - 1);
            command.Text = ready ? SetupGuideLogic.RegisterCommand((AiTool)idx, launcher, dev ?? Bundle)
                : T("엔진 설정 필요");
            onRefresh?.Invoke();
        }
        tools.SelectionChanged += (_, _) => Refresh();
        Refresh();
        var content = Column(14, StudioCard(Column(6, engine, engineNote, local), 14),
            Label(T("AI 도구 연결 (선택 사항)"), 16, true),
            Label(T("AI를 연결하지 않아도 앱 안의 '직접 수정'과 스템 분리·완성본 만들기는 모두 바로 쓸 수 있어요. AI를 연결하면 대화로 다듬고, 비트에서 Suno로 곡을 뽑을 수 있어요.")),
            Across(8, (tools, -1), (status, 0)), StudioWell(command, 12),
            Row(8, copy, QuietButton(T("상태 다시 확인"), Refresh)),
            Label(T("1. PowerShell에 위 명령을 한 번 붙여넣어 등록하세요.")),
            Label(T("2. 이미 열어 둔 AI 창이 있다면 닫았다가 다시 여세요 (새로 열어야 연결돼요).")),
            Label(T("3. AI에게 \"AfterTake 프로젝트 목록 보여 줘\"라고 말하면 연결 상태가 초록색으로 바뀌어요.")));
        await host.ShowDialogAsync(new ContentDialog
        {
            Title = T("엔진 및 AI 연결 안내"),
            Content = new ScrollViewer { Content = content, MaxHeight = Math.Clamp(host.Root.ActualHeight - 220, 160, 560) },
            CloseButtonText = T("닫기")
        });
    }
}
