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
    public static ElementTheme Theme { get; set; }
    private static ResourceDictionary Tokens => _tokens ??= Application.Current.Resources.MergedDictionaries
        .First(d => d.ThemeDictionaries.ContainsKey("Light") && d.ThemeDictionaries.ContainsKey("Dark")
            && d.ContainsKey("AfterTakeRadiusCard"));
    private static ResourceDictionary? _tokens;
    private static readonly Dictionary<(ElementTheme, string), SolidColorBrush> Brushes = new();

    private static object Token(string key)
    {
        var dictionaries = Tokens.ThemeDictionaries;
        string mode = Theme == ElementTheme.Dark ? "Dark" : "Light";
        if (dictionaries.TryGetValue(mode, out var dictionary) && dictionary is ResourceDictionary values
            && values.TryGetValue(key, out var value)) return value;
        throw new KeyNotFoundException($"Missing {mode} theme resource: {key}");
    }

    public static SolidColorBrush Brush(string key)
    {
        var mode = Theme == ElementTheme.Dark ? ElementTheme.Dark : ElementTheme.Light;
        if (Brushes.TryGetValue((mode, key), out var cached)) return cached;
        string colorKey = key.EndsWith("Brush", StringComparison.Ordinal) ? key[..^5] + "Color" : key;
        var brush = new SolidColorBrush(Color(colorKey));
        Brushes[(mode, key)] = brush;
        return brush;
    }
    public static Windows.UI.Color Color(string key) => (Windows.UI.Color)Token(key);
    public static CornerRadius Radius(string key) => (CornerRadius)Tokens[key];

    public static string T(string key, string fallback) => Strings.Has(key) ? Strings.T(key) : fallback;

    public static string Time(double seconds)
    {
        if (!double.IsFinite(seconds) || seconds < 0) seconds = 0;
        int minutes = (int)(seconds / 60); return $"{minutes:00}:{seconds % 60:00.0}";
    }

    public static Border Meter() => new() { Width = 62, Height = 8, CornerRadius = new CornerRadius(4), Background = Brush("AfterTakeHairlineBrush"), Child = new Border { Width = 2, HorizontalAlignment = HorizontalAlignment.Left, Background = Brush("AfterTakeWaveNowBrush"), CornerRadius = new CornerRadius(4) } };
    /// <summary>The level, in the colour of how close to clipping it is (the Mac meter's thresholds).</summary>
    public static void SetMeter(Border? border, double value)
    {
        if (border?.Child is not Border fill) return;
        fill.Width = Math.Clamp(value, 0, 1) * border.Width;
        string tone = value > 0.97 ? "AfterTakeAccentBrush" : value > 0.85 ? "AfterTakeCautionBrush" : "AfterTakeWaveNowBrush";
        if (tone.Equals(fill.Tag)) return;
        fill.Tag = tone;
        fill.Background = Brush(tone);
    }

    /// <summary>The Mac's key signs in a shared text, as they are on this keyboard.</summary>
    public static string Keys(string text) => text.Replace("⌘", "Ctrl+").Replace("⌥", "Alt+").Replace("⇧", "Shift+");
}
