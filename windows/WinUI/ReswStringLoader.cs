using System.Globalization;
using System.Xml.Linq;
using AfterTake.Core;

namespace AfterTake;

/// <summary>File based .resw reader for unpackaged apps, avoiding package-only ResourceLoader APIs.</summary>
public sealed class ReswStringLoader(string root)
{
    private static readonly string[] Locales = ["ko-KR", "en-US", "ja-JP", "zh-Hans"];
    private readonly Dictionary<string, Dictionary<string, string>> _tables = new(StringComparer.OrdinalIgnoreCase);

    public void UseCurrentLanguage()
    {
        string current = CultureInfo.CurrentUICulture.Name;
        string locale = Locales.FirstOrDefault(x => x.Equals(current, StringComparison.OrdinalIgnoreCase))
            ?? (current.StartsWith("ja", StringComparison.OrdinalIgnoreCase) ? "ja-JP"
            : current.StartsWith("zh", StringComparison.OrdinalIgnoreCase) ? "zh-Hans"
            : current.StartsWith("en", StringComparison.OrdinalIgnoreCase) ? "en-US" : "ko-KR");
        Use(locale);
    }

    public void Use(string locale)
    {
        if (!Locales.Contains(locale, StringComparer.OrdinalIgnoreCase)) throw new ArgumentOutOfRangeException(nameof(locale));
        if (!_tables.TryGetValue(locale, out var table))
        {
            string path = Path.Combine(root, locale, "Resources.resw");
            table = new Dictionary<string, string>(StringComparer.Ordinal);
            if (File.Exists(path))
            {
                foreach (XElement data in XDocument.Load(path).Root?.Elements("data") ?? [])
                {
                    string? name = (string?)data.Attribute("name");
                    string? value = data.Element("value")?.Value;
                    if (name is not null && value is not null) table[name] = value;
                }
            }
            _tables[locale] = table;
        }
        Strings.Use(name => table.TryGetValue(name, out string? value) ? value : null,
            CultureInfo.GetCultureInfo(locale));
    }
}
