// Shortcuts.cs: the window's keys (Space, Ctrl+Z, `, R, M, L, Esc, Alt+←/→, 0-9, + and -).

using System;
using AfterTake.Core;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;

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
        shortcuts._root.AddHandler(UIElement.KeyDownEvent, new KeyEventHandler(shortcuts.OnKeyDown), true);
    }

    private static bool InEditor(DependencyObject? node, bool space)
    {
        for (; node is not null; node = VisualTreeHelper.GetParent(node))
            if (node is TextBox or NumberBox or ComboBox or ComboBoxItem or PasswordBox or RichEditBox || (space && node is ButtonBase or ToggleSwitch or Slider)) return true;
        return false;
    }

    private void OnKeyDown(object sender, KeyRoutedEventArgs e)
    {
        bool space = e.Key == Windows.System.VirtualKey.Space;
        if (_host.OverlayOpen || e.Handled || _host.IsClosed || _host.IsBusy || !_host.HasProject || _root.XamlRoot is null || InEditor(e.OriginalSource as DependencyObject, space)
            || InEditor(FocusManager.GetFocusedElement(_root.XamlRoot) as DependencyObject, space)) return;
        bool ctrl = InputKeyboardSource.GetKeyStateForCurrentThread(Windows.System.VirtualKey.Control).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down);
        bool shift = InputKeyboardSource.GetKeyStateForCurrentThread(Windows.System.VirtualKey.Shift).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down);
        try
        {
            if (_host.IsBeatProject)
            {
                if (e.Key == Windows.System.VirtualKey.Space) _core.BeatTogglePlay();
                else if (ctrl && e.Key == Windows.System.VirtualKey.Z) { if (shift) _core.BeatRedo(); else _core.BeatUndo(); _ = _host.RefreshStateAsync(); }
                else return;
                e.Handled = true;
                return;
            }
            if (ctrl && e.Key == Windows.System.VirtualKey.Number0) { _ = _host.ToggleDetailStageAsync(); }
            else if (ctrl && e.Key == Windows.System.VirtualKey.Number1) { _core.ToggleTakesFold(); _ = _host.RefreshStateAsync(); }
            else if (ctrl && e.Key == Windows.System.VirtualKey.Number2)
            {
                bool on = _host.State?["folds"]?["show_spectrum"]?.GetValue<bool>() != true;
                _core.SetShowSpectrum(on);
                if (!on) _timeline.ClearSpectrum();
                _ = _host.RefreshStateAsync();
            }
            else if (ctrl && e.Key == Windows.System.VirtualKey.Number3)
            {
                if (_host.State?["folds"]?["has_notes"]?.GetValue<bool>() == true)
                {
                    bool notesShown = _host.State?["folds"]?["notes_shown"]?.GetValue<bool>() == true;
                    _core.SetNotesShown(!notesShown);
                    _ = _host.RefreshStateAsync();
                }
            }
            else if (ctrl && e.Key == Windows.System.VirtualKey.Number4)
            {
                if (_host.State?["folds"]?["has_stems"]?.GetValue<bool>() == true)
                {
                    bool stemsShown = _host.State?["folds"]?["show_stems"]?.GetValue<bool>() == true;
                    _core.SetShowStems(!stemsShown);
                    _ = _host.RefreshStateAsync();
                }
            }
            else if (e.Key == Windows.System.VirtualKey.Space) _core.SongTogglePlay();
            else if (ctrl && e.Key == Windows.System.VirtualKey.Z) { if (shift) _core.Redo(); else _core.Undo(); _ = _host.RefreshStateAsync(); }
            else if ((int)e.Key == 0xC0) { _core.ToggleAB(); _ = _host.RefreshStateAsync(); } // VK_OEM_3: the backtick key
            else if ((int)e.Key == 0xDB) _host.StepSpeed(-1); // VK_OEM_4: [
            else if ((int)e.Key == 0xDD) _host.StepSpeed(1); // VK_OEM_6: ]
            else if (e.Key == Windows.System.VirtualKey.R) { _core.ToggleRemoved(); _ = _host.RefreshStateAsync(); }
            else if (e.Key == Windows.System.VirtualKey.B) { _core.ToggleBandSolo(); _ = _host.RefreshStateAsync(); }
            else if (e.Key == Windows.System.VirtualKey.F) _timeline.ResetZoom();
            else if (e.Key == Windows.System.VirtualKey.Home) _core.SongSeek(0);
            else if (e.Key == Windows.System.VirtualKey.M) { _host.SelectMark(_core.AddMark()); _ = _host.RefreshStateAsync(); }
            else if (e.Key == Windows.System.VirtualKey.L && _core.TrySnapshot(out var s)) { _core.SongSetLooping(!s.IsLooping); _ = _host.RefreshStateAsync(); }
            else if (e.Key == Windows.System.VirtualKey.Escape) { _core.CloseMark(); _ = _host.RefreshStateAsync(); }
            else if (e.Key == Windows.System.VirtualKey.Left && InputKeyboardSource.GetKeyStateForCurrentThread(Windows.System.VirtualKey.Menu).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down)) { _host.SelectMark(_core.OpenAdjacentMark(-1)); _ = _host.RefreshStateAsync(); }
            else if (e.Key == Windows.System.VirtualKey.Right && InputKeyboardSource.GetKeyStateForCurrentThread(Windows.System.VirtualKey.Menu).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down)) { _host.SelectMark(_core.OpenAdjacentMark(1)); _ = _host.RefreshStateAsync(); }
            else if (e.Key == Windows.System.VirtualKey.Number0 || e.Key == Windows.System.VirtualKey.Number1 || e.Key == Windows.System.VirtualKey.Number2 || e.Key == Windows.System.VirtualKey.Number3 || e.Key == Windows.System.VirtualKey.Number4 || e.Key == Windows.System.VirtualKey.Number5 || e.Key == Windows.System.VirtualKey.Number6 || e.Key == Windows.System.VirtualKey.Number7 || e.Key == Windows.System.VirtualKey.Number8 || e.Key == Windows.System.VirtualKey.Number9) { _core.PressDigit((int)e.Key - (int)Windows.System.VirtualKey.Number0); _ = _host.RefreshStateAsync(); }
            else if (e.Key == Windows.System.VirtualKey.Add) _timeline.ZoomIn();
            else if (e.Key == Windows.System.VirtualKey.Subtract) _timeline.ZoomOut();
            else return;
            e.Handled = true;
        }
        catch (CoreException ex) { e.Handled = true; _ = _host.Alert("AfterTake", EngineJobs.ErrorMessage(ex)); }
    }
}
