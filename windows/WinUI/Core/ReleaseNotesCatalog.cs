// ReleaseNotesCatalog.cs: bundled release notes and post-update launch policy for AfterTake for Windows.
// No WinUI types, so Core.Tests compiles and verifies it directly.

using System;
using System.Collections.Generic;
using System.Linq;

namespace AfterTake.Core;

public sealed record ReleaseNoteItem(string Id, string Glyph, string Title, string Detail);

public sealed record ReleaseNoteEntry(string Version, string Summary, IReadOnlyList<ReleaseNoteItem> Items);

public enum ReleaseNotesLaunchKind { None, RecordSilently, PresentAndRecord }

public sealed record ReleaseNotesLaunchDecision(ReleaseNotesLaunchKind Kind, string? Version = null)
{
    public static readonly ReleaseNotesLaunchDecision None = new(ReleaseNotesLaunchKind.None);
    public static ReleaseNotesLaunchDecision RecordSilently(string version) => new(ReleaseNotesLaunchKind.RecordSilently, version);
    public static ReleaseNotesLaunchDecision PresentAndRecord(string version) => new(ReleaseNotesLaunchKind.PresentAndRecord, version);
}

public static class ReleaseNotesCatalog
{
    public const string BaselineVersion = "0.1.0";
    public const string LatestNotesVersion = "0.2.0";

    private static string StripPrefix(string? version)
    {
        string trimmed = (version ?? "").Trim();
        if (trimmed.StartsWith('v') || trimmed.StartsWith('V'))
            trimmed = trimmed[1..].Trim();
        return trimmed;
    }

    public static int CompareVersions(string lhs, string rhs)
    {
        string[] a = StripPrefix(lhs).Split('.', StringSplitOptions.RemoveEmptyEntries);
        string[] b = StripPrefix(rhs).Split('.', StringSplitOptions.RemoveEmptyEntries);
        int count = Math.Max(a.Length, b.Length);
        for (int i = 0; i < count; i++)
        {
            string sa = i < a.Length ? a[i] : "0";
            string sb = i < b.Length ? b[i] : "0";
            bool naOk = int.TryParse(sa, out int na);
            bool nbOk = int.TryParse(sb, out int nb);
            if (naOk && nbOk)
            {
                if (na != nb) return na.CompareTo(nb);
            }
            else
            {
                int cmp = string.Compare(sa, sb, StringComparison.OrdinalIgnoreCase);
                if (cmp != 0) return cmp;
            }
        }
        return 0;
    }

    public static bool HasNotes(string? version)
    {
        string normalized = StripPrefix(version);
        return normalized.Length > 0 && CatalogEntries().Any(e => StripPrefix(e.Version) == normalized);
    }

    public static ReleaseNotesLaunchDecision EvaluateLaunch(
        string? currentVersion,
        string? lastSeenVersion,
        bool hasExistingUserHistory,
        bool isShowingFirstLaunchLanguage,
        bool suppressed)
    {
        if (suppressed) return ReleaseNotesLaunchDecision.None;
        string current = StripPrefix(currentVersion);
        if (current.Length == 0) return ReleaseNotesLaunchDecision.None;

        string seen = StripPrefix(lastSeenVersion);
        if (seen.Length == 0)
        {
            if (!hasExistingUserHistory || isShowingFirstLaunchLanguage)
                return ReleaseNotesLaunchDecision.RecordSilently(current);
            if (CompareVersions(current, BaselineVersion) > 0)
                return ReleaseNotesLaunchDecision.PresentAndRecord(current);
            return ReleaseNotesLaunchDecision.RecordSilently(current);
        }
        return CompareVersions(current, seen) > 0
            ? ReleaseNotesLaunchDecision.PresentAndRecord(current)
            : ReleaseNotesLaunchDecision.None;
    }

    public static IReadOnlyList<ReleaseNoteEntry> CatalogEntries() =>
    [
        new(
            "0.2.0",
            Strings.T("마커 편집과 스템 분리 진행 안내를 더 직관적으로 다듬고, Windows GPU 가속 안내와 이어받기를 더했어요."),
            [
                new("right-panel", "\uE945",
                    Strings.T("우측 마커 패널 · AI 요청 개편"),
                    Strings.T("마커를 열면 AI 요청 카드와 소리 다듬기 칩이 바로 보이고, 이펙트 직접 수정에서 원본·수정본 비교와 되돌아가기가 쉬워졌어요.")),
                new("bulk-and-band", "\uE762",
                    Strings.T("마커 다중 삭제 & 스펙트로그램 영역 마커 바"),
                    Strings.T("목록 ‘편집’으로 여러 마커를 한 번에 지우거나 Ctrl+Z로 복구하고, 스펙트로그램에서 네모 영역을 고르면 ‘이 영역 마커 만들기’ 바가 바로 떠요.")),
                new("checkup-stems", "\uE721",
                    Strings.T("중앙 곡 점검 카드 & 빠른 스템 팝오버"),
                    Strings.T("곡 점검 상태를 화면 가운데 카드로 또렷하게 보여 주고, 상단 ‘스템 분리’ 메뉴에서 보컬·4스템과 파일 가져오기를 바로 실행해요.")),
                new("stems-hud-eta", "\uE916",
                    Strings.T("플로팅 스템 진행 카드 · 실시간 진행률과 예상 시간"),
                    Strings.T("화면이 밀리지 않는 플로팅 진행 카드에서 0~100% 실시간 진행률과 남은 시간을 보여 주고, 분리 시작 전에도 곡 길이에 맞춘 예상 소요 시간을 안내해요.")),
                new("directml-runner-resume", "\uE945",
                    Strings.T("DirectML GPU 스템 분리 & 외부 러너 이어받기"),
                    Strings.T("실시간 진행률·오류 안내와 대용량 외부 러너 자동 이어받기를 지원해, 긴 분리 작업도 안정적으로 확인하고 재시도할 수 있어요.")),
                new("consent-save-stage", "\uE73E",
                    Strings.T("읽기 쉬운 스템·저장 시트 & 정밀 보기 안정화"),
                    Strings.T("스템 분리 전 모델·용량·라이선스를 요약 카드로 정리하고, 고친 곡 저장 대화상자와 정밀 보기 전환 시 흔들림을 깔끔하게 다듬었어요.")),
            ]),
        new(
            "0.1.0",
            Strings.T("AfterTake 첫 공개 릴리스"),
            [
                new("v010-compare", "\uE8D6",
                    Strings.T("타임라인 파형 · 스펙트로그램 · 마커 A/B 비교"),
                    Strings.T("거슬리는 구간을 마커로 짚고 숫자 키로 원본과 수정본, 차이 듣기를 즉시 비교해요.")),
                new("v010-ai-stems", "\uE950",
                    Strings.T("로컬 AI 스템 분리 & MCP AI 연동"),
                    Strings.T("보컬·4스템 로컬 분리, 외부 무손실 스템 가져오기, Claude Code·Codex 등 AI 도구 연동을 지원해요.")),
                new("v010-master", "\uE9E9",
                    Strings.T("완성본 합성 · 스트리밍 코덱 미리듣기 · 비트 베타"),
                    Strings.T("선택한 수정본을 자연스럽게 합치고 음량·코덱 변화를 확인한 뒤 저장해요.")),
            ]),
    ];

    public static (ReleaseNoteEntry Primary, IReadOnlyList<ReleaseNoteEntry> Previous) Entries(
        string? currentVersion,
        IReadOnlyList<ReleaseNoteEntry>? catalog = null)
    {
        IReadOnlyList<ReleaseNoteEntry> all = catalog is { Count: > 0 } ? catalog : CatalogEntries();
        string normalized = StripPrefix(currentVersion);
        if (normalized.Length > 0 && CompareVersions(normalized, BaselineVersion) > 0)
        {
            for (int i = 0; i < all.Count; i++)
            {
                if (StripPrefix(all[i].Version) == normalized)
                    return (all[i], all.Skip(i + 1).ToArray());
            }
        }
        return (all[0], all.Skip(1).ToArray());
    }
}
