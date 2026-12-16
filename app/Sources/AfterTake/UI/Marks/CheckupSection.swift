import SwiftUI

/// 곡 점검: problems common in AI songs, measured over the whole song. Findings are suggestions: 듣기 (tap the
/// row), 짚기 (becomes a mark with the proposed band and cards, rendered right away) or 아니에요.
struct CheckupSection: View {
    @ObservedObject var model: AppModel
    @State private var all = false

    var body: some View {
        let list = model.shownFindings
        let places = list.filter(\.isPlace), notes = list.filter { !$0.isPlace }
        let open = true   // a page of the right panel (2026-12-13): nothing to fold
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                DisclosureHeader(title: String(localized: "원곡 기준 점검"), open: open, folds: false) {} summary: {
                    if model.checkingUp {
                        EmptyView()
                    } else if model.checkup == nil {
                        Text("아직 안 함").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                    } else if list.isEmpty {
                        // nothing found, or everything found already handled (a marker made, or 제외)
                        StatusText((model.checkup?.findings.isEmpty ?? true) ? String(localized: "문제 없음") : String(localized: "모두 확인함"), .kept)
                    } else {
                        Text("\(list.count)개").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                    }
                }
                Spacer()
                if model.checkingUp {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("점검 중…").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                    }
                } else if model.checkup != nil {
                    Button("다시 점검") { model.runCheckup() }
                        .buttonStyle(TextButtonStyle())
                        .help("곡을 수정한 뒤 다시 분석해요. 제외한 항목은 다시 나오지 않아요")
                }
            }
            if open {
                if model.checkup == nil {
                    Text("AI 곡에서 흔한 문제를 곡 전체에서 찾아요. 치찰음, 공진음, 반복 구간 간 음량 차이, 클리핑, 갑작스러운 엔딩 등.")
                        .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                    if !model.checkingUp {
                        Button("점검 시작") { model.runCheckup() }
                            .buttonStyle(OutlineButtonStyle())
                            .help("곡 전체를 분석해요. 소리는 바꾸지 않고, 찾은 곳을 들어 보고 정할 수 있게 보여 줘요")
                    }
                } else {
                    if places.isEmpty && notes.isEmpty {
                        Text("찾은 문제가 없어요. 그래도 거슬리는 곳이 있으면 마커를 추가하세요.")
                            .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !places.isEmpty {
                        Card {
                            ForEach(Array((all ? places : Array(places.prefix(5))).enumerated()), id: \.element.id) { i, f in
                                if i > 0 { RowDivider() }
                                FindingRow(model: model, f: f)
                            }
                        }
                        if places.count > 5 {
                            Button(all ? String(localized: "접기") : String(localized: "\(places.count - 5)곳 더 보기")) { all.toggle() }
                                .buttonStyle(TextButtonStyle(size: 11.5))
                        }
                    }
                    ForEach(notes) { f in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(f.shownTitle).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Color(Theme.ink))
                                Text(f.shownDetail).font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 6)
                            Button("확인") { model.dismissFinding(f) }.buttonStyle(TextButtonStyle(size: 11.5))
                        }
                    }
                    if !model.dismissedFindings.isEmpty {
                        Button(String(localized: "숨긴 항목 \(model.dismissedFindings.count)곳 다시 보기")) {
                            model.resetDismissedFindings()
                        }
                        .buttonStyle(TextButtonStyle(size: 11))
                        .help("‘괜찮아요’로 넘겼던 원곡 점검 결과를 다시 표시해요")
                    }
                    if let checks = model.checkup?.checks {
                        let ran = checks.filter(\.ran).map { Names.check($0.check, fallback: $0.name) }
                        let skipped = checks.filter { !$0.ran }.map { Names.check($0.check, fallback: $0.name) }
                        if !ran.isEmpty {
                            Text("점검 항목: \(ran.joined(separator: ", "))")
                                .font(.system(size: 10.5)).foregroundStyle(Color(Theme.sub))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if !skipped.isEmpty {
                            Text("건너뛴 항목: \(skipped.joined(separator: ", ")) (가사나 박자 정보가 없어 빠졌어요)")
                                .font(.system(size: 10.5)).foregroundStyle(Color(Theme.sub))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
    }
}

private struct FindingRow: View {
    @ObservedObject var model: AppModel
    let f: Finding

    var body: some View {
        let heard = f.start.map { s in model.isHearing(s, min(f.end ?? s, s + 6)) } ?? false
        HStack(alignment: .top, spacing: 10) {
            PlayGlyph(playing: false)
                .fill(Color(heard ? Theme.ink : Theme.sub))
                .frame(width: 9, height: 9)
                .frame(width: 12, height: 17)
            VStack(alignment: .leading, spacing: 3) {
                Text(f.shownTitle).font(.system(size: 13, weight: heard ? .semibold : .regular))
                    .foregroundStyle(Color(Theme.ink)).fixedSize(horizontal: false, vertical: true)
                Text(verbatim: "\(Fmt.time(f.start ?? 0)) · \(f.shownDetail)")
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub)).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 12) {
                    Button("고쳐 보기") { model.acceptFinding(f) }
                        .buttonStyle(OutlineButtonStyle())
                        .help(f.chain == nil ? String(localized: "이 곳에 마커를 추가해 AI 요청이나 직접 수정으로 다듬어요")
                                             : String(localized: "이 곳에 마커를 추가하고, 맞는 이펙트로 수정본을 바로 만들어요"))
                    Button("괜찮아요") { model.dismissFinding(f) }
                        .buttonStyle(TextButtonStyle(size: 11.5))
                        .help("이 부분은 문제로 보지 않고 목록에서 숨겨요")
                }
                .padding(.top, 3)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .rowState(heard: heard)
        .contentShape(Rectangle())
        .onTapGesture { model.listenFinding(f) }
        .help("클릭하면 이 위치에서 원본 재생")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(f.shownTitle)
    }
}
