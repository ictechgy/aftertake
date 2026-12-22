// BeatProposal.cs: what an AI proposal would change in the beat, said before it is applied.
//
// The words and their order are the Mac's (BeatModel.proposalChanges). No WinUI type is used here.

using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace AfterTake.Core;

public static class BeatProposal
{
    private static readonly string[] Sharps = ["C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B"];
    private static readonly string[] Flats = ["C", "D♭", "D", "E♭", "E", "F", "G♭", "G", "A♭", "A", "B♭", "B"];

    /// <summary>The beat was edited after the proposal was made: applying it takes those edits back out.</summary>
    public static bool IsStale(JsonObject proposal, JsonObject beat)
    {
        string made = Text(proposal["base_updated"]) ?? "", now = Text(beat["updated"]) ?? "";
        return made.Length > 0 && now.Length > 0 && made != now;
    }

    public static string Title(JsonObject proposal) =>
        new[] { "label", "title", "id" }.Select(key => Text(proposal[key])).FirstOrDefault(text => !string.IsNullOrWhiteSpace(text)) ?? "";

    public static string Note(JsonObject proposal) => (Text(proposal["note"]) ?? Text(proposal["summary"]) ?? "").Trim();

    /// <summary>The beat as it would be: the proposal's own, or its changes put into the one there is (the core's rule).</summary>
    public static JsonObject? Result(JsonObject proposal, JsonObject beat)
    {
        if (proposal["beat"] is JsonObject whole) return whole;
        return proposal["changes"] is JsonObject changes ? Merge(beat, changes["beat"] ?? changes) as JsonObject : null;
    }

    public static IReadOnlyList<string> Changes(JsonObject proposal, JsonObject beat)
    {
        var list = new List<string>();
        if (Result(proposal, beat) is not { } next) return list;
        double tempo = Number(beat["tempo"]), nextTempo = Number(next["tempo"]);
        if (tempo != nextTempo) list.Add(Strings.T("빠르기 %lld→%lld BPM", Whole(tempo), Whole(nextTempo)));
        string key = KeyName(beat["key"]), nextKey = KeyName(next["key"]);
        if (key != nextKey) list.Add(Strings.T("키 %@→%@", key, nextKey));

        var sections = Sections(beat);
        var after = Sections(next);
        string? Names(IEnumerable<JsonObject> some) => string.Join(", ", some.Select(s => RowName(Text(s["name"]) ?? ""))) is { Length: > 0 } text ? text : null;
        JsonObject? Old(JsonObject section) => sections.FirstOrDefault(s => Text(s["id"]) == Text(section["id"]));
        string? added = Names(after.Where(s => Old(s) is null));
        string? removed = Names(sections.Where(s => after.All(n => Text(n["id"]) != Text(s["id"]))));
        string? edited = Names(after.Where(s => Old(s) is { } old && !Same(old, s)));
        if (added is not null) list.Add(Strings.T("구간 추가: %@", added));
        if (removed is not null) list.Add(Strings.T("구간 삭제: %@", removed));
        if (edited is not null) list.Add(Strings.T("구간 바뀜: %@", edited));
        else if (added is null && removed is null && !sections.Select(s => Text(s["id"])).SequenceEqual(after.Select(s => Text(s["id"]))))
            list.Add(Strings.T("구간 순서 바뀜"));

        bool Differs(params string[] fields) => fields.Any(field => !Same(beat[field], next[field]));
        if (Differs("swing", "keys", "bass", "humanize") || Number(beat["room"]) != Number(next["room"])) list.Add(Strings.T("연주 스타일 바뀜"));
        if (Differs("instruments")) list.Add(Strings.T("악기 트랙 바뀜"));
        if (Differs("clips")) list.Add(Strings.T("MIDI 클립 바뀜"));
        if (Differs("tracks", "mixer", "delay", "master")) list.Add(Strings.T("믹서 설정 바뀜"));
        if (Differs("automation")) list.Add(Strings.T("오토메이션 바뀜"));
        return list;
    }

    /// <summary>A row's or section's name: the ones a new beat comes with are the catalogue's, a name typed in is as it is.</summary>
    public static string RowName(string name) => name.Length > 0 && !name.Contains('%') && Strings.Has(name) ? Strings.T(name) : name;

    public static string NoteName(int root, bool minor)
    {
        int major = minor ? root + 3 : root;
        return ((((major % 12) + 12) % 12) is 5 or 10 or 3 or 8 or 1 or 6 ? Flats : Sharps)[((root % 12) + 12) % 12];
    }

    private static string KeyName(JsonNode? key)
    {
        bool minor = Text(key?["mode"]) == "minor";
        return NoteName(Whole(Number(key?["root"])), minor) + (minor ? "m" : "");
    }

    private static JsonObject[] Sections(JsonObject beat) => (beat["sections"] as JsonArray)?.OfType<JsonObject>().ToArray() ?? [];

    private static int Whole(double value) => (int)Math.Round(value, MidpointRounding.AwayFromZero);

    private static string? Text(JsonNode? node) => node is JsonValue value && value.TryGetValue(out string? text) ? text : null;

    private static double Number(JsonNode? node) =>
        node is JsonValue value && value.GetValueKind() == JsonValueKind.Number ? double.Parse(value.ToJsonString(), CultureInfo.InvariantCulture) : 0;

    /// <summary>The same values: 4 and 4.0 are one number, and what is not there is null, an empty list or an empty object.</summary>
    internal static bool Same(JsonNode? a, JsonNode? b)
    {
        static bool Nothing(JsonNode? node) => node is null or JsonArray { Count: 0 } or JsonObject { Count: 0 };
        if (Nothing(a) || Nothing(b)) return Nothing(a) && Nothing(b);
        if (a is JsonObject x && b is JsonObject y)
            return x.Select(p => p.Key).Union(y.Select(p => p.Key)).All(key => Same(x[key], y[key]));
        if (a is JsonArray m && b is JsonArray n)
            return m.Count == n.Count && m.Zip(n).All(pair => Same(pair.First, pair.Second));
        if (a is not JsonValue || b is not JsonValue || a!.GetValueKind() != b!.GetValueKind()) return false;
        return a.GetValueKind() == JsonValueKind.Number ? Math.Abs(Number(a) - Number(b)) < 1e-9 : a.ToJsonString() == b.ToJsonString();
    }

    private static JsonNode? Merge(JsonNode? target, JsonNode? patch)
    {
        if (target is not JsonObject old || patch is not JsonObject changes) return patch?.DeepClone();
        var merged = (JsonObject)old.DeepClone();
        foreach (var (key, value) in changes)
            merged[key] = merged.ContainsKey(key) ? Merge(merged[key], value) : value?.DeepClone();
        return merged;
    }
}
