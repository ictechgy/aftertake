import AppKit
import SwiftUI

struct ReleaseNoteItem: Equatable, Identifiable {
    let id: String
    let symbol: String
    let title: String
    let detail: String
}

struct ReleaseNoteEntry: Equatable, Identifiable {
    let version: String
    let summary: String
    let items: [ReleaseNoteItem]
    var id: String { version }
}

/// Bundled release notes and post-update launch policy.
enum ReleaseNotesCatalog {
    static let baselineVersion = "0.1.0"
    static let latestNotesVersion = "0.2.2"
    static let upcomingFallbackVersion = latestNotesVersion
    static let lastSeenDefaultsKey = "lastSeenReleaseNotesVersion"

    static func hasNotes(for version: String?) -> Bool {
        guard let raw = version?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return false }
        let normalized = stripPrefix(raw)
        return !normalized.isEmpty && catalogEntries().contains(where: { stripPrefix($0.version) == normalized })
    }

    enum LaunchDecision: Equatable {
        case none
        case recordSilently(String)
        case presentAndRecord(String)
    }

    static func currentBundleVersion(_ info: [String: Any]?) -> String? {
        guard let raw = info?["CFBundleShortVersionString"] as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = stripPrefix(trimmed)
        return stripped.isEmpty ? nil : stripped
    }

    private static func stripPrefix(_ version: String) -> String {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            return String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let a = stripPrefix(lhs).split(separator: ".").map(String.init)
        let b = stripPrefix(rhs).split(separator: ".").map(String.init)
        let count = max(a.count, b.count)
        for i in 0..<count {
            let sa = i < a.count ? a[i] : "0"
            let sb = i < b.count ? b[i] : "0"
            if let na = Int(sa), let nb = Int(sb) {
                if na < nb { return .orderedAscending }
                if na > nb { return .orderedDescending }
            } else {
                let cmp = sa.compare(sb, options: .numeric)
                if cmp != .orderedSame { return cmp }
            }
        }
        return .orderedSame
    }

    static func evaluateLaunch(
        currentVersion: String?,
        lastSeenVersion: String?,
        hasExistingUserHistory: Bool,
        isShowingFirstLaunchLanguage: Bool,
        isDebugRun: Bool,
        isRunningTests: Bool,
        isScriptedRun: Bool
    ) -> LaunchDecision {
        if isRunningTests || isDebugRun || isScriptedRun { return .none }
        guard let rawCurrent = currentVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCurrent.isEmpty else { return .none }
        let current = stripPrefix(rawCurrent)
        guard !current.isEmpty else { return .none }

        let seen = stripPrefix(lastSeenVersion ?? "")
        if seen.isEmpty {
            if !hasExistingUserHistory || isShowingFirstLaunchLanguage {
                return .recordSilently(current)
            }
            if compareVersions(current, baselineVersion) == .orderedDescending {
                return .presentAndRecord(current)
            }
            return .recordSilently(current)
        }
        if compareVersions(current, seen) == .orderedDescending {
            return .presentAndRecord(current)
        }
        return .none
    }

    static func catalogEntries() -> [ReleaseNoteEntry] {
        let v022 = ReleaseNoteEntry(
            version: "0.2.2",
            summary: String(localized: "워크벤치 레이아웃과 6축 리사이즈, 온보딩·코치마크를 전면 다듬고, Meta Stem Fission 외부 스템 러너 2종을 더했어요."),
            items: [
                ReleaseNoteItem(
                    id: "v022-workbench-v3",
                    symbol: "rectangle.split.3x1",
                    title: String(localized: "새 워크벤치 레이아웃 · 좌측 레일과 상단 곡 정보 바"),
                    detail: String(localized: "상단에는 곡 제목·샘플레이트·BPM을 깔끔하게 정리하고, 좌측 레일에서 정밀 보기·스펙트럼·스템·가사와 AI·문의·설정을 바로 오갈 수 있어요.")
                ),
                ReleaseNoteItem(
                    id: "v022-six-axis-resize",
                    symbol: "arrow.up.left.and.arrow.down.right",
                    title: String(localized: "6축 자유 리사이즈 · 드래그 조절과 더블클릭 초기화"),
                    detail: String(localized: "좌측 라벨 폭, 우측 패널 폭, 곡 전체·확대 파형·스펙트로그램·스템 행 높이를 경계 드래그로 원하는 비율로 맞추고, 경계 더블클릭이나 ⋯ 더 보기 메뉴에서 바로 되돌릴 수 있어요.")
                ),
                ReleaseNoteItem(
                    id: "v022-onboarding-coachmarks",
                    symbol: "questionmark.circle",
                    title: String(localized: "새 워크벤치 맞춤 온보딩 · 실화면 코치마크와 스펙트로그램 가이드"),
                    detail: String(localized: "스포트라이트 안내와 도움말을 새 레이아웃에 맞춰 다듬고, STFT 스펙트로그램 가이드와 우측 패널(곡 점검·마커 직접 수정·완성본) 코치마크를 실제 UI 흐름에 맞게 보강했어요.")
                ),
                ReleaseNoteItem(
                    id: "v022-stem-fission",
                    symbol: "cpu",
                    title: String(localized: "Meta Stem Fission 외부 스템 러너 추가 (4스템 · 보컬 2스템)"),
                    detail: String(localized: "외부 스템 러너에서 Meta Stem Fission v1-Small(4스템)과 v1-Large Vocals(보컬 2스템)를 설치해 쓸 수 있고, 샘플 단위 정렬·합산 검증과 실행 시간 안내를 함께 지원해요.")
                ),
            ]
        )

        let v021 = ReleaseNoteEntry(
            version: "0.2.1",
            summary: String(localized: "완성본 음량 비교와 피크 진단을 정교하게 다듬고, 단독 가사 불러오기와 .aftertake 프로젝트 파일을 더했어요."),
            items: [
                ReleaseNoteItem(
                    id: "v021-loudness-peaks",
                    symbol: "waveform.path.ecg",
                    title: String(localized: "짧은 구간 3초 비교 음량 · 리미터/코덱 피크 바로 듣기"),
                    detail: String(localized: "짧은 구간에서는 곡 길이 안에서 비교 음량 기준을 3초로 넓혀 수정 전후 크기가 흔들리지 않게 하고, 리미터가 가장 많이 눌린 곳과 코덱 피크 지점을 눌러 바로 반복 재생할 수 있어요.")
                ),
                ReleaseNoteItem(
                    id: "v021-codec-summary",
                    symbol: "slider.horizontal.below.rectangle",
                    title: String(localized: "코덱 이전 비교 요약 & 목표 최대치 한 번에 낮추기"),
                    detail: String(localized: "완성본과 코덱 미리듣기를 다시 만들면 이전 코덱 최고 피크와의 변화를 비교해 보여 주고, 0 dBFS를 넘기면 추천 최대치로 한 번에 낮출 수 있어요.")
                ),
                ReleaseNoteItem(
                    id: "v021-lyrics-archive",
                    symbol: "doc.text.magnifyingglass",
                    title: String(localized: "단독 가사 불러오기 & .aftertake 프로젝트 파일"),
                    detail: String(localized: "SRT·LRC·TXT·MD·Suno JSON 가사를 열린 곡에 바로 붙일 수 있고, 곡과 비트를 하나의 .aftertake 파일로 저장해 Mac과 Windows 사이에서 주고받을 수 있어요.")
                ),
                ReleaseNoteItem(
                    id: "v021-stability",
                    symbol: "checkmark.shield",
                    title: String(localized: "녹음·가져오기·스템 복구 안정성 개선"),
                    detail: String(localized: "비트 녹음 중 종료·전환 시 미저장 녹음을 안전하게 지키고, 가져오기 실패 롤백과 스템 백업 복구 안정성을 강화했어요.")
                ),
            ]
        )

        let v020 = ReleaseNoteEntry(
            version: "0.2.0",
            summary: String(localized: "마커 편집과 스템 분리 진행 안내를 더 직관적으로 다듬고, Apple Silicon 12스템 GPU 가속을 더했어요."),
            items: [
                ReleaseNoteItem(
                    id: "right-panel",
                    symbol: "sparkles",
                    title: String(localized: "우측 마커 패널 · AI 요청 개편"),
                    detail: String(localized: "마커를 열면 AI 요청 카드와 소리 다듬기 칩이 바로 보이고, 이펙트 직접 수정에서 원본·수정본 비교와 되돌아가기가 쉬워졌어요.")
                ),
                ReleaseNoteItem(
                    id: "bulk-and-band",
                    symbol: "checklist",
                    title: String(localized: "마커 다중 삭제 & 스펙트로그램 영역 마커 바"),
                    detail: String(localized: "목록 ‘편집’으로 여러 마커를 한 번에 지우거나 ⌘Z로 복구하고, 스펙트로그램에서 네모 영역을 고르면 ‘이 영역 마커 만들기’ 바가 바로 떠요.")
                ),
                ReleaseNoteItem(
                    id: "checkup-stems",
                    symbol: "waveform.badge.magnifyingglass",
                    title: String(localized: "중앙 곡 점검 카드 & 빠른 스템 팝오버"),
                    detail: String(localized: "곡 점검 상태를 화면 가운데 카드로 또렷하게 보여 주고, 상단 ‘스템 분리’ 팝오버에서 2·4·6스템과 파일 가져오기를 바로 실행해요.")
                ),
                ReleaseNoteItem(
                    id: "stems-hud-eta",
                    symbol: "timer",
                    title: String(localized: "플로팅 스템 진행 카드 · 실시간 진행률과 예상 시간"),
                    detail: String(localized: "화면이 밀리지 않는 플로팅 진행 카드에서 0~100% 실시간 진행률과 남은 시간을 보여 주고, 분리 시작 전에도 곡 길이에 맞춘 예상 소요 시간을 안내해요.")
                ),
                ReleaseNoteItem(
                    id: "deformer-mps-runner",
                    symbol: "bolt.fill",
                    title: String(localized: "12스템 Metal(MPS) GPU 가속 & 외부 러너 이어받기"),
                    detail: String(localized: "Apple Silicon GPU(FP16) 가속과 오버랩 최적화로 DeFormer 12스템 분리 속도를 크게 높였고, 대용량 외부 러너 다운로드가 끊겨도 자동으로 이어받아요.")
                ),
                ReleaseNoteItem(
                    id: "consent-save-stage",
                    symbol: "checkmark.shield",
                    title: String(localized: "읽기 쉬운 스템·저장 시트 & 정밀 보기 안정화"),
                    detail: String(localized: "스템 분리 전 모델·용량·라이선스를 요약 카드로 정리하고, 고친 곡 저장 시트 버튼과 정밀 보기 전환 시 파형 잔상·흔들림을 깔끔하게 다듬었어요.")
                ),
            ]
        )

        let v010 = ReleaseNoteEntry(
            version: "0.1.0",
            summary: String(localized: "AfterTake 첫 공개 릴리스"),
            items: [
                ReleaseNoteItem(
                    id: "v010-compare",
                    symbol: "waveform",
                    title: String(localized: "타임라인 파형 · 스펙트로그램 · 마커 A/B 비교"),
                    detail: String(localized: "거슬리는 구간을 마커로 짚고 숫자 키로 원본과 수정본, 차이 듣기를 즉시 비교해요.")
                ),
                ReleaseNoteItem(
                    id: "v010-ai-stems",
                    symbol: "cpu",
                    title: String(localized: "로컬 AI 스템 분리 & MCP AI 연동"),
                    detail: String(localized: "보컬·4·6스템 로컬 분리, 외부 무손실 스템 가져오기, Claude Code·Codex 등 AI 도구 연동을 지원해요.")
                ),
                ReleaseNoteItem(
                    id: "v010-master",
                    symbol: "dial.medium",
                    title: String(localized: "완성본 합성 · 스트리밍 코덱 미리듣기 · 비트 베타"),
                    detail: String(localized: "선택한 수정본을 자연스럽게 합치고 음량·코덱 변화를 확인한 뒤 저장해요.")
                ),
            ]
        )

        return [v022, v021, v020, v010]
    }

    static func entries(currentVersion: String?, catalog: [ReleaseNoteEntry] = catalogEntries()) -> (primary: ReleaseNoteEntry, previous: [ReleaseNoteEntry]) {
        let all = catalog.isEmpty ? catalogEntries() : catalog
        let normalizedCurrent = currentVersion.map(stripPrefix).flatMap { $0.isEmpty ? nil : $0 }
        if let normalizedCurrent,
           compareVersions(normalizedCurrent, baselineVersion) == .orderedDescending,
           let idx = all.firstIndex(where: { stripPrefix($0.version) == normalizedCurrent }) {
            return (all[idx], Array(all[(idx + 1)...]))
        }
        return (all[0], Array(all.dropFirst()))
    }
}

/// Clean post-update "What's New" sheet (also opened manually from `⋯`, Help menu, and Settings).
struct ReleaseNotesSheet: View {
    @ObservedObject var model: AppModel
    var openedFromUpdate: Bool = false
    @Environment(\.dismiss) private var dismiss
    @State private var openPreviousVersions: Set<String> = []

    var body: some View {
        let content = ReleaseNotesCatalog.entries(
            currentVersion: ReleaseNotesCatalog.currentBundleVersion(Bundle.main.infoDictionary)
        )
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 9) {
                Image(systemName: "heart.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(Theme.waveNow))
                Text("AfterTake를 사용해 주셔서 고마워요. 보내 주신 의견 덕분에 이번 업데이트도 만들 수 있었어요.")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color(Theme.ink))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).fill(Color(Theme.waveFill)))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).strokeBorder(Color(Theme.waveNow).opacity(0.28), lineWidth: 1))

            HStack(alignment: .top, spacing: 12) {
                AppIconMark(size: 40)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(openedFromUpdate ? String(localized: "AfterTake의 새로운 기능") : String(localized: "릴리즈 노트"))
                            .font(.system(size: 17, weight: .bold))
                            .foregroundStyle(Color(Theme.ink))
                            .lineLimit(1)
                        ToolBadge(text: "v\(content.primary.version)", monospaced: true)
                        if openedFromUpdate {
                            ToolBadge(text: String(localized: "업데이트됨"), tint: Theme.waveNow)
                        }
                    }
                    Text(verbatim: content.primary.summary)
                        .font(.system(size: 12.5))
                        .foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    EasyGroup {
                        ForEach(Array(content.primary.items.enumerated()), id: \.element.id) { idx, item in
                            if idx > 0 { EasyRowLine() }
                            releaseItemRow(item)
                        }
                    }
                    ForEach(content.previous) { prev in
                        let isOpen = Binding<Bool>(
                            get: { openPreviousVersions.contains(prev.version) },
                            set: { open in
                                if open { openPreviousVersions.insert(prev.version) }
                                else { openPreviousVersions.remove(prev.version) }
                            }
                        )
                        ToolDisclosure(title: "이전 버전", summary: "v\(prev.version)", isOpen: isOpen) {
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(prev.items.enumerated()), id: \.element.id) { idx, item in
                                    if idx > 0 { EasyRowLine() }
                                    releaseItemRow(item, compact: true)
                                }
                            }
                        }
                    }
                }
                .padding(.bottom, 2)
            }
            .frame(maxHeight: 380)

            HStack(spacing: 10) {
                Button("전체 릴리스 노트 (GitHub)…") {
                    NSWorkspace.shared.open(AppLinks.releases)
                }
                .buttonStyle(OutlineButtonStyle(tall: true))
                Spacer(minLength: 8)
                Button("확인") { dismiss() }
                    .buttonStyle(PrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 520)
        .background(Color(Theme.canvas))
    }

    private func releaseItemRow(_ item: ReleaseNoteItem, compact: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ToolIconBadge(symbol: item.symbol)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: item.title)
                    .font(.system(size: compact ? 13 : 13.5, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: item.detail)
                    .font(.system(size: compact ? 12 : 12.5))
                    .foregroundStyle(Color(Theme.sub))
                    .lineSpacing(2.5)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, compact ? 10 : 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
