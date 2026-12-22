using AfterTake.Core;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;

namespace AfterTake;

internal static class StudioUi
{
    public static Image AppIconView(double size) => new()
    {
        Source = new BitmapImage(new Uri($"ms-appx:///Assets/Square{(size <= 40 ? "44x44" : "150x150")}Logo.scale-200.png")),
        Width = size, Height = size, VerticalAlignment = VerticalAlignment.Center
    };

    /// <summary>What a box of several lines holds, with the line ends marks.json and the engine use.</summary>
    public static string Typed(TextBox box) => UiText.Lines(box.Text);

    public static TextBlock Label(string text, double size = 13, bool bold = false, string color = "AfterTakeInkBrush") => new()
    {
        Text = text, FontSize = size, FontWeight = bold ? FontWeights.SemiBold : FontWeights.Normal,
        Foreground = Ui.Brush(color), VerticalAlignment = VerticalAlignment.Center,
        TextWrapping = TextWrapping.Wrap, TextTrimming = TextTrimming.CharacterEllipsis
    };

    public static StackPanel Row(double gap, params UIElement[] children)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = gap, VerticalAlignment = VerticalAlignment.Center };
        foreach (var child in children) row.Children.Add(child);
        return row;
    }

    public static StackPanel Column(double gap, params UIElement[] children)
    {
        var stack = new StackPanel { Spacing = gap };
        foreach (var child in children) stack.Children.Add(child);
        return stack;
    }

    public static Grid Across(double gap, params (FrameworkElement element, double width)[] cells)
    {
        var grid = new Grid { ColumnSpacing = gap };
        foreach (var (element, width) in cells)
        {
            Grid.SetColumn(element, grid.ColumnDefinitions.Count);
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = width < 0 ? new GridLength(-width, GridUnitType.Star)
                : width == 0 ? GridLength.Auto : new GridLength(width) });
            grid.Children.Add(element);
        }
        return grid;
    }

    public static Border StudioBar(UIElement content, double height) => new()
    {
        Child = content, Height = height, Padding = new Thickness(14, 0, 14, 0),
        Background = Ui.Brush("AfterTakeSurfaceBrush"), BorderBrush = Ui.Brush("AfterTakeHairlineBrush"),
        BorderThickness = new Thickness(0, 0, 0, 1)
    };

    public static Border StudioCard(UIElement content, double padding = 18) => new()
    {
        Child = content, Padding = new Thickness(padding), CornerRadius = Ui.Radius("AfterTakeRadiusCard"),
        Background = Ui.Brush("AfterTakeSurfaceBrush"), BorderBrush = Ui.Brush("AfterTakeHairlineBrush"), BorderThickness = new Thickness(1)
    };

    public static Border StudioWell(UIElement content, double padding = 8) => new()
    {
        Child = content, Padding = new Thickness(padding), CornerRadius = Ui.Radius("AfterTakeRadiusControl"),
        Background = Ui.Brush("AfterTakeWellBrush"), VerticalAlignment = VerticalAlignment.Center
    };

    public static Button OutlineButton(string text, Action? action = null)
    {
        var b = new Button
        {
            Content = text, Background = Ui.Brush("AfterTakeElevatedBrush"), BorderBrush = Ui.Brush("AfterTakeEdgeBrush"),
            BorderThickness = new Thickness(1), Padding = new Thickness(11, 5, 11, 6), FontSize = 13,
            Foreground = Ui.Brush("AfterTakeInkBrush"), CornerRadius = Ui.Radius("AfterTakeRadiusControl"),
            VerticalAlignment = VerticalAlignment.Center, MinHeight = 30
        };
        b.Resources["ButtonBackgroundPointerOver"] = b.Resources["ButtonBackgroundPressed"] = Ui.Brush("AfterTakeSelectedBrush");
        b.Resources["ButtonForegroundPointerOver"] = b.Resources["ButtonForegroundPressed"] = Ui.Brush("AfterTakeInkBrush");
        if (action != null) b.Click += (_, _) => action();
        return b;
    }

    public static Button PrimaryButton(string text, Action? action = null)
    {
        var b = OutlineButton(text, action);
        b.Background = b.BorderBrush = Ui.Brush("AfterTakeInkBrush");
        b.Resources["ButtonBackgroundPointerOver"] = Ui.Brush("AfterTakeSoftBrush");
        b.Resources["ButtonBackgroundPressed"] = Ui.Brush("AfterTakeSoftBrush");
        b.Resources["ButtonForegroundPointerOver"] = Ui.Brush("AfterTakePrimaryInkBrush");
        b.Resources["ButtonForegroundPressed"] = Ui.Brush("AfterTakePrimaryInkBrush");
        b.Foreground = Ui.Brush("AfterTakePrimaryInkBrush");
        b.FontWeight = FontWeights.SemiBold;
        b.MinHeight = 34;
        return b;
    }

    public static Button QuietButton(string text, Action? action = null)
    {
        var b = OutlineButton(text, action);
        b.Background = Ui.Brush("AfterTakeGlowEdgeBrush");
        b.BorderThickness = new Thickness(0);
        b.Padding = new Thickness(7, 3, 7, 4);
        return b;
    }

    public static Button Named(Button button, string name, string? automationId = null)
    {
        AutomationProperties.SetName(button, name);
        if (automationId != null) AutomationProperties.SetAutomationId(button, automationId);
        ToolTipService.SetToolTip(button, Ui.Keys(name));
        return button;
    }

    /// <summary>A button that is a picture: <paramref name="name"/> is read out and shown on hover, with the key that does the same.</summary>
    public static Button SymbolButton(string glyph, string name, Action? action = null, string? key = null)
    {
        var button = QuietButton("", action);
        button.MinWidth = 32;
        button.MinHeight = 32;
        SetSymbol(button, glyph, name, key);
        return button;
    }

    public static void SetSymbol(Button button, string glyph, string name, string? key = null)
    {
        button.Content = new FontIcon { Glyph = glyph, FontSize = 15 };
        AutomationProperties.SetName(button, name);
        ToolTipService.SetToolTip(button, key is null ? Ui.Keys(name) : $"{name} ({key})");
    }

    /// <summary>A picture beside words, for a button.</summary>
    public static StackPanel IconText(string glyph, string text, double size = 13) => Row(6,
        new FontIcon { Glyph = glyph, FontSize = size }, new TextBlock { Text = text, FontSize = size, VerticalAlignment = VerticalAlignment.Center });

    /// <summary>A button that opens a menu: the words and a small arrow.</summary>
    public static Button MenuButton(string text, FlyoutBase menu, bool quiet = false)
    {
        var button = quiet ? QuietButton("") : OutlineButton("");
        button.Content = Row(6, new TextBlock { Text = text, FontSize = 13, VerticalAlignment = VerticalAlignment.Center }, new FontIcon { Glyph = "\uE70D", FontSize = 9 });
        AutomationProperties.SetName(button, text);
        button.Flyout = menu;
        return button;
    }

    public static Border PillBadge(string text, bool accent = false)
    {
        var pill = StudioWell(Label(text, 12, true, accent ? "AfterTakeAccentTextBrush" : "AfterTakeSoftBrush"), 0);
        pill.Padding = new Thickness(9, 3, 9, 4);
        pill.CornerRadius = new CornerRadius(20);
        if (accent) pill.Background = Ui.Brush("AfterTakeMarkSoftBrush");
        return pill;
    }

    public static Border SegmentedControl(string[] choices, int selection, Action<int> changed)
    {
        var row = Row(2);
        for (int i = 0; i < choices.Length; i++)
        {
            int index = i;
            var cell = QuietButton(choices[i], () => changed(index));
            cell.MinHeight = 25;
            cell.Padding = new Thickness(10, 2, 10, 3);
            cell.CornerRadius = Ui.Radius("AfterTakeRadiusCell");
            if (selection == i)
            {
                cell.Background = Ui.Brush("AfterTakeSegOnBrush");
                cell.FontWeight = FontWeights.SemiBold;
            }
            else cell.Foreground = Ui.Brush("AfterTakeSubBrush");
            row.Children.Add(cell);
        }
        return StudioWell(row, 3);
    }

    public static ScrollViewer Horizontal(UIElement content) => new()
    {
        Content = content, HorizontalScrollMode = ScrollMode.Enabled, HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
        VerticalScrollMode = ScrollMode.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
        VerticalContentAlignment = VerticalAlignment.Center
    };
}
