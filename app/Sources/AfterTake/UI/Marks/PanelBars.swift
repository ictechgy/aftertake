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
                        if d.isBatch {
                            Text("마커 \(d.count)개 삭제됨").font(.system(size: 12, weight: .semibold))
                            Text(d.entries.map(\.title).joined(separator: ", ")).font(.system(size: 11)).opacity(0.75).lineLimit(1)
                        } else {
                            Text("마커 \(d.number) 삭제됨").font(.system(size: 12, weight: .semibold))
                            Text(d.title).font(.system(size: 11)).opacity(0.75).lineLimit(1)
                        }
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
                    Announce.say(d.isBatch
                                 ? String(localized: "마커 \(d.count)개 삭제됨. ⌘Z로 되돌려요")
                                 : String(localized: "마커 \(d.number) 삭제됨. ⌘Z로 되돌려요"))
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

    static let buttonHeight: CGFloat = 38
    static let buttonFontSize: CGFloat = 14
    static let horizontalPadding: CGFloat = 16
    static let buttonPadding: CGFloat = 14
    static let buttonSpacing: CGFloat = 8
    static let archiveIconSize: CGFloat = 38

    static func shouldShowArchive(shownCount: Int, shelvedCount: Int) -> Bool {
        shownCount >= 2 || (shownCount >= 1 && shelvedCount > 0)
    }

    static func canCommit(targetMarkID: String, targetCandidateID: String?, currentSelectedMarkID: String?, currentHeardCandidateID: String?) -> Bool {
        currentSelectedMarkID == targetMarkID && currentHeardCandidateID == targetCandidateID
    }

    private func currentHeardCandidate() -> Candidate? {
        model.activeSlot == 0 ? nil : model.candidate(slot: model.activeSlot).flatMap { $0.mark_id == mark.id ? $0 : nil }
    }

    var body: some View {
        let fixes = model.shownCandidates(for: mark.id)
        let shelved = model.archivedCandidates(for: mark.id)
        let hasComparable = !fixes.isEmpty || !shelved.isEmpty || mark.status == "resolved"
        let heard = currentHeardCandidate()
        let chosenID = mark.chosen_candidate_id
        let isChoice = heard != nil && heard?.id == chosenID
        let showArchive = Self.shouldShowArchive(shownCount: fixes.count, shelvedCount: shelved.count)
        let archiveDisabled = heard == nil || isChoice || shelved.contains { $0.id == heard?.id }
        let targetMarkID = mark.id
        let targetHeardID = heard?.id
        let hearingDiff = heard != nil && model.hearingRemoved
        let buttonRowSpacing = Self.buttonSpacing

        VStack(spacing: 0) {
            Rectangle().fill(Color(Theme.line2)).frame(height: 1)
            VStack(spacing: 6) {
                if hearingDiff {
                    Text("차이(빠진 소리)만 듣는 중")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Color(Theme.sub))
                        .lineSpacing(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if heard == nil && !isChoice && hasComparable {
                    Text("수정본을 들으면 고를 수 있어요")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Color(Theme.sub))
                        .lineSpacing(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if showArchive {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: buttonRowSpacing) {
                            chooseSlot(heard: heard, isChoice: isChoice, hearingDiff: hearingDiff, targetMarkID: targetMarkID, targetHeardID: targetHeardID)
                            keepOriginalSlot(hasComparable: hasComparable, heard: heard, chosenID: chosenID, targetMarkID: targetMarkID, targetHeardID: targetHeardID)
                            archiveIconButton(heard: heard, disabled: archiveDisabled, targetMarkID: targetMarkID, targetHeardID: targetHeardID)
                        }
                        VStack(spacing: 6) {
                            HStack(spacing: buttonRowSpacing) {
                                chooseSlot(heard: heard, isChoice: isChoice, hearingDiff: hearingDiff, targetMarkID: targetMarkID, targetHeardID: targetHeardID)
                                keepOriginalSlot(hasComparable: hasComparable, heard: heard, chosenID: chosenID, targetMarkID: targetMarkID, targetHeardID: targetHeardID)
                            }
                            archiveFullButton(heard: heard, disabled: archiveDisabled, targetMarkID: targetMarkID, targetHeardID: targetHeardID)
                        }
                    }
                } else {
                    HStack(spacing: buttonRowSpacing) {
                        chooseSlot(heard: heard, isChoice: isChoice, hearingDiff: hearingDiff, targetMarkID: targetMarkID, targetHeardID: targetHeardID)
                        keepOriginalSlot(hasComparable: hasComparable, heard: heard, chosenID: chosenID, targetMarkID: targetMarkID, targetHeardID: targetHeardID)
                    }
                }
            }
            .padding(.horizontal, Self.horizontalPadding).padding(.vertical, 10)
        }
        .background(Color(Theme.panel))
    }

    @ViewBuilder
    private func chooseSlot(heard: Candidate?, isChoice: Bool, hearingDiff: Bool, targetMarkID: String, targetHeardID: String?) -> some View {
        if hearingDiff {
            Button {
                if let c = heard { model.listen(to: c, at: targetMarkID, removed: false) }
            } label: {
                Text("수정본 전체 듣기")
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(DecisionButtonStyle(primary: true))
            .help(String(localized: "빠진 소리가 아니라 완성된 수정본 소리를 듣고 선택하세요"))
        } else if isChoice {
            HStack(spacing: 6) {
                CheckGlyph().stroke(Color(Theme.ink), style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                    .frame(width: 11, height: 11)
                Text("선택됨")
                    .font(.system(size: Self.buttonFontSize, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .frame(maxWidth: .infinity)
            .frame(height: Self.buttonHeight)
            .accessibilityElement(children: .combine)
        } else {
            Button {
                guard Self.canCommit(targetMarkID: targetMarkID, targetCandidateID: targetHeardID,
                                     currentSelectedMarkID: model.selectedMarkID, currentHeardCandidateID: currentHeardCandidate()?.id),
                      !model.hearingRemoved,
                      let c = heard else { return }
                model.choose(c, for: targetMarkID)
            } label: {
                Text("이걸로 선택")
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(DecisionButtonStyle(primary: heard != nil))
            .disabled(heard == nil)
            .help(heard != nil ? String(localized: "이 수정본으로 선택") : String(localized: "수정본을 듣는 동안 그 수정본을 골라요"))
        }
    }

    private func keepOriginalSlot(hasComparable: Bool, heard: Candidate?, chosenID: String?, targetMarkID: String, targetHeardID: String?) -> some View {
        let keepTitle = String(localized: "mark.decision.keepOriginal", defaultValue: "원본 유지", comment: "Action button to keep the original audio without applying a fix")
        let isPrimary = hasComparable && heard == nil && chosenID == nil
        return Button {
            guard Self.canCommit(targetMarkID: targetMarkID, targetCandidateID: targetHeardID,
                                 currentSelectedMarkID: model.selectedMarkID, currentHeardCandidateID: currentHeardCandidate()?.id) else { return }
            model.choose(nil, for: targetMarkID)
        } label: {
            Text(keepTitle)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .buttonStyle(DecisionButtonStyle(primary: isPrimary))
        .disabled(chosenID == "original")
        .help(String(localized: "수정하지 않고 원본 유지"))
    }

    private func archiveIconButton(heard: Candidate?, disabled: Bool, targetMarkID: String, targetHeardID: String?) -> some View {
        Button {
            guard Self.canCommit(targetMarkID: targetMarkID, targetCandidateID: targetHeardID,
                                 currentSelectedMarkID: model.selectedMarkID, currentHeardCandidateID: currentHeardCandidate()?.id),
                  let c = heard else { return }
            model.archive([c])
        } label: {
            Image(systemName: "archivebox")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color(Theme.ink))
                .frame(width: Self.archiveIconSize, height: Self.buttonHeight)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(Theme.lane)))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color(Theme.edge), lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.4 : 1)
        .accessibilityLabel(String(localized: "보관"))
        .help("안 쓸 수정본을 접어 둬요. 번호와 숫자 키는 그대로예요")
    }

    private func archiveFullButton(heard: Candidate?, disabled: Bool, targetMarkID: String, targetHeardID: String?) -> some View {
        Button {
            guard Self.canCommit(targetMarkID: targetMarkID, targetCandidateID: targetHeardID,
                                 currentSelectedMarkID: model.selectedMarkID, currentHeardCandidateID: currentHeardCandidate()?.id),
                  let c = heard else { return }
            model.archive([c])
        } label: {
            Text("보관")
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(DecisionButtonStyle(primary: false))
        .disabled(disabled)
        .help("안 쓸 수정본을 접어 둬요. 번호와 숫자 키는 그대로예요")
    }
}

private struct DecisionButtonStyle: ButtonStyle {
    let primary: Bool
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        Dimmed(pressed: configuration.isPressed, pressedOpacity: 0.72) {
            configuration.label
                .font(.system(size: DecisionBar.buttonFontSize, weight: .semibold))
                .foregroundStyle(Color(primary ? Theme.primaryInk : Theme.ink))
                .padding(.horizontal, DecisionBar.buttonPadding)
                .frame(height: DecisionBar.buttonHeight)
                .background(shape.fill(Color(primary ? Theme.ink : Theme.lane)))
                .overlay { if !primary { shape.strokeBorder(Color(Theme.edge), lineWidth: 1) } }
                .contentShape(Rectangle())
        }
        .opacity(enabled ? 1 : 0.4)
    }
}
