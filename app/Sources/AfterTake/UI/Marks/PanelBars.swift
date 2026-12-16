import SwiftUI

/// marks.json is there but does not read, so nothing is saved until it does. A notice that stays while it lasts: a
/// toast said it once, and every change after it looked saved.
struct SavingStoppedBar: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ZStack {
            if model.marksUnreadable {
                VStack(alignment: .leading, spacing: 1) {
                    Text("marks.json을 읽지 못해 저장을 멈췄어요").font(.system(size: 12, weight: .semibold))
                    Text("파일을 고치거나 다른 곳으로 옮기면 다시 저장해요").font(.system(size: 11)).opacity(0.75)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.vertical, 9)
                .studioHUD()
                .padding(.horizontal, 12).padding(.top, 12)
                .padding(.bottom, model.deletedMark == nil ? 12 : 0)   // the delete bar below brings its own
                .accessibilityElement(children: .combine)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .task { Announce.say(String(localized: "marks.json을 읽지 못해 저장을 멈췄어요")) }
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.marksUnreadable)
    }
}

/// Right after a marker is deleted: which one, and 되돌리기 (⌘Z does the same). At the bottom of the panel, where the
/// user was looking, not on the timeline like the other notices.
struct DeletedBar: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ZStack {
            if let d = model.deletedMark {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("마커 \(d.number) 삭제됨").font(.system(size: 12, weight: .semibold))
                        Text(d.title).font(.system(size: 11)).opacity(0.75).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Button { model.undoDelete() } label: {
                        Text("되돌리기").font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color(Theme.hudInk))
                            // a button face, not an underline (no underlined text buttons, 2026-12-12)
                            .padding(.horizontal, 9).frame(height: 24)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(Theme.hudInk).opacity(0.14)))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    // once AI marks came in after the delete, ⌘Z takes them back first: no ⌘Z promise then
                    .help(d.commandZ ? String(localized: "⌘Z로도 되돌려요") : "")
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
                .studioHUD()
                .padding(12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .task(id: d.token) {
                    Announce.say(String(localized: "마커 \(d.number) 삭제됨. ⌘Z로 되돌려요"))
                    try? await Task.sleep(for: .seconds(8))
                    model.dismissDeleted(d.token)
                }
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.deletedMark?.token)
    }
}

/// 이걸로 선택 | 원본 유지 | 보관 for the open marker, pinned under its page: in reach however many fixed versions
/// or however long a memo it has, and always in the same places (a number key changes what plays, never what a
/// button under the pointer does. Codex 18차). The same order as on the iPhone. 이걸로 선택 takes the fixed version
/// being heard, 원본 유지 leaves the spot as it is, 보관 puts the heard one away. The filled one is the one that
/// takes what plays now.
struct DecisionBar: View {
    @ObservedObject var model: AppModel
    let mark: Mark

    var body: some View {
        let heard: Candidate? = model.activeSlot == 0 ? nil
            : model.candidate(slot: model.activeSlot).flatMap { $0.mark_id == mark.id ? $0 : nil }
        let chosenID = mark.chosen_candidate_id
        let isChoice = heard != nil && heard?.id == chosenID
        let shelved = model.archivedCandidates(for: mark.id)
        VStack(spacing: 0) {
            Rectangle().fill(Color(Theme.line2)).frame(height: 1)
            HStack(spacing: 7) {
                if heard != nil, !isChoice {
                    Button { model.choose(heard, for: mark.id) } label: { Text("이걸로 선택").lineLimit(1).frame(maxWidth: .infinity) }
                        .buttonStyle(PrimaryButtonStyle())
                        .help(String(localized: "이 수정본으로 선택"))
                } else {
                    Button {} label: { Text("이걸로 선택").lineLimit(1).frame(maxWidth: .infinity) }
                        .buttonStyle(OutlineButtonStyle(tall: true))
                        .disabled(true)
                        .help(isChoice ? String(localized: "지금 듣는 수정본이 선택돼 있어요") : String(localized: "수정본을 듣는 동안 그 수정본을 골라요"))
                }
                if heard == nil, chosenID == nil {
                    Button { model.choose(nil, for: mark.id) } label: { Text("원본 유지").lineLimit(1) }
                        .buttonStyle(PrimaryButtonStyle())
                        .help(String(localized: "수정하지 않고 원본 유지"))
                } else {
                    Button { model.choose(nil, for: mark.id) } label: { Text("원본 유지").lineLimit(1) }
                        .buttonStyle(OutlineButtonStyle(tall: true))
                        .disabled(chosenID == "original")
                        .help(String(localized: "수정하지 않고 원본 유지"))
                }
                Button { if let c = heard { model.archive([c]) } } label: { Text("보관").lineLimit(1) }
                    .buttonStyle(OutlineButtonStyle(tall: true))
                    .disabled(heard == nil || isChoice || shelved.contains { $0.id == heard?.id })
                    .help("안 쓸 수정본을 접어 둬요. 번호와 숫자 키는 그대로예요")
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
        }
        .background(Color(Theme.panel))
    }
}

struct SaveFooterBar: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(subtitle)
                        .font(.system(size: 11.5, weight: model.staleChosenMarkNumbers.isEmpty ? .regular : .medium))
                        .foregroundStyle(Color(model.staleChosenMarkNumbers.isEmpty ? Theme.sub : Theme.accentText))
                        .lineLimit(1)
                    if let e = model.lastExport {
                        Text("최근 저장: \(e.lastPathComponent)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Color(Theme.sub))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if model.masterWork != nil {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("처리 중…").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                    }
                } else {
                    // the next thing to do is the one black button: choosing while markers wait, saving after
                    let choosing = model.markCounts.toChoose > 0
                    Button { model.showSaveSheet = true } label: {
                        HStack(spacing: 5) {
                            Text("고친 곡 저장…").lineLimit(1)
                            KeyHint(key: "⌘S", ink: choosing ? Theme.sub : Theme.primaryInk)
                        }
                        .fixedSize()   // the line beside it gives way, not the button (English is wider)
                    }
                    .buttonStyle(SaveButtonStyle(primary: !choosing))
                    .help("지금까지 고른 수정본과 곡 다듬기를 합쳐 파일로 저장해요 (⌘S)")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .studioBar(edge: .top)
        }
    }

    private var subtitle: String {
        if !model.staleChosenMarkNumbers.isEmpty {
            return String(localized: "마커 \(MasterSection.list(model.staleChosenMarkNumbers)) 위치 변경됨, 다시 만들기 필요")
        }
        let n = model.chosenFixes.count
        if n > 0 { return String(localized: "고른 수정 \(n)곳 적용해 저장") }
        return String(localized: "원곡 다듬기, 파일로 저장")
    }
}

/// 고친 곡 저장… in the panel's footer: black once nothing waits for a choice, a grey button until then.
private struct SaveButtonStyle: ButtonStyle {
    let primary: Bool
    func makeBody(configuration: Configuration) -> some View {
        if primary {
            PrimaryButtonStyle().makeBody(configuration: configuration)
        } else {
            OutlineButtonStyle(tall: true).makeBody(configuration: configuration)
        }
    }
}
