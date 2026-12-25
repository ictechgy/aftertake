import SwiftUI

/// 비슷한 곳 찾기: the engine looks for the same sound elsewhere; each place is a suggestion to hear, then
/// 짚기 (make it a mark like this one) or 아니에요 (drop it).
struct SimilarSection: View {
    @ObservedObject var model: AppModel
    let mark: Mark

    /// Asked for from the marker's ••• menu: open, with 곡 전체에서 찾기 in reach.
    var startOpen = false
    @State private var opened = false

    var body: some View {
        content.onAppear { opened = startOpen || model.search(for: mark.id) != nil }
    }

    @ViewBuilder private var content: some View {
        let search = model.search(for: mark.id)
        let list = model.suggestions(for: mark.id)
        let searching = model.searchingMarkID == mark.id
        let tooLong = mark.end - mark.start > AppModel.similarMaxLength && !model.toneSearch(mark)
        let open = opened || searching
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Button { opened.toggle() } label: {
                    HStack(spacing: 6) {
                        Chevron().stroke(Color(Theme.sub), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                            .frame(width: 7, height: 9)
                            .rotationEffect(.degrees(open ? 90 : 0))
                        Text("비슷한 곳 찾기").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                        if !list.isEmpty {
                            Text("\(list.count)").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(searching)
                .help("같은 소리가 곡의 다른 곳에도 있는지 찾아요")
                Spacer()
                if !open {
                    EmptyView()
                } else if searching {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("찾는 중…").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                        if let job = model.activeJobs.first(where: { $0.kind == .similar }), job.cancellable {
                            Button("취소") { model.cancelJob(job.id) }
                                .buttonStyle(TextButtonStyle(size: 12))
                        }
                    }
                } else if !tooLong, search == nil {
                    Button("곡 전체에서 찾기") { model.findSimilar(mark.id) }
                        .buttonStyle(OutlineButtonStyle())
                        .disabled(model.searchingMarkID != nil)
                        .help("이 소리와 비슷하게 튀는 곳을 곡 전체에서 찾아요. 찾은 곳은 들어 보고 마커를 추가해요")
                } else if !tooLong {
                    Button("다시 찾기") { model.findSimilar(mark.id) }
                        .buttonStyle(TextButtonStyle())
                        .disabled(model.searchingMarkID != nil)
                        .help("마커를 옮겼으면 다시 찾아요. 제외한 곳은 다시 나오지 않아요")
                }
            }
            if !open {
                EmptyView()
            } else if tooLong {
                Text("1초보다 짧은 마커만 찾을 수 있어요.")
                    .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
            } else if let search {
                if search.isTone, let hz = search.tone_hz {
                    Text("같은 높이(\(String(Int(hz.rounded())))Hz)가 튀는 곳이에요. 추가한 마커에는 이 높이의 대역과 같은 이펙트가 들어가요.")
                        .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                } else if let t = search.template, t.count == 2 {
                    HStack(spacing: 6) {
                        Text("기준 소리: \(Fmt.time(t[0], ms: true))").font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                        Button(model.isHearing(t[0], t[1]) ? String(localized: "재생 중") : String(localized: "듣기")) { model.listenAt(t[0], t[1]) }
                            .buttonStyle(TextButtonStyle(size: 11))
                            .help("엔진이 기준으로 쓴 소리예요. 마커한 소리와 다르면 마커를 그 소리에 맞게 옮기고 다시 찾아요")
                    }
                }
                if list.isEmpty {
                    Text(search.suggestions.isEmpty ? String(localized: "비슷한 곳이 없어요.") : String(localized: "찾은 곳을 모두 확인했어요."))
                        .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(list.enumerated()), id: \.element.id) { i, s in
                            if i > 0 { RowDivider() }
                            SuggestionRow(model: model, markID: mark.id, s: s)
                        }
                    }
                    .studioCard(radius: Theme.Radius.tile, shadow: false)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.tile, style: .continuous))
                    HStack(alignment: .firstTextBaseline) {
                        Text("ㅅ·ㅊ 발음이나 심벌처럼 비슷하게 튀는 다른 소리도 섞여 있을 수 있어요.")
                            .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        if list.count > 1 {
                            Button("모두 마커 추가") { model.acceptAllSuggestions(from: mark.id) }
                                .buttonStyle(TextButtonStyle(size: 11.5))
                                .help("남은 \(list.count)곳 모두 이 마커처럼 마커 추가")
                        }
                    }
                }
                if !model.lastAcceptedAll.isEmpty {
                    Button("방금 추가한 마커 \(model.lastAcceptedAll.count)개 되돌리기") { model.undoAcceptAll() }
                        .buttonStyle(TextButtonStyle(size: 11.5))
                }
            } else {
                Text("같은 소리가 다른 곳에도 있으면 곡 전체에서 찾아 줘요.")
                    .font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct SuggestionRow: View {
    @ObservedObject var model: AppModel
    let markID: String
    let s: Suggestion

    var body: some View {
        let heard = model.isHearing(s.start, s.end)
        HStack(spacing: 10) {
            PlayGlyph(playing: false)
                .fill(Color(heard ? Theme.ink : Theme.sub))
                .frame(width: 9, height: 9)
                .frame(width: 12, height: 17)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.describe(s.start, s.end)).font(.system(size: 12.5, weight: heard ? .semibold : .regular))
                    .foregroundStyle(Color(Theme.ink)).lineLimit(1)
                Text(heard && model.isPlaying ? String(localized: "재생 중 · \(Fmt.time(s.start))") : Fmt.time(s.start))
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
            }
            Spacer(minLength: 6)
            Button("제외") { model.dismissSuggestion(s) }
                .buttonStyle(TextButtonStyle(size: 11.5))
                .fixedSize()
                .help("같은 소리가 아니에요. 목록에서 제외")
            Button("+ 마커") { model.acceptSuggestion(s, from: markID) }
                .buttonStyle(OutlineButtonStyle())
                .fixedSize()
                .help("이 곳에도 같은 마커 추가")
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .rowState(heard: heard)
        .contentShape(Rectangle())
        .onTapGesture { model.listenAt(s.start, s.end) }
        .help("클릭하면 이 위치에서 원본 반복 재생")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(model.describe(s.start, s.end))
    }
}
