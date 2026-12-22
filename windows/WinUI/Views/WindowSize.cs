// WindowSize.cs: how big the window opens and how small it can get, in the screen's own scale.

using System;
using System.Runtime.InteropServices;
using Microsoft.UI;
using Microsoft.UI.Windowing;
using Windows.Graphics;
using WinRT.Interop;

namespace AfterTake;

public sealed partial class MainWindow
{
    // The Mac window's numbers (ContentView.swift), in effective pixels.
    private const double MinimumWidth = 960, MinimumHeight = 540, OpeningWidth = 1440, OpeningHeight = 900;
    private const uint GetMinMaxInfo = 0x0024;

    private delegate nint SubclassProc(nint window, uint message, nuint wParam, nint lParam, nuint id, nuint data);

    [StructLayout(LayoutKind.Sequential)]
    private struct MinMaxInfo
    {
        public PointInt32 Reserved, MaxSize, MaxPosition, MinTrackSize, MaxTrackSize;
    }

    [DllImport("comctl32.dll", ExactSpelling = true)]
    private static extern bool SetWindowSubclass(nint window, SubclassProc proc, nuint id, nuint data);

    [DllImport("comctl32.dll", ExactSpelling = true)]
    private static extern nint DefSubclassProc(nint window, uint message, nuint wParam, nint lParam);

    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern uint GetDpiForWindow(nint window);

    // Held here: the window calls it for as long as it lives.
    private SubclassProc? _sizeProc;

    /// <summary>1440 x 900 in the screen's scale, inside its work area, and never under 960 x 540. (The presenter's
    /// own minimum size came after WinAppSDK 1.6, so the window answers WM_GETMINMAXINFO itself.)</summary>
    private void SetWindowSize()
    {
        nint window = WindowNative.GetWindowHandle(this);
        _sizeProc = OnSizeMessage;
        SetWindowSubclass(window, _sizeProc, 1, 0);
        try
        {
            double scale = Scale(window);
            var work = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Nearest).WorkArea;
            int width = Math.Min((int)(OpeningWidth * scale), work.Width), height = Math.Min((int)(OpeningHeight * scale), work.Height);
            AppWindow.MoveAndResize(new RectInt32(work.X + (work.Width - width) / 2, work.Y + (work.Height - height) / 2, width, height));
        }
        catch (COMException e) { App.LogCrash("MainWindow.SetWindowSize", e, e.Message); }
    }

    private static double Scale(nint window) => Math.Max(96, GetDpiForWindow(window)) / 96d;

    private static nint OnSizeMessage(nint window, uint message, nuint wParam, nint lParam, nuint id, nuint data)
    {
        if (message == GetMinMaxInfo)
        {
            nint result = DefSubclassProc(window, message, wParam, lParam);
            var info = Marshal.PtrToStructure<MinMaxInfo>(lParam);
            double scale = Scale(window);
            int width = (int)(MinimumWidth * scale), height = (int)(MinimumHeight * scale);
            // A screen smaller than that (150 % on a small laptop) still gets a window it can hold.
            if (DisplayArea.GetFromWindowId(Win32Interop.GetWindowIdFromWindow(window), DisplayAreaFallback.Nearest)?.WorkArea is { } work)
            {
                width = Math.Min(width, work.Width);
                height = Math.Min(height, work.Height);
            }
            info.MinTrackSize = new PointInt32(width, height);
            Marshal.StructureToPtr(info, lParam, false);
            return result;
        }
        return DefSubclassProc(window, message, wParam, lParam);
    }
}
