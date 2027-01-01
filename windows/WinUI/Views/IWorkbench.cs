// IWorkbench.cs: the window as its views, dialogs and shortcuts see it.

using System;
using System.Collections.Generic;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using AfterTake.Core;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace AfterTake;

/// <summary>What a view, a dialog or the shortcuts need of the window they belong to: the core, the state
/// last read from it, and the window's own ways of running a command and of saying that one failed.
/// MainWindow is the one that has it; nothing outside it holds the window itself.</summary>
internal interface IWorkbench
{
    AfterTakeCoreClient Core { get; }

    /// <summary>The engine job the footer follows.</summary>
    EngineJobs Jobs { get; }

    /// <summary>Manages optional external stem runner installs independently from the song footer.</summary>
    ManagedRunnerController ManagedRunners { get; }

    /// <summary>Registers an active stems/import/restore/runner job with the floating HUD and session tracker.</summary>
    void TrackStemsJob(long jobId, StemEstimateTarget? target, string quality, IReadOnlyList<string>? runnerArgs = null, bool useCudaGpu = false, bool isManagedRunner = false);

    /// <summary>The window's root: a dialog takes its XamlRoot, a drawing its theme.</summary>
    FrameworkElement Root { get; }

    /// <summary>The UI thread's queue, for a timer.</summary>
    DispatcherQueue Dispatcher { get; }

    /// <summary>The window's handle, for a file or folder picker.</summary>
    IntPtr WindowHandle { get; }

    /// <summary>The song screen (or the beat screen) as it was last read; null with no project open.</summary>
    JsonObject? State { get; }

    bool HasProject { get; }
    bool IsBeatProject { get; }

    /// <summary>Whether the bottom detail stage is open.</summary>
    bool IsDetailStage { get; }

    /// <summary>Toggles the bottom detail stage (persisted via SetSongEasy for wire compatibility).</summary>
    Task ToggleDetailStageAsync();

    /// <summary>Steps playback speed by <paramref name="delta"/> presets (0.25x, 0.5x, 0.75x, 1x).</summary>
    void StepSpeed(int delta);

    void ToggleStemSolo(int index, bool exclusive);
    void ToggleStemMute(int index);
    void HearAllStems();
    Task NudgeLyricsAsync(double delta);
    Task ResetLyricsOffsetAsync();
    Task ImportFileAsync();
    Task CreateBeatAsync();
    Task PickProjectAsync();
    void ToggleBeatLoop();

    /// <summary>The window was closed: nothing is shown or asked of the core any more.</summary>
    bool IsClosed { get; }
    bool OverlayOpen { get; }

    /// <summary>A command that holds the core is running off the UI thread: nothing else is sent meanwhile.</summary>
    bool IsBusy { get; }

    /// <summary>The marker the side panel has open.</summary>
    void SelectMark(string? id);

    /// <summary>A failure kept as the status, shown when the footer is built next.</summary>
    void Report(string status);

    /// <summary>A failure shown in the footer now, when the footer is there.</summary>
    void ShowStatus(string status);

    /// <summary>A device or filesystem command off the UI thread; polling waits for it.</summary>
    Task<JsonObject> BlockingCommandAsync(Func<JsonObject> command);

    /// <summary>Runs an action; what the core, the files or the UI refuse becomes an alert.</summary>
    Task Safe(Func<Task> action);

    Task Alert(string title, string message);

    /// <summary>A bar in the window: nothing waits for it.</summary>
    void Notify(string message, string? title = null, InfoBarSeverity severity = InfoBarSeverity.Error);

    /// <summary>Persists user preferences safely, surfacing IO or permission failures instead of throwing.</summary>
    void SavePreferences();

    /// <summary>Shows a dialog when those before it are closed (never one from inside another that is still open).</summary>
    Task<ContentDialogResult> ShowDialogAsync(ContentDialog dialog);

    /// <summary>Saving the finished song, as the bar's button does.</summary>
    Task SaveSongAsync();

    /// <summary>Esc: closes the tool that is open in the marker's page, else the marker.</summary>
    Task StepBackAsync();

    /// <summary>A button whose click runs through <see cref="Safe"/>.</summary>
    Button Button(string label, Func<Task> action);

    /// <summary>Reads the state again and draws it (one refresh at a time).</summary>
    Task RefreshStateAsync();
}
