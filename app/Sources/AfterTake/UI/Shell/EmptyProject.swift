import AppKit
import SwiftUI

/// How the start screen's project list is ordered: 최신순 (the folder that changed last first) or 이름순.
enum LibrarySortOrder: String, CaseIterable, Sendable {
    case recent, name

    var label: String {
        switch self {
        case .recent: return String(localized: "최신순")
        case .name: return String(localized: "이름순")
        }
    }
}

struct EmptyProject: View {
    @ObservedObject var model: AppModel
    @State private var searchQuery = ""
    @AppStorage("librarySortOrder") private var sortOrder: LibrarySortOrder = .recent

    /// The project folders in `order`. 최신순: `lastModified` newest first (read from the disk while a row's summary is
    /// still loading), then by title; 이름순: the title shown (the folder's name until loaded), then by path.
    static func sortedProjects(_ urls: [URL], summaries: [URL: ProjectListSummary], order: LibrarySortOrder,
                               modified: (URL) -> Date = ProjectListSummaryCache.lastModified(of:)) -> [URL] {
        let rows = urls.map { url -> (url: URL, title: String, date: Date?) in
            let summary = summaries[url.standardizedFileURL] ?? summaries[url]
            let date = order == .recent ? (summary?.lastModified ?? modified(url)) : nil
            return (url, summary?.title ?? url.lastPathComponent, date)
        }
        return rows.sorted { a, b in
            if order == .recent, let da = a.date, let db = b.date, da != db { return da > db }
            switch a.title.localizedStandardCompare(b.title) {
            case .orderedAscending: return true
            case .orderedDescending: return false
            case .orderedSame: return a.url.path < b.url.path
            }
        }
        .map(\.url)
    }

    /// The last project opened, when it sits outside the folder the library lists (a source build kept its songs in
    /// `<repo>/projects`; the DMG app lists ~/AfterTake/Projects): nil when there is none or it is in the list.
    static func projectOutsideLibrary(lastProject: String? = UserDefaults.standard.string(forKey: "lastProject"),
                                      root: URL = Paths.projectsRoot) -> URL? {
        guard let path = lastProject, !path.isEmpty,
              FileManager.default.fileExists(atPath: (path as NSString).appendingPathComponent("project.json")) else { return nil }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        return Paths.isOutsideProjectsRoot(url, root: root) ? url : nil
    }

    private var trimmedQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        let allProjects = model.projectList
        let visibleProjects: [URL] = {
            let matching = trimmedQuery.isEmpty ? allProjects : allProjects.filter { url in
                let title = model.recentSummaries[url.standardizedFileURL]?.title ?? ""
                return title.localizedCaseInsensitiveContains(trimmedQuery)
                    || url.lastPathComponent.localizedCaseInsensitiveContains(trimmedQuery)
            }
            return Self.sortedProjects(matching, summaries: model.recentSummaries, order: sortOrder)
        }()
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                AppIconMark(size: 24)
                Text("AfterTake")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Spacer()
                FeedbackTopBarButton(compact: false) { model.showFeedbackSheet = true }
                Button { model.replayOnboarding() } label: {
                    Image(systemName: "questionmark.circle")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(Color(Theme.sub))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(String(localized: "곡 목록 안내 다시 보기"))
                .accessibilityLabel(String(localized: "곡 목록 안내 다시 보기"))
                AppearanceMenuButton(model: model)
                LanguageMenuButton(model: model)
                SettingsButton()
                ConnectionStatusPill(model: model)
                    .anchorPreference(key: SpotlightAnchorKey.self, value: .bounds) { [.aiStatus: $0] }
            }
            .padding(.horizontal, 20).padding(.vertical, 10)
            .studioBar()

            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if let earlier = Self.projectOutsideLibrary() {
                        EarlierProjectNotice(model: model, project: earlier)
                    }
                    if allProjects.isEmpty {
                        emptyState
                    } else {
                        populatedState(allProjects: allProjects, visibleProjects: visibleProjects)
                    }

                    if let err = model.activeError {
                        ErrorCardView(model: model, error: err)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 26)
                .frame(maxWidth: 780, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(Theme.canvas))
        .task(id: allProjects) {
            model.loadRecentSummaries(for: model.projectList)
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .center, spacing: 18) {
                    AppIconMark(size: 60)
                    VStack(alignment: .leading, spacing: 5) {
                        Text("AfterTake")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color(Theme.waveNow))
                        Text("곡 목록")
                            .font(.system(size: 25, weight: .bold))
                            .foregroundStyle(Color(Theme.ink))
                        Text("노래 파일을 불러와 거슬리는 부분을 다듬거나, 새 반주를 만들어 Suno로 곡을 뽑을 수 있어요.")
                            .font(.system(size: 13.5))
                            .foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        FlowStepPill(number: "1", text: String(localized: "곡 불러오기"))
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color(Theme.faint))
                            .accessibilityHidden(true)
                        FlowStepPill(number: "2", text: String(localized: "구간 짚고 A/B 비교"))
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color(Theme.faint))
                            .accessibilityHidden(true)
                        FlowStepPill(number: "3", text: String(localized: "완성본 저장"))
                        Spacer(minLength: 0)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        FlowStepPill(number: "1", text: String(localized: "곡 불러오기"))
                        FlowStepPill(number: "2", text: String(localized: "구간 짚고 A/B 비교"))
                        FlowStepPill(number: "3", text: String(localized: "완성본 저장"))
                    }
                }
            }
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color(Theme.waveFill).opacity(0.65), Color(Theme.surface)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color(Theme.hairline), lineWidth: 1)
            )
            .anchorPreference(key: SpotlightAnchorKey.self, value: .bounds) { [.libraryList: $0] }

            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 14) {
                    songCard
                    beatCard
                }
                VStack(spacing: 12) {
                    songCard
                    beatCard
                }
            }

            HStack {
                Button("기존 프로젝트 열기…") { Panels.openProject(model) }
                    .buttonStyle(TextButtonStyle(size: 12.5))
                Spacer()
            }
        }
    }

    private func populatedState(allProjects: [URL], visibleProjects: [URL]) -> some View {
        let totalWaiting = allProjects.reduce(0) { acc, url in
            if case .waiting(let n) = model.recentSummaries[url.standardizedFileURL]?.status {
                return acc + n
            }
            return acc
        }
        return VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center, spacing: 14) {
                AppIconMark(size: 40)
                VStack(alignment: .leading, spacing: 3) {
                    Text("곡 목록")
                        .font(.system(size: 23, weight: .bold))
                        .foregroundStyle(Color(Theme.ink))
                    HStack(spacing: 8) {
                        Text("프로젝트 \(allProjects.count)개")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(Color(Theme.sub))
                        if totalWaiting > 0 {
                            Text("·")
                                .font(.system(size: 12.5))
                                .foregroundStyle(Color(Theme.faint))
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(Color(Theme.markTone))
                                    .frame(width: 6, height: 6)
                                    .accessibilityHidden(true)
                                Text("고를 것 총 \(totalWaiting)곳")
                                    .font(Theme.digits(12.5, weight: .semibold))
                                    .foregroundStyle(Color(Theme.ink))
                            }
                        } else {
                            Text("·")
                                .font(.system(size: 12.5))
                                .foregroundStyle(Color(Theme.faint))
                            Text("오디오 파일이나 곡 폴더를 창에 끌어다 놓아 바로 시작하세요")
                                .font(.system(size: 12.5))
                                .foregroundStyle(Color(Theme.sub))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 2)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    quickSongCard
                    quickBeatCard
                }
                VStack(spacing: 10) {
                    quickSongCard
                    quickBeatCard
                }
            }
            .anchorPreference(key: SpotlightAnchorKey.self, value: .bounds) { [.libraryStart: $0] }

            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 8) {
                    Text("최근 프로젝트")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Color(Theme.soft))
                    Text("\(allProjects.count)")
                        .font(Theme.digits(11.5, weight: .semibold))
                        .foregroundStyle(Color(Theme.sub))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color(Theme.well)))
                    Spacer(minLength: 8)
                    if allProjects.count > 1 {
                        Segmented(items: LibrarySortOrder.allCases.map { ($0, $0.label) }, selection: $sortOrder,
                                  compact: true)
                            .fixedSize()
                            .help(String(localized: "곡 목록 정렬"))
                            .accessibilityLabel(String(localized: "곡 목록 정렬"))
                    }
                    Button("다른 프로젝트 열기…") { Panels.openProject(model) }
                        .buttonStyle(TextButtonStyle(size: 12.5))
                }

                if allProjects.count > 4 {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(Color(Theme.sub))
                            .accessibilityHidden(true)
                        TextField("곡 검색…", text: $searchQuery)
                            .textFieldStyle(.plain)
                            .font(.system(size: 13))
                            .foregroundStyle(Color(Theme.ink))
                        if !searchQuery.isEmpty {
                            Button { searchQuery = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(Color(Theme.sub))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(String(localized: "검색 지우기"))
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .studioWell(radius: 9)
                }

                if visibleProjects.isEmpty {
                    VStack(spacing: 8) {
                        Text("‘\(searchQuery)’와 일치하는 곡이 없어요")
                            .font(.system(size: 13.5))
                            .foregroundStyle(Color(Theme.sub))
                        Button("검색 지우기") { searchQuery = "" }
                            .buttonStyle(TextButtonStyle(size: 12.5))
                    }
                    .padding(.vertical, 28)
                    .frame(maxWidth: .infinity)
                    .studioCard()
                    .anchorPreference(key: SpotlightAnchorKey.self, value: .bounds) { [.libraryList: $0] }
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(visibleProjects.enumerated()), id: \.element.path) { i, url in
                            if i > 0 { RowDivider().padding(.leading, 56) }
                            RecentRow(
                                url: url,
                                summary: model.recentSummaries[url.standardizedFileURL]
                            ) { model.open(url) }
                        }
                    }
                    .studioCard(radius: 14)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .anchorPreference(key: SpotlightAnchorKey.self, value: .bounds) { [.libraryList: $0] }
                }
            }
        }
    }

    private var quickSongCard: some View {
        QuickStartCard(
            symbol: "waveform",
            iconTint: Theme.waveNow,
            badgeFill: Theme.waveFill,
            badgeEdge: Theme.waveEdge,
            title: String(localized: "노래 다듬기"),
            subtitle: String(localized: "MP3 · WAV · ZIP · 폴더 가져오기 또는 드래그앤드롭")
        ) {
            Button("가져오기…") { Panels.importSong(model) }
                .buttonStyle(EasyButtonStyle(kind: .primary))
                .disabled(model.isImportingOrCreating)
        }
    }

    private var quickBeatCard: some View {
        QuickStartCard(
            symbol: "square.grid.3x3.fill",
            iconTint: Theme.soft,
            badgeFill: Theme.well,
            badgeEdge: Theme.hairline,
            title: String(localized: "새 반주 만들기"),
            subtitle: String(localized: "드럼 · 코드 · 베이스를 쌓고 Suno로 곡 만들기")
        ) {
            Button("새 비트…") { model.requestNewBeat() }
                .buttonStyle(EasyButtonStyle(kind: .plain))
                .disabled(model.isImportingOrCreating)
        }
    }

    private var songCard: some View {
        StartCard(
            symbol: "waveform",
            tint: Theme.waveNow,
            badgeFill: Theme.waveFill,
            badgeEdge: Theme.waveEdge,
            title: String(localized: "노래 다듬기"),
            text: String(localized: "Suno에서 받은 .mp3·.wav·ZIP이나 곡 폴더를 창에 끌어다 놓거나 고르세요. 원본은 그대로 두고 사본으로 작업해요."),
            dropHint: String(localized: "또는 이 창에 파일·폴더를 끌어다 놓으세요")
        ) {
            Button("노래 파일 가져오기…") { Panels.importSong(model) }
                .buttonStyle(EasyButtonStyle(kind: .primary))
                .disabled(model.isImportingOrCreating)
        }
        .anchorPreference(key: SpotlightAnchorKey.self, value: .bounds) { [.libraryStart: $0] }
    }

    private var beatCard: some View {
        StartCard(
            symbol: "square.grid.3x3.fill",
            tint: Theme.soft,
            badgeFill: Theme.well,
            badgeEdge: Theme.hairline,
            title: String(localized: "새 반주(비트) 만들기"),
            text: String(localized: "스타일을 들어 보고 골라 반주를 만든 뒤 AI(Suno)로 노래를 뽑을 수 있어요."),
            dropHint: nil
        ) {
            Button("새 비트 만들기…") { model.requestNewBeat() }
                .buttonStyle(EasyButtonStyle(kind: .plain))
                .disabled(model.isImportingOrCreating)
        }
    }
}

/// Real AfterTake app icon (`AppIcon.icns`) with a faithful miniature fallback if the bundle resource is missing.
private enum AppIconCache {
    static let image: NSImage? = {
        if let bundled = Bundle.main.image(forResource: NSImage.Name("AppIcon")) {
            return bundled
        }
        let repoIcon = Paths.repoRoot.appendingPathComponent("app/Resources/AppIcon.icns")
        if FileManager.default.fileExists(atPath: repoIcon.path),
           let fromDisk = NSImage(contentsOf: repoIcon) {
            return fromDisk
        }
        if Bundle.main.bundleURL.pathExtension == "app",
           let appIcon = NSApp?.applicationIconImage {
            return appIcon
        }
        return nil
    }()
}

/// The start screen's soft note about a project outside the library's folder: open it where it is, or see it in
/// Finder to move it in by hand. The app never moves a project folder.
private struct EarlierProjectNotice: View {
    @ObservedObject var model: AppModel
    let project: URL

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "folder.badge.questionmark")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Color(Theme.sub))
            VStack(alignment: .leading, spacing: 4) {
                Text("이전에 쓰던 프로젝트가 기본 프로젝트 폴더 밖에 있어요")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                Text("그 자리에서 그대로 열 수 있어요. 곡 목록에 함께 보이게 하려면 Finder에서 프로젝트 폴더를 기본 폴더로 옮기세요. 앱이 직접 옮기지는 않아요.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: project.deletingLastPathComponent().path)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Color(Theme.sub))
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 8) {
                    Button("이 프로젝트 열기") { model.open(project) }
                        .buttonStyle(OutlineButtonStyle())
                    Button("Finder에서 보기") { NSWorkspace.shared.activateFileViewerSelecting([project]) }
                        .buttonStyle(OutlineButtonStyle())
                    Button("기본 프로젝트 폴더 열기") {
                        try? FileManager.default.createDirectory(at: Paths.projectsRoot, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(Paths.projectsRoot)
                    }
                    .buttonStyle(OutlineButtonStyle())
                }
                .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .studioCard()
    }
}

struct AppIconMark: View {
    let size: CGFloat

    var body: some View {
        Group {
            if let icon = AppIconCache.image {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
            } else {
                FallbackAppIcon(size: size)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Matches `scripts/make-icon.swift`: white squircle, 5 rounded bars (marked bar green), coral bookmark ribbon.
private struct FallbackAppIcon: View {
    let size: CGFloat
    private let heights: [CGFloat] = [0.46, 0.72, 0.96, 0.68, 0.42]

    var body: some View {
        let plate = RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
        ZStack(alignment: .top) {
            plate
                .fill(LinearGradient(
                    colors: [Color(red: 1, green: 1, blue: 1), Color(red: 0.91, green: 0.925, blue: 0.95)],
                    startPoint: .top, endPoint: .bottom
                ))
                .overlay(plate.strokeBorder(Color.black.opacity(0.08), lineWidth: max(0.75, size * 0.025)))
            HStack(spacing: size * 0.048) {
                ForEach(Array(heights.enumerated()), id: \.offset) { idx, h in
                    Capsule()
                        .fill(idx == 2
                              ? Color(red: 0.35, green: 0.68, blue: 0.51)
                              : Color(red: 0.18, green: 0.20, blue: 0.26))
                        .frame(width: max(1.5, size * 0.095), height: size * 0.52 * h)
                }
            }
            .frame(maxHeight: .infinity)
            Path { p in
                let w = size * 0.22
                let h = size * 0.52
                let x = (size - w) / 2
                p.move(to: CGPoint(x: x, y: 0))
                p.addLine(to: CGPoint(x: x + w, y: 0))
                p.addLine(to: CGPoint(x: x + w, y: h))
                p.addLine(to: CGPoint(x: size / 2, y: h - size * 0.07))
                p.addLine(to: CGPoint(x: x, y: h))
                p.closeSubpath()
            }
            .fill(Color(red: 0.90, green: 0.40, blue: 0.36))
            .clipShape(plate)
        }
        .frame(width: size, height: size)
    }
}

private struct FlowStepPill: View {
    let number: String
    let text: String

    var body: some View {
        HStack(spacing: 6) {
            Text(number)
                .font(Theme.digits(11, weight: .bold))
                .foregroundStyle(Color(Theme.waveNow))
                .frame(width: 18, height: 18)
                .background(Circle().fill(Color(Theme.waveFill)))
            Text(text)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color(Theme.soft))
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(Color(Theme.well).opacity(0.8)))
        .overlay(Capsule().strokeBorder(Color(Theme.hairline), lineWidth: 1))
    }
}

private struct QuickStartCard<Action: View>: View {
    let symbol: String
    let iconTint: NSColor
    let badgeFill: NSColor
    let badgeEdge: NSColor
    let title: String
    let subtitle: String
    @ViewBuilder var action: Action

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color(iconTint))
                .frame(width: 36, height: 36)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(badgeFill)))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color(badgeEdge), lineWidth: 1))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color(Theme.sub))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            action
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 74, alignment: .leading)
        .studioCard(radius: 13)
    }
}

/// One of the two ways in on the empty window: a tinted icon badge, what it is for, and its one button.
private struct StartCard<Action: View>: View {
    let symbol: String
    let tint: NSColor
    let badgeFill: NSColor
    let badgeEdge: NSColor
    let title: String
    let text: String
    let dropHint: String?
    @ViewBuilder var action: Action

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color(tint))
                .frame(width: 36, height: 36)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(badgeFill)))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color(badgeEdge), lineWidth: 1))
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color(Theme.ink))
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(Color(Theme.sub))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            action
            if let dropHint {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.doc")
                        .font(.system(size: 11, weight: .medium))
                    Text(dropHint)
                        .font(.system(size: 11.5))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .foregroundStyle(Color(Theme.sub))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(Theme.well).opacity(0.6)))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color(Theme.edge).opacity(0.8), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                )
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, minHeight: 204, alignment: .leading)
        .studioCard(radius: 14)
    }
}

/// A recent project row with optional async summary (never fakes 0 or saved while unverified/unreadable).
private struct RecentRow: View {
    let url: URL
    let summary: ProjectListSummary?
    let open: () -> Void
    @State private var hover = false

    var body: some View {
        let isBeat = summary?.kind == .beat
        let title = summary?.title ?? url.lastPathComponent
        Button(action: open) {
            HStack(spacing: 12) {
                Image(systemName: isBeat ? "square.grid.3x3" : "waveform")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color(isBeat ? Theme.soft : Theme.waveNow))
                    .frame(width: 30, height: 30)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(isBeat ? Theme.well : Theme.waveFill)))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color(isBeat ? Theme.hairline : Theme.waveEdge.withAlphaComponent(0.7)), lineWidth: 1))
                    .accessibilityHidden(true)
                Text(verbatim: title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                    .lineLimit(1).truncationMode(.middle)
                if let summary {
                    Text(summary.kind == .beat ? String(localized: "반주") : String(localized: "노래"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color(Theme.sub))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color(Theme.well)))
                        .lineLimit(1)
                        .fixedSize()
                }
                Spacer(minLength: 8)
                if let summary {
                    statusView(summary.status)
                }
                Chevron().stroke(Color(hover ? Theme.ink : Theme.sub.withAlphaComponent(0.7)), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                    .frame(width: 6, height: 9)
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .frame(minHeight: 52)
            .background(Color(hover ? Theme.well.withAlphaComponent(0.65) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }

    @ViewBuilder
    private func statusView(_ status: ProjectListSummary.Status) -> some View {
        switch status {
        case .waiting(let n):
            HStack(spacing: 5) {
                Circle().fill(Color(Theme.markTone)).frame(width: 6, height: 6).accessibilityHidden(true)
                Text("고를 것 \(n)곳")
                    .font(Theme.digits(11.5, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color(Theme.markTone).opacity(0.12)))
            .overlay(Capsule().strokeBorder(Color(Theme.markTone).opacity(0.32), lineWidth: 1))
            .fixedSize()
        case .allDone(let n):
            HStack(spacing: 4) {
                Image(systemName: "checkmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(Color(Theme.waveNow))
                    .accessibilityHidden(true)
                Text("\(n)곳 끝남")
                    .font(Theme.digits(11.5, weight: .medium))
                    .foregroundStyle(Color(Theme.soft))
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color(Theme.well)))
            .fixedSize()
        case .inProgress(let n):
            Text("마커 \(n)개")
                .font(Theme.digits(11.5, weight: .medium))
                .foregroundStyle(Color(Theme.sub))
                .lineLimit(1)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color(Theme.well)))
                .fixedSize()
        case .unreadable:
            Text("상태 확인 필요")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color(Theme.accentText))
                .lineLimit(1)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color(Theme.accentText).opacity(0.12)))
                .fixedSize()
        case .fresh, .beat:
            EmptyView()
        }
    }
}
