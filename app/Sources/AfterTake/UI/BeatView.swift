import AppKit
import SwiftUI

/// 비트 화면 (2026-11-25): in a beat project it takes the place of the song's timeline. Sections across the top,
/// the selected section's drum grid, chords, keys and bass below, and what to do with the beat on the right.
struct BeatView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var beat: BeatModel
    @Environment(\.undoManager) private var undoManager
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            BeatTopBar(beat: beat, clock: beat.clock)
            Rectangle().fill(Color(Theme.line)).frame(height: 1)
            SectionStrip(beat: beat, clock: beat.clock)
            Rectangle().fill(Color(Theme.line)).frame(height: 1)
            HStack(spacing: 0) {
                ScrollView([.vertical]) {
                    if let s = beat.selected {
                        SectionEditor(beat: beat, section: s)
                            .padding(18)
                    }
                }
                .frame(minWidth: 560)
                .overlay(alignment: .bottomLeading) {
                    VStack(alignment: .leading, spacing: 0) {
                        Toast(text: model.status)   // app-level news (a new beat that couldn't be made)
                        Toast(text: beat.status)
                    }
                }
                Rectangle().fill(Color(Theme.line)).frame(width: 1)
                BeatSidePanel(beat: beat)
                    .frame(width: 320)
            }
        }
        .frame(minWidth: 960, minHeight: 540)
        .background(Color(Theme.bg))
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(.space) { beat.togglePlay(); return .handled }
        .onKeyPress(.home) { beat.goToStart(); return .handled }
        .onKeyPress(characters: CharacterSet(charactersIn: "lL")) { _ in beat.toggleLoop(); return .handled }
        .onAppear { beat.undoManager = undoManager; focused = true }
        .onChange(of: beat.keysBack) { _, _ in
            NSApp.keyWindow?.makeFirstResponder(nil)   // out of a text field first, then back to the screen
            focused = true
        }
    }
}

// MARK: top bar

private struct BeatTopBar: View {
    @ObservedObject var beat: BeatModel
    @ObservedObject var clock: BeatClock
    @State private var tempoText = ""

    var body: some View {
        HStack(spacing: 12) {
            Text(beat.title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color(Theme.ink))
                .lineLimit(1)
                .frame(minWidth: 40, maxWidth: 180, alignment: .leading)
                .layoutPriority(-1)
            IconButton(symbol: "backward.end.fill", help: String(localized: "처음으로 (Home)")) { beat.goToStart() }
                .padding(.trailing, -6)
            Button { beat.togglePlay() } label: {
                PlayGlyph(playing: beat.playing)
                    .fill(Color(Theme.bg))
                    .frame(width: 13, height: 13)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(Color(Theme.ink)))
            }
            .buttonStyle(.plain)
            .help(beat.playing ? String(localized: "일시정지 (Space)") : String(localized: "재생 (Space)"))
            .accessibilityLabel(beat.playing ? String(localized: "일시정지") : String(localized: "재생"))
            Text(verbatim: "\(clock.bar + 1).\(clock.step / 4 + 1)")
                .font(.system(size: 14, design: .monospaced))
                .foregroundStyle(Color(Theme.ink))
                .frame(width: 52, alignment: .leading)
                .help(String(localized: "마디.박"))

            HStack(spacing: 4) {
                Text("템포").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                Button { beat.setTempo(beat.doc.tempo - 1) } label: { Image(systemName: "minus").font(.system(size: 10, weight: .semibold)) }
                    .buttonStyle(.plain).help(String(localized: "템포 1 내리기"))
                TextField("", text: $tempoText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 48)
                    .multilineTextAlignment(.center)
                    .onSubmit {
                        if let v = Double(tempoText) { beat.setTempo(v) }
                        tempoText = Self.fmt(beat.doc.tempo)
                        beat.giveKeysBack()
                    }
                Button { beat.setTempo(beat.doc.tempo + 1) } label: { Image(systemName: "plus").font(.system(size: 10, weight: .semibold)) }
                    .buttonStyle(.plain).help(String(localized: "템포 1 올리기"))
                Text(verbatim: "BPM").font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
            }
            .onAppear { tempoText = Self.fmt(beat.doc.tempo) }
            .onChange(of: beat.doc.tempo) { _, t in tempoText = Self.fmt(t) }

            HStack(spacing: 6) {
                Text("스윙").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                Segmented(items: [(0.5, String(localized: "곧게")), (0.57, String(localized: "약간")), (0.64, String(localized: "많이"))],
                          selection: Binding(get: { Self.swingPreset(beat.doc.swing) }, set: { beat.setSwing($0) }), compact: true)
            }

            HStack(spacing: 6) {
                Text("키").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                Menu {
                    ForEach(0..<12, id: \.self) { r in
                        Button(Chord.noteName(r, flats: BeatKey(root: r, mode: beat.doc.key.mode).prefersFlats)) {
                            beat.setKey(root: r, minor: beat.doc.key.isMinor)
                        }
                    }
                } label: {
                    Text(verbatim: Chord.noteName(beat.doc.key.root, flats: beat.doc.key.prefersFlats))
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(String(localized: "키를 바꾸면 코드도 같이 옮겨져요"))
                Segmented(items: [(false, String(localized: "장조")), (true, String(localized: "단조"))],
                          selection: Binding(get: { beat.doc.key.isMinor }, set: { beat.setKey(root: beat.doc.key.root, minor: $0) }),
                          compact: true)
            }

            Spacer(minLength: 8)

            Button { beat.toggleLoop() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "repeat").font(.system(size: 11, weight: .semibold))
                    Text("구간 반복")
                    KeyCap(key: "L", color: beat.looping ? Color(Theme.bg) : Color(Theme.sub))
                }
            }
            .buttonStyle(LoopButtonStyle(on: beat.looping))
            .help(String(localized: "고른 구간만 되풀이해서 들어요 (L)"))
        }
        .padding(.horizontal, 16)
        .frame(height: 56)
    }

    static func fmt(_ t: Double) -> String { t == t.rounded() ? String(Int(t)) : String(format: "%.1f", t) }

    static func swingPreset(_ s: Double) -> Double { [0.5, 0.57, 0.64].min { abs($0 - s) < abs($1 - s) }! }
}

/// The loop toggle: filled dark blue while on, as the song screen's ↻ 구간 반복.
private struct LoopButtonStyle: ButtonStyle {
    var on: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(Color(on ? Theme.bg : Theme.ink))
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(on ? Color(Theme.loop) : Color.clear))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color(on ? Theme.loop : Theme.edge), lineWidth: 1))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

// MARK: sections

private struct SectionStrip: View {
    @ObservedObject var beat: BeatModel
    @ObservedObject var clock: BeatClock
    @State private var renaming: String?
    @State private var newName = ""

    var body: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(beat.doc.sections) { s in chip(s) }
                }
                .padding(.vertical, 10)
            }
            Menu {
                ForEach(BeatDocument.sectionNames, id: \.self) { n in Button(n) { beat.addSection(n) } }
            } label: {
                Label("구간 추가", systemImage: "plus").font(.system(size: 12.5))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.horizontal, 16)
        .alert(String(localized: "구간 이름"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("", text: $newName)
            Button("바꾸기") { if let id = renaming { beat.renameSection(id, newName) }; renaming = nil }
            Button("취소", role: .cancel) { renaming = nil }
        }
    }

    private func chip(_ s: BeatSection) -> some View {
        let on = s.id == beat.selectedSectionID
        let i = beat.doc.sectionIndex(s.id) ?? 0
        let start = beat.doc.startBar(of: i)
        let here = beat.playing && clock.bar >= start && clock.bar < start + s.bars
        return HStack(spacing: 6) {
            if here { Circle().fill(Color(Theme.loop)).frame(width: 6, height: 6) }
            Text(s.name).font(.system(size: 12.5, weight: on ? .semibold : .regular))
            Text("\(s.bars)마디").font(.system(size: 11)).foregroundStyle(Color(on ? Theme.ink : Theme.sub))
        }
        .padding(.horizontal, 11).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7).fill(on ? Color(Theme.groove) : Color.clear))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color(on ? Theme.ink : Theme.edge), lineWidth: on ? 1.2 : 1))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { beat.jump(toSection: s.id); if !beat.playing { beat.togglePlay() } }
        .onTapGesture { beat.select(s.id) }
        .help(String(localized: "누르면 이 구간을 고치고, 두 번 누르면 여기서부터 들어요"))
        .contextMenu {
            Button("이름 바꾸기…") { newName = s.name; renaming = s.id }
            Button("복제") { beat.duplicateSection(s.id) }
            Divider()
            Button("왼쪽으로") { beat.moveSection(s.id, by: -1) }.disabled(i == 0)
            Button("오른쪽으로") { beat.moveSection(s.id, by: 1) }.disabled(i == beat.doc.sections.count - 1)
            Divider()
            Button("삭제", role: .destructive) { beat.deleteSection(s.id) }.disabled(beat.doc.sections.count < 2)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }
}

// MARK: the selected section

private struct SectionEditor: View {
    @ObservedObject var beat: BeatModel
    let section: BeatSection

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                Text(section.name).font(.system(size: 17, weight: .semibold))
                Stepper(value: Binding(get: { section.bars }, set: { beat.setSectionBars($0) }), in: 1...BeatDocument.maxSectionBars) {
                    Text("\(section.bars)마디").font(.system(size: 12.5)).foregroundStyle(Color(Theme.ink))
                }
                .fixedSize()
                HStack(spacing: 6) {
                    Text("드럼 패턴").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                    Segmented(items: [(1, String(localized: "1마디")), (2, String(localized: "2마디")), (4, String(localized: "4마디"))],
                              selection: Binding(get: { section.pattern.bars }, set: { beat.setPatternBars($0) }), compact: true)
                        .help(String(localized: "이 길이의 드럼이 구간 끝까지 되풀이돼요"))
                }
                Spacer()
                Button("복제") { beat.duplicateSection(section.id) }.buttonStyle(TextButtonStyle(size: 12))
                    .help(String(localized: "바로 뒤에 같은 구간을 하나 더 만들어요. 따로 고칠 수 있어요"))
            }

            DrumGrid(beat: beat, clock: beat.clock, section: section)

            ChordLane(beat: beat, section: section)

            PartLane(beat: beat, section: section, row: "keys", name: String(localized: "건반"),
                     items: [("hold", String(localized: "길게")), ("comp", String(localized: "리듬")),
                             ("stabs", String(localized: "짧게")), ("half", String(localized: "반 마디"))],
                     value: beat.doc.keys.rhythm, gain: beat.doc.keys.gain_db) { beat.setKeysRhythm($0) }
            PartLane(beat: beat, section: section, row: "bass", name: String(localized: "베이스"),
                     items: [("kick", String(localized: "킥 따라")), ("root", String(localized: "마디마다")),
                             ("half", String(localized: "반 마디")), ("eighth", String(localized: "8분"))],
                     value: beat.doc.bass.rhythm, gain: beat.doc.bass.gain_db) { beat.setBassRhythm($0) }
        }
    }
}

/// Solo (heard alone while listening) and 이 구간에서 빼기 for a row.
private struct RowButtons: View {
    @ObservedObject var beat: BeatModel
    let section: BeatSection
    let row: String
    var body: some View {
        let soloed = beat.solo.contains(row), muted = section.mute.contains(row)
        HStack(spacing: 2) {
            Button { beat.toggleSolo(row) } label: {
                Image(systemName: "headphones").font(.system(size: 11))
                    .foregroundStyle(Color(soloed ? Theme.loop : Theme.sub))
                    .frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "솔로: 들을 때 이 줄만 (저장하는 비트에는 영향 없음)"))
            Button { beat.toggleMute(row) } label: {
                Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2").font(.system(size: 11))
                    .foregroundStyle(Color(muted ? Theme.accentText : Theme.sub))
                    .frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(muted ? String(localized: "이 구간에서 다시 넣기") : String(localized: "이 구간에서 빼기"))
        }
    }
}

// MARK: drum grid

private struct DrumGrid: View {
    @ObservedObject var beat: BeatModel
    @ObservedObject var clock: BeatClock
    let section: BeatSection

    static let cellW: CGFloat = 20, cellH: CGFloat = 26, gap: CGFloat = 2, barGap: CGFloat = 8, header: CGFloat = 176

    enum Drag { case undecided, velocity(Double), paint(Bool) }
    @State private var drag: Drag?
    @State private var dragRow = 0
    @State private var dragGesture: Int?
    /// The last step a paint drag reached: a fast drag skips cells between two events, so the span is painted.
    @State private var lastStep: Int?

    var body: some View {
        let steps = section.pattern.bars * 16
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: Self.gap) {
                    ForEach(beat.doc.tracks) { t in rowHeader(t).frame(height: Self.cellH) }
                }
                .frame(width: Self.header, alignment: .leading)
                ScrollView(.horizontal, showsIndicators: true) {
                    ZStack(alignment: .topLeading) {
                        Canvas { ctx, _ in draw(ctx, steps: steps) }
                            .frame(width: Self.width(steps), height: Self.height(beat.doc.tracks.count))
                            .gesture(dragGestureRecognizer(steps: steps))
                        PlayheadColumn(beat: beat, clock: clock, section: section, rows: beat.doc.tracks.count)
                    }
                    .padding(.bottom, 8)
                }
            }
        }
        .accessibilityLabel(String(localized: "드럼 칸"))
    }

    private func rowHeader(_ t: BeatTrack) -> some View {
        let muted = section.mute.contains(t.id)
        return HStack(spacing: 4) {
            RowButtons(beat: beat, section: section, row: t.id)
            Button { beat.audition(t) } label: {
                Text(t.name).font(.system(size: 12.5)).foregroundStyle(Color(muted ? Theme.sub : Theme.ink))
                    .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "눌러서 소리 듣기"))
            Menu {
                ForEach(BeatVoices.drumSounds, id: \.id) { s in
                    Button(BeatVoices.drumName(s.id)) { beat.setTrackSound(t.id, s.id) }
                }
            } label: {
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(String(localized: "이 줄의 소리 바꾸기"))
        }
        .padding(.trailing, 8)
    }

    static func x(_ step: Int) -> CGFloat { CGFloat(step) * (cellW + gap) + CGFloat(step / 16) * barGap }
    static func width(_ steps: Int) -> CGFloat { x(steps) - gap - (steps % 16 == 0 ? barGap : 0) }
    static func height(_ rows: Int) -> CGFloat { CGFloat(rows) * (cellH + gap) - gap }

    private func cell(at p: CGPoint, steps: Int) -> (row: Int, step: Int)? {
        let row = Int(p.y / (Self.cellH + Self.gap))
        guard row >= 0, row < beat.doc.tracks.count else { return nil }
        for s in 0..<steps where p.x >= Self.x(s) && p.x < Self.x(s) + Self.cellW + Self.gap { return (row, s) }
        return nil
    }

    private func draw(_ ctx: GraphicsContext, steps: Int) {
        for (r, t) in beat.doc.tracks.enumerated() {
            let muted = section.mute.contains(t.id)
            let y = CGFloat(r) * (Self.cellH + Self.gap)
            for s in 0..<steps {
                let rect = CGRect(x: Self.x(s), y: y, width: Self.cellW, height: Self.cellH)
                let path = Path(roundedRect: rect, cornerRadius: 4)
                ctx.fill(path, with: .color(Color(s % 4 == 0 ? Theme.groove : Theme.line).opacity(muted ? 0.5 : 1)))
                if let h = section.pattern.hit(t.id, s) {
                    // a hit fills its cell from the bottom as high as it is strong (a soft ghost note is short)
                    let fill = rect.height * CGFloat(0.3 + 0.7 * h.vel)
                    let bar = CGRect(x: rect.minX, y: rect.maxY - fill, width: rect.width, height: fill)
                    ctx.fill(Path(roundedRect: bar, cornerRadius: 4), with: .color(Color(Theme.ink).opacity(muted ? 0.3 : 0.85)))
                }
            }
        }
    }

    private func dragGestureRecognizer(steps: Int) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                if drag == nil {
                    guard let c = cell(at: v.startLocation, steps: steps) else { return }
                    let track = beat.doc.tracks[c.row].id
                    dragRow = c.row
                    dragGesture = beat.beginGesture()
                    lastStep = c.step
                    if section.pattern.hit(track, c.step) != nil {
                        drag = .undecided
                    } else {
                        drag = .paint(true)
                        beat.toggleStep(track, c.step, gesture: dragGesture, on: true)
                    }
                }
                let track = beat.doc.tracks[dragRow].id
                switch drag {
                case .undecided:
                    let dx = v.translation.width, dy = v.translation.height
                    if abs(dy) > 4, abs(dy) > abs(dx), let c = cell(at: v.startLocation, steps: steps),
                       let h = section.pattern.hit(track, c.step) {
                        drag = .velocity(h.vel)
                        beat.setVelocity(track, c.step, min(1, max(0.05, h.vel - Double(dy) / 90)), gesture: dragGesture)
                    } else if abs(dx) > 4, let c = cell(at: v.startLocation, steps: steps) {
                        drag = .paint(false)
                        beat.toggleStep(track, c.step, gesture: dragGesture, on: false)
                    }
                case .velocity(let start):
                    if let c = cell(at: v.startLocation, steps: steps) {
                        beat.setVelocity(track, c.step, min(1, max(0.05, start - Double(v.translation.height) / 90)), gesture: dragGesture)
                    }
                case .paint(let on):
                    let x = min(max(v.location.x, 0), Self.width(steps) - 1)
                    let p = CGPoint(x: x, y: CGFloat(dragRow) * (Self.cellH + Self.gap) + Self.cellH / 2)
                    if let c = cell(at: p, steps: steps) {
                        let from = lastStep ?? c.step
                        for st in min(from, c.step)...max(from, c.step) {
                            beat.toggleStep(track, st, gesture: dragGesture, on: on)
                        }
                        lastStep = c.step
                    }
                case nil: break
                }
            }
            .onEnded { v in
                if case .undecided = drag, let c = cell(at: v.startLocation, steps: steps) {
                    beat.toggleStep(beat.doc.tracks[dragRow].id, c.step, gesture: dragGesture, on: false)   // a click on a hit
                }
                drag = nil
                dragGesture = nil
                lastStep = nil
                beat.endGesture()
                beat.giveKeysBack()
            }
    }
}

/// The step being heard, drawn over the grid (its own view, so the grid doesn't redraw 60 times a second).
private struct PlayheadColumn: View {
    @ObservedObject var beat: BeatModel
    @ObservedObject var clock: BeatClock
    let section: BeatSection
    let rows: Int

    var body: some View {
        let i = beat.doc.sectionIndex(section.id) ?? 0
        let start = beat.doc.startBar(of: i)
        if beat.playing, clock.bar >= start, clock.bar < start + section.bars {
            let step = ((clock.bar - start) % max(1, section.pattern.bars)) * 16 + clock.step
            RoundedRectangle(cornerRadius: 4)
                .stroke(Color(Theme.loop), lineWidth: 2)
                .frame(width: DrumGrid.cellW + 2, height: DrumGrid.height(rows) + 4)
                .offset(x: DrumGrid.x(step) - 1, y: -2)
                .allowsHitTesting(false)
        }
    }
}

// MARK: chords

private struct ChordLane: View {
    @ObservedObject var beat: BeatModel
    let section: BeatSection
    @State private var picking: Int?

    var body: some View {
        HStack(alignment: .center, spacing: 0) {
            HStack(spacing: 4) {
                RowButtons(beat: beat, section: section, row: "keys").hidden().frame(width: 48)
                Text("코드").font(.system(size: 12.5)).foregroundStyle(Color(Theme.ink))
            }
            .frame(width: DrumGrid.header, alignment: .leading)
            HStack(spacing: 6) {
                ForEach(Array(section.chords.enumerated()), id: \.offset) { slot, sym in
                    Button { picking = slot } label: {
                        Text(verbatim: label(sym))
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color(sym == nil ? Theme.sub : Theme.ink))
                            .frame(minWidth: 64).padding(.vertical, 7)
                            .background(RoundedRectangle(cornerRadius: 7).fill(Color(Theme.panel)))
                            .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color(Theme.edge), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "\(slot + 1)번째 마디의 코드"))
                    .popover(isPresented: Binding(get: { picking == slot }, set: { if !$0 { picking = nil } })) {
                        ChordPicker(key: beat.doc.key, current: sym) { beat.setChord(slot, $0); picking = nil }
                    }
                }
                Stepper(value: Binding(get: { section.chords.count }, set: { beat.setChordCycle($0) }), in: 1...8) {
                    Text("\(section.chords.count)마디마다 되풀이").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                }
                .fixedSize()
                .padding(.leading, 8)
            }
        }
    }

    private func label(_ sym: String?) -> String {
        guard let sym else { return "—" }
        if sym == Chord.noChord { return sym }
        return Chord(sym)?.symbol(flats: beat.doc.key.prefersFlats) ?? sym
    }
}

private struct ChordPicker: View {
    let key: BeatKey
    let current: String?
    let pick: (String?) -> Void
    @State private var otherRoot = 0
    @State private var otherQuality = "maj7"

    var body: some View {
        let rows = Chord.diatonic(key)
        let numerals = key.isMinor ? ["i", "ii°", "III", "iv", "v", "VI", "VII"] : ["I", "ii", "iii", "IV", "V", "vi", "vii°"]
        VStack(alignment: .leading, spacing: 12) {
            Text("이 키의 코드").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color(Theme.sub))
            HStack(alignment: .top, spacing: 6) {
                ForEach(0..<rows.count, id: \.self) { d in
                    VStack(spacing: 4) {
                        Text(verbatim: numerals[d]).font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
                        ForEach(rows[d], id: \.quality) { c in
                            let sym = c.symbol(flats: key.prefersFlats)
                            Button { pick(sym) } label: {
                                Text(verbatim: sym).font(.system(size: 12, weight: .medium))
                                    .frame(width: 62).padding(.vertical, 4)
                                    .background(RoundedRectangle(cornerRadius: 5).fill(Color(isCurrent(c) ? Theme.groove : Theme.panel)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            Divider()
            HStack(spacing: 8) {
                Text("다른 코드").font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                Picker("", selection: $otherRoot) {
                    ForEach(0..<12, id: \.self) { Text(verbatim: Chord.noteName($0, flats: key.prefersFlats)).tag($0) }
                }
                .labelsHidden().frame(width: 64)
                Picker("", selection: $otherQuality) {
                    ForEach(Chord.qualities.map(\.0), id: \.self) { Text(verbatim: $0.isEmpty ? "maj" : $0).tag($0) }
                }
                .labelsHidden().frame(width: 80)
                Button("넣기") { pick(Chord(root: otherRoot, quality: otherQuality).symbol(flats: key.prefersFlats)) }
                    .buttonStyle(OutlineButtonStyle())
            }
            HStack(spacing: 14) {
                Button("앞 코드 그대로") { pick(nil) }.buttonStyle(TextButtonStyle(size: 12))
                    .help(String(localized: "이 마디는 앞 마디의 코드를 이어서 쳐요"))
                Button("쉬기 (N.C.)") { pick(Chord.noChord) }.buttonStyle(TextButtonStyle(size: 12))
                    .help(String(localized: "이 마디는 건반과 베이스가 쉬어요"))
            }
        }
        .padding(16)
        .onAppear {
            if let s = current, let c = Chord(s) { otherRoot = c.root; otherQuality = c.quality } else { otherRoot = key.root }
        }
    }

    private func isCurrent(_ c: Chord) -> Bool { current.flatMap(Chord.init) == c }
}

// MARK: keys and bass

private struct PartLane: View {
    @ObservedObject var beat: BeatModel
    let section: BeatSection
    let row: String
    let name: String
    let items: [(String, String)]
    let value: String
    let gain: Double
    let set: (String) -> Void
    @State private var gesture: Int?

    var body: some View {
        let muted = section.mute.contains(row)
        HStack(spacing: 0) {
            HStack(spacing: 4) {
                RowButtons(beat: beat, section: section, row: row)
                Text(name).font(.system(size: 12.5)).foregroundStyle(Color(muted ? Theme.sub : Theme.ink))
            }
            .frame(width: DrumGrid.header, alignment: .leading)
            Segmented(items: items, selection: Binding(get: { value }, set: { set($0) }), compact: true)
                .opacity(muted ? 0.5 : 1)
            HStack(spacing: 6) {
                Text("음량").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
                Slider(value: Binding(get: { gain }, set: { v in
                    if gesture == nil { gesture = beat.beginGesture() }
                    beat.setGain(row, (v * 2).rounded() / 2, gesture: gesture)
                }), in: -12...6) { editing in if !editing { gesture = nil; beat.endGesture() } }
                    .frame(width: 110)
                Text(verbatim: String(format: "%+.1f dB", gain)).font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Color(Theme.sub)).frame(width: 58, alignment: .leading)
            }
            .padding(.leading, 16)
        }
    }
}

// MARK: side panel

private struct BeatSidePanel: View {
    @ObservedObject var beat: BeatModel

    var body: some View {
        let seconds = Double(beat.doc.totalBars * 16) * BeatScheduler.stepFrames(tempo: beat.doc.tempo) / BeatMixer.sampleRate
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("비트").font(.system(size: 15, weight: .semibold))
                VStack(alignment: .leading, spacing: 4) {
                    info(String(localized: "길이"), String(localized: "\(beat.doc.totalBars)마디 · \(Fmt.time(seconds))"))
                    info(String(localized: "템포"), "\(BeatTopBarFormat.tempo(beat.doc.tempo)) BPM")
                    info(String(localized: "키"), beat.doc.key.isMinor
                         ? String(localized: "\(Chord.noteName(beat.doc.key.root, flats: beat.doc.key.prefersFlats)) 단조")
                         : String(localized: "\(Chord.noteName(beat.doc.key.root, flats: beat.doc.key.prefersFlats)) 장조"))
                }
                Toggle(isOn: Binding(get: { beat.doc.humanize }, set: { beat.setHumanize($0) })) {
                    Text("사람 손맛").font(.system(size: 12.5))
                }
                .toggleStyle(.checkbox)
                .help(String(localized: "칸마다 몇 ms씩 앞뒤로, 세기도 조금씩 달라요. 다시 들어도 같아요"))

                Rectangle().fill(Color(Theme.line)).frame(height: 1)

                Text("이 비트로 곡 뽑기").font(.system(size: 13.5, weight: .semibold))
                Text("비트 파일을 저장한 뒤 Claude에게 \"이 비트로 곡 뽑아 줘\"라고 말해 주세요. Suno가 이 비트를 바탕으로 노래를 만들어요.")
                    .font(.system(size: 12)).foregroundStyle(Color(Theme.sub))
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 6) {
                    route(String(localized: "커버"), String(localized: "이 스타일로 다시 연주해요. 템포와 구성은 남고 소리는 새로 나와요."))
                    route(String(localized: "연장"), String(localized: "고른 구간까지는 이 비트 그대로, 그 뒤를 이어 불러요."))
                    route(String(localized: "악기 추가"), String(localized: "이 비트를 그대로 깔고 목소리와 악기를 얹어요."))
                }
                Button(beat.exporting ? String(localized: "만드는 중…") : String(localized: "비트 파일 저장")) { beat.exportBase() }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(beat.exporting || beat.unreadable)
                if let url = beat.lastExport {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: url.lastPathComponent).font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Color(Theme.sub)).lineLimit(1).truncationMode(.middle)
                        Button("Finder에서 보기") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                            .buttonStyle(TextButtonStyle(size: 12))
                    }
                }
            }
            .padding(18)
        }
        .background(Color(Theme.panel))
    }

    private func info(_ k: String, _ v: String) -> some View {
        HStack(spacing: 8) {
            Text(k).font(.system(size: 12)).foregroundStyle(Color(Theme.sub)).frame(width: 34, alignment: .leading)
            Text(v).font(.system(size: 12.5)).foregroundStyle(Color(Theme.ink))
        }
    }

    private func route(_ name: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(name).font(.system(size: 12, weight: .semibold))
            Text(text).font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub)).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private enum BeatTopBarFormat {
    static func tempo(_ t: Double) -> String { t == t.rounded() ? String(Int(t)) : String(format: "%.1f", t) }
}
