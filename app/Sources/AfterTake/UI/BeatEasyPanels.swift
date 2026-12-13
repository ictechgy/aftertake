import AppKit
import SwiftUI

/// 쉽게 만들기, under the timeline: the selected section. Its 소리 세기 as three cards, its length a step shorter or
/// longer, 복제 and 구간 관리.
struct BeatSectionDock: View {
    @ObservedObject var beat: BeatModel
    let section: BeatSection
    /// A narrow window: the length buttons move up into the header row.
    let compact: Bool
    let cardHeight: CGFloat
    @State private var renaming = false
    @State private var newName = ""

    var body: some View {
        let d = beat.activeDoc
        let idx = d.sectionIndex(section.id) ?? 0
        let readOnly = beat.isPreviewingProposal
        let nowEnergy = beat.energy(of: section)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(section.name)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(Color(Theme.ink))
                    .lineLimit(1)
                Text("\(section.bars)마디, 약 \(BeatFmt.duration(beat.sectionSeconds(section)))")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(Theme.sub))
                    .monospacedDigit()
                    .lineLimit(1)
                Spacer(minLength: 8)
                if compact { lengthButtons(readOnly: readOnly) }
                Button("복제") { beat.duplicateSection(section.id) }
                    .buttonStyle(OutlineButtonStyle())
                    .disabled(readOnly)
                    .help(String(localized: "바로 뒤에 같은 구간을 하나 더 만들어요. 따로 고칠 수 있어요"))
                Menu {
                    Button("이름 바꾸기…") { newName = section.name; renaming = true }
                    Divider()
                    Button("앞으로 옮기기") { beat.moveSection(section.id, by: -1) }.disabled(idx == 0)
                    Button("뒤로 옮기기") { beat.moveSection(section.id, by: 1) }.disabled(idx == d.sections.count - 1)
                    Divider()
                    Button("삭제", role: .destructive) { beat.deleteSection(section.id) }.disabled(d.sections.count < 2)
                } label: {
                    Text("구간 관리").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .padding(.horizontal, 10).padding(.vertical, 4.5)
                .background(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).fill(Color(Theme.button)))
                .disabled(readOnly)
                .opacity(readOnly ? 0.5 : 1)
            }
            .padding(.horizontal, 14)
            .frame(height: 40)
            .overlay(alignment: .bottom) { Rectangle().fill(Color(Theme.line2)).frame(height: 1) }

            HStack(alignment: .top, spacing: 22) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        fieldLabel(String(localized: "소리 세기"))
                        if nowEnergy == nil {
                            Text("직접 고침").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                        }
                    }
                    HStack(spacing: 10) {
                        ForEach(BeatEnergy.allCases) { energy in
                            energyCard(energy, on: nowEnergy == energy)
                        }
                    }
                    .disabled(readOnly)
                    .opacity(readOnly ? 0.6 : 1)
                }
                if !compact {
                    VStack(alignment: .leading, spacing: 8) {
                        fieldLabel(String(localized: "길이"))
                        HStack(spacing: 10) {
                            Button("조금 짧게") { beat.nudgeSectionLength(longer: false) }
                                .buttonStyle(OutlineButtonStyle(tall: true))
                                .disabled(readOnly || section.bars <= 2)
                            Text("약 \(BeatFmt.duration(beat.sectionSeconds(section)))")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(Color(Theme.ink))
                                .monospacedDigit()
                                .frame(minWidth: 62, alignment: .center)
                            Button("조금 길게") { beat.nudgeSectionLength(longer: true) }
                                .buttonStyle(OutlineButtonStyle(tall: true))
                                .disabled(readOnly || section.bars >= BeatDocument.maxSectionBars)
                        }
                        Text(readOnly
                             ? String(localized: "위의 [적용하기]를 누르면 내 비트에 반영돼요")
                             : (beat.lastActionNote ?? String(localized: "카드를 누르면 바로 바뀌어 들려요")))
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color(Theme.sub))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: 250, alignment: .leading)
                            .padding(.top, 2)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 18).padding(.top, 12).padding(.bottom, 14)
        }
        .background(Color(Theme.panel))
        .overlay(alignment: .top) { Rectangle().fill(Color(Theme.hairline)).frame(height: 1) }
        .alert(String(localized: "구간 이름"), isPresented: $renaming) {
            TextField("", text: $newName)
            Button("바꾸기") { beat.renameSection(section.id, newName); renaming = false }
            Button("취소", role: .cancel) { renaming = false }
        }
    }

    private func fieldLabel(_ s: String) -> some View {
        Text(s).font(.system(size: 12, weight: .medium)).foregroundStyle(Color(Theme.sub)).lineLimit(1)
    }

    private func lengthButtons(readOnly: Bool) -> some View {
        HStack(spacing: 6) {
            Button("조금 짧게") { beat.nudgeSectionLength(longer: false) }
                .buttonStyle(OutlineButtonStyle())
                .disabled(readOnly || section.bars <= 2)
            Button("조금 길게") { beat.nudgeSectionLength(longer: true) }
                .buttonStyle(OutlineButtonStyle())
                .disabled(readOnly || section.bars >= BeatDocument.maxSectionBars)
        }
    }

    private func energyCard(_ energy: BeatEnergy, on: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return Button { beat.setEnergy(energy) } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(energy.label)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(Color(Theme.ink))
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    if on {
                        Text("선택됨").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Color(Theme.wave)).lineLimit(1)
                    }
                }
                Text(energy.hint)
                    .font(.system(size: 12))
                    .foregroundStyle(Color(Theme.sub))
                    .lineLimit(cardHeight >= 96 ? 2 : 1)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if cardHeight >= 96 {
                    BeatEnergyPicture(energy: energy, on: on)
                        .frame(height: min(34, cardHeight - 76))
                }
            }
            .padding(.horizontal, 13).padding(.vertical, 11)
            .frame(maxWidth: 206, alignment: .leading)
            .frame(height: cardHeight)
            .background(shape.fill(Color(on ? Theme.waveFill : Theme.lane)))
            .overlay(shape.strokeBorder(Color(on ? Theme.wave : Theme.hairline), lineWidth: on ? 2 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? [.isSelected] : [])
    }
}

/// A level of 소리 세기 as a picture: a few low blocks, more and taller, or a full row. A sign for the level, not a
/// reading of the section.
private struct BeatEnergyPicture: View {
    let energy: BeatEnergy
    let on: Bool

    private var bars: [CGFloat] {
        switch energy {
        case .quiet: [0.26, 0, 0, 0.26, 0, 0, 0.26, 0, 0.26, 0, 0, 0.26]
        case .normal: [0.6, 0.3, 0.6, 0, 0.6, 0.3, 0.6, 0.3, 0.6, 0, 0.6, 0.3]
        case .full: [1, 0.6, 0.78, 0.6, 1, 0.66, 0.86, 0.6, 1, 0.6, 0.78, 0.7]
        }
    }

    var body: some View {
        let heights = bars
        Canvas { ctx, size in
            let gap: CGFloat = 4
            let w = (size.width - gap * CGFloat(heights.count - 1)) / CGFloat(heights.count)
            for (i, f) in heights.enumerated() where f > 0 {
                let h = max(4, size.height * f)
                ctx.fill(Path(roundedRect: CGRect(x: CGFloat(i) * (w + gap), y: size.height - h, width: w, height: h), cornerRadius: 1.5),
                         with: .color(Color(on ? Theme.wave : Theme.faint)))
            }
        }
        .accessibilityHidden(true)
    }
}

/// 쉽게 만들기, at the right: the three steps. 느낌 고르기 (what was picked, and 고치기 to change it), 구간 세기
/// 다듬기 (the sections and their levels), 반주 파일 만들고 AI에게 요청. 되돌리기 at the foot.
struct BeatStepsPanel: View {
    @ObservedObject var model: AppModel
    @ObservedObject var beat: BeatModel
    @State private var editingFeel = false

    /// Picking a section (it loops) is already work on the sections, heard or not.
    private var step1Done: Bool { beat.hasPlayed || beat.hasEdited || beat.isCurrentExported || beat.looping }
    private var needsResave: Bool { beat.lastExport != nil && !beat.isCurrentExported }
    /// Where the work is: 1 until the beat was heard or changed or a section picked, 3 once a file was made, else 2.
    private var current: Int { !step1Done ? 1 : (beat.isCurrentExported || needsResave ? 3 : 2) }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("쉽게 만들기").font(.system(size: 14, weight: .bold)).foregroundStyle(Color(Theme.ink)).lineLimit(1)
                Spacer(minLength: 6)
                Text("3단계 중 \(current)단계").font(.system(size: 12.5)).foregroundStyle(Color(Theme.sub)).lineLimit(1)
            }
            .padding(.horizontal, 16)
            .frame(height: 40)
            .overlay(alignment: .bottom) { Rectangle().fill(Color(Theme.line2)).frame(height: 1) }

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    feelStep
                    divider
                    sectionsStep
                    divider
                    exportStep
                    divider
                    help
                }
            }
            BeatUndoBar(beat: beat)
        }
        .background(Color(Theme.panel))
        .overlay(alignment: .leading) { Rectangle().fill(Color(Theme.hairline)).frame(width: 1) }
    }

    private var divider: some View { Rectangle().fill(Color(Theme.line2)).frame(height: 1) }

    private func stepHeader(_ n: Int, _ title: String, done: Bool) -> some View {
        let active = current == n
        return HStack(spacing: 10) {
            ZStack {
                Circle().fill(Color(done ? Theme.fixed : (active ? Theme.ink : Theme.panel)))
                Circle().strokeBorder(Color(Theme.faint), lineWidth: 1.2).opacity(done || active ? 0 : 1)
                if done {
                    CheckGlyph()
                        .stroke(Color(Theme.primaryInk), style: StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round))
                        .frame(width: 9, height: 9)
                } else {
                    Text(verbatim: "\(n)")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Color(active ? Theme.primaryInk : Theme.sub))
                }
            }
            .frame(width: 20, height: 20)
            .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 13.5, weight: active ? .bold : .semibold))
                .foregroundStyle(Color(active || done ? Theme.ink : Theme.soft))
                .lineLimit(1)
            Spacer(minLength: 0)
        }
    }

    // MARK: 1 느낌 고르기

    private var feelSummary: String {
        var parts = [beat.currentVibe?.name ?? String(localized: "직접 고친 스타일")]
        let bpm = BeatFmt.tempo(beat.activeDoc.tempo)
        parts.append(beat.currentTempoStep.map { "\($0.label) \(bpm) BPM" } ?? "\(bpm) BPM")
        if let mood = beat.currentMood { parts.append(mood.name) }
        return parts.joined(separator: ", ")
    }

    private var feelStep: some View {
        let open = editingFeel || current == 1
        return VStack(alignment: .leading, spacing: 9) {
            stepHeader(1, String(localized: "느낌 고르기"), done: step1Done)
            HStack(alignment: .center, spacing: 8) {
                Text(feelSummary)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if current != 1 {
                    Button(editingFeel ? String(localized: "접기") : String(localized: "고치기")) { editingFeel.toggle() }
                        .buttonStyle(OutlineButtonStyle(on: editingFeel))
                        .fixedSize()
                }
            }
            .padding(.leading, 30)
            if open {
                VStack(alignment: .leading, spacing: 11) {
                    feelRow(String(localized: "스타일")) { styleControl }
                    feelRow(String(localized: "빠르기")) { tempoControl }
                    feelRow(String(localized: "분위기")) { moodControl }
                }
                .padding(.leading, 30).padding(.top, 3)
                .disabled(beat.isPreviewingProposal)
                .opacity(beat.isPreviewingProposal ? 0.65 : 1)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
    }

    private func feelRow<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 11.5, weight: .medium)).foregroundStyle(Color(Theme.sub))
            content()
        }
    }

    private var styleControl: some View {
        Menu {
            ForEach(BeatVibe.all) { v in
                Button(v.name) { beat.applyVibe(v, keepStructure: true) }
            }
            Divider()
            Button("소리 들어 보고 고르기…") { beat.openVibePicker() }
        } label: {
            Text(beat.currentVibe?.name ?? String(localized: "직접 고친 스타일"))
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Color(Theme.ink))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).fill(Color(Theme.button)))
    }

    private var tempoControl: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Segmented<BeatTempoStep?>(
                    items: BeatTempoStep.allCases.map { (Optional.some($0), $0.label) },
                    selection: Binding(get: { beat.currentTempoStep }, set: { if let s = $0 { beat.setTempoStep(s) } }),
                    compact: true
                )
                Text(verbatim: "\(BeatFmt.tempo(beat.activeDoc.tempo)) BPM")
                    .font(Theme.digits(12, weight: .medium))
                    .foregroundStyle(Color(Theme.sub))
                    .lineLimit(1)
            }
            Button("두드려 맞추기") { beat.tapTempo() }
                .buttonStyle(OutlineButtonStyle())
                .help(String(localized: "박자에 맞춰 여러 번 누르면 빠르기를 맞춰 줘요"))
        }
    }

    private var moodControl: some View {
        let nowMood = beat.currentMood
        let other = nowMood.flatMap { $0.primary ? nil : $0 }
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 6, alignment: .leading)], alignment: .leading, spacing: 6) {
            ForEach(BeatMood.all.filter(\.primary)) { m in
                let on = nowMood?.id == m.id
                Button { beat.setMood(m) } label: { moodChip(m.name, on: on) }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(on ? [.isSelected] : [])
            }
            Menu {
                ForEach(BeatMood.all.filter { !$0.primary }) { m in
                    Button(m.name) { beat.setMood(m) }
                }
            } label: {
                Text(other?.name ?? String(localized: "더 보기"))
                    .font(.system(size: 12, weight: other != nil ? .bold : .medium))
                    .foregroundStyle(Color(Theme.ink))
            }
            .menuStyle(.borderlessButton)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 6).frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(other != nil ? Theme.selected : Theme.button)))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color(Theme.ink).opacity(other != nil ? 1 : 0), lineWidth: 1.3))
        }
    }

    private func moodChip(_ name: String, on: Bool) -> some View {
        Text(name)
            .font(.system(size: 12, weight: on ? .bold : .medium))
            .foregroundStyle(Color(Theme.ink))
            .lineLimit(1)
            .frame(maxWidth: .infinity)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(on ? Theme.selected : Theme.button)))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color(Theme.ink).opacity(on ? 1 : 0), lineWidth: 1.3))
            .contentShape(Rectangle())
    }

    // MARK: 2 구간 세기 다듬기

    private var sectionsStep: some View {
        let d = beat.activeDoc
        return VStack(alignment: .leading, spacing: 8) {
            stepHeader(2, String(localized: "구간 세기 다듬기"), done: beat.isCurrentExported)
            VStack(spacing: 2) {
                ForEach(d.sections) { s in
                    let on = s.id == beat.selectedSectionID
                    let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
                    Button { beat.selectLooping(s.id) } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 7) {
                            Text(s.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(Color(Theme.ink)).lineLimit(1)
                            Text("\(s.bars)마디").font(.system(size: 12)).foregroundStyle(Color(Theme.sub)).lineLimit(1)
                            Spacer(minLength: 6)
                            Text(beat.energy(of: s)?.label ?? String(localized: "직접 고침"))
                                .font(.system(size: 12.5, weight: on ? .semibold : .regular))
                                .foregroundStyle(Color(on ? Theme.ink : Theme.soft))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 32)
                        .background(shape.fill(Color(Theme.waveFill)).opacity(on ? 1 : 0))
                        .overlay(shape.strokeBorder(Color(Theme.waveEdge), lineWidth: 1).opacity(on ? 1 : 0))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(on ? [.isSelected] : [])
                }
            }
            .padding(.leading, 24)
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
    }

    // MARK: 3 반주 파일 만들고 AI에게 요청

    private var exportStep: some View {
        VStack(alignment: .leading, spacing: 9) {
            stepHeader(3, String(localized: "반주 파일 만들고 AI에게 요청"), done: beat.isCurrentExported)
            if let url = beat.currentExportURL ?? beat.lastExport {
                HStack(spacing: 8) {
                    if beat.isCurrentExported {
                        Button("AI에 보낼 말 복사") { beat.copyAIPrompt() }
                            .buttonStyle(PrimaryButtonStyle())
                            .disabled(beat.isPreviewingProposal)
                            .help(beat.isPreviewingProposal
                                  ? String(localized: "AI 제안을 적용하거나 '내 비트'로 돌아간 뒤 복사할 수 있어요")
                                  : String(localized: "Suno에 붙여 넣을 안내 문구를 복사해요"))
                    } else {
                        Button("다시 만들고 복사") { beat.exportBase(thenCopyPrompt: true) }
                            .buttonStyle(OutlineButtonStyle(tall: true))
                            .disabled(beat.exporting || beat.exportingMIDI || beat.unreadable || beat.isPreviewingProposal)
                    }
                    Button("Finder에서 보기") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        .buttonStyle(TextButtonStyle(size: 12))
                }
                .padding(.leading, 30)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
    }

    // MARK: what to do next, and the AI

    private var help: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: beat.isCurrentExported ? "checkmark.circle.fill" : "lightbulb")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(beat.isCurrentExported ? Theme.fixed : Theme.sub))
                    .frame(width: 20)
                Text(guideMessage)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(Theme.ink))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button("AI와 같이 고치기 복사") { beat.copyAICollabPrompt() }
                    .buttonStyle(TextButtonStyle(size: 12))
                    .help(String(localized: "AI 채팅창에 붙여넣으면 지금 비트를 보고 수정안을 제안해 줘요"))
                if !model.hasSeenMCP {
                    Button("AI 연결 방법") { model.showSetupGuide = true }
                        .buttonStyle(TextButtonStyle(size: 12))
                        .help(String(localized: "Claude Code, Codex 같은 AI 도구를 AfterTake에 연결하는 방법을 봐요"))
                }
            }
            .padding(.leading, 28)
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
    }

    private var guideMessage: String {
        if needsResave {
            return String(localized: "저장한 뒤에 비트가 바뀌었어요. 오른쪽 위 [반주 파일 만들기]를 한 번 더 눌러 주세요.")
        }
        if beat.isCurrentExported {
            return String(localized: "반주 파일이 준비됐어요. 위 버튼으로 말을 복사해 AI 창에 붙여 넣으세요. (Suno로 노래를 만들 땐 크레딧이 들며, AI가 먼저 확인해요)")
        }
        if beat.hasEdited {
            return String(localized: "구간을 더 넣으려면 [구간 추가], 다 됐으면 오른쪽 위 [반주 파일 만들기]를 눌러 주세요.")
        }
        if beat.hasPlayed {
            return String(localized: "구간을 눌러 고르고, 소리 세기 줄을 끌거나 아래 카드에서 세기를 바꿔 보세요.")
        }
        return String(localized: "먼저 재생 버튼(Space)을 눌러 기본 비트를 들어 보세요.")
    }
}
