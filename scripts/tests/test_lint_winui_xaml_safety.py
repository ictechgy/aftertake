"""scripts/lint-winui-xaml-safety.py: each rule finds the bug it is named for (the code as it was before 37d031a and
f27bedb, shortened) and leaves the fixed code alone.

    python3 -m unittest discover -s scripts/tests
"""
import importlib.util
import sys
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("lint_winui", SCRIPTS / "lint-winui-xaml-safety.py")
lint = importlib.util.module_from_spec(spec)
sys.modules["lint_winui"] = lint
spec.loader.exec_module(lint)


def source(text, path="Views/Some.cs"):
    return lint.Source(path, text, lint.blanked(text))


def rules(findings):
    return [f.rule for f in findings]


XAML = """<ResourceDictionary xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
                    xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml">
  <ResourceDictionary.ThemeDictionaries>
    <ResourceDictionary x:Key="Light">
      <Color x:Key="AfterTakeCanvasColor">#FFFFFFFF</Color>
      <SolidColorBrush x:Key="AfterTakeCanvasBrush" Color="%s" />
    </ResourceDictionary>
  </ResourceDictionary.ThemeDictionaries>
  %s
</ResourceDictionary>
"""


class W01(unittest.TestCase):
    def test_a_static_colour_inside_a_theme_is_found(self):
        found = lint.w01("ThemeResources.xaml", XAML % ("{StaticResource AfterTakeCanvasColor}", ""))
        self.assertEqual(rules(found), ["W01"])
        self.assertEqual(found[0].line, 6)
        self.assertIn("AfterTakeCanvasColor", found[0].message)

    def test_every_way_to_write_it(self):
        for value in ("{ StaticResource AfterTakeCanvasColor }", "{StaticResource ResourceKey=AfterTakeCanvasColor}"):
            self.assertEqual(rules(lint.w01("a.xaml", XAML % (value, ""))), ["W01"], value)
        element = XAML.replace('<SolidColorBrush x:Key="AfterTakeCanvasBrush" Color="%s" />',
                               '<StaticResource x:Key="AfterTakeOtherColor" ResourceKey="AfterTakeCanvasColor" />%s')
        self.assertEqual(rules(lint.w01("a.xaml", element % ("", ""))), ["W01"])

    def test_the_colour_itself_a_theme_resource_and_a_use_outside_are_fine(self):
        self.assertEqual(lint.w01("a.xaml", XAML % ("#FFFFFFFF", "")), [])
        self.assertEqual(lint.w01("a.xaml", XAML % ("{ThemeResource AfterTakeCanvasColor}", "")), [])
        outside = '<SolidColorBrush x:Key="Once" Color="{StaticResource AfterTakeCanvasColor}" />'
        self.assertEqual(lint.w01("a.xaml", XAML % ("#FFFFFFFF", outside)), [])

    def test_broken_xml_is_not_a_pass(self):
        self.assertEqual(rules(lint.w01("a.xaml", "<ResourceDictionary>")), ["W01"])


OLD_BUTTONS = """
internal static class StudioUi
{
    public static Button OutlineButton(string text, Action? action = null)
    {
        var b = new Button { Content = text, MinHeight = 30 };
        b.Resources["ButtonBackgroundPointerOver"] = b.Resources["ButtonBackgroundPressed"] = Ui.Brush("AfterTakeSelectedBrush");
        if (action != null) b.Click += (_, _) => action();
        return b;
    }

    public static Button PrimaryButton(string text, Action? action = null)
    {
        var b = OutlineButton(text, action);
        b.Resources["ButtonBackgroundPointerOver"] = Ui.Brush("AfterTakeSoftBrush");
        b.Resources["ButtonBackgroundPressed"] = Ui.Brush("AfterTakeSoftBrush");
        return b;
    }
}
"""

NEW_BUTTONS = """
internal static class StudioUi
{
    private static Button MakeButton(string text, Action? action, string hover)
    {
        var b = new Button { Content = text, MinHeight = 30 };
        b.Resources["ButtonBackgroundPointerOver"] = Ui.Brush(hover);
        b.Resources["ButtonBackgroundPressed"] = Ui.Brush(hover);
        if (action != null) b.Click += (_, _) => action();
        return b;
    }

    public static Button OutlineButton(string text, Action? action = null) =>
        MakeButton(text, action, "AfterTakeSelectedBrush");

    public static Button PrimaryButton(string text, Action? action = null)
    {
        var b = MakeButton(text, action, "AfterTakeSoftBrush");
        b.Background = Ui.Brush("AfterTakeInkBrush");
        return b;
    }
}
"""


class W02(unittest.TestCase):
    def test_the_old_buttons_are_found(self):
        found = lint.w02(source(OLD_BUTTONS, "Views/StudioUi.cs"))
        self.assertEqual([(f.rule, f.line) for f in found], [("W02", 7), ("W02", 15), ("W02", 16)])
        self.assertIn("OutlineButton()", found[1].message)

    def test_the_fixed_buttons_are_not(self):
        self.assertEqual(lint.w02(source(NEW_BUTTONS, "Views/StudioUi.cs")), [])

    def test_a_key_the_factory_behind_the_factory_wrote(self):
        again = NEW_BUTTONS.replace('b.Background = Ui.Brush("AfterTakeInkBrush");', 'b.Resources["ButtonBackgroundPressed"] = Ui.Brush("X");') \
            .replace('MakeButton(text, action, "AfterTakeSoftBrush")', "OutlineButton(text, action)")
        self.assertEqual(rules(lint.w02(source(again))), ["W02"])

    def test_the_same_key_twice_in_one_method(self):
        twice = 'class A { void Make() { var b = new Button(); b.Resources["K"] = one; b.Resources.Add("K", two); } }'
        self.assertEqual(rules(lint.w02(source(twice))), ["W02"])
        listed = 'class A { Button Make() => new() { Resources = { ["K"] = one, ["L"] = one, ["K"] = two } }; }'
        self.assertEqual(rules(lint.w02(source(listed))), ["W02"])

    def twice(self, first: str, second: str) -> list:
        return lint.w02(source("class A { void Make() { var a = new Button(); var b = new Button(); var r = a.Resources;\n" + first + "\n" + second + "\n} }"))

    def test_every_way_to_write_a_key(self):
        ways = ('a.Resources["K"] = one;', 'a.Resources.Add("K", one);', 'a.Resources.Add(key: "K", value: one);',
                'a.Resources.Add(value: Ui.Brush("X", 1), key: "K");', 'a.Resources.TryAdd("K", one);', 'a.Resources.TryAdd(\n key: "K",\n value: one);',
                'r["K"] = one;', 'r.Add("K", one);', 'r.Add(value: one, key: "K");', 'r.TryAdd(key: "K", value: one);', 'this.a.Resources["K"] = one;')
        for first in ways:
            for second in ways:
                found = self.twice(first, second)
                self.assertEqual([(f.rule, f.line) for f in found], [("W02", 3 + first.count("\n"))], (first, second))
                self.assertIn('a.Resources["K"]', found[0].message)
            for other in ('b.Resources.Add(key: "K", value: one);', 'r["L"] = one;', 'r.Add(key: "L", value: "K");', 'r.Add(value: "K", key: "L");', 'var x = r["K"];',
                          'if (r["K"] == x) return;', 'other.r["K"] = one;', 'names["K"] = one;', 'names.Add("K", one);'):
                self.assertEqual(self.twice(first, other), [], (first, other))

    def test_a_dropped_value_is_not_called_a_second_write(self):
        again = self.twice('a.Resources["K"] = one;', 'r.Add("K", two);')[0].message
        self.assertIn("is written again (first on line 2)", again)
        dropped = self.twice('a.Resources["K"] = one;', 'r.TryAdd("K", two);')[0].message
        self.assertIn("TryAdd leaves", dropped)
        self.assertIn("first on line 2", dropped)
        self.assertNotIn("written again", dropped)
        after = self.twice('a.Resources.TryAdd("K", one);', 'a.Resources["K"] = two;')[0].message
        self.assertIn("is written again", after)                        # the later one is the write that throws
        factory = NEW_BUTTONS.replace('b.Background = Ui.Brush("AfterTakeInkBrush");', 'b.Resources.TryAdd("ButtonBackgroundPressed", x);') \
            .replace('MakeButton(text, action, "AfterTakeSoftBrush")', "OutlineButton(text, action)")
        found = lint.w02(source(factory))
        self.assertEqual(rules(found), ["W02"])
        self.assertIn("as OutlineButton() wrote it", found[0].message)

    def test_a_dictionarys_own_name_goes_with_its_element(self):
        moved = 'class A { void Make() { var a = new Button(); var b = new Button(); ResourceDictionary r = a.Resources; r["K"] = x; r = b.Resources; r["K"] = y; } }'
        self.assertEqual(lint.w02(source(moved)), [])
        self.assertEqual(rules(lint.w02(source(moved.replace("r = b.Resources", "r = a.Resources")))), ["W02"])
        self.assertEqual(lint.w02(source(moved.replace("r = b.Resources", "r = Some()"))), [])      # whose, nobody can say
        shared = 'class A { void Make() { var a = new Button(); var r = a.Resources; r["K"] = r["L"] = brush; } }'
        found = lint.w02(source(shared))
        self.assertEqual(rules(found), ["W02"])
        self.assertIn("one value is given", found[0].message)
        elsewhere = 'class A { void One() { var r = a.Resources; r["K"] = x; } void Two(Dictionary<string, int> r) { r["K"] = 1; r["K"] = 2; } }'
        self.assertEqual(lint.w02(source(elsewhere)), [])

    def test_two_elements_two_methods_and_a_read_are_fine(self):
        fine = '''class A
        {
            void One() { var a = new Button(); var b = new Button(); a.Resources["K"] = x; b.Resources["K"] = y; }
            void Two() { var a = new Button(); a.Resources["K"] = x; var y = a.Resources["K"]; if (a.Resources["K"] == x) return; }
            void Text() { Log("b.Resources[K] = b.Resources[K]"); /* b.Resources["K"] = 1; b.Resources["K"] = 2; */ }
        }'''
        self.assertEqual(lint.w02(source(fine)), [])

    def test_a_line_can_say_why_it_is_right(self):
        waived = 'class A { void Make() { var b = new Button(); b.Resources["K"] = one;\n b.Resources["K"] = two; // xaml-safety: W02 not shown yet\n } }'
        self.assertEqual(lint.w02(source(waived)), [])
        self.assertEqual(rules(lint.w02(source(waived.replace(" not shown yet", "")))), ["W02"])     # a reason is needed


class W03(unittest.TestCase):
    def test_the_old_side_panel_is_found(self):
        found = lint.w03([source("class A\n{\n    private readonly Border _sideTabs = new(), _sideTop = new(), _sideFoot = new();\n}")], {})
        self.assertEqual([(f.rule, f.line) for f in found], [("W03", 3)] * 3)
        self.assertEqual([f.message.split()[0] for f in found], ["_sideTabs", "_sideTop", "_sideFoot"])

    def test_the_fixed_side_panel_is_not(self):
        self.assertEqual(lint.w03([source("class A { private Border _sideTabs = null!, _sideTop = null!; }")], {}), [])

    def test_own_element_types_get_only_properties_and_full_names(self):
        own = [source("class Wave : UserControl { }", "Views/Wave.cs"), source("class B { private readonly Wave _wave = new(); }", "Views/B.cs")]
        self.assertEqual(rules(lint.w03(own, {})), ["W03"])
        self.assertEqual(rules(lint.w03([source("class A { public Grid Root { get; } = new(); }")], {})), ["W03"])
        self.assertEqual(rules(lint.w03([source("class A { readonly Microsoft.UI.Xaml.Controls.Grid _g = new() { Tag = 1 }; }")], {})), ["W03"])

    def test_what_is_no_element_is_fine(self):
        fine = "class A { readonly AppPreferences _prefs = new(); readonly object _lock = new(); static readonly string[] Keys = [\"Grid\"]; }\n" \
               "interface IHost { FrameworkElement Root { get; } }"
        self.assertEqual(lint.w03([source(fine)], {}), [])

    def test_the_list_of_what_is_placed_once_has_to_be_true(self):
        listed = {("Views/Some.cs", "_root"): "the window's content"}
        self.assertEqual(lint.w03([source("class A { private readonly Grid _root = new(); }")], listed), [])
        stale = lint.w03([source("class A { private Grid _root = new(); }")], listed)
        self.assertEqual(rules(stale), ["W03"])
        self.assertIn("PLACED_ONCE", stale[0].message)


DIALOG = """
class RetakeDialog
{
    async Task ShowAsync()
    {
        var dialog = new ContentDialog();
        void Close()
        {
            leaving = true;
            dialog.Hide();
        }

        async Task LeaveAsync()
        {
            if (question is not null)
            {
                question.TrySetResult(false);
                return;
            }
            if (rs["recording"]?.GetValue<bool>() == true)
            {
                await StopRecordingAsync();
                if (rs["recording"]?.GetValue<bool>() == true) return;
            }
            if (editing || leaving) return;
            if (takeIds.Count == 0 || await AskAsync(T("delete?"), T("keep"))) Close();
        }

        dialog.Closing += (sender, e) =>
        {
            if (leaving || _host.IsClosed) return;
%s            e.Cancel = true;
            if (!editing) _ = LeaveAsync();
        };
        await _host.ShowDialogAsync(dialog);
    }
}
"""
LETS_IT_CLOSE = """            if (question is null && !editing && rs["recording"]?.GetValue<bool>() != true && takeIds.Count == 0)
            {
                leaving = true;
                return;
            }
"""


class W04(unittest.TestCase):
    def closing(self, body):
        return lint.w04(source("class A { void Show() { var dialog = new ContentDialog(); dialog.Closing += %s; } }" % body))

    def test_the_old_retake_dialog_is_found(self):
        found = lint.w04(source(DIALOG % ""))
        self.assertEqual(rules(found), ["W04"])
        self.assertIn("takeIds.Count == 0", found[0].message)

    def test_the_fixed_retake_dialog_is_not(self):
        self.assertEqual(lint.w04(source(DIALOG % LETS_IT_CLOSE)), [])

    def test_a_guard_that_still_cancels_or_asks_something_else_is_no_guard(self):
        still = LETS_IT_CLOSE.replace("leaving = true;", "e.Cancel = true;")
        self.assertEqual(rules(lint.w04(source(DIALOG % still))), ["W04"])
        other = LETS_IT_CLOSE.replace("takeIds.Count == 0", "takeIds.Count == 1")
        self.assertEqual(rules(lint.w04(source(DIALOG % other))), ["W04"])

    def test_hiding_at_once_is_found_however_it_is_written(self):
        for body in ("(_, e) => { e.Cancel = true; dialog.Hide(); }", "(sender, e) => sender.Hide()", "async (_, e) => { dialog.Hide(); await Save(); }",
                     "(_, e) => { if (e.Result == X) { e.Cancel = true; dialog.Hide(); } }", "(_, e) => { try { dialog.Hide(); } finally { Done(); } }"):
            self.assertEqual(rules(self.closing(body)), ["W04"], body)

    def test_a_named_handler_is_read_too(self):
        text = """class A
        {
            void Show() { dialog.Closing += OnClosing; }
            void OnClosing(ContentDialog sender, ContentDialogClosingEventArgs args) { args.Cancel = true; Leave(); }
            void Leave() { dialog.Hide(); }
        }"""
        self.assertEqual(rules(lint.w04(source(text))), ["W04"])

    def test_hiding_later_is_fine(self):
        for body in ("(_, e) => e.Cancel = e.Result != ContentDialogResult.Primary", "async (_, e) => { e.Cancel = true; await Save(); dialog.Hide(); }",
                     "async (_, e) => { e.Cancel = true; if (await Ask()) dialog.Hide(); }",
                     "(_, e) => { e.Cancel = true; DispatcherQueue.TryEnqueue(() => dialog.Hide()); }",
                     "(_, e) => { e.Cancel = true; ok.Click += (_, _) => dialog.Hide(); }", "(_, e) => { flyout.Hide(); }"):
            self.assertEqual(self.closing(body), [], body)


class Reading(unittest.TestCase):
    def test_strings_and_comments_are_blanked_in_place(self):
        text = 'a = "x // y"; // b = "c"\nd = $"{e["f"]} }}{{ g"; /* h\n*/ i = @"j""k\\"; l = \'"\'; m = """n "o" p""";'
        code = lint.blanked(text)
        self.assertEqual(len(code), len(text))
        self.assertEqual(code.count("\n"), 2)
        for word in ("a", "d", "i", "l", "m"):
            self.assertRegex(code, r"\b%s =" % word)
        for word in ("//", "y", "b =", "g", "h", "k", "o", "p"):
            self.assertNotIn(word, code)

    def test_this_checkout_is_clean(self):
        findings, cs, xaml = lint.check(SCRIPTS.parent)
        self.assertEqual([str(f) for f in findings], [])
        self.assertGreater(cs, 20)
        self.assertEqual(xaml, 2)


if __name__ == "__main__":
    unittest.main()
