// Notices.cs: how the window says things. Dialogs come one at a time, a failure nobody asked for is a bar that
// holds nothing up, and edits that cannot be saved stay in sight until they can be.

using System;
using System.Collections.Generic;
using System.IO;
using System.Text;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using AfterTake.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Windows.Storage.Pickers;
using WinRT.Interop;
using static AfterTake.Core.Strings;
using static AfterTake.StudioUi;

namespace AfterTake;

public sealed partial class MainWindow
{
    private enum Leave { Stay, Retry, Discard }

    private readonly DialogQueue _dialogs = new();
    private readonly StackPanel _notices = new()
    {
        HorizontalAlignment = HorizontalAlignment.Center,
        VerticalAlignment = VerticalAlignment.Top,
        Margin = new Thickness(16, 64, 16, 0),
        MaxWidth = 640,
        Spacing = 6,
    };

    /// <summary>A bar at the top of the window: nothing waits for it. A failure stays until it is closed, anything
    /// else goes after a few seconds.</summary>
    public void Notify(string message, string? title = null, InfoBarSeverity severity = InfoBarSeverity.Error, string? replaceKey = null)
    {
        if (_disposed) return;
        string tag = replaceKey ?? message;
        // The same words (or same keyed notice slot) are one bar.
        for (int i = _notices.Children.Count - 1; i >= 0; i--)
            if (_notices.Children[i] is Border { Tag: string shown } && shown == tag) _notices.Children.RemoveAt(i);
        while (_notices.Children.Count >= 3) _notices.Children.RemoveAt(0);
        var bar = new InfoBar { IsOpen = true, Severity = severity, Message = message, Title = title == message ? "" : title ?? "" };
        // The severity's own ground lets what is under it through.
        var ground = new Border { Child = bar, Tag = tag, Background = Ui.Brush("AfterTakeSurfaceBrush"), CornerRadius = Ui.Radius("AfterTakeRadiusControl") };
        bar.Closed += (_, _) => _notices.Children.Remove(ground);
        _notices.Children.Add(ground);
        if (severity is InfoBarSeverity.Error or InfoBarSeverity.Warning) return;
        var timer = DispatcherQueue.CreateTimer();
        timer.Interval = TimeSpan.FromSeconds(6);
        timer.IsRepeating = false;
        timer.Tick += (_, _) => _notices.Children.Remove(ground);
        timer.Start();
    }

    /// <summary>Shows a dialog when those before it are closed, on this window and in its theme. One that cannot be
    /// shown is written down and said in a bar; the answer is then None, the same as closing it.</summary>
    public async Task<ContentDialogResult> ShowDialogAsync(ContentDialog dialog)
    {
        try
        {
            return await _dialogs.RunAsync(async () =>
            {
                dialog.XamlRoot = _root.XamlRoot;
                dialog.RequestedTheme = Ui.Theme;
                UpdateFeedbackTip();
                return await dialog.ShowAsync();
            }, () => !_disposed && _root.XamlRoot is not null);
        }
        catch (Exception e)
        {
            App.LogCrash("MainWindow.ShowDialogAsync", e, e.Message);
            Notify(EngineJobs.ErrorMessage(e));
            return ContentDialogResult.None;
        }
        finally
        {
            UpdateFeedbackTip();
        }
    }

    /// <summary>A message to be read before going on. With a dialog already in front it is a bar instead: behind
    /// that dialog it would come only after it was too late to be of use.</summary>
    private async Task Alert(string title, string message)
    {
        if (_dialogs.Busy)
        {
            Notify(message, title);
            return;
        }
        await ShowDialogAsync(new ContentDialog
        {
            Title = title,
            Content = new TextBlock { Text = message, TextWrapping = TextWrapping.Wrap },
            CloseButtonText = T("닫기"),
        });
    }

    /// <summary>A question whose safe answer is the default one: Enter and Esc both leave things as they are.</summary>
    private async Task<bool> ConfirmAsync(string title, UIElement content, string go) =>
        await ShowDialogAsync(new ContentDialog
        {
            Title = title,
            Content = content,
            PrimaryButtonText = go,
            CloseButtonText = T("취소"),
            DefaultButton = ContentDialogButton.Close,
        }) == ContentDialogResult.Primary;

    // MARK: marks that cannot be saved

    /// <summary>Under the transport bar whenever marks.json cannot be read, failed to write, or hit a conflict leaving an unsaved draft.</summary>
    private FrameworkElement? SavingStoppedBar()
    {
        bool unreadable = _state?["marks_unreadable"]?.GetValue<bool>() == true;
        bool writeFailed = _state?["marks_write_failed"]?.GetValue<bool>() == true;
        bool conflictUnsaved = _state?["marks_conflict_unsaved"]?.GetValue<bool>() == true;
        if (!unreadable && !writeFailed && !conflictUnsaved) return null;
        string heading = unreadable ? "marks.json을 읽지 못해 저장을 멈췄어요" : "편집 내용을 저장하지 못했어요";
        string detail = unreadable
            ? "파일을 고치거나 다른 곳으로 옮기면 다시 저장해요"
            : "변경 사항이 아직 저장되지 않아 화면을 닫지 않았어요. 저장 권한을 확인한 뒤 다시 시도하거나 복구 사본을 저장하세요.";
        var texts = Column(1, Label(T(heading), 13, true, "AfterTakeCautionBrush"),
            Label(T(detail), 12, color: "AfterTakeSubBrush"));
        var copy = OutlineButton(T("복구 사본 저장…"), () => _ = Safe(async () =>
        {
            if (await SaveRecoveryCopyAsync() is bool saved)
                Notify(T(saved ? "복구 사본을 저장했어요" : "복구 사본을 저장하지 못했어요"), severity: saved ? InfoBarSeverity.Success : InfoBarSeverity.Error);
        }));
        var bar = StudioBar(Across(12, (new FontIcon { Glyph = "\uE7BA", FontSize = 16, Foreground = Ui.Brush("AfterTakeCautionBrush") }, 0),
            (texts, -1), (copy, 0)), 48);
        AutomationProperties.SetAutomationId(bar, "SavingStopped");
        return bar;
    }

    /// <summary>The markers as they are now, written where the user says. Null when they did not say; the open
    /// project's own files are not touched.</summary>
    private async Task<bool?> SaveRecoveryCopyAsync()
    {
        string json = _core.MarksRecovery();
        var picker = new FileSavePicker { SuggestedStartLocation = PickerLocationId.DocumentsLibrary, SuggestedFileName = "marks.recovery" };
        picker.FileTypeChoices.Add("JSON", new List<string> { ".json" });
        InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(this));
        if (await picker.PickSaveFileAsync() is not { } target) return null;
        if (_projectDir is not null && string.Equals(Path.GetFullPath(target.Path), Path.GetFullPath(Path.Combine(_projectDir, "marks.json")), StringComparison.OrdinalIgnoreCase))
            return false;
        string temp = target.Path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            await File.WriteAllTextAsync(temp, json, new UTF8Encoding(false));
            File.Move(temp, target.Path, overwrite: true);
            return true;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            App.LogCrash("MainWindow.SaveRecoveryCopyAsync", e, e.Message);
            return false;
        }
        finally
        {
            try { File.Delete(temp); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        }
    }

    /// <summary>The core did not leave the open project. Edits that are not in marks.json can be saved again or
    /// copied elsewhere before they are given up; any other failure is said as what it is.</summary>
    private async Task<Leave> ConfirmLeaveAsync(CoreException failure)
    {
        bool marks = failure.IsUnsavedMarks;
        var body = Column(12, new TextBlock
        {
            Text = marks ? T("변경 사항이 아직 저장되지 않아 화면을 닫지 않았어요. 저장 권한을 확인한 뒤 다시 시도하거나 복구 사본을 저장하세요.") : EngineJobs.ErrorMessage(failure),
            TextWrapping = TextWrapping.Wrap,
        });
        if (marks)
        {
            // The copy leaves the question open: with it kept, closing without saving is still a choice to make.
            var said = Label("", 12, color: "AfterTakeSubBrush");
            var copy = OutlineButton(T("복구 사본 저장…"));
            copy.Click += async (_, _) =>
            {
                copy.IsEnabled = false;
                try { said.Text = await SaveRecoveryCopyAsync() switch { true => T("복구 사본을 저장했어요"), false => T("복구 사본을 저장하지 못했어요"), null => "" }; }
                catch (Exception e)
                {
                    App.LogCrash("MainWindow.ConfirmLeaveAsync", e, e.Message);
                    said.Text = T("복구 사본을 저장하지 못했어요");
                }
                finally { copy.IsEnabled = true; }
            };
            body.Children.Add(Row(10, copy, said));
            body.Children.Add(Label(T("변경 사항을 저장하지 못하고 종료하면 최근 편집을 잃을 수 있어요."), 12, color: "AfterTakeSubBrush"));
        }
        var result = await ShowDialogAsync(new ContentDialog
        {
            Title = T(marks ? "편집 내용을 저장하지 못했어요" : "프로젝트를 닫지 못했어요"),
            Content = body,
            PrimaryButtonText = T(marks ? "다시 저장" : "다시 시도"),
            SecondaryButtonText = T("저장하지 않고 닫기"),
            CloseButtonText = T("취소"),
            DefaultButton = ContentDialogButton.Primary,
        });
        return result switch { ContentDialogResult.Primary => Leave.Retry, ContentDialogResult.Secondary => Leave.Discard, _ => Leave.Stay };
    }
}
