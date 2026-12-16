import SwiftUI

/// Two ways to ask: put the spot on the request list (an AI reads it with get_requests when the user tells it
/// "요청한 곳 고쳐 줘"), or copy a sentence to paste. Nothing is sent from here, and the words say so.
struct AskClaude: View {
    @ObservedObject var model: AppModel
    let mark: Mark
    let hasFixes: Bool
    let resolved: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if resolved {
                Text("선택을 취소하면 다시 요청할 수 있어요.")
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            } else if mark.requested == nil {
                if !model.hasSeenMCP {
                    HStack(spacing: 6) {
                        LED(color: Theme.sub, on: false, size: 6)
                        Text("아직 AI가 연결되지 않았어요. 바로 고치려면 위의 '직접 수정'을 쓰세요.")
                            .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button("연결 방법") { model.showSetupGuide = true }
                            .buttonStyle(TextButtonStyle(size: 11))
                    }
                    .padding(8)
                    .studioWell(radius: 7)
                }
                // the explanation comes before the button, so it is read first
                Text("여기서 AI에 바로 보내지는 않아요. 목록에 추가한 뒤 연결한 AI에 \"요청한 곳 고쳐 줘\"라고 말하면 수정본을 만들어 줘요.")
                    .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
                LabeledRow("요청 강도") {
                    Segmented(items: MarkAmount.allCases.map { ($0, $0.label) },
                              selection: Binding(get: { mark.amount }, set: { v in model.updateMark(mark.id) { $0.amount = v } }),
                              compact: true)
                }
                .help("AI가 얼마나 강하게 수정할지")
                HStack(spacing: 8) {
                    let add = Button("요청 목록에 추가") { model.request(mark.id) }
                    // once there are fixes, choosing is the next step: asking again is a plain button
                    Group {
                        if hasFixes { add.buttonStyle(OutlineButtonStyle()) } else { add.buttonStyle(PrimaryButtonStyle()) }
                    }
                    .help("이 마커를 요청 목록에 올려요. 연결한 AI(Claude Code, Codex 등)에 \"요청한 곳 고쳐 줘\"라고 하면 목록을 가져가 수정해요")
                    Button("요청문 복사") { model.copyRequest(mark) }
                        .buttonStyle(OutlineButtonStyle())
                        .help("AI 대화창에 붙여 넣을 요청문 복사")
                }
            } else {
                let waiting = model.answers(to: mark) == 0
                let seenByAI = waiting && model.markRequestSeenByAI(mark)
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    StatusText(waiting
                               ? (seenByAI ? String(localized: "AI가 확인했어요") : String(localized: "요청 대기"))
                               : String(localized: "요청 목록에 있어요"),
                               .waiting)
                    Spacer()
                    Button("요청문 복사") { model.copyRequest(mark) }.buttonStyle(TextButtonStyle(size: 11.5))
                    Button("목록에서 빼기") { model.cancelRequest(mark.id) }.buttonStyle(TextButtonStyle(size: 11.5))
                }
                if waiting {
                    Text(seenByAI
                         ? String(localized: "AI가 요청 목록을 읽어 갔어요. 수정본이 만들어지면 위의 비교 듣기에 나타나요.")
                         : String(localized: "연결한 AI에 \"요청한 곳 고쳐 줘\"라고 말하면 수정본이 비교 듣기에 생겨요."))
                        .font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        Button("\"요청한 곳 고쳐 줘\" 복사") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(String(localized: "요청한 곳 고쳐 줘"), forType: .string)
                            model.status = String(localized: "명령을 복사했어요. AI 창에 붙여 넣으세요")
                        }
                        .buttonStyle(OutlineButtonStyle())
                        if !model.hasSeenMCP {
                            Button("AI 연결 방법") { model.showSetupGuide = true }
                                .buttonStyle(TextButtonStyle(size: 11.5))
                        }
                    }
                }
            }
        }
    }
}
