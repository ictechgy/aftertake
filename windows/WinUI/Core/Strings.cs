// Strings.cs: the app's text, by the same Korean keys the Mac app uses.
//
// scripts/export-winui-strings.py makes windows/WinUI/Strings/<locale>/Resources.resw (ko-KR, en-US, ja-JP,
// zh-Hans) and strings.manifest.json from app/Localizable.xcstrings. A resource is named "S_" + the first
// 12 hex digits of the SHA-1 of its key, so the app can find a text from the key alone:
//
//   Strings.Use(new Microsoft.Windows.ApplicationModel.Resources.ResourceLoader().GetString);   // once, at startup
//   title.Text = Strings.T("완성본이 아직 없어요");
//   status.Text = Strings.T("%lld번 수정본을 읽는 중이에요", 3);     // the key keeps the Mac's placeholders;
//                                                                    // the resource has {0}, formatted here
//
// No WinUI type is used here: the lookup is a delegate, so this file compiles and is tested without WinUI.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace AfterTake.Core;

/// <summary>Text lookup by the Mac app's keys.</summary>
public static class Strings
{
    private static Func<string, string?> _lookup = _ => null;
    private static CultureInfo _culture = CultureInfo.CurrentUICulture;
    private static IReadOnlyDictionary<string, Entry>? _manifest;

    /// <summary>What strings.manifest.json says of a key.</summary>
    public sealed record Entry(string Name, bool Format, IReadOnlyList<string> Args);

    /// <summary>Sets where the texts come from: <c>ResourceLoader.GetString</c> in the app, a dictionary in a
    /// test. <paramref name="culture"/> formats numbers (the UI language unless given).</summary>
    public static void Use(Func<string, string?> lookup, CultureInfo? culture = null)
    {
        _lookup = lookup ?? throw new ArgumentNullException(nameof(lookup));
        _culture = culture ?? CultureInfo.CurrentUICulture;
    }

    /// <summary>Loads strings.manifest.json (optional). With it, a debug build says when a key is not in the
    /// catalogue or is given the wrong number of arguments; a release build needs nothing from it.</summary>
    public static void LoadManifest(string path)
    {
        using JsonDocument doc = JsonDocument.Parse(File.ReadAllText(path, Encoding.UTF8));
        var entries = new Dictionary<string, Entry>(StringComparer.Ordinal);
        foreach (JsonProperty item in doc.RootElement.GetProperty("strings").EnumerateObject())
        {
            var args = new List<string>();
            foreach (JsonElement kind in item.Value.GetProperty("args").EnumerateArray())
            {
                args.Add(kind.GetString() ?? "string");
            }
            entries[item.Name] = new Entry(item.Value.GetProperty("name").GetString() ?? Name(item.Name), item.Value.GetProperty("format").GetBoolean(), args);
        }
        _manifest = entries;
    }

    /// <summary>The resource name of a key: "S_" + the first 12 hex digits of the SHA-1 of its UTF-8 bytes
    /// (the rule of scripts/export-winui-strings.py).</summary>
    public static string Name(string key)
    {
        byte[] hash = SHA1.HashData(Encoding.UTF8.GetBytes(key));
        return "S_" + Convert.ToHexString(hash, 0, 6).ToLowerInvariant();
    }

    // Check the payload beside this executable, even if a manifest was copied from a different build.
    internal static string ModelNotice(string bundleRoot) =>
        File.Exists(Path.Combine(bundleRoot, "engine", "python", "Lib", "site-packages", "swift_f0", "model.onnx"))
            ? T("Windows 번들에는 swift-f0 음정 분석용 ONNX 모델(약 135 KB, MIT)이 포함돼요. 스템 분리 모델은 해당 기능을 처음 사용할 때 별도로 내려받아요.")
            : T("이 Windows 버전에는 AI 모델 가중치가 포함되지 않아요. 음높이는 내장 YIN 알고리즘으로 분석하고, 스템 분리 모델은 처음 사용할 때 내려받아요.");

    /// <summary>The text for a key in the app's language, with its arguments put in. A key that has no
    /// resource comes back as the key itself (as on the Mac), so a missing text is seen, not blank.</summary>
    public static string T(string key, params object?[] args)
    {
        Check(key, args.Length);
        string? text = _lookup(Name(key));
        if (string.IsNullOrEmpty(text))
        {
            return key;
        }
        if (args.Length == 0)
        {
            // a text without arguments is stored as it is: braces in it are braces
            return text;
        }
        try
        {
            return string.Format(_culture, text, args);
        }
        catch (FormatException)
        {
            return text;
        }
    }

    /// <summary>Whether the app's language has this key.</summary>
    public static bool Has(string key) => !string.IsNullOrEmpty(_lookup(Name(key)));

    /// <summary>A text of the core's song screen (<c>GetAppState</c>, a command's reply) in the app's
    /// language: <c>{"key","args"}</c> through <see cref="T"/> (an argument may itself be a text),
    /// <c>{"text"}</c> as it is (a memo, a lyric, a file name), <c>{"parts"}</c> one after another. A symbolic
    /// key the language lacks gives its <c>default</c>. Null for null.</summary>
    public static string? Render(JsonNode? text)
    {
        switch (text)
        {
            case null:
                return null;
            case JsonValue value:
                return value.TryGetValue(out string? plain) ? plain : value.ToJsonString();
            case JsonObject keyed when keyed["key"] is JsonValue keyValue && keyValue.TryGetValue(out string? key):
                if (keyed["default"] is JsonValue fallback && fallback.TryGetValue(out string? byDefault) && !Has(key))
                {
                    return byDefault;
                }
                var args = new List<object?>();
                if (keyed["args"] is JsonArray given)
                {
                    foreach (JsonNode? arg in given)
                    {
                        args.Add(Argument(arg));
                    }
                }
                return T(key, args.ToArray());
            case JsonObject plainObject when plainObject["text"] is JsonValue plainText && plainText.TryGetValue(out string? words):
                return words;
            case JsonObject joinedObject when joinedObject["parts"] is JsonArray parts:
                var joined = new StringBuilder();
                foreach (JsonNode? part in parts)
                {
                    joined.Append(Render(part));
                }
                return joined.ToString();
            case JsonObject other:
                return other["ko"] is JsonValue korean && korean.TryGetValue(out string? ko) ? ko : null;
            default:
                return text.ToJsonString();
        }
    }

    private static object? Argument(JsonNode? arg)
    {
        if (arg is JsonValue v)
        {
            if (v.TryGetValue(out long whole))
            {
                return whole;
            }
            if (v.TryGetValue(out double number))
            {
                return number;
            }
            if (v.TryGetValue(out string? words))
            {
                return words;
            }
        }
        return arg is null ? null : Render(arg);
    }

    [Conditional("DEBUG")]
    private static void Check(string key, int given)
    {
        if (_manifest is null)
        {
            return;
        }
        if (!_manifest.TryGetValue(key, out Entry? entry))
        {
            Debug.Fail($"No string for the key \"{key}\": add it to the Mac catalogue or windows/i18n/extra.py, then run scripts/export-winui-strings.py.");
            return;
        }
        Debug.Assert(entry.Args.Count == given, $"\"{key}\" takes {entry.Args.Count} arguments, {given} given.");
    }
}
