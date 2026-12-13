import AppKit
import SwiftUI

/// The beat's timeline (2026-12-12), one for 쉽게 만들기 and 자세히 고치기, in the look of the song's timeline: a
/// header column and flat lanes. From the top: the 마디 ruler (an amber brace over the looped section), the 구간
/// lane, in 쉽게 만들기 the 소리 세기 lane (a step per section: drag or click to change it), the 코드 lane, then one
/// lane per track with what it plays drawn small inside section clips (the selected section's blue, the rest grey).
/// 쉽게 만들기 shows the drum kit as one lane; 자세히 고치기 gives each drum row its own, with 솔로 and 뮤트.
struct BeatLanes: View {
    @ObservedObject var beat: BeatModel
    let easy: Bool
    /// The header column: 196 pt, less in a narrow window.
    let headerW: CGFloat
    @State private var renaming: String?
    @State private var newName = ""
    /// While a block's edge is dragged: its id, its bars when the drag began, and the undo gesture.
    @State private var resizing: (id: String, from: Int, gesture: Int)?

    enum Row: Identifiable {
        case ruler, sections, energy, chords, drums
        case drum(BeatTrack), part(String), instrument(InstrumentTrack), audio(AudioTrack)

        var id: String {
            switch self {
            case .ruler: "#ruler"
            case .sections: "#sections"
            case .energy: "#energy"
            case .chords: "#chords"
            case .drums: "#drums"
            case .drum(let t): t.id
            case .part(let id): id
            case .instrument(let i): i.id
            case .audio(let a): a.id
            }
        }

        var isTrack: Bool {
            switch self {
            case .ruler, .sections, .energy, .chords: false
            default: true
            }
        }
    }

    struct Metrics {
        var ruler: CGFloat = 26, sections: CGFloat = 28, energy: CGFloat = 0, chords: CGFloat = 26, track: CGFloat = 30

        func height(_ row: Row) -> CGFloat {
            switch row {
            case .ruler: ruler
            case .sections: sections
            case .energy: energy
            case .chords: chords
            default: track
            }
        }
    }

    /// How tall a level's step stands in the 소리 세기 lane, of the lane's height.
    static func fraction(_ energy: BeatEnergy) -> CGFloat {
        switch energy {
        case .quiet: 0.30
        case .normal: 0.60
        case .full: 0.90
        }
    }

    static func rows(_ d: BeatDocument, easy: Bool) -> [Row] {
        var rows: [Row] = [.ruler, .sections]
        if easy { rows.append(.energy) }
        rows.append(.chords)
        if easy {
            if !d.tracks.isEmpty { rows.append(.drums) }
        } else {
            rows += d.tracks.map { .drum($0) }
        }
        rows += [.part("keys"), .part("bass")]
        rows += d.effectiveInstruments.map { .instrument($0) }
        rows += d.effectiveAudioTracks.map { .audio($0) }
        return rows
    }

    /// 쉽게 만들기 shares the room out: the 소리 세기 lane takes about a third, the tracks the rest, each within its
    /// limits. 자세히 고치기 keeps every track at 30 pt.
    static func metrics(easy: Bool, tracks: Int, height: CGFloat) -> Metrics {
        guard easy else { return Metrics(chords: 24) }
        var m = Metrics()
        let rest = height - m.ruler - m.sections - m.chords
        m.energy = min(176, max(92, (rest * 0.37).rounded()))
        m.track = min(104, max(40, ((rest - m.energy) / CGFloat(max(1, tracks))).rounded(.down)))
        return m
    }

    /// The timeline's height in 자세히 고치기: all its lanes, or under `limit` as many track lanes as fit and half
    /// of the next one, which shows that the lanes scroll.
    static func detailedHeight(_ d: BeatDocument, atMost limit: CGFloat) -> CGFloat {
        let rows = rows(d, easy: false)
        let m = metrics(easy: false, tracks: 0, height: 0)
        let whole = rows.reduce(0) { $0 + m.height($1) }
        guard whole > limit else { return whole }
        let fixed = rows.filter { !$0.isTrack }.reduce(0) { $0 + m.height($1) }
        let shown = max(1, ((limit - fixed) / m.track - 0.5).rounded(.down)) + 0.5
        return fixed + shown * m.track
    }

    var body: some View {
        GeometryReader { geo in
            let d = beat.activeDoc
            let rows = Self.rows(d, easy: easy)
            let m = Self.metrics(easy: easy, tracks: rows.filter(\.isTrack).count, height: geo.size.height)
            let contentH = rows.reduce(0) { $0 + m.height($1) }
            let bars = max(1, d.arrangementBars)
            let room = max(120, geo.size.width - headerW)
            let shortest = CGFloat(max(1, d.sections.map(\.bars).min() ?? 1))
            let barW = max(12, room / CGFloat(bars), 44 / shortest)
            let content = HStack(alignment: .top, spacing: 0) {
                headers(rows, m)
                    .frame(width: headerW)
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: CGFloat(bars) * barW > room + 1) {
                        ZStack(alignment: .topLeading) {
                            lanes(rows, d, m, barW: barW)
                            loopBrace(d, barW: barW)
                            BeatLanePlayhead(clock: beat.clock, barW: barW, height: contentH)
                        }
                        .frame(width: CGFloat(bars) * barW, height: contentH, alignment: .topLeading)
                        .id("timeline-start")
                        .coordinateSpace(name: "timeline")
                    }
                    .onChange(of: beat.scrollToStart) { _, _ in
                        proxy.scrollTo("timeline-start", anchor: .leading)
                    }
                }
            }
            .frame(height: contentH)

            Group {
                if contentH > geo.size.height + 0.5 {
                    ScrollView(.vertical, showsIndicators: true) { content }
                } else {
                    content.frame(maxHeight: .infinity, alignment: .top)
                }
            }
            .background(alignment: .leading) {
                Color(Theme.surface).frame(width: headerW)
                    .overlay(alignment: .trailing) { Rectangle().fill(Color(Theme.hairline)).frame(width: 1) }
            }
        }
        .background(Color(Theme.lane))
        .alert(String(localized: "구간 이름"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("", text: $newName)
            Button("바꾸기") { if let id = renaming { beat.renameSection(id, newName) }; renaming = nil }
            Button("취소", role: .cancel) { renaming = nil }
        }
    }

    /// Picking a section: in 쉽게 만들기 it is looped too, so what is changed is what is heard.
    private func pick(_ id: String) {
        if easy { beat.selectLooping(id) } else { beat.select(id) }
    }

    // MARK: the header column

    private func headers(_ rows: [Row], _ m: Metrics) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { row in
                header(row, m)
                    .frame(height: m.height(row))
                    .overlay(alignment: .bottom) { Rectangle().fill(Color(Theme.line2)).frame(height: 1).allowsHitTesting(false) }
            }
        }
        .overlay(alignment: .trailing) { Rectangle().fill(Color(Theme.hairline)).frame(width: 1) }
    }

    @ViewBuilder
    private func header(_ row: Row, _ m: Metrics) -> some View {
        switch row {
        case .ruler:
            HStack(spacing: 4) {
                label(String(localized: "마디"))
                Spacer(minLength: 2)
                if !easy { BeatAddTrackMenu(beat: beat) }
            }
            .padding(.leading, 14).padding(.trailing, 8)
        case .sections:
            HStack(spacing: 4) {
                label(String(localized: "구간"))
                Spacer(minLength: 2)
                addSectionMenu
                    .disabled(beat.isPreviewingProposal)
                    .opacity(beat.isPreviewingProposal ? 0.45 : 1)
            }
            .padding(.leading, 14).padding(.trailing, 8)
        case .energy:
            energyHeader(m.energy)
        case .chords:
            HStack { label(String(localized: "코드")); Spacer(minLength: 0) }
                .padding(.leading, 14)
        case .drums:
            trackHeader(nil, name: String(localized: "드럼"))
        case .drum(let t):
            trackHeader(t.id, name: beat.mixerName(t.id))
        case .part(let id):
            trackHeader(id, name: beat.mixerName(id))
        case .instrument(let inst):
            trackHeader(inst.id, name: inst.name)
        case .audio(let track):
            trackHeader(track.id, name: track.name, audio: track)
        }
    }

    private func label(_ s: String) -> some View {
        Text(s).font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub)).lineLimit(1)
    }

    private var addSectionMenu: some View {
        Menu {
            ForEach(BeatDocument.sectionNames, id: \.self) { n in
                Button(n) { if easy { beat.addSectionEasy(n) } else { beat.addSection(n) } }
            }
        } label: {
            Text("구간 추가").font(.system(size: 11.5, weight: .medium)).foregroundStyle(Color(Theme.ink))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color(Theme.button)))
        .help(String(localized: "고른 구간 뒤에 새 구간을 넣어요"))
    }

    /// 소리 세기: the lane's name, and each level's name where its step's top stands.
    private func energyHeader(_ h: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            VStack(alignment: .leading, spacing: 1) {
                Text("소리 세기").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Color(Theme.ink)).lineLimit(1)
                if h >= 150, headerW >= 180 {
                    Text("구간마다 끌어서 조절").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub)).lineLimit(1)
                }
            }
            .padding(.leading, 14)
            .offset(y: h >= 150 ? h * 0.13 : h * 0.5 - 8)
            ForEach(BeatEnergy.allCases) { e in
                Text(e.label).font(.system(size: 11)).foregroundStyle(Color(Theme.sub)).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.trailing, 9)
                    .offset(y: (h - 1) * (1 - Self.fraction(e)) - 6)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "소리 세기"))
    }

    /// The strip the mixer shows, or the instrument being edited: its header is lit.
    private var litRow: String? {
        guard !easy else { return nil }
        return beat.editorTab == .mixer ? beat.shownMixerRow : beat.selectedInstrumentID
    }

    private func trackHeader(_ id: String?, name: String, audio: AudioTrack? = nil) -> some View {
        let muted = id.map { beat.mixerMuted($0) } ?? false
        let on = id != nil && litRow == id
        return HStack(spacing: 4) {
            Text(name)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Color(muted ? Theme.sub : Theme.ink))
                .lineLimit(1)
            Spacer(minLength: 2)
            if !easy, let id {
                if let audio, headerW >= 180 { BeatAudioTrackControls(beat: beat, track: audio, compact: true) }
                BeatWordToggle(title: String(localized: "솔로"), on: beat.solo.contains(id), tint: Theme.loop, onInk: .white, onSelected: on) {
                    beat.toggleSolo(id)
                    beat.giveKeysBack()
                }
                BeatWordToggle(title: String(localized: "뮤트"), on: muted, onSelected: on) {
                    if beat.activeDoc.instrument(id) != nil { beat.toggleInstrumentMute(id) } else { beat.toggleMixerMute(id) }
                    beat.giveKeysBack()
                }
                .disabled(beat.isPreviewingProposal)
            }
        }
        .padding(.leading, 14).padding(.trailing, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(Color(Theme.selected).opacity(on ? 1 : 0))
        .overlay(alignment: .leading) { Rectangle().fill(Color(Theme.ink)).frame(width: 3).opacity(on ? 1 : 0) }
        .contentShape(Rectangle())
        .onTapGesture { if !easy, let id { pickTrack(id) } }
        .help(name)
    }

    /// A track's header: the mixer shows its strip; an instrument opens in the piano roll (or 트랙과 샘플 while it
    /// has no clip), unless the mixer is what is open.
    private func pickTrack(_ id: String) {
        let d = beat.activeDoc
        beat.mixerRow = id
        guard d.instrument(id) != nil else { return }
        beat.selectedInstrumentID = id
        guard beat.editorTab != .mixer else { return }
        if let first = d.effectiveClips.first(where: { $0.track_id == id }) {
            beat.selectedClipID = first.id
            beat.editorTab = .pianoRoll
        } else {
            beat.editorTab = .tracks
        }
    }

    // MARK: the lanes

    private func lanes(_ rows: [Row], _ d: BeatDocument, _ m: Metrics, barW: CGFloat) -> some View {
        let chords = BeatTimelineBarChords.barChords(d)
        let width = CGFloat(max(1, d.arrangementBars)) * barW
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { row in
                lane(row, d, m, chords: chords, barW: barW)
                    .frame(width: width, height: m.height(row), alignment: .topLeading)
                    .overlay(alignment: .bottom) { Rectangle().fill(Color(Theme.line2)).frame(height: 1).allowsHitTesting(false) }
            }
        }
    }

    @ViewBuilder
    private func lane(_ row: Row, _ d: BeatDocument, _ m: Metrics, chords: [String], barW: CGFloat) -> some View {
        switch row {
        case .ruler:
            ruler(bars: d.arrangementBars, barW: barW, height: m.ruler)
        case .sections:
            HStack(spacing: 0) { ForEach(d.sections) { s in block(s, barW: barW, height: m.sections) } }
        case .energy:
            BeatEnergyLane(beat: beat, barW: barW, height: m.energy)
        case .chords:
            chordLane(d, chords: chords, barW: barW, height: m.chords)
        case .drums:
            noteLane(d, marks: BeatLaneArt.drums(d, tracks: d.tracks), dots: true, barW: barW, height: m.track,
                     silent: { _ in false }, dimmed: false)
        case .drum(let t):
            noteLane(d, marks: BeatLaneArt.drums(d, tracks: [t]), dots: true, barW: barW, height: m.track,
                     silent: { $0.mute.contains(t.id) }, dimmed: beat.mixerMuted(t.id))
        case .part(let id):
            partLane(d, row: id, chords: chords, barW: barW, height: m.track)
        case .instrument(let inst):
            instrumentLane(d, inst: inst, barW: barW, height: m.track)
        case .audio(let track):
            BeatAudioTimelineLane(beat: beat, track: track, barWidth: barW, bars: d.arrangementBars, height: m.track - 1)
                .opacity(beat.mixerMuted(track.id) ? 0.6 : 1)
        }
    }

    // the ruler: a number every 4 bars (every bar when there is room); click or drag to listen from there
    private func ruler(bars: Int, barW: CGFloat, height: CGFloat) -> some View {
        Canvas { ctx, size in
            let every = barW >= 34 ? 1 : 4
            for b in 0...bars {
                let x = CGFloat(b) * barW
                let major = b % 4 == 0
                ctx.fill(Path(CGRect(x: x, y: size.height - (major ? 11 : 5), width: 1, height: major ? 10 : 4)),
                         with: .color(Color(Theme.sub).opacity(major ? 0.7 : 0.4)))
                if b < bars, b % every == 0 {
                    ctx.draw(Text(verbatim: "\(b + 1)").font(Theme.digits(11)).foregroundColor(Color(Theme.sub)),
                             at: CGPoint(x: x + 5, y: 10), anchor: .leading)
                }
            }
        }
        .frame(width: CGFloat(bars) * barW, height: height)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { v in beat.seek(bar: Int(max(0, v.location.x) / barW)) }
            .onEnded { _ in beat.giveKeysBack() })
        .help(String(localized: "누르면 재생 위치가 그 마디로 가요"))
    }

    /// 구간 반복: an amber brace over the looped section, on the ruler.
    @ViewBuilder
    private func loopBrace(_ d: BeatDocument, barW: CGFloat) -> some View {
        if beat.looping, let i = d.sectionIndex(beat.selectedSectionID) {
            let w = CGFloat(d.sections[i].bars) * barW
            ZStack(alignment: .top) {
                Rectangle().fill(Color(Theme.cycle)).frame(height: 5)
                HStack {
                    Rectangle().fill(Color(Theme.cycle)).frame(width: 2)
                    Spacer(minLength: 0)
                    Rectangle().fill(Color(Theme.cycle)).frame(width: 2)
                }
            }
            .frame(width: max(4, w), height: 10)
            .offset(x: CGFloat(d.startBar(of: i)) * barW)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func block(_ s: BeatSection, barW: CGFloat, height: CGFloat) -> some View {
        let on = s.id == beat.selectedSectionID
        let i = beat.activeDoc.sectionIndex(s.id) ?? 0
        let count = beat.activeDoc.sections.count
        let w = CGFloat(s.bars) * barW
        let ink = on ? Theme.primaryInk : Theme.ink
        return ZStack(alignment: .leading) {
            Rectangle().fill(Color(on ? Theme.wave : Theme.waveFill))
                .overlay(alignment: .leading) { Rectangle().fill(Color(Theme.waveEdge)).frame(width: 3).opacity(on ? 0 : 1) }
            // the name first: a short section drops its length, then cuts the name
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(s.name).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Color(ink)).lineLimit(1).fixedSize()
                    Text("\(s.bars)마디").font(.system(size: 11)).foregroundStyle(Color(on ? Theme.primaryInk : Theme.sub).opacity(on ? 0.75 : 1))
                        .lineLimit(1).fixedSize()
                }
                Text(s.name).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Color(ink)).lineLimit(1)
            }
            .padding(.leading, 9).padding(.trailing, on && !easy && w >= 86 ? 22 : 4)
            .frame(width: max(1, w - 3), alignment: .leading)
            .clipped()
            if on, !easy, w >= 86, !beat.isPreviewingProposal {
                Menu {
                    Button("이름 바꾸기…") { newName = s.name; renaming = s.id }
                    Button("복제") { beat.duplicateSection(s.id) }
                    Divider()
                    Button("앞으로 옮기기") { beat.moveSection(s.id, by: -1) }.disabled(i == 0)
                    Button("뒤로 옮기기") { beat.moveSection(s.id, by: 1) }.disabled(i == count - 1)
                    Divider()
                    Button("삭제", role: .destructive) { beat.deleteSection(s.id) }.disabled(count < 2)
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 11, weight: .bold)).foregroundStyle(Color(ink))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(String(localized: "이름 바꾸기, 복제, 옮기기, 삭제"))
                .frame(width: w - 14, alignment: .trailing)
            }
        }
        .frame(width: max(1, w - 3), height: height - 7)
        .frame(width: w, height: height, alignment: .leading)
        .padding(.leading, 0)
        .offset(x: 1.5)
        .contentShape(Rectangle())
        .onTapGesture { pick(s.id) }
        .overlay(alignment: .trailing) { if !beat.isPreviewingProposal { edgeHandle(s, barW: barW, height: height, selected: on) } }
        .contextMenu {
            if !beat.isPreviewingProposal {
                Button("이름 바꾸기…") { newName = s.name; renaming = s.id }
                Button("복제") { beat.duplicateSection(s.id) }
                Divider()
                Button("앞으로 옮기기") { beat.moveSection(s.id, by: -1) }.disabled(i == 0)
                Button("뒤로 옮기기") { beat.moveSection(s.id, by: 1) }.disabled(i == count - 1)
                Divider()
                Button("삭제", role: .destructive) { beat.deleteSection(s.id) }.disabled(count < 2)
            }
        }
        .help(String(localized: "누르면 아래에서 이 구간을 고쳐요. 오른쪽 끝을 끌면 길이가 바뀌어요"))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }

    /// The right edge of a block: drag to change its bars (one undo step per drag, the new count shown while dragging).
    private func edgeHandle(_ s: BeatSection, barW: CGFloat, height: CGFloat, selected: Bool) -> some View {
        let dragging = resizing?.id == s.id
        return Rectangle()
            .fill(Color.clear)
            .frame(width: 9, height: height)
            .overlay(alignment: .center) {
                Capsule().fill(Color(selected ? Theme.primaryInk : Theme.ink).opacity(dragging ? 0.85 : (selected ? 0.45 : 0)))
                    .frame(width: 3, height: 12)
            }
            .contentShape(Rectangle())
            .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("timeline"))
                .onChanged { v in
                    if resizing?.id != s.id { resizing = (s.id, s.bars, beat.beginGesture()); beat.select(s.id) }
                    guard let r = resizing else { return }
                    let n = max(1, r.from + Int((v.translation.width / barW).rounded()))
                    beat.setBars(s.id, n, gesture: r.gesture)
                }
                .onEnded { _ in resizing = nil; beat.endGesture(); beat.giveKeysBack() })
            .overlay(alignment: .bottom) {
                if dragging, let r = resizing {
                    Text(verbatim: "\(r.from) → \(s.bars)")
                        .font(Theme.digits(11, weight: .semibold))
                        .foregroundStyle(Color(Theme.primaryInk))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color(Theme.ink)))
                        .fixedSize()
                        .offset(y: 20)
                }
            }
            .zIndex(dragging ? 1 : 0)
    }

    /// The chord heard on each bar: its name where it changes, and a taller line where the section's chords start over.
    private func chordLane(_ doc: BeatDocument, chords: [String], barW: CGFloat, height: CGFloat) -> some View {
        struct Cell { var x: CGFloat; var name: String?; var short: String?; var brief: String?; var restart: Bool }
        var cells: [Cell] = []
        var b = 0
        let flats = doc.key.prefersFlats
        for s in doc.sections {
            for j in 0..<s.bars where b < chords.count {
                let c = chords[b]
                let changed = b == 0 || j == 0 || chords[b - 1] != c
                let chord = changed && c != Chord.noChord ? Chord(c) : nil
                let name = changed && c != Chord.noChord ? (chord?.symbol(flats: flats) ?? c) : nil
                let minor = chord.map { $0.quality.hasPrefix("m") && !$0.quality.hasPrefix("maj") } ?? false
                cells.append(Cell(x: CGFloat(b) * barW, name: name, short: name?.replacingOccurrences(of: "maj", with: "M"),
                                  brief: chord.map { Chord.noteName($0.root, flats: flats) + (minor ? "m" : "") } ?? name,
                                  restart: j % max(1, s.chords.count) == 0))
                b += 1
            }
        }
        let ink = Color(Theme.sub)
        return Canvas { ctx, size in
            // one size for the whole lane: the largest at which every name fits its bar, then shorter names
            // (maj → M); in bars too narrow for that the names sit on two rows, each over its own bar and the next,
            // then as the root with its m. A name is never cut off mid-way.
            struct Form { var name: KeyPath<Cell, String?>; var size: CGFloat; var rows: Int }
            let forms = [Form(name: \.name, size: 12, rows: 1), Form(name: \.name, size: 11, rows: 1),
                         Form(name: \.short, size: 11, rows: 1), Form(name: \.short, size: 10, rows: 1),
                         Form(name: \.short, size: 9, rows: 1), Form(name: \.short, size: 9, rows: 2),
                         Form(name: \.short, size: 8.5, rows: 2), Form(name: \.brief, size: 8.5, rows: 2)]
            func text(_ s: String, _ pt: CGFloat) -> GraphicsContext.ResolvedText {
                ctx.resolve(Text(verbatim: s).font(.system(size: pt, weight: .semibold)).foregroundColor(ink))
            }
            let form = forms.first { form in
                Set(cells.compactMap { $0[keyPath: form.name] }).allSatisfy {
                    text($0, form.size).measure(in: CGSize(width: 500, height: 40)).width <= barW * CGFloat(form.rows) - 6
                }
            }
            for (i, cell) in cells.enumerated() {
                let low = form?.rows == 2 && i % 2 == 1
                let two = form?.rows == 2
                // a bar's line: the whole height where the progression starts over; on two rows only beside its own
                // name, since the name before it runs under or over it
                let line = two ? CGRect(x: cell.x, y: low ? size.height / 2 : 0, width: 1, height: size.height / 2 - (cell.restart ? 0 : 3))
                    : CGRect(x: cell.x, y: cell.restart ? 0 : 7, width: 1, height: cell.restart ? size.height : size.height - 14)
                ctx.fill(Path(line), with: .color(Color(cell.restart ? Theme.hairline : Theme.line2)))
                guard let form, let name = cell[keyPath: form.name] else { continue }
                let y = two ? (low ? size.height * 0.74 : size.height * 0.28) : (size.height - 1) / 2
                let shown = text(name, form.size)
                let x = cell.x + (two ? 3.5 : 5)
                // the last bar's name ends with the lane
                if x + shown.measure(in: CGSize(width: 500, height: 40)).width > size.width - 1 {
                    ctx.draw(shown, at: CGPoint(x: size.width - 2, y: y), anchor: .trailing)
                } else {
                    ctx.draw(shown, at: CGPoint(x: x, y: y), anchor: .leading)
                }
            }
        }
        .frame(width: CGFloat(doc.totalBars) * barW, height: height)
        .allowsHitTesting(false)
    }

    /// A track's lane: a flat clip per section, and in it what the track plays there (dots for drum hits, lines for
    /// held notes). `silent`: the track is off in that section, so its clip stays empty.
    private func noteLane(_ d: BeatDocument, marks: [BeatLaneArt.Mark], dots: Bool, barW: CGFloat, height: CGFloat,
                          silent: (BeatSection) -> Bool, dimmed: Bool) -> some View {
        struct Clip { var x: CGFloat; var w: CGFloat; var on: Bool; var quiet: Bool }
        var clips: [Clip] = []
        var selected: Range<Double> = -1.0 ..< -1.0
        var b0 = 0
        for s in d.sections {
            let on = s.id == beat.selectedSectionID
            if on { selected = Double(b0)..<Double(b0 + s.bars) }
            clips.append(Clip(x: CGFloat(b0) * barW + 1.5, w: max(2, CGFloat(s.bars) * barW - 3), on: on, quiet: silent(s)))
            b0 += s.bars
        }
        return ZStack(alignment: .topLeading) {
            Canvas { ctx, size in
                let top: CGFloat = 3, h = size.height - 7
                for clip in clips {
                    let path = Path(roundedRect: CGRect(x: clip.x, y: top, width: clip.w, height: h), cornerRadius: 5)
                    ctx.fill(path, with: .color(Color(clip.on ? Theme.waveFill : Theme.dimFill).opacity(clip.quiet ? 0.6 : 1)))
                    ctx.stroke(path, with: .color(Color(clip.on ? Theme.waveEdge : Theme.dimEdge)), lineWidth: 1)
                }
                let thick: CGFloat = dots ? 2 : min(2.5, max(1.5, h / 22))
                for mark in marks {
                    let x = CGFloat(mark.bar) * barW + 2.5
                    let w = dots ? min(2, max(1, barW / 16 - 0.6)) : max(2, CGFloat(mark.len) * barW - 2)
                    let y = top + 5 + CGFloat(mark.y) * (h - 10) - thick / 2
                    ctx.fill(Path(CGRect(x: x, y: y, width: w, height: thick)),
                             with: .color(Color(selected.contains(mark.bar) ? Theme.wave : Theme.dim)))
                }
            }
            .allowsHitTesting(false)
            HStack(spacing: 0) {
                ForEach(d.sections) { s in
                    Color.clear
                        .frame(width: CGFloat(s.bars) * barW, height: height)
                        .contentShape(Rectangle())
                        .onTapGesture { pick(s.id) }
                }
            }
        }
        .frame(width: CGFloat(d.totalBars) * barW, height: height, alignment: .topLeading)
        .opacity(dimmed ? 0.6 : 1)
    }

    /// 건반 or 베이스: the notes the chords give it in each section, and over them the MIDI clips that replace them.
    private func partLane(_ d: BeatDocument, row: String, chords: [String], barW: CGFloat, height: CGFloat) -> some View {
        let clips = d.effectiveClips.filter { $0.track_id == row }
        let marks = row == "keys" ? BeatLaneArt.keys(d, chords: chords) : BeatLaneArt.bass(d, chords: chords)
        return ZStack(alignment: .topLeading) {
            noteLane(d, marks: marks, dots: false, barW: barW, height: height, silent: { $0.mute.contains(row) }, dimmed: false)
            HStack(spacing: 0) {
                ForEach(d.sections) { s in
                    let start = d.startBar(of: d.sectionIndex(s.id) ?? 0)
                    let muted = s.mute.contains(row)
                    Color.clear
                        .frame(width: CGFloat(s.bars) * barW, height: height)
                        .contentShape(Rectangle())
                        .onTapGesture { pick(s.id) }
                        .contextMenu {
                            if !beat.isPreviewingProposal {
                                Button("'\(s.name)' 코드를 피아노 롤 클립으로 풀기") {
                                    beat.convertChordsToMidiClip(part: row, sectionID: s.id)
                                }
                                Button("새 빈 MIDI 클립 넣기") {
                                    beat.addClip(trackID: row, startBar: start, bars: min(4, s.bars))
                                }
                            }
                        }
                        .help(muted ? String(localized: "이 구간에서는 꺼져 있어요")
                              : String(localized: "코드가 있는 마디에서 연주해요. 오른쪽 클릭으로 피아노 롤 편집 가능"))
                }
            }
            ForEach(clips) { clip in
                BeatMidiClipBlock(beat: beat, clip: clip, totalBars: d.totalBars, barW: barW, height: height, autoPart: true)
            }
        }
        .frame(width: CGFloat(d.totalBars) * barW, height: height, alignment: .topLeading)
        .opacity(beat.mixerMuted(row) ? 0.6 : 1)
    }

    private func instrumentLane(_ d: BeatDocument, inst: InstrumentTrack, barW: CGFloat, height: CGFloat) -> some View {
        let clips = d.effectiveClips.filter { $0.track_id == inst.id }
        let totalBars = d.totalBars
        return ZStack(alignment: .topLeading) {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { loc in
                    guard !beat.isPreviewingProposal else { return }
                    let bar = max(0, min(totalBars - 1, Int(loc.x / barW)))
                    beat.addClip(trackID: inst.id, startBar: bar, bars: min(4, max(1, totalBars - bar)))
                }
                .help(String(localized: "두 번 누르면 새 MIDI 클립을 만들어요"))
            ForEach(clips) { clip in
                BeatMidiClipBlock(beat: beat, clip: clip, totalBars: totalBars, barW: barW, height: height, autoPart: false)
            }
        }
        .frame(width: CGFloat(totalBars) * barW, height: height, alignment: .topLeading)
        .opacity(beat.mixerMuted(inst.id) ? 0.6 : 1)
    }
}

/// What a track plays, as marks for its lane: where (in bars from the beat's start), how long, and how high in the
/// lane (0 at the top, 1 at the bottom). Read from the document the way the scheduler reads it.
enum BeatLaneArt {
    struct Mark {
        var bar: Double
        var len: Double
        var y: Double
    }

    /// The drum hits of `tracks`, a row each (the first at the bottom): the section's pattern tiled across it, a
    /// fill's hits where it replaces the pattern, and the fills laid over it.
    static func drums(_ d: BeatDocument, tracks: [BeatTrack]) -> [Mark] {
        var marks: [Mark] = []
        let n = tracks.count
        var b0 = 0
        for s in d.sections {
            let muted = Set(s.mute)
            let fills = s.effectiveFills
            let every = max(1, s.pattern.bars)
            for j in 0..<s.bars {
                let replace = fills.last { $0.replace && j >= $0.start_bar && j < $0.start_bar + $0.bars }
                let layers = fills.filter { !$0.replace && j >= $0.start_bar && j < $0.start_bar + $0.bars }
                for (ti, t) in tracks.enumerated() where !muted.contains(t.id) {
                    let y = n <= 1 ? 0.5 : 0.92 - 0.84 * Double(ti) / Double(n - 1)
                    func add(_ hits: [StepHit]?, localBar: Int) {
                        for h in hits ?? [] where h.step / 16 == localBar {
                            marks.append(Mark(bar: Double(b0 + j) + Double(h.step % 16) / 16, len: 1.0 / 32, y: y))
                        }
                    }
                    if let replace { add(replace.hits[t.id], localBar: j - replace.start_bar) }
                    else { add(s.pattern.hits[t.id], localBar: j % every) }
                    for layer in layers { add(layer.hits[t.id], localBar: j - layer.start_bar) }
                }
            }
            b0 += s.bars
        }
        return marks
    }

    /// The bars a part's MIDI clips cover (there the clip plays, not the chords).
    private static func clipBars(_ d: BeatDocument, _ row: String) -> Set<Int> {
        var bars = Set<Int>()
        for clip in d.effectiveClips where clip.muted != true && clip.track_id == row {
            for b in clip.start_bar..<(clip.start_bar + clip.bars) { bars.insert(b) }
        }
        return bars
    }

    /// The keys: each bar's chord in its voicing, struck in the keys' rhythm.
    static func keys(_ d: BeatDocument, chords: [String]) -> [Mark] {
        let covered = clipBars(d, "keys")
        let rhythm = BeatScheduler.keysRhythm(d.keys.rhythm)
        var voicings: [String: [Int]] = [:]
        var notes: [(bar: Double, len: Double, pitch: Int)] = []
        var b = 0
        for s in d.sections {
            for _ in 0..<s.bars {
                defer { b += 1 }
                guard b < chords.count, chords[b] != Chord.noChord, !s.mute.contains("keys"), !covered.contains(b) else { continue }
                let sym = chords[b]
                let voicing = voicings[sym] ?? Chord(sym)?.voicing ?? []
                voicings[sym] = voicing
                for strike in rhythm {
                    for pitch in voicing {
                        notes.append((Double(b) + Double(strike.step) / 16, Double(strike.len) / 16, pitch))
                    }
                }
            }
        }
        return place(notes)
    }

    /// The bass: each bar's root, on the kick's steps or in the bass's own rhythm.
    static func bass(_ d: BeatDocument, chords: [String]) -> [Mark] {
        let covered = clipBars(d, "bass")
        let kickID = d.tracks.first { $0.sound == "kick" || $0.sound == "808-kick" }?.id
        var notes: [(bar: Double, len: Double, pitch: Int)] = []
        var b = 0
        for s in d.sections {
            let every = max(1, s.pattern.bars)
            for j in 0..<s.bars {
                defer { b += 1 }
                guard b < chords.count, chords[b] != Chord.noChord, !s.mute.contains("bass"), !covered.contains(b),
                      let chord = Chord(chords[b]) else { continue }
                let kicks = (kickID.flatMap { s.pattern.hits[$0] } ?? []).filter { $0.step / 16 == j % every }.map { $0.step % 16 }
                for nt in BeatScheduler.bassRhythm(d.bass.rhythm, kicks: kicks) {
                    notes.append((Double(b) + Double(nt.step) / 16, Double(nt.len) / 16, chord.bassNote))
                }
            }
        }
        return place(notes)
    }

    /// Notes to marks: the highest pitch at the top of the lane, the lowest at the bottom.
    private static func place(_ notes: [(bar: Double, len: Double, pitch: Int)]) -> [Mark] {
        guard let lo = notes.map(\.pitch).min(), let hi = notes.map(\.pitch).max() else { return [] }
        let span = Double(max(1, hi - lo))
        return notes.map { Mark(bar: $0.bar, len: $0.len, y: hi == lo ? 0.5 : Double(hi - $0.pitch) / span) }
    }
}

/// 소리 세기: each section a step at 조용히, 보통 or 꽉 차게 (a section changed by hand stands as full as it
/// sounds). A click picks the section; a click on the picked one, or a drag up or down, sets its level.
private struct BeatEnergyLane: View {
    @ObservedObject var beat: BeatModel
    let barW: CGFloat
    let height: CGFloat
    @State private var drag: (id: String?, moved: Bool)?

    private struct Step {
        var x: CGFloat
        var w: CGFloat
        var fraction: CGFloat
        var label: String
        var on: Bool
    }

    var body: some View {
        let d = beat.activeDoc
        var steps: [Step] = []
        var b0 = 0
        for s in d.sections {
            let energy = beat.energy(of: s)
            steps.append(Step(x: CGFloat(b0) * barW + 1.5, w: max(2, CGFloat(s.bars) * barW - 3),
                              fraction: energy.map { BeatLanes.fraction($0) } ?? CGFloat(BeatEnergy.density(of: s)) * 0.9,
                              label: energy?.label ?? String(localized: "직접 고침"), on: s.id == beat.selectedSectionID))
            b0 += s.bars
        }
        let drawn = steps
        return Canvas { ctx, size in
            let h = size.height - 1
            for e in BeatEnergy.allCases {
                let y = (h * (1 - BeatLanes.fraction(e))).rounded()
                ctx.fill(Path(CGRect(x: 0, y: y, width: size.width, height: 1)), with: .color(Color(Theme.line2)))
            }
            for step in drawn {
                let top = (h * (1 - step.fraction)).rounded()
                ctx.fill(Path(CGRect(x: step.x, y: top, width: step.w, height: h - top)),
                         with: .color(Color(step.on ? Theme.waveFill : Theme.dimFill)))
                ctx.fill(Path(CGRect(x: step.x, y: top, width: step.w, height: 3)),
                         with: .color(Color(step.on ? Theme.wave : Theme.dim)))
                if step.w >= 44, h - top >= 24 {
                    ctx.draw(Text(step.label).font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Color(step.on ? Theme.ink : Theme.soft)),
                             at: CGPoint(x: step.x + 8, y: top + 15), anchor: .leading)
                }
                if step.on, step.w >= 34 {
                    let grip = Path(roundedRect: CGRect(x: step.x + step.w / 2 - 13, y: top - 4, width: 26, height: 11), cornerRadius: 3)
                    ctx.fill(grip, with: .color(Color(Theme.wave)))
                    ctx.stroke(grip, with: .color(Color(Theme.lane)), lineWidth: 1.5)
                }
            }
        }
        .frame(width: CGFloat(max(1, d.totalBars)) * barW, height: height)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { v in
                if drag == nil { drag = (sectionID(at: v.startLocation.x), false) }
                guard !beat.isPreviewingProposal, let id = drag?.id else { return }
                if drag?.moved == true || abs(v.translation.height) >= 3 {
                    drag?.moved = true
                    set(id, level(at: v.location.y))
                }
            }
            .onEnded { v in
                defer { drag = nil; beat.giveKeysBack() }
                guard let id = drag?.id, drag?.moved == false else { return }
                if id != beat.selectedSectionID || beat.isPreviewingProposal {
                    beat.selectLooping(id)
                } else {
                    set(id, level(at: v.location.y))
                }
            })
        .help(String(localized: "구간을 누르면 고르고, 위아래로 끌면 소리 세기가 바뀌어요"))
        .accessibilityHidden(true)
    }

    private func sectionID(at x: CGFloat) -> String? {
        let d = beat.activeDoc
        guard let at = d.locate(bar: Int(max(0, x) / barW)) else { return nil }
        return d.sections[at.section].id
    }

    /// The level whose step's top is nearest to where the pointer is.
    private func level(at y: CGFloat) -> BeatEnergy {
        let up = 1 - y / max(1, height - 1)
        return up < 0.45 ? .quiet : (up < 0.75 ? .normal : .full)
    }

    private func set(_ id: String, _ level: BeatEnergy) {
        if id != beat.selectedSectionID { beat.selectLooping(id) }
        guard let s = beat.selected, s.id == id, beat.energy(of: s) != level else { return }
        beat.setEnergy(level)
    }
}

/// The play line over the whole timeline (its own view, so the lanes don't redraw 60 times a second).
private struct BeatLanePlayhead: View {
    @ObservedObject var clock: BeatClock
    let barW: CGFloat
    let height: CGFloat

    var body: some View {
        let x = (CGFloat(clock.bar) + CGFloat(clock.step) / 16) * barW
        ZStack(alignment: .top) {
            Rectangle().fill(Color(Theme.playhead)).frame(width: 1.5, height: height)
            BeatPlayheadCap().fill(Color(Theme.playhead)).frame(width: 9, height: 7)
        }
        .frame(width: 9)
        .offset(x: x - 4.5)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct BeatPlayheadCap: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        p.addLine(to: CGPoint(x: r.midX, y: r.maxY))
        p.closeSubpath()
        return p
    }
}

/// A MIDI clip in a lane: a flat clip with its notes, blue where it lies in the selected section. Drag to move it,
/// drag its right edge to resize it, click to open it in the piano roll.
struct BeatMidiClipBlock: View {
    @ObservedObject var beat: BeatModel
    let clip: MidiClip
    let totalBars: Int
    let barW: CGFloat
    let height: CGFloat
    /// On 건반 or 베이스, where deleting the clip gives the bars back to the chords.
    let autoPart: Bool

    @State private var moving: (origBar: Int, gesture: Int)?
    @State private var resizing: (origBars: Int, gesture: Int)?

    var body: some View {
        let w = max(10, CGFloat(clip.bars) * barW - 3)
        let h = height - 7
        let selected = beat.selectedClipID == clip.id && beat.editorTab == .pianoRoll
        let muted = clip.muted == true
        let d = beat.activeDoc
        // the part of the clip inside the selected section, in the clip's own points
        let lit: ClosedRange<CGFloat>? = d.sectionIndex(beat.selectedSectionID).flatMap { i in
            let s0 = d.startBar(of: i), s1 = s0 + d.sections[i].bars
            let from = max(0, CGFloat(s0 - clip.start_bar) * barW - 1.5), to = min(w, CGFloat(s1 - clip.start_bar) * barW - 1.5)
            return to > from ? from...to : nil
        }
        let notes = clip.notes
        let loopBars = clip.effectiveLoopBars
        let clipBars = clip.bars

        Canvas { ctx, size in
            func draw(_ c: GraphicsContext, fill: NSColor, edge: NSColor, note: NSColor) {
                let path = Path(roundedRect: CGRect(origin: .zero, size: size).insetBy(dx: 0.5, dy: 0.5), cornerRadius: 5)
                c.fill(path, with: .color(Color(fill)))
                c.stroke(path, with: .color(Color(selected ? Theme.ink : edge)), lineWidth: selected ? 1.5 : 1)
                guard !notes.isEmpty else { return }
                let lo = (notes.map(\.pitch).min() ?? 48) - 1
                let hi = max(lo + 6, (notes.map(\.pitch).max() ?? 72) + 1)
                let span = CGFloat(max(1, hi - lo))
                let loopSteps = Double(loopBars * 16)
                let total = Double(clipBars * 16)
                let thick: CGFloat = min(2.5, max(1.5, size.height / 22))
                for rep in 0..<max(1, (clipBars + loopBars - 1) / loopBars) {
                    let off = Double(rep * loopBars * 16)
                    if rep > 0 {
                        c.fill(Path(CGRect(x: CGFloat(rep * loopBars) * barW - 1.5, y: 3, width: 1, height: size.height - 6)),
                               with: .color(Color(edge)))
                    }
                    for nt in notes where nt.step < loopSteps {
                        let st = off + nt.step
                        guard st < total else { continue }
                        let nx = CGFloat(st / 16.0) * barW + 1
                        let nw = max(2, CGFloat(nt.len / 16.0) * barW - 1)
                        let ny = 4 + (1.0 - CGFloat(nt.pitch - lo) / span) * (size.height - 8 - thick)
                        c.fill(Path(CGRect(x: nx, y: ny, width: min(nw, size.width - nx - 1), height: thick)), with: .color(Color(note)))
                    }
                }
            }
            draw(ctx, fill: Theme.dimFill, edge: Theme.dimEdge, note: Theme.dim)
            if let lit {
                var inner = ctx
                inner.clip(to: Path(CGRect(x: lit.lowerBound, y: 0, width: lit.upperBound - lit.lowerBound, height: size.height)))
                draw(inner, fill: Theme.waveFill, edge: Theme.waveEdge, note: Theme.wave)
            }
        }
        .frame(width: w, height: h)
        .opacity(muted ? 0.6 : 1)
        .contentShape(Rectangle())
        .onTapGesture {
            if !autoPart { beat.selectedInstrumentID = clip.track_id }
            beat.selectedClipID = clip.id
            beat.editorTab = .pianoRoll
        }
        .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .named("timeline"))
            .onChanged { v in
                guard !beat.isPreviewingProposal else { return }
                if moving == nil { moving = (clip.start_bar, beat.beginGesture()) }
                guard let m = moving else { return }
                let deltaBars = Int((v.translation.width / barW).rounded())
                let maxB = max(0, totalBars - 1)
                beat.moveClip(clip.id, toStartBar: min(maxB, max(0, m.origBar + deltaBars)), gesture: m.gesture)
            }
            .onEnded { _ in
                moving = nil
                beat.endGesture()
                beat.giveKeysBack()
            })
        .overlay(alignment: .trailing) {
            if !beat.isPreviewingProposal {
                Rectangle()
                    .fill(Color.clear)
                    .frame(width: 7, height: h)
                    .contentShape(Rectangle())
                    .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("timeline"))
                        .onChanged { v in
                            if resizing == nil { resizing = (clip.bars, beat.beginGesture()) }
                            guard let r = resizing else { return }
                            let deltaBars = Int((v.translation.width / barW).rounded())
                            beat.resizeClip(clip.id, bars: max(1, r.origBars + deltaBars), gesture: r.gesture)
                        }
                        .onEnded { _ in
                            resizing = nil
                            beat.endGesture()
                            beat.giveKeysBack()
                        })
            }
        }
        .contextMenu {
            Button("피아노 롤에서 열기") {
                beat.selectedClipID = clip.id
                beat.editorTab = .pianoRoll
            }
            if !beat.isPreviewingProposal {
                Button("복제") { beat.duplicateClip(clip.id) }
                if clip.bars >= 2 {
                    Button("가운데에서 분할") { beat.splitClip(clip.id, atBar: clip.start_bar + clip.bars / 2) }
                }
                Button(muted ? "뮤트 끄기" : "뮤트") { beat.toggleClipMute(clip.id) }
                Divider()
                if autoPart {
                    Button("삭제 (자동 반주로 돌아감)", role: .destructive) { beat.deleteClip(clip.id) }
                } else {
                    Button("삭제", role: .destructive) { beat.deleteClip(clip.id) }
                }
            }
        }
        .offset(x: CGFloat(clip.start_bar) * barW + 1.5, y: 3)
        .help(clip.name.isEmpty ? beat.trackName(for: clip.track_id) : clip.name)
    }
}
