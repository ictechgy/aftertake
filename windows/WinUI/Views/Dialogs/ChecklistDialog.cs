// ChecklistDialog.cs: 발매 전 점검표.

using System.Text.Json.Nodes;
using System.Threading.Tasks;
using AfterTake.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace AfterTake;

/// <summary>The release checklist's rows as the core has them, then (선택과 비교) the same compared with a
/// fix's or the finished song's audio.</summary>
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
        var compare = new ComboBox { ItemsSource = new[] { "원본과 비교", "수정본 1", "수정본 2", "완성본" }, SelectedIndex = 0 };
        content.Children.Add(compare);
        foreach (JsonNode? row in sheet["rows"]?.AsArray() ?? [])
        {
            content.Children.Add(new TextBlock { Text = $"{Strings.Render(row?["title"])} · {Strings.Render(row?["state_label"] ?? row?["state"])}", TextWrapping = TextWrapping.Wrap, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });
            if (Strings.Render(row?["detail"]) is string detail) content.Children.Add(new TextBlock { Text = detail, TextWrapping = TextWrapping.Wrap, Foreground = Ui.Brush("AfterTakeSubBrush", 105, 105, 110) });
            if (Strings.Render(row?["caution"]) is string caution) content.Children.Add(new TextBlock { Text = caution, TextWrapping = TextWrapping.Wrap, Foreground = Ui.Brush("AfterTakeMarkRedBrush", 185, 50, 60) });
        }
        var dialog = new ContentDialog { Title = Ui.T("발매 전 점검표", "발매 전 점검표"), Content = new ScrollViewer { Content = content, MaxHeight = 520 }, PrimaryButtonText = "선택과 비교", CloseButtonText = "닫기", XamlRoot = _root.XamlRoot };
        if (await dialog.ShowAsync() == ContentDialogResult.Primary)
        {
            int? slot = compare.SelectedIndex switch { 1 => 1, 2 => 2, 3 => 11, _ => null };
            JsonObject updated = await Task.Run(() => _core.ReleaseChecklist(slot));
            await ShowChecklistResultAsync(updated);
        }
    }

    private async Task ShowChecklistResultAsync(JsonObject sheet)
    {
        var content = new StackPanel { Spacing = 6 };
        foreach (JsonNode? row in sheet["rows"]?.AsArray() ?? [])
        {
            content.Children.Add(new TextBlock { Text = $"{Strings.Render(row?["title"])} · {Strings.Render(row?["state_label"] ?? row?["state"])}", TextWrapping = TextWrapping.Wrap });
            if (Strings.Render(row?["caution"]) is string caution)
                content.Children.Add(new TextBlock { Text = caution, TextWrapping = TextWrapping.Wrap, Foreground = Ui.Brush("AfterTakeMarkRedBrush", 185, 50, 60) });
        }
        await new ContentDialog { Title = "비교 결과", Content = new ScrollViewer { Content = content, MaxHeight = 520 }, CloseButtonText = "닫기", XamlRoot = _root.XamlRoot }.ShowAsync();
    }
}
