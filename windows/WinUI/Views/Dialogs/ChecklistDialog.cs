// ChecklistDialog.cs: 발매 전 점검표.

using System.Text.Json.Nodes;
using System.Threading.Tasks;
using AfterTake.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace AfterTake;

/// <summary>Read-only release checks. Audio slots cannot supply a similarity match count.</summary>
internal sealed class ChecklistDialog
{
    private readonly AfterTakeCoreClient _core;
    private readonly FrameworkElement _root;

    public ChecklistDialog(IWorkbench host)
    {
        _core = host.Core;
        _root = host.Root;
    }

    public async Task ShowAsync()
    {
        JsonObject sheet = await Task.Run(() => _core.ReleaseChecklist());
        var content = new StackPanel { Spacing = 7 };
        foreach (JsonNode? row in sheet["rows"]?.AsArray() ?? [])
        {
            content.Children.Add(new TextBlock { Text = $"{Strings.Render(row?["title"])} · {Strings.Render(row?["state_label"] ?? row?["state"])}", TextWrapping = TextWrapping.Wrap, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });
            if (Strings.Render(row?["detail"]) is string detail) content.Children.Add(new TextBlock { Text = detail, TextWrapping = TextWrapping.Wrap, Foreground = Ui.Brush("AfterTakeSubBrush") });
            if (Strings.Render(row?["caution"]) is string caution) content.Children.Add(new TextBlock { Text = caution, TextWrapping = TextWrapping.Wrap, Foreground = Ui.Brush("AfterTakeAccentTextBrush") });
        }
        await new ContentDialog
        {
            RequestedTheme = Ui.Theme,
            Title = Strings.T("발매 전 점검표"), Content = new ScrollViewer { Content = content, MaxHeight = 520 },
            CloseButtonText = Strings.T("닫기"), XamlRoot = _root.XamlRoot,
        }.ShowAsync();
    }
}
