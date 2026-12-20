import SwiftUI

/// One sound at a spot: the original (no members), a fixed version, or one recipe at several strengths.
/// Clicking the row plays it there (the heard row gets the ink bar). Choosing is a separate button that only the
/// heard row shows: 이걸로 선택, or 원본 유지 on the original. Before 2026-11-22 every row had its own 선택, which
/// looked like every other box in the panel. The heard row also holds 차이 듣기 (what the fix took out: voice or
/// drums in there mean it was too strong), 보관 and the strength switch, so the rows at rest are one line each.
struct ListenRow: View {
    @ObservedObject var model: AppModel
    let members: [Candidate]
    let markID: String?
    let chosenID: String?
    let choose: ((Candidate?) -> Void)?
    /// A row in the folded 보관 list: 꺼내기 instead of choosing.
    var shelved = false
    /// A row of an open marker's 들어 보고 고르기: 이걸로 선택, 원본 유지 and 보관 are in the bar under the page
    /// (`DecisionBar`), so the heard row offers 차이 듣기 and its notes only.
    var bar = false

    /// The member shown: the one playing, else the chosen one, else 보통, else the first.
    private var current: Candidate? {
        members.first { model.activeSlot != 0 && model.playSlot(of: $0) == model.activeSlot }
            ?? members.first { $0.id == chosenID }
            ?? members.first { $0.strengthLevel == .normal }
            ?? members.first
    }

    var body: some View {
        let c = current
        let tap = c.map { model.playSlot(of: $0) } ?? 0       // nil: no number key and not loaded yet
        let loading = c.map { model.spareLoadingID == $0.id } ?? false
        // a fixed version without a key loads when its row is clicked; a key whose read failed reads again on a click
        let ready = !loading && (tap.map { $0 == 0 || model.loadedSlots.contains($0) || !model.isReading($0) } ?? true)
        // the original row is heard only at this marker: a preview of another spot (비슷한 곳, a reference) also
        // plays the original, with its own selection (Codex)
        let heard = (tap.map { model.activeSlot == $0 } ?? false) && (c != nil || model.selection == nil)
        let playing = heard && model.isPlaying
        let removed = heard && c != nil && model.hearingRemoved
        let chosenMember = members.first { $0.id == chosenID }
        let rc = AppModel.rowChoice(members: members.map(\.id), shown: c?.id, chosenID: chosenID)
        let chosen = rc.holds, isChoice = rc.isChoice
        let group = members.count > 1
        // a strength group names its strength in the switch while heard, in the title once one is chosen
        let title = c.map { !group || (!heard && chosenMember != nil) ? model.title(of: $0) : $0.shownLabel } ?? String(localized: "원본")
        HStack(alignment: .top, spacing: 10) {
            // the number key that plays this row, or ▶ for one without a key: a button, so the keyboard (Tab) and
            // VoiceOver can play a row too; a click anywhere on the row does the same
            Button { model.listen(to: c, at: markID) } label: {
                Group {
                    if let key = model.rowKey(c, at: markID) {
                        KeyCap(key: "\(key)", color: Color(heard ? Theme.ink : Theme.sub))
                    } else {
                        PlayGlyph(playing: false).fill(Color(heard ? Theme.ink : Theme.sub)).frame(width: 9, height: 9)
                    }
                }
                .frame(minWidth: 18, minHeight: 17)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "듣기: \(title)"))
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.system(size: 14.5, weight: heard ? .semibold : .regular))
                    .foregroundStyle(Color(shelved && !heard ? Theme.sub : Theme.ink)).lineLimit(3)
                if playing {   // under the title, so the actions below keep the row's width
                    Text(removed ? String(localized: "차이 듣는 중") : String(localized: "재생 중"))
                        .font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                }
                // what the fix did, under its name: one line until it is the one heard
                if bar, let n = c?.shownNote, !n.isEmpty {
                    Text(n).font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                        .lineLimit(heard ? 4 : 1).fixedSize(horizontal: false, vertical: true)
                }
                if group, let c { strengths(c, heard: heard, chosenMember: chosenMember) }
                if heard { actions(c, removed: removed, chosen: isChoice) }
                if let c, c.melodyChanged {
                    Text(Self.melodyWarning(c))
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(Color(Theme.accentText))
                        .fixedSize(horizontal: false, vertical: true)
                        .help("바뀐 구간에서 원본과 음높이를 비교하니 달라요. 이 수정본은 음이 바뀌었을 수 있어요")
                }
            }
            Spacer(minLength: 6)
            Group {
                if !ready {
                    ProgressView().controlSize(.small)
                } else if shelved {
                    Button("꺼내기") { model.unarchive(members) }
                        .buttonStyle(OutlineButtonStyle())
                        .help("보관함에서 비교 듣기 목록으로 돌려놔요")
                } else if choose != nil, isChoice {
                    let tint = c == nil ? Theme.sub : Theme.fixed
                    HStack(spacing: 4) {
                        CheckGlyph().stroke(Color(tint), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                            .frame(width: 9, height: 9)
                        Text(c == nil ? String(localized: "원본 유지") : String(localized: "선택됨"))
                            .font(.system(size: 12, weight: .semibold)).foregroundStyle(Color(tint))
                    }
                    .fixedSize()
                }
            }
            .frame(minHeight: 17)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(chosen && choose != nil && !bar ? Color(c == nil ? Theme.sub : Theme.fixed).opacity(0.08) : Color.clear)
        .rowState(heard: heard)
        .contentShape(Rectangle())
        .onTapGesture { model.listen(to: c, at: markID) }
        .contextMenu {
            if !shelved, c != nil, chosenMember == nil { Button("보관") { model.archive(members) } }
            if shelved { Button("꺼내기") { model.unarchive(members) } }
        }
        .help(help(c))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibility(title, playing: playing, removed: removed, chosen: isChoice, original: c == nil))
        .accessibilityAddTraits(heard ? .isSelected : [])   // the heard row, also while paused
        .accessibilityAction(named: Text("듣기")) { model.listen(to: c, at: markID) }
    }

    /// 약하게 | 보통 | 세게 on the heard row (keys included when they fit); a quiet count on the others.
    @ViewBuilder private func strengths(_ c: Candidate, heard: Bool, chosenMember: Candidate?) -> some View {
        if heard {
            let items = members.map { ($0.id, $0.strengthLevel?.label ?? $0.shownLabel) }
            let pick = Binding(get: { c.id }, set: { id in
                if let m = members.first(where: { $0.id == id }) { model.listen(to: m, at: markID, removed: nil) }
            })
            // with the key caps when they fit; a narrow panel keeps the words whole and drops the caps
            ViewThatFits(in: .horizontal) {
                Segmented(items: items, selection: pick, compact: true,
                          keys: Dictionary(uniqueKeysWithValues: members.compactMap { m in model.key(of: m).map { (m.id, "\($0)") } }))
                    .fixedSize()
                Segmented(items: items, selection: pick, compact: true)
            }
            .help("강도만 바꿔 들어요. 숫자 키로도 골라요. 차이를 듣는 중이면 차이로 계속 들어요")
            if let other = chosenMember, other.id != c.id {
                Text("선택됨: \(other.strengthLevel?.label ?? other.shownLabel)")
                    .font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
            }
        } else if chosenMember == nil {
            Text("강도 \(members.count)가지").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
        }
    }

    /// What the heard row offers: choosing it, 차이 듣기, 보관, and opening its effects.
    @ViewBuilder private func actions(_ c: Candidate?, removed: Bool, chosen: Bool) -> some View {
        let canShelve = !bar && !shelved && c != nil && !members.contains { $0.id == chosenID }
        let pick: ((Candidate?) -> Void)? = chosen || bar ? nil : choose
        if pick != nil || c != nil {
            // one line when it fits; else the choice, then the links; else one under another
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    choiceButton(c, pick: pick)
                    linkButtons(c, removed: removed, canShelve: canShelve)
                }
                VStack(alignment: .leading, spacing: 8) {
                    choiceButton(c, pick: pick)
                    HStack(spacing: 12) { linkButtons(c, removed: removed, canShelve: canShelve) }
                }
                VStack(alignment: .leading, spacing: 8) {
                    choiceButton(c, pick: pick)
                    linkButtons(c, removed: removed, canShelve: canShelve)
                }
            }
            .padding(.top, 2)
        }
        if let c {
            if removed {
                Text("목소리나 악기가 들리면 너무 강하게 수정한 거예요.")
                    .font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !c.melodyChanged, !c.soundRemoved.isEmpty {
                Text(Self.removedNote(c))
                    .font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
                    .help("음은 그대로이고 원본에 있던 소리가 빠졌어요. 지우려던 소리면 괜찮아요. 차이 듣기로 무엇이 빠졌는지 들어 보세요")
            }
            if !shelved, c.chain != nil, c.cards != true, c.mark_id != nil {
                Button("이펙트로 열기") { model.openCards(from: c) }
                    .buttonStyle(TextButtonStyle(size: 11.5))
                    .help("이 수정본을 만든 이펙트 설정을 직접 수정으로 불러와요. 강도를 바꿔 다시 만들 수 있어요")
            }
        }
    }

    @ViewBuilder private func choiceButton(_ c: Candidate?, pick: ((Candidate?) -> Void)?) -> some View {
        if let pick {
            let keepTitle = String(localized: "mark.decision.keepOriginal", defaultValue: "원본 유지", comment: "Action button to keep the original audio without applying a fix")
            Button(c == nil ? keepTitle : String(localized: "이걸로 선택")) { pick(c) }
                .buttonStyle(OutlineButtonStyle())
                .fixedSize()
                .help(c == nil ? String(localized: "수정하지 않고 원본 유지") : String(localized: "이 수정본으로 선택"))
        }
    }

    @ViewBuilder private func linkButtons(_ c: Candidate?, removed: Bool, canShelve: Bool) -> some View {
        if let c {
            Button(removed ? String(localized: "수정본 듣기") : String(localized: "차이 듣기")) {
                model.listen(to: c, at: markID, removed: !removed)
            }
            .buttonStyle(TextButtonStyle(size: 11.5))
            .fixedSize()
            .help(removed ? String(localized: "수정본으로 돌아가기 (R)") : String(localized: "원본과 이 수정본의 차이만 들어요. 목소리나 악기가 들리면 너무 강하게 수정한 거예요 (R)"))
            if canShelve {
                Button("보관") { model.archive(members) }
                    .buttonStyle(TextButtonStyle(size: 11.5))
                    .fixedSize()
                    .help("안 쓸 수정본을 접어 둬요. 번호와 숫자 키는 그대로예요")
            }
        }
    }

    private func accessibility(_ title: String, playing: Bool, removed: Bool, chosen: Bool, original: Bool) -> String {
        var parts = [title]
        if playing { parts.append(removed ? String(localized: "차이 듣는 중") : String(localized: "재생 중")) }
        if chosen && choose != nil { parts.append(original ? String(localized: "원본 유지") : String(localized: "선택됨")) }
        return parts.joined(separator: ", ")
    }

    static func melodyWarning(_ c: Candidate) -> String {
        let spans = (c.melody?.differs ?? []).filter { $0.count == 2 }
        guard let first = spans.first else { return String(localized: "멜로디가 바뀌었을 수 있어요") }
        let more = spans.count > 1 ? String(localized: " 외 \(spans.count - 1)곳") : ""
        return String(localized: "멜로디가 바뀌었을 수 있어요 (\(Fmt.time(first[0]))–\(Fmt.time(first[1]))\(more))")
    }

    /// Notes kept, but a pitched sound of the original went (often the very thing the fix was for).
    static func removedNote(_ c: Candidate) -> String {
        let spans = c.soundRemoved
        guard let first = spans.first else { return "" }
        let more = spans.count > 1 ? String(localized: " 외 \(spans.count - 1)곳") : ""
        return String(localized: "원본에 있던 소리가 빠졌어요 (\(Fmt.time(first[0]))–\(Fmt.time(first[1]))\(more)). 차이 듣기로 확인하세요")
    }

    private func help(_ c: Candidate?) -> String {
        var parts: [String] = []
        if let n = c?.shownNote, !n.isEmpty { parts.append(n) }
        if let key = model.rowKey(c, at: markID) {
            parts.append(key == 0 ? String(localized: "0 키로 재생") : String(localized: "\(key) 키로 재생"))
        } else {
            parts.append(String(localized: "숫자 키 없음: 줄을 눌러 들어요"))
        }
        return parts.joined(separator: "\n")
    }
}

/// 보관한 수정본: folded under the list. Each row still plays when clicked, and 꺼내기 brings it back.
struct ShelfRows: View {
    @ObservedObject var model: AppModel
    let shelved: [Candidate]
    let markID: String?
    @State private var open = false

    var body: some View {
        let items = AppModel.listenItems(shelved)
        VStack(spacing: 0) {
            HStack {
                DisclosureHeader(title: String(localized: "보관한 수정본 \(items.count)개"), open: open, size: 11.5) {
                    withAnimation(.easeOut(duration: 0.15)) { open.toggle() }
                }
                Spacer()
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .help("안 쓰기로 한 수정본이에요. 눌러서 펼치면 다시 들을 수 있어요")
            if open {
                ForEach(items) { item in
                    RowDivider()
                    ListenRow(model: model, members: item.members, markID: markID, chosenID: nil, choose: nil, shelved: true)
                }
            }
        }
    }
}
