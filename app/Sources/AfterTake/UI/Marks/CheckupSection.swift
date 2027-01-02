import SwiftUI

/// 곡 점검: problems common in AI songs, measured over the whole song. Findings are suggestions: 듣기 (tap the
/// row), 고쳐 보기 (becomes a mark with the proposed band and cards, rendered right away) or 괜찮아요.
struct CheckupSection: View {
    @ObservedObject var model: AppModel
    @State private var all = false
    @State private var showChecks = false

    var body: some View {
        let list = model.shownFindings
        let places = list.filter(\.isPlace)
        let notes = list.filter { !$0.isPlace }
        VStack(alignment: .leading, spacing: 14) {
            if model.checkup == nil {
                emptyCheckupCard
                    .anchorPreference(key: SpotlightAnchorKey.self, value: .bounds) { [.checkupCard: $0] }
            } else {
                summaryRow(listCount: list.count)
                if places.isEmpty && notes.isEmpty {
                    let reallyEmpty = model.checkup?.findings.isEmpty ?? true
                    EasyGroup {
                        VStack(alignment: .leading, spacing: 8) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(reallyEmpty
                                     ? String(localized: "발견된 문제가 없어요")
                                     : String(localized: "모든 항목을 확인하거나 숨겼어요"))
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(Color(Theme.ink))
                                Text("거슬리는 곳이 있다면 파형을 끌어 표시하세요.")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(Color(Theme.sub))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if !reallyEmpty && !model.dismissedFindings.isEmpty {
                                Button(String(localized: "숨긴 항목 \(model.dismissedFindings.count)곳 다시 보기")) {
                                    model.resetDismissedFindings()
                                }
                                .buttonStyle(TextButtonStyle(size: 12.5))
                            }
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if !places.isEmpty {
                    let visible = all ? places : Array(places.prefix(5))
                    EasyGroup {
                        ForEach(Array(visible.enumerated()), id: \.element.id) { i, f in
                            if i > 0 { EasyRowLine() }
                            FindingRow(model: model, f: f)
                        }
                        if places.count > 5 {
                            EasyRowLine()
                            Button {
                                withAnimation(.easeOut(duration: 0.16)) { all.toggle() }
                            } label: {
                                Text(all ? String(localized: "접기") : String(localized: "\(places.count - 5)곳 더 보기"))
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(Color(Theme.textButton))
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 36)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                if !notes.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ToolSectionLabel("곡 전체 참고")
                        EasyGroup {
                            ForEach(Array(notes.enumerated()), id: \.element.id) { i, f in
                                if i > 0 { EasyRowLine() }
                                HStack(alignment: .firstTextBaseline, spacing: 10) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(f.shownTitle)
                                            .font(.system(size: 13.5, weight: .semibold))
                                            .foregroundStyle(Color(Theme.ink))
                                            .fixedSize(horizontal: false, vertical: true)
                                        Text(f.shownDetail)
                                            .font(.system(size: 12.5))
                                            .foregroundStyle(Color(Theme.sub))
                                            .lineSpacing(2)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    Spacer(minLength: 6)
                                    Button("괜찮아요") { model.dismissFinding(f) }
                                        .buttonStyle(TextButtonStyle(size: 12.5))
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                            }
                        }
                    }
                }
                if !model.dismissedFindings.isEmpty {
                    Button(String(localized: "숨긴 항목 \(model.dismissedFindings.count)곳 다시 보기")) {
                        model.resetDismissedFindings()
                    }
                    .buttonStyle(TextButtonStyle(size: 12.5))
                    .padding(.leading, 2)
                    .help("‘괜찮아요’로 넘겼던 원곡 점검 결과를 다시 표시해요")
                }
                if let checks = model.checkup?.checks {
                    let ran = checks.filter(\.ran).map { Names.check($0.check, fallback: $0.name) }
                    let skipped = checks.filter { !$0.ran }.map { Names.check($0.check, fallback: $0.name) }
                    if !ran.isEmpty || !skipped.isEmpty {
                        ToolDisclosure(title: "점검 항목 보기", summary: String(localized: "\(ran.count)개"), isOpen: $showChecks) {
                            VStack(alignment: .leading, spacing: 10) {
                                if !ran.isEmpty {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("확인함")
                                            .font(.system(size: 11.5, weight: .semibold))
                                            .foregroundStyle(Color(Theme.ink))
                                        Text(ran.joined(separator: " · "))
                                            .font(.system(size: 12))
                                            .foregroundStyle(Color(Theme.sub))
                                            .lineSpacing(2)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                if !skipped.isEmpty {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("건너뜀 (가사·박자 정보 없음)")
                                            .font(.system(size: 11.5, weight: .semibold))
                                            .foregroundStyle(Color(Theme.ink))
                                        Text(skipped.joined(separator: " · "))
                                            .font(.system(size: 12))
                                            .foregroundStyle(Color(Theme.sub))
                                            .lineSpacing(2)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        }
    }

    private var emptyCheckupCard: some View {
        EasyGroup {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    ToolIconBadge(symbol: "waveform.badge.magnifyingglass")
                    VStack(alignment: .leading, spacing: 2) {
                        Text("곡 전체 자동 점검")
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(Color(Theme.ink))
                        Text("소리는 바꾸지 않고 문제 구간만 찾아요")
                            .font(.system(size: 12.5))
                            .foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        ToolBadge(text: String(localized: "치찰음"))
                        ToolBadge(text: String(localized: "공진음"))
                        ToolBadge(text: String(localized: "음량 차이"))
                    }
                    HStack(spacing: 6) {
                        ToolBadge(text: String(localized: "클리핑"))
                        ToolBadge(text: String(localized: "엔딩"))
                    }
                }
                if model.checkingUp {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("점검 중…")
                            .font(.system(size: 13))
                            .foregroundStyle(Color(Theme.sub))
                        if let job = model.activeJobs.first(where: { $0.kind == .checkup }), job.cancellable {
                            Button("취소") { model.cancelJob(job.id) }
                                .buttonStyle(TextButtonStyle(size: 12.5))
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: Easy.button)
                } else {
                    Button("점검 시작") { model.runCheckup() }
                        .buttonStyle(EasyButtonStyle(kind: .primary, wide: true))
                        .help("곡 전체를 분석해요. 소리는 바꾸지 않고, 찾은 곳을 들어 보고 정할 수 있게 보여 줘요")
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func summaryRow(listCount: Int) -> some View {
        HStack(spacing: 8) {
            if model.checkingUp {
                ProgressView().controlSize(.mini)
                Text("점검 중…")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(Color(Theme.sub))
            } else if listCount == 0 {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(Color(Theme.sub))
                Text((model.checkup?.findings.isEmpty ?? true) ? String(localized: "문제 없음") : String(localized: "모두 확인함"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
            } else {
                Text(String(localized: "찾은 곳 \(listCount)개"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
            }
            Spacer(minLength: 6)
            if model.checkingUp {
                if let job = model.activeJobs.first(where: { $0.kind == .checkup }), job.cancellable {
                    Button("취소") { model.cancelJob(job.id) }
                        .buttonStyle(TextButtonStyle(size: 12.5))
                }
            } else {
                Button("다시 점검") { model.runCheckup() }
                    .buttonStyle(TextButtonStyle(size: 13))
                    .help("곡을 수정한 뒤 다시 분석해요. 제외한 항목은 다시 나오지 않아요")
            }
        }
        .padding(.horizontal, 2)
    }
}

private struct FindingRow: View {
    @ObservedObject var model: AppModel
    let f: Finding

    var body: some View {
        let heard = f.start.map { s in model.isHearing(s, min(f.end ?? s, s + 6)) } ?? false
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                PlayGlyph(playing: heard && model.isPlaying)
                    .fill(Color(heard ? Theme.waveNow : Theme.sub))
                    .frame(width: 9, height: 9)
                    .frame(width: 12, height: 14)
                Text(f.shownTitle)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                ToolBadge(text: Fmt.time(f.start ?? 0), monospaced: true)
            }
            Text(f.shownDetail)
                .font(.system(size: 12.5))
                .foregroundStyle(Color(Theme.sub))
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 20)
            HStack(spacing: 10) {
                if AppModel.easyFixable(f) {
                    Button("수정본 만들기") { model.easyAccept(f) }
                        .buttonStyle(OutlineButtonStyle())
                        .help(String(localized: "이 곳에 마커를 추가하고, 맞는 이펙트로 수정본을 바로 만들어요"))
                } else {
                    Button("마커로 남기기") { model.acceptFinding(f) }
                        .buttonStyle(OutlineButtonStyle())
                        .help(String(localized: "이 곳에 마커를 추가해 AI 요청이나 직접 수정으로 다듬어요"))
                }
                Button("괜찮아요") { model.dismissFinding(f) }
                    .buttonStyle(TextButtonStyle(size: 12.5))
                    .help("이 부분은 문제로 보지 않고 목록에서 숨겨요")
            }
            .padding(.leading, 20)
            .padding(.top, 2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .rowState(heard: heard)
        .contentShape(Rectangle())
        .onTapGesture { model.listenFinding(f) }
        .help("클릭하면 이 위치에서 원본 재생")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(f.shownTitle)
    }
}
