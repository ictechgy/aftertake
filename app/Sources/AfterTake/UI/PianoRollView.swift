import AppKit
import SwiftUI

enum BeatColors {
    static func color(for trackID: String, in doc: BeatDocument) -> NSColor {
        if trackID == "keys" { return Theme.wave }
        if trackID == "bass" { return Theme.candidate }
        let name = doc.instrument(trackID)?.color ?? "indigo"
        return named(name)
    }

    static func named(_ name: String) -> NSColor {
        switch name {
        case "amber": return Theme.caution
        case "emerald": return Theme.candidate
        case "rose": return Self.dyn(0xC2405A, 0xFF7A8E)
        case "cyan": return Self.dyn(0x1B86A8, 0x55C3DA)
        case "violet": return Theme.kind(.melody)
        default: return Theme.loop
        }
    }

    private static func dyn(_ light: UInt32, _ dark: UInt32) -> NSColor {
        NSColor(name: nil) { ap in
            let hex = ap.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
    }
}

struct PianoRollView: View {
    @ObservedObject var beat: BeatModel

    enum DragMode {
        case move(anchorID: String, anchorOrigPitch: Int, anchorOrigStep: Double, allOrig: [String: (pitch: Int, step: Double)])
        case resize(noteID: String, origLen: Double)
        case draw(noteID: String, startStep: Double)
        case marquee(start: CGPoint)
    }

    private struct GridChoice: Identifiable {
        let id: String
        let label: String
        let steps: Double   // 0 = free
    }

    private static let grids: [GridChoice] = [
        GridChoice(id: "4", label: "1/4", steps: 4.0),
        GridChoice(id: "2", label: "1/8", steps: 2.0),
        GridChoice(id: "1", label: "1/16", steps: 1.0),
        GridChoice(id: "t", label: String(localized: "셋잇단"), steps: 2.0 / 3.0),
        GridChoice(id: "0.5", label: "1/32", steps: 0.5),
        GridChoice(id: "0", label: String(localized: "자유"), steps: 0.0),
    ]

    @State private var gridSteps: Double = 1.0
    @State private var showScale = true
    @State private var scaleLock = false
    @State private var stepW: CGFloat = 18.0
    @State private var rowH: CGFloat = 14.0
    @State private var lastLen: Double = 2.0
    @State private var selectedIDs: Set<String> = []
    @State private var dragMode: DragMode?
    @State private var suppressDrag = false
    @State private var marqueeRect: CGRect?
    @State private var dragGesture: Int?
    @State private var velGesture: Int?
    @State private var renamingClip = false
    @State private var renameText = ""

    private let keyW: CGFloat = 52
    private let rulerH: CGFloat = 22
    private let velH: CGFloat = 62

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let clip = beat.selectedClip {
                editor(for: clip)
            } else {
                emptyState
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
        .onChange(of: beat.selectedClipID) { _, _ in
            selectedIDs = []
            dragMode = nil
            marqueeRect = nil
        }
    }

    // MARK: empty state

    private var emptyState: some View {
        let doc = beat.activeDoc
        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("피아노 롤 (멜로디 · 코드 편집기)").font(.system(size: 16, weight: .semibold))
                Text("악기 트랙에 클립을 만들거나, 기존 건반·베이스 코드를 피아노 롤로 펼쳐 음표 하나씩 직접 그릴 수 있어요.")
                    .font(.system(size: 12.5)).foregroundStyle(Color(Theme.sub))
            }
            HStack(spacing: 10) {
                Button {
                    beat.addInstrumentTrack(sound: "lead", createStarterClip: true)
                } label: {
                    Label("멜로디 트랙 & 클립 만들기", systemImage: "plus")
                }
                .buttonStyle(PrimaryButtonStyle())

                if let sec = beat.selected {
                    Button("'\(sec.name)' 건반 코드를 피아노 롤로 풀기") {
                        beat.convertChordsToMidiClip(part: "keys", sectionID: sec.id)
                    }
                    .buttonStyle(OutlineButtonStyle())
                    Button("'\(sec.name)' 베이스를 피아노 롤로 풀기") {
                        beat.convertChordsToMidiClip(part: "bass", sectionID: sec.id)
                    }
                    .buttonStyle(OutlineButtonStyle())
                }
            }
            .disabled(beat.isPreviewingProposal)

            if !doc.effectiveClips.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("열려 있는 클립").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color(Theme.sub))
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 180, maximum: 260), spacing: 8)], alignment: .leading, spacing: 8) {
                        ForEach(doc.effectiveClips) { clip in
                            Button { beat.selectedClipID = clip.id } label: {
                                HStack(spacing: 8) {
                                    Circle().fill(Color(BeatColors.color(for: clip.track_id, in: doc))).frame(width: 8, height: 8)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(clip.name.isEmpty ? beat.trackName(for: clip.track_id) : clip.name)
                                            .font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                                        Text("\(clip.start_bar + 1)–\(clip.start_bar + clip.bars)마디 · 음표 \(clip.notes.count)개")
                                            .font(.system(size: 10.5)).foregroundStyle(Color(Theme.sub))
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(9)
                                .studioTile(on: false, radius: 8)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .studioCard()
    }

    // MARK: editor

    private func editor(for clip: MidiClip) -> some View {
        let doc = beat.activeDoc
        let displayBars = clip.effectiveLoopBars
        let totalSteps = displayBars * 16
        let minPitch = min(36, (clip.notes.map(\.pitch).min() ?? 60) - 4)
        let maxPitch = max(84, (clip.notes.map(\.pitch).max() ?? 60) + 4)
        let loPitch = max(21, minPitch)
        let hiPitch = min(108, maxPitch)
        let pitchRows = hiPitch - loPitch + 1
        let trackColor = BeatColors.color(for: clip.track_id, in: doc)
        let gridW = max(320, CGFloat(totalSteps) * stepW)
        let gridH = CGFloat(pitchRows) * rowH

        return VStack(alignment: .leading, spacing: 8) {
            toolbar(for: clip)

            // Shared horizontal scroller holds bar ruler, vertically-scrolled keyboard + note grid, and velocity lane
            ScrollView(.horizontal, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    // Top bar ruler row
                    HStack(spacing: 0) {
                        Text(verbatim: doc.key.name)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Color(Theme.sub))
                            .frame(width: keyW, height: rulerH)
                            .background(Color(Theme.panel))
                            .overlay(alignment: .bottom) { Rectangle().fill(Color(Theme.line)).frame(height: 1) }

                        ZStack(alignment: .topLeading) {
                            clipRuler(clip: clip, bars: displayBars, width: gridW)
                            PianoRollPlayhead(beat: beat, clock: beat.clock, clip: clip, stepW: stepW, height: rulerH)
                        }
                    }

                    // Middle scrollable pitch rows (Keyboard + Note Canvas)
                    ScrollViewReader { vProxy in
                        ScrollView(.vertical, showsIndicators: true) {
                            HStack(spacing: 0) {
                                pianoKeyboard(track: clip.track_id, lo: loPitch, hi: hiPitch)
                                    .frame(width: keyW, height: gridH)

                                ZStack(alignment: .topLeading) {
                                    Canvas { ctx, _ in
                                        drawGrid(ctx, clip: clip, doc: doc, totalSteps: totalSteps, lo: loPitch, hi: hiPitch,
                                                 width: gridW, height: gridH, accent: trackColor)
                                    }
                                    .frame(width: gridW, height: gridH)
                                    .contentShape(Rectangle())
                                    .gesture(noteGesture(clip: clip, lo: loPitch, hi: hiPitch, totalSteps: totalSteps))
                                    .allowsHitTesting(!beat.isPreviewingProposal)

                                    if let m = marqueeRect {
                                        Rectangle()
                                            .fill(Color(Theme.loop).opacity(0.14))
                                            .overlay(Rectangle().stroke(Color(Theme.loop), lineWidth: 1))
                                            .frame(width: m.width, height: m.height)
                                            .offset(x: m.minX, y: m.minY)
                                            .allowsHitTesting(false)
                                    }

                                    PianoRollPlayhead(beat: beat, clock: beat.clock, clip: clip, stepW: stepW, height: gridH)
                                }
                            }
                            .overlay(alignment: .topLeading) {
                                // Layout-based invisible anchor around C4 (60) so scrollTo centers cleanly
                                VStack(spacing: 0) {
                                    Color.clear.frame(height: max(0, CGFloat(hiPitch - 60) * rowH))
                                    Color.clear.frame(width: 1, height: rowH).id("c4-anchor")
                                }
                                .allowsHitTesting(false)
                            }
                        }
                        .frame(height: 310)
                        .onAppear {
                            DispatchQueue.main.async { vProxy.scrollTo("c4-anchor", anchor: .center) }
                        }
                    }

                    Rectangle().fill(Color(Theme.line)).frame(height: 1)

                    // Bottom synchronized velocity lane
                    HStack(spacing: 0) {
                        Text("세기")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Color(Theme.sub))
                            .frame(width: keyW, height: velH)
                            .background(Color(Theme.panel))
                            .overlay(alignment: .trailing) { Rectangle().fill(Color(Theme.line)).frame(width: 1) }

                        ZStack(alignment: .topLeading) {
                            Canvas { ctx, size in
                                drawVelocityLane(ctx, size: size, clip: clip, totalSteps: totalSteps, accent: trackColor)
                            }
                            .frame(width: gridW, height: velH)
                            .background(Color(Theme.panel).opacity(0.45))
                            .contentShape(Rectangle())
                            .gesture(velocityGesture(clip: clip, totalSteps: totalSteps))
                            .allowsHitTesting(!beat.isPreviewingProposal)

                            PianoRollPlayhead(beat: beat, clock: beat.clock, clip: clip, stepW: stepW, height: velH)
                        }
                    }
                }
            }
            .background(RoundedRectangle(cornerRadius: Theme.Radius.tile, style: .continuous).fill(Color(Theme.surface)))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.tile, style: .continuous).strokeBorder(Color(Theme.edge), lineWidth: 1))
        }
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(.delete) { deleteSelected(in: clip) }
        .onKeyPress(.upArrow) { nudgePitch(in: clip, by: 1) }
        .onKeyPress(.downArrow) { nudgePitch(in: clip, by: -1) }
        .alert(String(localized: "클립 이름"), isPresented: $renamingClip) {
            TextField("", text: $renameText)
            Button("바꾸기") { beat.renameClip(clip.id, renameText); renamingClip = false }
            Button("취소", role: .cancel) { renamingClip = false }
        }
    }

    // MARK: toolbar

    private func toolbar(for clip: MidiClip) -> some View {
        let doc = beat.activeDoc
        return HStack(spacing: 8) {
            Menu {
                ForEach(doc.effectiveClips) { c in
                    Button {
                        beat.selectedClipID = c.id
                    } label: {
                        let title = c.name.isEmpty ? beat.trackName(for: c.track_id) : c.name
                        Text("\(title) (\(c.start_bar + 1)–\(c.start_bar + c.bars)마디)")
                    }
                }
                if !doc.effectiveInstruments.isEmpty {
                    Divider()
                    ForEach(doc.effectiveInstruments) { inst in
                        Button("+ \(inst.name) 새 클립") {
                            let sb = beat.selectedIndex.map { doc.startBar(of: $0) } ?? 0
                            beat.addClip(trackID: inst.id, startBar: sb, bars: 4)
                        }
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Circle().fill(Color(BeatColors.color(for: clip.track_id, in: doc))).frame(width: 8, height: 8)
                    Text(clip.name.isEmpty ? beat.trackName(for: clip.track_id) : clip.name)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(Color(Theme.sub))
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
                .studioTile(on: false, radius: 6)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            BeatMIDIArmButton(beat: beat, row: clip.track_id)

            Button {
                renameText = clip.name
                renamingClip = true
            } label: {
                Image(systemName: "pencil").font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .help(String(localized: "클립 이름 바꾸기"))
            .disabled(beat.isPreviewingProposal)

            Text("\(clip.start_bar + 1)–\(clip.start_bar + clip.bars)마디")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Color(Theme.sub))

            Menu {
                Button(String(localized: "전체 (\(clip.bars)마디)")) { beat.setClipLoopBars(clip.id, loopBars: nil) }
                ForEach([1, 2, 4, 8].filter { $0 < clip.bars }, id: \.self) { lb in
                    Button(String(localized: "\(lb)마디 반복")) { beat.setClipLoopBars(clip.id, loopBars: lb) }
                }
            } label: {
                Text(clip.loop_bars == nil
                     ? String(localized: "루프: \(clip.bars)마디")
                     : String(localized: "루프: \(clip.effectiveLoopBars)/\(clip.bars)"))
                    .font(.system(size: 11.5))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(beat.isPreviewingProposal)
            .help(String(localized: "짧은 패턴을 클립 길이만큼 반복해요"))

            Menu {
                ForEach(Self.grids) { g in
                    Button(g.label) { gridSteps = g.steps }
                }
            } label: {
                Text(String(localized: "격자: \(Self.grids.first { abs($0.steps - gridSteps) < 0.01 }?.label ?? "1/16")"))
                    .font(.system(size: 11.5))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            Toggle(isOn: $showScale) {
                Text("스케일").font(.system(size: 11.5))
            }
            .toggleStyle(.checkbox)
            .controlSize(.small)
            .help(String(localized: "\(doc.key.name) 스케일 음을 밝게 표시해요"))

            Toggle(isOn: $scaleLock) {
                Text("스케일 맞춤").font(.system(size: 11.5))
            }
            .toggleStyle(.checkbox)
            .controlSize(.small)
            .help(String(localized: "찍거나 옮기는 음표를 \(doc.key.name) 음계 안으로 맞춰요"))

            Spacer(minLength: 4)

            Group {
                Button("박자 맞추기") { beat.quantizeClip(clip.id, gridSteps: max(0.5, gridSteps)) }
                    .buttonStyle(OutlineButtonStyle())
                    .help(String(localized: "선택한 격자에 음표 시작을 맞춥니다"))
                Button("손맛") { beat.humanizeClip(clip.id) }
                    .buttonStyle(OutlineButtonStyle())
                    .help(String(localized: "음표 위치와 세기에 자연스러운 흔들림을 더해요"))
                Button("-8va") { beat.transposeClip(clip.id, semitones: -12, noteIDs: selectedIDs.isEmpty ? nil : selectedIDs) }
                    .buttonStyle(OutlineButtonStyle())
                Button("+8va") { beat.transposeClip(clip.id, semitones: 12, noteIDs: selectedIDs.isEmpty ? nil : selectedIDs) }
                    .buttonStyle(OutlineButtonStyle())
                Button("복제") { beat.duplicateClip(clip.id) }
                    .buttonStyle(OutlineButtonStyle())
                Button("삭제", role: .destructive) { beat.deleteClip(clip.id) }
                    .buttonStyle(TextButtonStyle(size: 11.5))
            }
            .disabled(beat.isPreviewingProposal)

            HStack(spacing: 4) {
                Button { stepW = max(10, stepW - 4) } label: { Image(systemName: "minus.magnifyingglass").font(.system(size: 11)) }
                    .buttonStyle(.plain)
                Button { stepW = min(36, stepW + 4) } label: { Image(systemName: "plus.magnifyingglass").font(.system(size: 11)) }
                    .buttonStyle(.plain)
            }
            .foregroundStyle(Color(Theme.sub))
        }
    }

    // MARK: ruler & keyboard

    private func clipRuler(clip: MidiClip, bars: Int, width: CGFloat) -> some View {
        let doc = beat.activeDoc
        let chords = BeatTimelineBarChords.barChords(doc)
        return Canvas { ctx, size in
            ctx.fill(Path(CGRect(x: 0, y: 0, width: size.width, height: size.height)), with: .color(Color(Theme.panel)))
            for b in 0..<bars {
                let absBar = clip.start_bar + b
                let x = CGFloat(b * 16) * stepW
                ctx.fill(Path(CGRect(x: x, y: 0, width: 1, height: size.height)), with: .color(Color(Theme.faint)))
                let chordSym = (absBar < chords.count && chords[absBar] != Chord.noChord) ? "  \(chords[absBar])" : ""
                let label = Text(verbatim: "\(absBar + 1)\(chordSym)")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundColor(Color(Theme.ink))
                ctx.draw(label, at: CGPoint(x: x + 4, y: size.height / 2), anchor: .leading)
                for beatIdx in 1..<4 {
                    let bx = x + CGFloat(beatIdx * 4) * stepW
                    ctx.fill(Path(CGRect(x: bx, y: size.height - 5, width: 1, height: 5)), with: .color(Color(Theme.line)))
                }
            }
            ctx.fill(Path(CGRect(x: 0, y: size.height - 1, width: size.width, height: 1)), with: .color(Color(Theme.line)))
        }
        .frame(width: width, height: rulerH)
        .contentShape(Rectangle())
        .onTapGesture { loc in
            let b = clip.start_bar + Int(max(0, loc.x) / (16 * stepW))
            beat.seek(bar: b)
        }
    }

    private func pianoKeyboard(track: String, lo: Int, hi: Int) -> some View {
        let rows = hi - lo + 1
        return Canvas { ctx, size in
            for r in 0..<rows {
                let midi = hi - r
                let pc = midi % 12
                let isBlack = [1, 3, 6, 8, 10].contains(pc)
                let y = CGFloat(r) * rowH
                let rect = CGRect(x: 0, y: y, width: size.width, height: rowH)
                // ivory across the row; an ebony key lies on it, shorter, with a lit front edge
                ctx.fill(Path(rect), with: .color(Color(Theme.keyWhite)))
                if isBlack {
                    let key = CGRect(x: 0, y: y, width: size.width * 0.64, height: rowH)
                    ctx.fill(Path(roundedRect: key, cornerSize: CGSize(width: 2, height: 2)), with: .color(Color(Theme.keyBlack)))
                    ctx.fill(Path(CGRect(x: key.maxX - 3, y: y + 1, width: 1, height: rowH - 2)), with: .color(Color.white.opacity(0.22)))
                } else if pc == 4 || pc == 11 {
                    // E–F and B–C: the gap between two ivories
                    ctx.fill(Path(CGRect(x: 0, y: y - 0.5, width: size.width, height: 1)), with: .color(Color(Theme.keyInk).opacity(0.22)))
                }
                if pc == 0 {
                    let octave = (midi / 12) - 1
                    ctx.draw(
                        Text(verbatim: "C\(octave)")
                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .foregroundColor(Color(Theme.keyInk).opacity(0.8)),
                        at: CGPoint(x: size.width - 4, y: y + rowH / 2),
                        anchor: .trailing
                    )
                }
            }
            ctx.fill(Path(CGRect(x: size.width - 1, y: 0, width: 1, height: size.height)), with: .color(Color(Theme.keyInk).opacity(0.3)))
        }
        .contentShape(Rectangle())
        .onTapGesture { loc in
            let row = max(0, min(rows - 1, Int(loc.y / rowH)))
            let midi = hi - row
            beat.auditionTrackNote(track, midi: midi, velocity: 0.9)
        }
    }

    // MARK: drawing

    private func drawGrid(_ ctx: GraphicsContext, clip: MidiClip, doc: BeatDocument,
                          totalSteps: Int, lo: Int, hi: Int, width: CGFloat, height: CGFloat, accent: NSColor) {
        let rows = hi - lo + 1
        // Horizontal pitch lanes
        for r in 0..<rows {
            let midi = hi - r
            let pc = midi % 12
            let isBlack = [1, 3, 6, 8, 10].contains(pc)
            let inScale = doc.key.containsPitchClass(pc)
            let y = CGFloat(r) * rowH
            let rect = CGRect(x: 0, y: y, width: width, height: rowH)
            let bg: Color
            if showScale {
                // the key's notes are the lit lanes; the rest sink into the well
                bg = inScale ? Color(isBlack ? Theme.canvas : Theme.surface) : Color(Theme.well)
            } else {
                bg = Color(isBlack ? Theme.canvas : Theme.surface)
            }
            ctx.fill(Path(rect), with: .color(bg))
            let lineColor = pc == 0 ? Color(Theme.faint) : Color(Theme.hairline)
            ctx.fill(Path(CGRect(x: 0, y: y + rowH - 0.5, width: width, height: pc == 0 ? 1 : 0.5)), with: .color(lineColor))
        }
        // Vertical bar/beat/step lines
        let sub = gridSteps > 0 ? gridSteps : 1.0
        var s = 0.0
        while s <= Double(totalSteps) + 0.001 {
            let x = CGFloat(s) * stepW
            let nearInt = abs(s - s.rounded()) < 0.01
            let si = Int(s.rounded())
            let isBar = nearInt && si % 16 == 0
            let isBeat = nearInt && si % 4 == 0
            let w: CGFloat = isBar ? 1.4 : (isBeat ? 0.9 : 0.5)
            let color = isBar ? Color(Theme.sub).opacity(0.6) : (isBeat ? Color(Theme.sub).opacity(0.28) : Color(Theme.hairline))
            ctx.fill(Path(CGRect(x: x, y: 0, width: w, height: height)), with: .color(color))
            s += sub
        }
        // Notes
        for nt in clip.notes {
            guard (lo...hi).contains(nt.pitch) else { continue }
            let r = hi - nt.pitch
            let x = CGFloat(nt.step) * stepW + 0.5
            let y = CGFloat(r) * rowH + 1.5
            let w = max(5, CGFloat(nt.len) * stepW - 1.5)
            let h = max(4, rowH - 3)
            let rect = CGRect(x: x, y: y, width: w, height: h)
            let sel = selectedIDs.contains(nt.id)
            // a bevelled block: its body as strong as its velocity, a lit top edge and a shaded foot
            let fillOpacity = 0.45 + 0.55 * nt.vel
            let body = Path(roundedRect: rect, cornerRadius: 3)
            ctx.fill(body, with: .color(Color(Theme.surface)))   // so a soft note is pale, not see-through over the grid
            ctx.fill(body, with: .color(Color(accent).opacity(fillOpacity)))
            if h >= 6 {
                ctx.fill(Path(roundedRect: CGRect(x: x + 1, y: y + 1, width: w - 2, height: 1.5), cornerRadius: 0.75),
                         with: .color(Color.white.opacity(0.38)))
                ctx.fill(Path(roundedRect: CGRect(x: x + 1, y: y + h - 2, width: w - 2, height: 1.5), cornerRadius: 0.75),
                         with: .color(Color.black.opacity(0.16)))
            }
            if sel {
                ctx.fill(body, with: .color(Color.white.opacity(0.2)))
                ctx.stroke(Path(roundedRect: rect.insetBy(dx: -1.5, dy: -1.5), cornerRadius: 4.5), with: .color(Color(accent).opacity(0.4)), lineWidth: 2)
                ctx.stroke(body, with: .color(Color(Theme.ink)), lineWidth: 1.5)
            } else {
                ctx.stroke(body, with: .color(Color(accent)), lineWidth: 0.75)
            }
            if w >= 26 {
                let name = Self.noteLabel(nt.pitch, flats: doc.key.prefersFlats)
                ctx.draw(Text(verbatim: name).font(.system(size: 8.5, weight: .semibold)).foregroundColor(.white),
                         at: CGPoint(x: x + 4, y: y + h / 2), anchor: .leading)
            }
        }
    }

    private func drawVelocityLane(_ ctx: GraphicsContext, size: CGSize, clip: MidiClip, totalSteps: Int, accent: NSColor) {
        for b in 0..<(totalSteps / 16) {
            let x = CGFloat(b * 16) * stepW
            ctx.fill(Path(CGRect(x: x, y: 0, width: 1, height: size.height)), with: .color(Color(Theme.line)))
        }
        for nt in clip.notes {
            let x = CGFloat(nt.step) * stepW + max(3, stepW * 0.25)
            let h = max(5, CGFloat(nt.vel) * (size.height - 10))
            let y = size.height - h - 2
            let sel = selectedIDs.contains(nt.id)
            let col = sel ? Color(Theme.ink) : Color(accent)
            ctx.fill(Path(roundedRect: CGRect(x: x - 1.5, y: y, width: 3, height: h), cornerRadius: 1.5), with: .color(col.opacity(0.7)))
            let cap = Path(ellipseIn: CGRect(x: x - 4, y: y - 4, width: 8, height: 8))
            ctx.fill(cap, with: .color(Color(Theme.surface)))
            ctx.fill(Path(ellipseIn: CGRect(x: x - 2.5, y: y - 2.5, width: 5, height: 5)), with: .color(col))
            ctx.stroke(cap, with: .color(col), lineWidth: 1.5)
        }
    }

    // MARK: gestures

    private func snapStep(_ raw: Double, totalSteps: Int) -> Double {
        if gridSteps <= 0 {
            return min(Double(totalSteps) - 0.25, max(0, (raw * 4).rounded() / 4))
        }
        let snapped = (raw / gridSteps).rounded(.down) * gridSteps
        return min(Double(totalSteps) - 0.25, max(0, snapped))
    }

    private func noteHitTest(at pt: CGPoint, in clip: MidiClip, hi: Int) -> (note: MidiNote, isResizeEdge: Bool)? {
        let pitch = hi - Int(floor(pt.y / rowH))
        let step = Double(pt.x / stepW)
        // Reverse order so top-most / later notes win hits naturally
        for nt in clip.notes.reversed() where nt.pitch == pitch {
            let noteW = max(5, CGFloat(nt.len) * stepW)
            let noteMinX = CGFloat(nt.step) * stepW
            let noteMaxX = noteMinX + noteW
            if pt.x >= noteMinX && pt.x <= noteMaxX + 2 {
                let edgeThreshold = min(8, max(3, noteW * 0.3))
                let isEdge = pt.x >= noteMaxX - edgeThreshold
                return (nt, isEdge)
            }
            if step >= nt.step && step <= nt.step + nt.len {
                return (nt, false)
            }
        }
        return nil
    }

    private func noteGesture(clip: MidiClip, lo: Int, hi: Int, totalSteps: Int) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                guard !suppressDrag else { return }
                if dragMode == nil {
                    dragGesture = beat.beginGesture()
                    if let hit = noteHitTest(at: v.startLocation, in: clip, hi: hi) {
                        if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
                            suppressDrag = true
                            selectedIDs.remove(hit.note.id)
                            beat.updateMidiNotes(clipID: clip.id, actionName: String(localized: "음표 지우기"), gesture: dragGesture) { notes in
                                notes.removeAll { $0.id == hit.note.id }
                            }
                            return
                        }
                        if NSEvent.modifierFlags.contains(.shift) {
                            if selectedIDs.contains(hit.note.id) { selectedIDs.remove(hit.note.id) } else { selectedIDs.insert(hit.note.id) }
                        } else if !selectedIDs.contains(hit.note.id) {
                            selectedIDs = [hit.note.id]
                        }
                        if hit.isResizeEdge {
                            dragMode = .resize(noteID: hit.note.id, origLen: hit.note.len)
                        } else {
                            let activeSelection = selectedIDs.contains(hit.note.id) ? selectedIDs : [hit.note.id]
                            var origMap: [String: (pitch: Int, step: Double)] = [:]
                            for nt in clip.notes where activeSelection.contains(nt.id) {
                                origMap[nt.id] = (nt.pitch, nt.step)
                            }
                            beat.auditionTrackNote(clip.track_id, midi: hit.note.pitch, velocity: hit.note.vel)
                            dragMode = .move(anchorID: hit.note.id, anchorOrigPitch: hit.note.pitch,
                                             anchorOrigStep: hit.note.step, allOrig: origMap)
                        }
                    } else if NSEvent.modifierFlags.contains(.option) || NSEvent.modifierFlags.contains(.shift) {
                        dragMode = .marquee(start: v.startLocation)
                        marqueeRect = CGRect(origin: v.startLocation, size: .zero)
                    } else {
                        let rawPitch = hi - Int(floor(max(0, v.startLocation.y) / rowH))
                        let clampedPitch = min(hi, max(lo, rawPitch))
                        let pitch = scaleLock ? beat.activeDoc.key.snapToScale(clampedPitch) : clampedPitch
                        let step = snapStep(Double(max(0, v.startLocation.x) / stepW), totalSteps: totalSteps)
                        let defLen = max(gridSteps > 0 ? gridSteps : 1.0, lastLen)
                        if let nid = beat.addMidiNote(clipID: clip.id, pitch: pitch, step: step, len: min(defLen, Double(totalSteps) - step),
                                                      vel: 0.85, gesture: dragGesture) {
                            selectedIDs = [nid]
                            beat.auditionTrackNote(clip.track_id, midi: pitch)
                            dragMode = .draw(noteID: nid, startStep: step)
                        }
                    }
                    return
                }

                switch dragMode {
                case .move(_, let anchorPitch, let anchorStep, let allOrig):
                    let dStepRaw = Double(v.translation.width / stepW)
                    let quantStep = gridSteps > 0 ? (dStepRaw / gridSteps).rounded() * gridSteps : (dStepRaw * 4).rounded() / 4
                    let dPitch = -Int((v.translation.height / rowH).rounded())
                    let maxStep = Double(totalSteps) - 0.25
                    beat.updateMidiNotes(clipID: clip.id, actionName: String(localized: "음표 옮기기"), gesture: dragGesture) { notes in
                        for i in notes.indices {
                            guard let orig = allOrig[notes[i].id] else { continue }
                            let rawP = min(hi, max(lo, orig.pitch + dPitch))
                            notes[i].pitch = scaleLock ? beat.activeDoc.key.snapToScale(rawP) : rawP
                            notes[i].step = min(maxStep, max(0, orig.step + quantStep))
                        }
                    }
                    _ = (anchorPitch, anchorStep)

                case .resize(let noteID, let origLen):
                    let dStepRaw = Double(v.translation.width / stepW)
                    let minL = max(0.25, gridSteps > 0 ? gridSteps : 0.25)
                    let newLenRaw = origLen + dStepRaw
                    let snapped = gridSteps > 0 ? max(minL, (newLenRaw / gridSteps).rounded() * gridSteps) : max(0.25, newLenRaw)
                    lastLen = snapped
                    beat.updateMidiNotes(clipID: clip.id, actionName: String(localized: "음표 길이 바꾸기"), gesture: dragGesture) { notes in
                        if let i = notes.firstIndex(where: { $0.id == noteID }) {
                            notes[i].len = min(64, snapped)
                        }
                    }

                case .draw(let noteID, let startStep):
                    guard abs(v.translation.width) > 4 else { return }
                    let curStepRaw = Double(max(0, v.location.x) / stepW)
                    let minL = max(0.25, gridSteps > 0 ? gridSteps : 1.0)
                    let endSnapped = gridSteps > 0
                        ? max(startStep + minL, ((curStepRaw / gridSteps).rounded(.up) * gridSteps))
                        : max(startStep + 0.5, curStepRaw)
                    let len = min(Double(totalSteps) - startStep, endSnapped - startStep)
                    lastLen = max(minL, len)
                    beat.updateMidiNotes(clipID: clip.id, actionName: String(localized: "음표 찍기"), gesture: dragGesture) { notes in
                        if let i = notes.firstIndex(where: { $0.id == noteID }) {
                            notes[i].len = max(0.25, len)
                        }
                    }

                case .marquee(let start):
                    let rect = CGRect(
                        x: min(start.x, v.location.x), y: min(start.y, v.location.y),
                        width: abs(v.location.x - start.x), height: abs(v.location.y - start.y)
                    )
                    marqueeRect = rect
                    var hits = Set<String>()
                    for nt in clip.notes {
                        let r = hi - nt.pitch
                        let nr = CGRect(x: CGFloat(nt.step) * stepW, y: CGFloat(r) * rowH,
                                        width: max(5, CGFloat(nt.len) * stepW), height: rowH)
                        if nr.intersects(rect) { hits.insert(nt.id) }
                    }
                    selectedIDs = hits

                case nil: break
                }
            }
            .onEnded { v in
                if case .move(let anchorID, _, _, _) = dragMode,
                   abs(v.translation.width) < 3, abs(v.translation.height) < 3,
                   v.time.timeIntervalSinceReferenceDate > 0 {
                    // Single click kept selection clean
                    _ = anchorID
                }
                suppressDrag = false
                dragMode = nil
                marqueeRect = nil
                dragGesture = nil
                beat.endGesture()
                beat.giveKeysBack()
            }
    }

    private func velocityGesture(clip: MidiClip, totalSteps: Int) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                if velGesture == nil { velGesture = beat.beginGesture() }
                let xStep = Double(max(0, v.location.x) / stepW)
                let targetVel = min(1.0, max(0.05, 1.0 - Double(v.location.y / max(1, velH - 8))))
                let nearest = clip.notes.min { abs($0.step - xStep) < abs($1.step - xStep) }
                guard let hit = nearest, abs(hit.step - xStep) <= max(1.0, Double(totalSteps) * 0.04) else { return }
                beat.updateMidiNotes(clipID: clip.id, actionName: String(localized: "음표 세기 바꾸기"), gesture: velGesture) { notes in
                    for i in notes.indices {
                        if notes[i].id == hit.id || (selectedIDs.contains(hit.id) && selectedIDs.contains(notes[i].id)) {
                            notes[i].vel = targetVel
                        }
                    }
                }
            }
            .onEnded { _ in
                velGesture = nil
                beat.endGesture()
                beat.giveKeysBack()
            }
    }

    private func deleteSelected(in clip: MidiClip) -> KeyPress.Result {
        guard !selectedIDs.isEmpty, !beat.isPreviewingProposal else { return .ignored }
        let drop = selectedIDs
        selectedIDs = []
        beat.updateMidiNotes(clipID: clip.id, actionName: String(localized: "음표 지우기")) { notes in
            notes.removeAll { drop.contains($0.id) }
        }
        return .handled
    }

    private func nudgePitch(in clip: MidiClip, by semitones: Int) -> KeyPress.Result {
        guard !selectedIDs.isEmpty, !beat.isPreviewingProposal else { return .ignored }
        let delta = NSEvent.modifierFlags.contains(.shift) ? semitones * 12 : semitones
        beat.transposeClip(clip.id, semitones: delta, noteIDs: selectedIDs)
        return .handled
    }

    static func noteLabel(_ midi: Int, flats: Bool) -> String {
        let oct = (midi / 12) - 1
        return Chord.noteName(midi, flats: flats) + "\(oct)"
    }
}

private struct PianoRollPlayhead: View {
    @ObservedObject var beat: BeatModel
    @ObservedObject var clock: BeatClock
    let clip: MidiClip
    let stepW: CGFloat
    let height: CGFloat

    var body: some View {
        let clipEnd = clip.start_bar + clip.bars
        if beat.playing || (clock.bar >= clip.start_bar && clock.bar < clipEnd) {
            if clock.bar >= clip.start_bar && clock.bar < clipEnd {
                let relBar = (clock.bar - clip.start_bar) % clip.effectiveLoopBars
                let x = CGFloat(relBar * 16 + clock.step) * stepW
                Rectangle()
                    .fill(Color(Theme.loop))
                    .frame(width: 1.5, height: height)
                    .shadow(color: Color(Theme.loop).opacity(0.6), radius: 3)
                    .offset(x: x)
                    .allowsHitTesting(false)
            }
        }
    }
}

/// Shared bar-chord helper exposed for Piano Roll ruler display.
enum BeatTimelineBarChords {
    static func barChords(_ doc: BeatDocument) -> [String] {
        var out: [String] = []
        var held: String?
        for s in doc.sections {
            let cycle = s.chords.isEmpty ? [nil] : s.chords
            for b in 0..<s.bars {
                let c = cycle[b % cycle.count]
                if c == Chord.noChord { held = nil } else if let c { held = c }
                out.append(held ?? Chord.noChord)
            }
        }
        return out
    }
}
