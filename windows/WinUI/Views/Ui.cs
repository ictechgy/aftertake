// Ui.cs: what every view and dialog of the window builds with.

using System;
using System.Collections.Generic;
using AfterTake.Core;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace AfterTake;

/// <summary>The theme's brushes, the catalogue's texts, a time as text and the level meter.</summary>
internal static class Ui
{
    public static Brush Brush(string key) =>
        Application.Current.Resources.TryGetValue(key, out object? brush) && brush is Brush value
            ? value
            : throw new KeyNotFoundException($"Missing theme brush resource: {key}");

    public static string T(string key, string fallback) => Strings.Has(key) ? Strings.T(key) : fallback;

    public static string Time(double seconds)
    {
        if (!double.IsFinite(seconds) || seconds < 0) seconds = 0;
        int minutes = (int)(seconds / 60); return $"{minutes:00}:{seconds % 60:00.0}";
    }

    public static Border Meter() => new() { Width = 62, Height = 8, CornerRadius = new CornerRadius(4), Background = Brush("AfterTakeHairlineBrush"), Child = new Border { Width = 2, HorizontalAlignment = HorizontalAlignment.Left, Background = Brush("AfterTakeWaveNowBrush"), CornerRadius = new CornerRadius(4) } };
    public static void SetMeter(Border? border, double value)
    {
        if (border?.Child is Border fill) fill.Width = Math.Clamp(value, 0, 1) * border.Width;
    }
}
