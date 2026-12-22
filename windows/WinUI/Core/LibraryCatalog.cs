using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace AfterTake.Core;

public enum LibraryStatus { Waiting, Done, InProgress, Fresh, Beat, Unreadable }
public sealed record ProjectListSummary(string Folder, string Title, string Kind, DateTime LastModified,
    LibraryStatus Status, int? MarkCount = null, int? Waiting = null, int? Done = null);

public static class LibraryCatalog
{
    private static readonly string[] Files = ["project", "marks", "candidates", "app", "beat", "session", "master", "stems", "lyrics"];

    public static ProjectListSummary[] Scan(string root) => !Directory.Exists(root) ? [] :
        Directory.EnumerateDirectories(root).Where(dir => File.Exists(Path.Combine(dir, "project.json")))
            .Select(Read).ToArray();

    public static IEnumerable<ProjectListSummary> SortedProjects(IEnumerable<ProjectListSummary> rows, string order, string query)
    {
        string term = query.Trim();
        var filtered = rows.Where(r => r.Title.Contains(term, StringComparison.CurrentCultureIgnoreCase)
            || Path.GetFileName(r.Folder).Contains(term, StringComparison.CurrentCultureIgnoreCase));
        return filtered.OrderByDescending(r => order == "name" ? default : r.LastModified)
            .ThenBy(r => r.Title, Comparer<string>.Create(CompareNames)).ThenBy(r => r.Folder, StringComparer.Ordinal);
    }

    // Compare numeric runs as numbers, so "Take 2" precedes "Take 10".
    private static int CompareNames(string? a, string? b)
    {
        if (a is null || b is null) return string.Compare(a, b, StringComparison.CurrentCulture);
        int i = 0, j = 0;
        while (i < a.Length && j < b.Length)
        {
            int x = i, y = j;
            bool digits = char.IsAsciiDigit(a[i]);
            if (digits != char.IsAsciiDigit(b[j])) return digits ? -1 : 1;
            while (i < a.Length && char.IsAsciiDigit(a[i]) == digits) i++;
            while (j < b.Length && char.IsAsciiDigit(b[j]) == digits) j++;
            var left = a.AsSpan(x, i - x);
            var right = b.AsSpan(y, j - y);
            if (digits)
            {
                left = left.TrimStart('0');
                right = right.TrimStart('0');
                if (left.Length != right.Length) return left.Length.CompareTo(right.Length);
            }
            int cmp = left.CompareTo(right, StringComparison.CurrentCultureIgnoreCase);
            if (cmp != 0) return cmp;
        }
        return (a.Length - i).CompareTo(b.Length - j);
    }

    internal static ProjectListSummary Read(string folder)
    {
        string PathOf(string name) => Path.Combine(folder, name + ".json");
        JsonObject? ReadObject(string name)
        {
            try { return JsonNode.Parse(File.ReadAllText(PathOf(name)))?.AsObject() ?? throw new JsonException(); }
            catch (FileNotFoundException) when (name != "project") { return null; }
        }
        JsonArray Rows(string key) => ReadObject(key) is { } obj ? obj[key]?.AsArray() ?? throw new JsonException() : [];
        static string Id(JsonNode? row, string field) => row?.AsObject()[field]?.GetValue<string>() is { Length: > 0 } id ? id : throw new JsonException();

        string title = Path.GetFileName(folder), kind = "song";
        DateTime modified = DateTime.MinValue;
        try
        {
            modified = Files.Select(PathOf).Where(File.Exists).Select(File.GetLastWriteTimeUtc)
                .DefaultIfEmpty(Directory.GetLastWriteTimeUtc(folder)).Max();
            var project = ReadObject("project")!;
            if (project["title"]?.GetValue<string>() is { Length: > 0 } name) title = name;
            if (project["kind"]?.GetValue<string>() == "beat")
            {
                kind = "beat";
                _ = ReadObject("beat");
                return new(folder, title, kind, modified, LibraryStatus.Beat);
            }
            if (project["title"] is null && project["audio"] is null) throw new JsonException();
            var marks = Rows("marks");
            var archived = ReadObject("app")?["archived_candidates"]?.AsArray()
                .Select(n => n?.GetValue<string>() ?? throw new JsonException()).ToHashSet() ?? [];
            var candidates = new HashSet<string>();
            var pending = new HashSet<string>();
            foreach (var c in Rows("candidates"))
            {
                string id = Id(c, "id");
                candidates.Add(id);
                // A fix of no marker is there to compare with: nothing waits for a choice.
                if (c!["mark_id"]?.GetValue<string>() is { Length: > 0 } markId && !archived.Contains(id)) pending.Add(markId);
            }
            int waiting = 0, done = 0;
            foreach (var m in marks)
            {
                string id = Id(m, "id");
                if (Id(m, "status") == "resolved")
                {
                    string? chosen = m!["chosen_candidate_id"]?.GetValue<string>();
                    if (chosen == "original" || chosen != null && candidates.Contains(chosen)) done++;
                    else waiting++;
                }
                else if (pending.Contains(id)) waiting++;
            }
            var status = waiting > 0 ? LibraryStatus.Waiting : marks.Count == 0 ? LibraryStatus.Fresh :
                done == marks.Count ? LibraryStatus.Done : LibraryStatus.InProgress;
            return new(folder, title, kind, modified, status, marks.Count, waiting, done);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or InvalidOperationException or JsonException or ArgumentException)
        {
            return new(folder, title, kind, modified, LibraryStatus.Unreadable);
        }
    }
}
