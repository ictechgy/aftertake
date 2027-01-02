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
    public const string LatestNotesVersion = "0.2.2";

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
            "0.2.2",
            Strings.T("워크벤치 레이아웃과 6축 리사이즈, 온보딩·코치마크를 전면 다듬고, Meta Stem Fission 외부 스템 러너 2종을 더했어요."),
            [
                new("v022-workbench-v3", "\uE8A9",
                    Strings.T("새 워크벤치 레이아웃 · 좌측 레일과 상단 곡 정보 바"),
                    Strings.T("상단에는 곡 제목·샘플레이트·BPM을 깔끔하게 정리하고, 좌측 레일에서 정밀 보기·스펙트럼·스템·가사와 AI·문의·설정을 바로 오갈 수 있어요.")),
                new("v022-six-axis-resize", "\uE740",
                    Strings.T("6축 자유 리사이즈 · 드래그 조절과 더블클릭 초기화"),
                    Strings.T("좌측 라벨 폭, 우측 패널 폭, 곡 전체·확대 파형·스펙트로그램·스템 행 높이를 경계 드래그로 원하는 비율로 맞추고, 경계 더블클릭이나 ⋯ 더 보기 메뉴에서 바로 되돌릴 수 있어요.")),
                new("v022-onboarding-coachmarks", "\uE897",
                    Strings.T("새 워크벤치 맞춤 온보딩 · 실화면 코치마크와 스펙트로그램 가이드"),
                    Strings.T("스포트라이트 안내와 도움말을 새 레이아웃에 맞춰 다듬고, STFT 스펙트로그램 가이드와 우측 패널(곡 점검·마커 직접 수정·완성본) 코치마크를 실제 UI 흐름에 맞게 보강했어요.")),
                new("v022-stem-fission", "\uE945",
                    Strings.T("Meta Stem Fission 외부 스템 러너 추가 (4스템 · 보컬 2스템)"),
                    Strings.T("외부 스템 러너에서 Meta Stem Fission v1-Small(4스템)과 v1-Large Vocals(보컬 2스템)를 설치해 쓸 수 있고, 샘플 단위 정렬·합산 검증과 실행 시간 안내를 함께 지원해요.")),
            ]),
        new(
            "0.2.1",
            Strings.T("완성본 피크 진단, 단독 가사·.aftertake 프로젝트 파일, Windows CUDA 스템 가속과 편집 기능을 보강했어요."),
            [
                new("v021-loudness-peaks", "\uE9D9",
                    Strings.T("짧은 구간 3초 비교 음량 · 리미터/코덱 피크 바로 듣기"),
                    Strings.T("짧은 구간에서는 곡 길이 안에서 비교 음량 기준을 3초로 넓혀 수정 전후 크기가 흔들리지 않게 하고, 리미터가 가장 많이 눌린 곳과 코덱 피크 지점을 눌러 바로 반복 재생할 수 있어요.")),
                new("v021-codec-summary", "\uE9E9",
                    Strings.T("코덱 이전 비교 요약 & 목표 최대치 한 번에 낮추기"),
                    Strings.T("완성본과 코덱 미리듣기를 다시 만들면 이전 코덱 최고 피크와의 변화를 비교해 보여 주고, 0 dBFS를 넘기면 추천 최대치로 한 번에 낮출 수 있어요.")),
                new("v021-lyrics-archive", "\uE8A5",
                    Strings.T("단독 가사 불러오기 & .aftertake 프로젝트 파일"),
                    Strings.T("SRT·LRC·TXT·MD·Suno JSON 가사를 열린 곡에 바로 붙일 수 있고, 곡과 비트를 하나의 .aftertake 파일로 저장해 Mac과 Windows 사이에서 주고받을 수 있어요.")),
                new("v021-win-cuda-parity", "\uE945",
                    Strings.T("NVIDIA CUDA 외부 스템 가속 & 타임라인·비트 편집 보강"),
                    Strings.T("NVIDIA GPU를 감지해 CUDA 가속으로 외부 스템 러너를 설치·전환할 수 있고, 가사 오프셋 조절, 박자 분석, 마커 드래그, 비트 구간 편집을 지원해요.")),
                new("v021-stability", "\uE73E",
                    Strings.T("가져오기·스템 복구 안정성 개선"),
                    Strings.T("가져오기 실패 시 이전 프로젝트 상태를 안전하게 되돌리고, 스템 백업 복구 안정성을 강화했어요.")),
            ]),
        new(
            "0.2.0",
            Strings.T("마커 편집과 스템 분리 진행 안내를 더 직관적으로 다듬고, 외부 러너 이어받기와 오류 안내를 보강했어요."),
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
                    Strings.T("실시간 스템 진행률 · 외부 러너 이어받기"),
                    Strings.T("분리 진행률·오류 안내와 대용량 외부 러너 자동 이어받기를 지원하며, DirectML GPU 가속을 기본 내장해요.")),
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
