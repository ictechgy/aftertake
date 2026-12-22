// Redraw.cs: when a workbench may be built again. A refresh replaces the bars and the panel with new controls, so
// one that comes in the middle of a click, with a menu open or while something is typed waits for its moment:
// the click still lands, the draft and the input method's half-made syllable stay, and so does the focus.

using System;
using System.Collections.Generic;
using System.Linq;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;

namespace AfterTake;

public sealed partial class MainWindow
{
    private bool _pressed, _drawOwed;

    private void WatchPointer()
    {
        var up = new PointerEventHandler((_, _) => _pressed = false);
        _root.AddHandler(UIElement.PointerPressedEvent, new PointerEventHandler((_, _) => _pressed = true), true);
        _root.AddHandler(UIElement.PointerReleasedEvent, up, true);
        _root.AddHandler(UIElement.PointerCanceledEvent, up, true);
        _root.AddHandler(UIElement.PointerCaptureLostEvent, up, true);
        // A button let go of outside the window is only noticed when the pointer is back.
        _root.AddHandler(UIElement.PointerMovedEvent, new PointerEventHandler((_, e) => _pressed &= e.Pointer.IsInContact), true);
    }

    /// <summary>A click is under way or a menu is open: new controls would take both away.</summary>
    private bool Held() => _pressed || _root.XamlRoot is { } root &&
        VisualTreeHelper.GetOpenPopupsForXamlRoot(root).Any(p => p.Child is MenuFlyoutPresenter or FlyoutPresenter)
        || Focused() is ComboBoxItem or MenuFlyoutItemBase;

    private object? Focused() => _root.XamlRoot is { } root ? FocusManager.GetFocusedElement(root) : null;

    private static bool Inside(DependencyObject host, DependencyObject? node)
    {
        for (; node is not null; node = VisualTreeHelper.GetParent(node)) if (node == host) return true;
        return false;
    }

    /// <summary>Something is being typed in there (a number box types in a text box of its own).</summary>
    private bool TypingIn(DependencyObject host) => Focused() is TextBox box && Inside(host, box);

    /// <summary>Every tick: what had to wait is drawn once nothing holds it.</summary>
    private void CatchUp()
    {
        if (_drawOwed && !Held())
        {
            _drawOwed = false;
            if (_viewKind == WorkbenchView.Song) ShowWorkbench();
            else if (_viewKind == WorkbenchView.Beat) ShowBeatWorkbench();
        }
        else if (_sideOwed && _viewKind == WorkbenchView.Song && !Held()) RefreshSidePanel();
        else if (_beatOwed && _viewKind == WorkbenchView.Beat && Focused() is not TextBox && !Held()) ShowBeatWorkbench();
        LetDeletedGo();
    }

    /// <summary>New controls in <paramref name="host"/> with the focus where it was, for whoever works by keyboard.</summary>
    private void KeepFocus(FrameworkElement host, Action build)
    {
        List<int>? path = null;
        var focused = Focused() as Control;
        FocusState how = focused?.FocusState ?? FocusState.Unfocused;
        if (focused is not null && how != FocusState.Unfocused && Inside(host, focused))
        {
            path = [];
            for (DependencyObject node = focused; node != host; node = VisualTreeHelper.GetParent(node))
            {
                var parent = VisualTreeHelper.GetParent(node);
                int index = 0;
                while (VisualTreeHelper.GetChild(parent, index) != node) index++;
                path.Insert(0, index);
            }
        }
        build();
        if (path is null) return;
        host.UpdateLayout();
        DependencyObject? at = host;
        foreach (int index in path)
        {
            if (at is null || index >= VisualTreeHelper.GetChildrenCount(at)) return;
            at = VisualTreeHelper.GetChild(at, index);
        }
        if (at is Control { IsEnabled: true } control && control.GetType() == focused!.GetType()) control.Focus(how);
    }
}
