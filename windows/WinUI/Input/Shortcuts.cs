// Shortcuts.cs: the window's keys (Space, Ctrl+Z, Ctrl+S, Ctrl+/, `, R, B, M, L, F, [ ], Esc, Alt+←/→, 0-9, + and -).
// Views/Dialogs/ShortcutsDialog.cs lists them; the two are kept in step.

using System;
using AfterTake.Core;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using Windows.System;
using Windows.UI.Core;

namespace AfterTake;

/// <summary>One KeyDown handler on the window's root, for keys already handled too. A key typed into a text
/// box, a number box or a combo box is that control's: it is never a shortcut (the letter M in a marker's
/// note must not add a marker).</summary>
internal sealed class Shortcuts
{
    private readonly FrameworkElement _root;
    private readonly IWorkbench _host;
    private AfterTakeCoreClient _core => _host.Core;
    private readonly TimelineCanvas _timeline;

    private Shortcuts(IWorkbench host, TimelineCanvas timeline)
    {
        _root = host.Root;
        _host = host;
        _timeline = timeline;
    }

    /// <summary>Listens on the window's root from now on.</summary>
    public static void Attach(IWorkbench host, TimelineCanvas timeline)
    {
        var shortcuts = new Shortcuts(host, timeline);
        shortcuts._root.PreviewKeyDown += shortcuts.OnPreviewKeyDown;
        shortcuts._root.AddHandler(UIElement.KeyDownEvent, new KeyEventHandler(shortcuts.OnKeyDown), true);
    }

    private static bool InEditor(DependencyObject? node, bool space)
    {
        for (; node is not null; node = VisualTreeHelper.GetParent(node))
            if (node is TextBox or NumberBox or ComboBox or ComboBoxItem or PasswordBox or RichEditBox || (space && node is ButtonBase or ToggleSwitch)) return true;
        return false;
    }

    private static bool Down(VirtualKey key) => InputKeyboardSource.GetKeyStateForCurrentThread(key).HasFlag(CoreVirtualKeyStates.Down);

    private bool WindowListening => !_host.OverlayOpen && !_host.IsClosed && !_host.IsBusy && _root.XamlRoot is not null;
    private bool Listening => WindowListening && _host.HasProject;

    /// <summary>Space plays after a click too: a button that was clicked keeps the focus, and would be pressed again.
    /// One reached by keyboard (with its focus ring) is still pressed by it.</summary>
    private void OnPreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key != VirtualKey.Space || e.Handled || !Listening || Down(VirtualKey.Control) || Down(VirtualKey.Menu)) return;
        if (FocusManager.GetFocusedElement(_root.XamlRoot) is not Control focused || focused is not (ButtonBase or ToggleSwitch)
            || focused.FocusState == FocusState.Keyboard) return;
        e.Handled = true;
        if (!e.KeyStatus.WasKeyDown) Run(() => { if (_host.IsBeatProject) _core.BeatTogglePlay(); else _core.SongTogglePlay(); });
    }

    private void OnKeyDown(object sender, KeyRoutedEventArgs e)
    {
        bool space = e.Key == VirtualKey.Space;
        if (e.Handled || !WindowListening || InEditor(e.OriginalSource as DependencyObject, space)
            || InEditor(FocusManager.GetFocusedElement(_root.XamlRoot) as DependencyObject, space)) return;
        bool ctrl = Down(VirtualKey.Control), alt = Down(VirtualKey.Menu), shift = Down(VirtualKey.Shift);
        Action? act = ctrl && !alt ? GlobalControlKey(e.Key, shift) : null;
        if (act is null)
        {
            if (!_host.HasProject) return;
            act = _host.IsBeatProject ? BeatKey(e.Key, ctrl, alt, shift)
                : ctrl ? alt ? null : ControlKey(e.Key, shift)
                : alt ? AltKey(e.Key) : PlainKey(e.Key);
        }
        if (act is null) return;
        e.Handled = true;
        // A key held down goes on moving and zooming, but does not play and stop, or mark, over and over.
        if (e.KeyStatus.WasKeyDown && e.Key is VirtualKey.Space or VirtualKey.M or VirtualKey.S or VirtualKey.L or VirtualKey.R or VirtualKey.B or VirtualKey.I or VirtualKey.N or VirtualKey.O or VirtualKey.Escape or OemSlash or OemBacktick) return;
        Run(act);
    }

    private const VirtualKey OemPlus = (VirtualKey)0xBB, OemMinus = (VirtualKey)0xBD, OemSlash = (VirtualKey)0xBF,
        OemBacktick = (VirtualKey)0xC0, OemOpen = (VirtualKey)0xDB, OemClose = (VirtualKey)0xDD;

    private Action? GlobalControlKey(VirtualKey key, bool shift) => key switch
    {
        VirtualKey.I when !shift => () => _ = _host.Safe(_host.ImportFileAsync),
        VirtualKey.N when !shift => () => _ = _host.Safe(_host.CreateBeatAsync),
        VirtualKey.O when !shift => () => _ = _host.Safe(_host.PickProjectAsync),
        OemSlash => () => _ = _host.Safe(() => ShortcutsDialog.ShowAsync(_host)),
        _ => null,
    };

    private Action? BeatKey(VirtualKey key, bool ctrl, bool alt, bool shift) => (key, ctrl, alt) switch
    {
        (VirtualKey.Space, false, false) => () => _core.BeatTogglePlay(),
        (VirtualKey.Home, false, false) => Then(() => _core.BeatSeek(0)),
        (VirtualKey.L, false, false) => () => _host.ToggleBeatLoop(),
        (VirtualKey.Z, true, false) => Then(() => { if (shift) _core.BeatRedo(); else _core.BeatUndo(); }),
        (VirtualKey.Y, true, false) when !shift => Then(() => _core.BeatRedo()),
        _ => null,
    };

    private Action? ControlKey(VirtualKey key, bool shift) => key switch
    {
        VirtualKey.Z => Then(() => { if (shift) _core.Redo(); else _core.Undo(); }),
        VirtualKey.Y when !shift => Then(() => _core.Redo()),
        VirtualKey.S when !shift => () => _ = _host.Safe(_host.SaveSongAsync),
        OemSlash => () => _ = _host.Safe(() => ShortcutsDialog.ShowAsync(_host)),
        OemOpen when Folds("has_lyrics") => () => _ = _host.Safe(() => _host.NudgeLyricsAsync(shift ? -0.1 : -0.01)),
        OemClose when Folds("has_lyrics") => () => _ = _host.Safe(() => _host.NudgeLyricsAsync(shift ? 0.1 : 0.01)),
        VirtualKey.Number0 => () => _ = _host.Safe(_host.ToggleDetailStageAsync),
        // The lanes that fold, by the Mac's numbers.
        VirtualKey.Number1 when Folds("can_fold_takes") => Then(_core.ToggleTakesFold),
        VirtualKey.Number2 => Then(() =>
        {
            bool on = _host.State?["folds"]?["show_spectrum"]?.GetValue<bool>() != true;
            _core.SetShowSpectrum(on);
            if (!on) _timeline.ClearSpectrum();
        }),
        VirtualKey.Number3 when Folds("has_notes") => Then(() => _core.SetNotesShown(!Folds("notes_shown"))),
        VirtualKey.Number4 when Folds("has_stems") => Then(() => _core.SetShowStems(!Folds("show_stems"))),
        _ => null,
    };

    private bool Folds(string key) => _host.State?["folds"]?[key]?.GetValue<bool>() == true;

    private Action? AltKey(VirtualKey key) => key switch
    {
        VirtualKey.Left => Then(() => _host.SelectMark(_core.OpenAdjacentMark(-1))),
        VirtualKey.Right => Then(() => _host.SelectMark(_core.OpenAdjacentMark(1))),
        _ => null,
    };

    private Action? PlainKey(VirtualKey key) => key switch
    {
        VirtualKey.Space => () => _core.SongTogglePlay(),
        VirtualKey.Home => () => _core.SongSeek(0),
        VirtualKey.Escape => StepBack,
        VirtualKey.R => Then(() => _core.ToggleRemoved()),
        VirtualKey.B => Then(_core.ToggleBandSolo),
        VirtualKey.F => _timeline.ResetZoom,
        VirtualKey.M => Then(() => _host.SelectMark(_core.AddMark())),
        VirtualKey.L => Then(() => { if (_core.TrySnapshot(out var s)) _core.SongSetLooping(!s.IsLooping); }),
        VirtualKey.Add or OemPlus => () => _ = _host.Safe(_timeline.ZoomInAsync),
        VirtualKey.Subtract or OemMinus => _timeline.ZoomOut,
        OemBacktick => Then(() => _core.ToggleAB()),
        OemOpen => () => _host.StepSpeed(-1),
        OemClose => () => _host.StepSpeed(1),
        >= VirtualKey.Number0 and <= VirtualKey.Number9 => Then(() => _core.PressDigit(key - VirtualKey.Number0)),
        _ => null,
    };

    /// <summary>Esc undoes the nearest thing: a drag under way, then the tool open in the marker's page, then the marker.</summary>
    private void StepBack()
    {
        if (!_timeline.CancelDrag()) _ = _host.Safe(_host.StepBackAsync);
    }

    /// <summary>A command, and the song read again after it.</summary>
    private Action Then(Action command) => () =>
    {
        command();
        _ = _host.RefreshStateAsync();
    };

    /// <summary>A key the core refuses says so in a bar: a dialog would take the keyboard away in the middle of listening.</summary>
    private void Run(Action act)
    {
        try { act(); }
        catch (CoreException e) { _host.Notify(EngineJobs.ErrorMessage(e)); }
    }
}
