import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct ReleaseChecklistSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var projects: [URL] = []
    @State private var audio: [URL] = []
    @State private var result: SimilarityResult?
    @State private var message: String?
    @State private var audition: Task<Void, Never>?
    @State private var reference: AVAudioPlayer?
    @State private var playingOwn = false

    private var stale: Bool { model.masterOutOfDate || !model.staleChosenMarkIDs.isEmpty }
    private var summary: ReleaseChecklist {
        ReleaseChecklist(checkup: model.checkup, remaining: model.shownFindings.count,
                         chosen: model.chosenFixes.map(\.candidate), stale: !model.staleChosenMarkIDs.isEmpty,
                         master: model.master, outdated: model.masterOutOfDate, codec: model.codec, comparison: result)
    }

    var body: some View {
        let s = summary
        VStack(spacing: 0) {
            HStack {
                Text("발매 전 점검표").font(.system(size: 19, weight: .semibold))
                Spacer()
                if audition != nil {
                    Button("재생 멈추기") { stopAudition() }.buttonStyle(OutlineButtonStyle())
                }
                Button("닫기") { dismiss() }.buttonStyle(TextButtonStyle()).keyboardShortcut(.cancelAction)
            }
            .padding(20)
            rule
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(spacing: 0) {
                        row("곡 점검", s.checkup, checkupDetail) {
                            action(model.checkingUp ? "점검 중…" : "곡 점검하기", disabled: model.checkingUp) { model.runCheckup() }
                        }
                        rule
                        row("선택된 수정본 품질", s.quality, qualityDetail(s)) { EmptyView() }
                        rule
                        row("완성본 음량 · 트루 피크", s.loudness, levelDetail) {
                            action(model.masterWork == .building ? "만드는 중…" : "완성본 만들기",
                                   disabled: model.masterWork != nil) { model.buildMaster() }
                        }
                        rule
                        row("스트리밍 코덱 미리듣기", s.codec, codecDetail) {
                            action(model.masterWork == .codec ? "만드는 중…" : "미리듣기 만들기",
                                   disabled: model.masterWork != nil || model.master == nil || stale) { model.buildCodec() }
                        }
                        rule
                        row("상업 사용 라이선스 점검", s.license, licenseDetail(s)) { EmptyView() }
                    }
                    .studioCard()
                    comparison(s.comparison)
                    if let error = model.activeError {
                        Text(error.summary).foregroundStyle(Color(Theme.accentText))
                    }
                }
                .padding(20)
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(Color(Theme.ink))
        .frame(width: 680, height: 510)
        .background(Color(Theme.bg))
        .onDisappear {
            stopAudition()
            if let job = model.comparisonJob { model.cancelJob(job.id) }
        }
    }

    private var rule: some View { Rectangle().fill(Color(Theme.hairline)).frame(height: 1) }

    private func status(_ state: ReleaseChecklist.State) -> StatusText {
        switch state {
        case .checked: StatusText(String(localized: "확인됨"), .kept)
        case .review: StatusText(String(localized: "봐야 함"), .needsYou)
        case .pending: StatusText(String(localized: "아직 안 함"), .waiting)
        }
    }

    private func row<Control: View>(_ title: LocalizedStringKey, _ state: ReleaseChecklist.State,
                                    _ detail: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 12) {
                    Text(title).font(.system(size: 14, weight: .semibold))
                    status(state)
                }
                Text(detail).foregroundStyle(Color(Theme.sub)).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            control()
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private func action(_ title: LocalizedStringKey, disabled: Bool, run: @escaping () -> Void) -> some View {
        Button(title, action: run).buttonStyle(OutlineButtonStyle()).disabled(disabled)
    }

    private var checkupDetail: String {
        guard let check = model.checkup else { return String(localized: "곡 전체에서 들어 볼 곳을 찾아요.") }
        let total = check.findings.count, pending = model.shownFindings.count
        return String(localized: "찾은 곳 \(total)개 · 남은 곳 \(pending)개")
    }

    private func qualityDetail(_ s: ReleaseChecklist) -> String {
        if model.chosenFixes.isEmpty { return String(localized: "고른 수정본이 없어요.") }
        if !model.staleChosenMarkIDs.isEmpty { return String(localized: "바뀐 마커의 수정본을 다시 만들어 주세요.") }
        let count = model.chosenFixes.count
        return String(localized: "선택 \(count)개 · 멜로디 변화 \(s.melodyWarnings)개 · 이음새 주의 \(s.seamWarnings)곳 · 미점검 \(s.unchecked)개")
    }

    private var levelDetail: String {
        if stale { return String(localized: "지금 고른 수정본과 설정으로 다시 만들어 주세요.") }
        guard let l = model.master?.loudness, let i = l.after.i, let tp = l.after.tp else {
            return String(localized: "완성본을 만들면 음량과 최대치를 확인할 수 있어요.")
        }
        let levels = String(format: "%.1f LUFS · %.2f dBTP", i, tp)
        guard l.on else { return levels }
        return levels + " · " + String(format: String(localized: "목표 %.1f LUFS · 한도 %.1f dBTP"), l.target, l.ceiling)
    }

    private var codecDetail: String {
        let services = [("apple", "Apple AAC 256"), ("youtube", "YouTube Opus 128"), ("spotify", "Spotify Vorbis 96")]
        return services.map { preset, label in
            guard !stale, let v = model.codec?.versions.first(where: { $0.preset == preset }) else { return label + " —" }
            if ReleaseChecklist.over(v) { return label + " " + String(localized: "초과") }
            return label + (v.tp.map { String(format: " %.1f dBTP", $0) } ?? " —")
        }.joined(separator: " · ")
    }

    private func licenseDetail(_ checklist: ReleaseChecklist) -> String {
        switch checklist.license {
        case .review:
            let name = model.master?.stem_provenance?.model ?? String(localized: "스템")
            if checklist.licenseTier == .datasetNotice {
                return String(localized: "\(name) 분리 모델은 오픈 가중치지만 학습 데이터에 연구용·비상업용 음원(MUSDB18·MoisesDB 등)이 포함되어 있어요. 상업 발매 전 확인하세요.")
            }
            return String(localized: "\(name) 분리 모델에 연구용 또는 비상업용 조건이 있어요. 사용 범위를 확인하세요.")
        case .checked:
            // two separate things: what this app can check (the stems' weights) and what it cannot (the song itself)
            return String(localized: "확인됨: 완성본에 제한된 스템 가중치(연구·비상업 전용)를 쓴 기록이 없어요. 확인 필요: 원곡과 Suno 이용 조건(상업 이용·크레딧 표기 등)은 이 점검표가 확인하지 않으니 별도로 확인하세요.")
        case .pending: return String(localized: "완성본의 스템 출처와 모델 이용 조건을 확인하세요.")
        }
    }

    private func comparison(_ state: ReleaseChecklist.State) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("유사 구간 후보 비교").font(.system(size: 15, weight: .semibold))
                status(state)
                Spacer()
                if let job = model.comparisonJob {
                    ProgressView().controlSize(.small)
                    Text(job.title)
                    Button("취소") { model.cancelJob(job.id) }.buttonStyle(TextButtonStyle())
                }
            }
            Text("후보 구간을 귀로 확인하는 도구예요. 표절·권리 판정을 대신하지 않아요.")
                .foregroundStyle(Color(Theme.sub))
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Button("프로젝트 폴더 선택…") { pick(project: true) }.buttonStyle(OutlineButtonStyle())
                    Button("참고 오디오 선택…") { pick(project: false) }.buttonStyle(OutlineButtonStyle())
                    Spacer()
                    Button("비교하기") {
                        clearResults()
                        model.compareSimilarity(projects: projects, audio: audio) { result, error in
                            self.result = result
                            message = error
                        }
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(projects.isEmpty && audio.isEmpty)
                }
                ForEach(projects + audio, id: \.self) { url in
                    HStack {
                        Text(url.lastPathComponent).lineLimit(1).help(url.path)
                        Spacer()
                        Button("제외") {
                            clearResults()
                            projects.removeAll { $0 == url }
                            audio.removeAll { $0 == url }
                        }.buttonStyle(TextButtonStyle())
                    }
                }
            }
            .disabled(model.comparisonJob != nil)
            if let message { Text(message).foregroundStyle(Color(Theme.accentText)) }
            if let result {
                if result.candidates.isEmpty { Text("비교할 수 있는 길이의 구간이 없어요.") }
                ForEach(result.candidates.indices, id: \.self) { i in
                    rule
                    matchRow(result.candidates[i])
                }
            }
        }.padding(16).studioCard()
    }

    private func matchRow(_ hit: SimilarityResult.Match) -> some View {
        let shift = String(format: "%+d", hit.transpose_semitones)
        let ratio = String(format: "%.2f", hit.tempo_ratio)
        return VStack(alignment: .leading, spacing: 9) {
            Text(hit.target_label).font(.system(size: 14, weight: .semibold)).help(hit.target_path)
            HStack {
                Text("멜로디 \(hit.melody_available == false ? "—" : percent(hit.melody_score))")
                Text("화성 \(percent(hit.harmony_score))")
                Text("리듬 \(percent(hit.rhythm_score))")
                Spacer()
                Text("\(shift) 반음 · 참고곡 \(ratio)배속").foregroundStyle(Color(Theme.sub))
            }.monospacedDigit()
            HStack(spacing: 20) {
                VStack(alignment: .leading) {
                    Button("내 곡 구간 듣기") { play(hit, own: true) }
                        .buttonStyle(OutlineButtonStyle()).disabled(!model.loadedSlots.contains(0))
                    Text(verbatim: "\(Fmt.time(hit.self_start)) – \(Fmt.time(hit.self_end))")
                }
                VStack(alignment: .leading) {
                    Button("참고곡 구간 듣기") { play(hit, own: false) }.buttonStyle(OutlineButtonStyle())
                    Text(verbatim: "\(Fmt.time(hit.ref_start)) – \(Fmt.time(hit.ref_end))")
                }
            }.monospacedDigit()
        }
    }

    private func percent(_ value: Double) -> String { value.formatted(.percent.precision(.fractionLength(0))) }

    private func pick(project: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = project
        panel.canChooseFiles = !project
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        if project {
            panel.directoryURL = model.root?.deletingLastPathComponent()
            panel.message = String(localized: "지금 곡과 같은 폴더에 있는 다른 노래 프로젝트를 고르세요.")
        } else {
            panel.allowedContentTypes = ["wav", "mp3", "m4a", "flac", "aiff"].compactMap { UTType(filenameExtension: $0) }
        }
        guard panel.runModal() == .OK else { return }
        clearResults()
        for url in panel.urls where !projects.contains(url) && !audio.contains(url) {
            if project { projects.append(url) } else { audio.append(url) }
        }
    }

    private func clearResults() {
        stopAudition()
        result = nil
        message = nil
    }

    private func stopAudition() {
        audition?.cancel()
        audition = nil
        reference?.stop()
        reference = nil
        if playingOwn {
            model.stop()
            model.looping = false
            playingOwn = false
        }
    }

    private func play(_ hit: SimilarityResult.Match, own: Bool) {
        stopAudition()
        model.stop()
        message = nil
        audition = Task { @MainActor in
            do {
                try Task.checkCancellation()
                if own {
                    playingOwn = true
                    model.listenToComparison(hit)
                    // The player's exact loop bounds keep even a late wakeup inside the chosen span.
                    try await Task.sleep(for: .seconds(hit.duration / Double(model.speed)))
                } else {
                    let player = try await Task.detached(priority: .userInitiated) {
                        try ReferenceAudio.player(for: hit)
                    }.value
                    try Task.checkCancellation()
                    reference = player
                    player.currentTime = hit.ref_start
                    guard player.play() else { throw CocoaError(.fileReadCorruptFile) }
                    while player.isPlaying && player.currentTime < hit.ref_end {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                message = String(localized: "참고곡을 재생하지 못했어요. 파일을 다시 골라 주세요.")
            }
            if !Task.isCancelled { stopAudition() }
        }
    }
}

enum ReferenceAudio {
    /// The path could have been replaced since comparison. Recheck before reading, including parent links.
    static func player(for hit: SimilarityResult.Match) throws -> AVAudioPlayer {
        let path = hit.ref_audio_path ?? hit.target_path
        let scoped = hit.target_kind == "file" ? path == hit.target_path :
            hit.target_kind == "project" && path.hasPrefix(hit.target_path + "/")
        guard scoped, !path.split(separator: "/").contains("..") else { throw CocoaError(.fileReadNoPermission) }
        // Foundation may shorten /private/var to /var for a temporary file.
        let absolute = path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
        var prefix = "", before = stat()
        let parts = absolute.split(separator: "/")
        guard absolute.hasPrefix("/"), !parts.isEmpty else { throw CocoaError(.fileReadNoPermission) }
        for (i, part) in parts.enumerated() {
            prefix += "/" + part
            let type = i == parts.count - 1 ? S_IFREG : S_IFDIR
            guard lstat(prefix, &before) == 0, before.st_mode & S_IFMT == type else {
                throw CocoaError(.fileReadNoPermission)
            }
        }
        let fd = open(absolute, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_dev == before.st_dev, info.st_ino == before.st_ino,
              let data = try file.readToEnd() else { throw CocoaError(.fileReadCorruptFile) }
        let player = try AVAudioPlayer(data: data)
        guard hit.ref_start >= 0, hit.ref_end > hit.ref_start, hit.ref_start < player.duration else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return player
    }
}
