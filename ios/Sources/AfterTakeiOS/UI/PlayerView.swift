import AfterTakeCore
import SwiftUI
import UIKit

/// Where the song list leads: a song, its marker list, one marker.
enum StudioRoute: Hashable {
    case song(String)
    case markers(String)
    /// `back` is the name of the screen the marker was opened from (the song's title, or 마커 목록).
    case marker(slug: String, markID: String, back: String)
}

// MARK: - Shared pieces

/// The top row of a screen: where back leads on the left, one or two things on the right.
struct StudioNavRow<Trailing: View>: View {
    var back: String?
    var onBack: () -> Void = {}
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 8) {
            if let back {
                Button(action: onBack) {
                    HStack(spacing: 4) {
                        Text(verbatim: "‹").font(.system(size: 19, weight: .semibold)).offset(y: -1)
                        Text(back).font(.system(size: 15, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                    }
                    .foregroundStyle(StudioTheme.ink)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(back)(으)로 돌아가기")
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
    }
}

/// A grey chip in the top row: 마커 목록 6, 다음 고를 곳 ›.
struct StudioChip: View {
    let text: String
    var count: Int? = nil

    var body: some View {
        HStack(spacing: 6) {
            Text(text).font(.system(size: 15, weight: .semibold))
            if let count { Text(verbatim: "\(count)").font(.system(size: 15, weight: .bold).monospacedDigit()) }
        }
        .foregroundStyle(StudioTheme.ink)
        .lineLimit(1)
        .padding(.horizontal, 12)
        .frame(height: 32)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(StudioTheme.button))
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

/// A screen's title block: the title, one line of facts under it.
struct StudioHeader<Lead: View, Tail: View>: View {
    let title: String
    @ViewBuilder var lead: Lead
    @ViewBuilder var tail: Tail

    var body: some View {
        HStack(alignment: .center, spacing: 9) {
            lead
            Text(title)
                .font(.system(size: 22, weight: .bold))
                .tracking(-0.4)
                .foregroundStyle(StudioTheme.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Spacer(minLength: 4)
            tail
        }
        .padding(.horizontal, 18)
        .padding(.top, 6)
    }
}

/// Seconds to points for one drawn stretch of the song.
struct TimeMap {
    let start: Double
    let pointsPerSecond: CGFloat
    func x(_ t: Double) -> CGFloat { CGFloat(t - start) * pointsPerSecond }
    func time(_ x: CGFloat) -> Double { start + Double(x / pointsPerSecond) }
}

enum WaveDraw {
    /// The outline of min/max columns `range`, `step` of them merged into one point; column i is drawn at `x(i)`.
    static func path(_ bins: WaveBins, range: Range<Int>, step: Int = 1, top: Float, mid: CGFloat, half: CGFloat,
                     x: (Double) -> CGFloat) -> Path {
        var p = Path()
        let lo = max(0, range.lowerBound), hi = min(bins.count, range.upperBound)
        guard hi > lo else { return p }
        let scale = half / CGFloat(max(top, 1e-6))
        let step = max(1, step)
        var upper: [CGPoint] = []
        var lower: [CGPoint] = []
        upper.reserveCapacity((hi - lo) / step + 1)
        lower.reserveCapacity((hi - lo) / step + 1)
        var i = lo
        while i < hi {
            let e = min(hi, i + step)
            var mn = bins.mins[i], mx = bins.maxs[i]
            var j = i + 1
            while j < e {
                if bins.mins[j] < mn { mn = bins.mins[j] }
                if bins.maxs[j] > mx { mx = bins.maxs[j] }
                j += 1
            }
            let px = x(Double(i + e) / 2)
            upper.append(CGPoint(x: px, y: mid - min(half, max(0, CGFloat(mx) * scale)) - 0.5))
            lower.append(CGPoint(x: px, y: mid + min(half, max(0, CGFloat(-mn) * scale)) + 0.5))
            i = e
        }
        p.move(to: upper[0])
        for pt in upper.dropFirst() { p.addLine(to: pt) }
        for pt in lower.reversed() { p.addLine(to: pt) }
        p.closeSubpath()
        return p
    }

    /// The loudest absolute value among columns `range`.
    static func top(_ bins: WaveBins, range: Range<Int>) -> Float {
        let lo = max(0, range.lowerBound), hi = min(bins.count, range.upperBound)
        var t: Float = 0
        var i = lo
        while i < hi {
            t = max(t, abs(bins.mins[i]), abs(bins.maxs[i]))
            i += 1
        }
        return t
    }

    /// Ruler ticks: a small one every quarter of `major`, a tall one with its time every `major` seconds.
    static func ruler(_ ctx: GraphicsContext, map: TimeMap, width: CGFloat, height: CGFloat, duration: Double) {
        let span = Double(width / map.pointsPerSecond)
        let major: Double = span <= 6 ? 1 : span <= 14 ? 2 : span <= 40 ? 5 : 15
        let minor = major / 4
        var k = Int((map.start / minor).rounded(.down))
        let end = map.start + span
        while Double(k) * minor <= end {
            let t = Double(k) * minor
            defer { k += 1 }
            guard t >= 0, duration <= 0 || t <= duration + 0.001 else { continue }
            let x = map.x(t)
            let isMajor = k % 4 == 0
            ctx.fill(Path(CGRect(x: x, y: height - (isMajor ? 11 : 6), width: 1, height: isMajor ? 11 : 6)),
                     with: .color(isMajor ? StudioTheme.sub : StudioTheme.faint))
            if isMajor {
                ctx.draw(Text(Fmt.clock(t)).font(StudioTheme.digits(11.5)).foregroundStyle(StudioTheme.sub),
                         at: CGPoint(x: x + 5, y: 3), anchor: .topLeading)
            }
        }
    }

    /// The sung words as bars with their text; the one being sung in ink. Text that would run into the one before
    /// it is left out (its bar stays).
    static func words(_ ctx: GraphicsContext, lines: [LyricLine], offset: Double, map: TimeMap, width: CGFloat,
                      top: CGFloat, now: Double) {
        var lastTextEnd: CGFloat = -.greatestFiniteMagnitude
        let t0 = map.time(-80), t1 = map.time(width + 20)
        for line in lines where line.end + offset >= t0 && line.start + offset <= t1 {
            for w in line.words {
                let s = w.s + offset, e = w.e + offset
                guard e >= t0, s <= t1 else { continue }
                let x0 = map.x(s), x1 = max(x0 + 2, map.x(e) - 3)
                let current = now >= s && now < e
                ctx.fill(Path(CGRect(x: x0, y: top + 30, width: x1 - x0, height: 2)),
                         with: .color(current ? StudioTheme.ink : StudioTheme.hairline))
                let text = ctx.resolve(Text(w.w).font(.system(size: 15, weight: current ? .bold : .medium))
                    .foregroundStyle(current ? StudioTheme.ink : StudioTheme.soft))
                let size = text.measure(in: CGSize(width: 400, height: 30))
                if x0 >= lastTextEnd + 4 {
                    ctx.draw(text, at: CGPoint(x: x0, y: top + 6), anchor: .topLeading)
                    lastTextEnd = x0 + size.width
                }
            }
        }
    }

    /// The playhead: a line with a small triangle on top.
    static func playhead(_ ctx: GraphicsContext, x: CGFloat, top: CGFloat, bottom: CGFloat) {
        ctx.fill(Path(CGRect(x: x - 0.75, y: top, width: 1.5, height: bottom - top)), with: .color(StudioTheme.playhead))
        var tri = Path()
        tri.move(to: CGPoint(x: x - 6, y: top))
        tri.addLine(to: CGPoint(x: x + 6, y: top))
        tri.addLine(to: CGPoint(x: x, y: top + 8))
        tri.closeSubpath()
        ctx.fill(tri, with: .color(StudioTheme.playhead))
    }
}

extension Mark {
    /// What a marker is called on screen: the user's own words, or its kind when there are none.
    var shownTitle: String {
        let first = note.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        return first.isEmpty ? "\(kind.label) 마커" : first
    }
}

/// A floating notice over a screen.
struct ToastBanner: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 14.5, weight: .medium))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .studioHUD(radius: 10)
            .padding(.horizontal, 20)
            .transition(.opacity)
    }
}

private struct StudioToast: ViewModifier {
    @ObservedObject var store: MobileAppStore
    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let toast = store.toastMessage {
                    ToastBanner(text: toast).padding(.top, 48)
                }
            }
            .animation(.easeOut(duration: 0.2), value: store.toastMessage)
    }
}

extension View {
    /// The store's notices, under the top row (the bottom of every screen holds what is pressed most).
    func studioToast(_ store: MobileAppStore) -> some View { modifier(StudioToast(store: store)) }
}

/// "동기화 대기 2" or "오프라인", when either is true; nothing when the Mac has everything.
private struct SyncNote: View {
    @ObservedObject var store: MobileAppStore
    let slug: String

    var body: some View {
        if let pending = store.pendingOpsBySlug[slug]?.count, pending > 0 {
            StudioBadge("동기화 대기 \(pending)", color: StudioTheme.caution, size: 12.5, dot: true)
                .accessibilityLabel("Mac에 아직 보내지 못한 변경 \(pending)개")
        } else if !store.isOnline {
            StudioBadge("오프라인", color: StudioTheme.caution, size: 12.5, dot: true)
        }
    }
}

private struct LoadingSong: View {
    var body: some View {
        VStack(spacing: 12) {
            Spacer()
            ProgressView().tint(StudioTheme.sub)
            Text("곡 불러오는 중…").font(.system(size: 15)).foregroundStyle(StudioTheme.sub)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Song screen

/// The song: the original drawn around the playhead, the lyrics, the transport and 마커 추가.
struct PlayerView: View {
    @ObservedObject var store: MobileAppStore
    let slug: String
    @Binding var path: [StudioRoute]
    @Environment(\.dismiss) private var dismiss
    @State private var loaded = false

    var body: some View {
        VStack(spacing: 0) {
            StudioNavRow(back: "곡 목록", onBack: { dismiss() }) {
                if let state = shownState {
                    moreMenu(state: state)
                    Button {
                        path.append(.markers(slug))
                    } label: {
                        StudioChip(text: "마커 목록", count: state.marks.count)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("마커 목록, \(state.marks.count)개")
                }
            }

            if let state = shownState {
                StudioHeader(title: state.project.title, lead: {}, tail: {})
                SongStatusLine(store: store, clock: store.clock, state: state, slug: slug)
                    .padding(.horizontal, 18)
                    .padding(.top, 4)
                    .padding(.bottom, 12)

                SongTimeline(store: store, clock: store.clock, state: state) { mark in
                    path.append(.marker(slug: slug, markID: mark.id, back: state.project.title))
                }
                .frame(minHeight: SongTimeline.fixedHeight + 96, maxHeight: SongTimeline.fixedHeight + 190)
                .layoutPriority(1)

                LyricLines(store: store, clock: store.clock, state: state)
                    .frame(minHeight: 84, maxHeight: .infinity)

                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    BigTime(clock: store.clock, size: 30)
                    Text(verbatim: "/ \(Fmt.clock(state.project.duration))")
                        .font(StudioTheme.digits(14, weight: .semibold))
                        .foregroundStyle(StudioTheme.sub)
                    Spacer(minLength: 8)
                    heardTag(state: state)
                }
                .padding(.horizontal, 18)
                .padding(.top, 6)
                .padding(.bottom, 14)

                transportRow(state: state)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 16)

                Button("마커 추가") {
                    store.quickMarkHere(kind: store.quickKind)
                }
                .buttonStyle(StudioPrimaryButtonStyle(fullWidth: true))
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
                .accessibilityLabel("지금 위치에 \(store.quickKind.label) 마커 추가")
            } else {
                LoadingSong()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(StudioTheme.canvas.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .studioToast(store)
        .task(id: slug) {
            if !loaded || store.activeSlug != slug {
                loaded = true
                await store.loadProject(slug: slug)
            }
            #if DEBUG
            if store.demoScreen == "player" { store.applyDemoPose() }
            #endif
        }
    }

    private var shownState: LinkProjectState? { store.activeSlug == slug ? store.projectState : nil }

    /// What is heard when it is not the original: said next to the time, since the lanes always draw the original.
    @ViewBuilder
    private func heardTag(state: LinkProjectState) -> some View {
        if store.selectedAssetID != "original",
           let asset = state.assets.first(where: { $0.asset_id == store.selectedAssetID }) {
            HStack(spacing: 5) {
                if store.loadingAssetIDs.contains(asset.asset_id) { ProgressView().controlSize(.mini) }
                Text(store.hearDifference ? "듣는 중 \(asset.label)의 차이" : "듣는 중 \(asset.label)")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(store.hearDifference ? StudioTheme.fixed : StudioTheme.heardText)
                    .lineLimit(1)
            }
        }
    }

    private func transportRow(state: LinkProjectState) -> some View {
        let loopMark = loopTarget(state: state)
        return HStack(spacing: 10) {
            Button {
                store.seek(to: 0)
            } label: {
                StudioToStartGlyph().fill(StudioTheme.ink).frame(width: 18, height: 18)
            }
            .buttonStyle(StudioTransportKeyStyle())
            .accessibilityLabel("처음으로")

            Button { store.jump(by: -5) } label: { Text(verbatim: "−5") }
                .buttonStyle(StudioTransportKeyStyle())
                .accessibilityLabel("5초 뒤로")

            PlayKey(store: store, width: 60, height: 48)

            Button { store.jump(by: 5) } label: { Text(verbatim: "+5") }
                .buttonStyle(StudioTransportKeyStyle())
                .accessibilityLabel("5초 앞으로")

            Spacer(minLength: 4)

            Button("구간 반복") {
                if store.looping {
                    store.looping = false
                } else if let loopMark {
                    store.selectMark(loopMark, seekToStart: false, loop: true)
                }
            }
            .buttonStyle(StudioToggleButtonStyle(on: store.looping))
            .disabled(!store.looping && loopMark == nil)
            .accessibilityAddTraits(store.looping ? .isSelected : [])
            .accessibilityHint("마커 구간을 되풀이해 들어요")
        }
    }

    /// The marker 구간 반복 would loop: the one the playhead is in, else the one last opened. A point has no range.
    private func loopTarget(state: LinkProjectState) -> Mark? {
        let t = store.currentTime
        if let under = state.marks.first(where: { !$0.isPoint && t >= $0.start - 0.05 && t <= $0.end + 0.05 }) { return under }
        return state.marks.first { $0.id == store.selectedMarkID && !$0.isPoint }
    }

    /// 더 보기: what the screen has no room to draw. What to hear (원본, 완성본, how streaming services sound, fixed
    /// versions that belong to no marker), 차이 듣기, 음량 맞추기, the speed, the kind 마커 추가 gives, and asking the
    /// Mac for a 완성본.
    private func moreMenu(state: LinkProjectState) -> some View {
        let master = state.assets.first { $0.asset_id == "master" }
        let loose = state.candidates.filter { c in c.mark_id == nil || !state.marks.contains { $0.id == c.mark_id } }
        return Menu {
            Section("듣는 소리") {
                hearItem("원본", assetID: "original")
                if master != nil {
                    hearItem(masterLabel(state), assetID: "master")
                }
                ForEach(state.codec?.versions ?? []) { v in
                    hearItem("\(v.service) (\(v.codec.uppercased()) \(v.kbps)kbps)", assetID: "codec:\(v.preset)")
                }
                ForEach(loose) { c in
                    if state.assets.contains(where: { $0.asset_id == "cand:\(c.id)" }) {
                        hearItem(c.shownLabel, assetID: "cand:\(c.id)")
                    }
                }
            }
            Section {
                Toggle("차이 듣기", isOn: Binding(
                    get: { store.hearDifference },
                    set: { store.hearDifference = $0 }
                ))
                .disabled(store.selectedAssetID == "original")
                Toggle("음량 맞추기", isOn: $store.loudnessMatch)
            }
            Section {
                Picker("속도", selection: $store.speed) {
                    ForEach(MobileAppStore.speeds, id: \.self) { s in Text(Fmt.speed(s)).tag(s) }
                }
                .pickerStyle(.menu)
                Picker("새 마커 유형", selection: $store.quickKind) {
                    ForEach(MarkKind.allCases) { k in Text(k.label).tag(k) }
                }
                .pickerStyle(.menu)
            }
            Section {
                Button(state.master == nil ? "Mac에서 완성본 만들기" : "Mac에서 완성본 다시 만들기") {
                    store.triggerMaster()
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(StudioTheme.ink)
                .frame(width: 36, height: 32)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(StudioTheme.button))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("더 보기")
    }

    private func masterLabel(_ state: LinkProjectState) -> String {
        if let lufs = state.master?.loudness.after.i { return String(format: "완성본 (%.1f LUFS)", lufs) }
        return "완성본"
    }

    private func hearItem(_ title: String, assetID: String) -> some View {
        Button {
            store.selectSource(assetID: assetID)
        } label: {
            if store.selectedAssetID == assetID {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }
}

/// The ink play key.
private struct PlayKey: View {
    @ObservedObject var store: MobileAppStore
    var width: CGFloat
    var height: CGFloat

    var body: some View {
        Button {
            store.togglePlay()
        } label: {
            StudioPlayGlyph(playing: store.isPlaying)
                .fill(StudioTheme.primaryInk)
                .frame(width: 18, height: 18)
        }
        .buttonStyle(StudioTransportKeyStyle(primary: true, width: width, height: height))
        .accessibilityLabel(store.isPlaying ? "일시정지" : "재생")
    }
}

/// The time under the playhead, to a tenth of a second.
private struct BigTime: View {
    @ObservedObject var clock: MobilePlayClock
    var size: CGFloat
    var body: some View {
        Text(Fmt.time(clock.time))
            .font(StudioTheme.digits(size, weight: .bold))
            .tracking(-0.5)
            .foregroundStyle(StudioTheme.ink)
            .accessibilityLabel("지금 \(Fmt.time(clock.time))")
    }
}

/// One line under the song's title: the section being sung, what is left to choose, and the sync state.
private struct SongStatusLine: View {
    @ObservedObject var store: MobileAppStore
    @ObservedObject var clock: MobilePlayClock
    let state: LinkProjectState
    let slug: String

    var body: some View {
        HStack(spacing: 8) {
            Text(facts)
                .font(StudioTheme.digits(13.5))
                .foregroundStyle(StudioTheme.sub)
                .lineLimit(1)
            Spacer(minLength: 4)
            SyncNote(store: store, slug: slug)
        }
    }

    private var facts: String {
        var parts: [String] = []
        if let section = store.lyricLine(at: clock.time)?.line.section, !section.isEmpty {
            parts.append(Names.section(section))
        }
        let phases = state.marks.map { MarkPhase.of($0, candidates: state.candidates) }
        let toChoose = phases.filter { if case .choose = $0 { return true } else { return false } }.count
        if toChoose > 0 {
            parts.append("고를 것 \(toChoose)")
        } else if state.marks.isEmpty {
            parts.append("마커 없음")
        } else if phases.allSatisfy(\.isDone) {
            parts.append("마커 \(state.marks.count)곳 모두 끝남")
        } else {
            parts.append("마커 \(state.marks.count)곳")
        }
        return parts.joined(separator: ", ")
    }
}

/// The song around the playhead: the whole song as a strip, then the ruler, the marker flags, the original as left
/// and right lanes, and the sung words. The playhead stands in the middle and the song moves under it.
private struct SongTimeline: View {
    @ObservedObject var store: MobileAppStore
    @ObservedObject var clock: MobilePlayClock
    let state: LinkProjectState
    var onOpenMark: (Mark) -> Void

    static let overviewHeight: CGFloat = 46
    static let rulerHeight: CGFloat = 24
    static let flagHeight: CGFloat = 26
    static let wordHeight: CGFloat = 38
    static let fixedHeight = overviewHeight + rulerHeight + flagHeight + wordHeight
    static let pointsPerSecond: CGFloat = 122

    @State private var dragFrom: Double?
    @State private var wasPlaying = false

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let lanes = max(60, geo.size.height - Self.fixedHeight)
            let map = TimeMap(start: clock.time - Double(width / 2 / Self.pointsPerSecond),
                              pointsPerSecond: Self.pointsPerSecond)
            VStack(spacing: 0) {
                SongOverview(store: store, state: state, now: clock.time,
                             visible: Double(width / Self.pointsPerSecond))
                    .frame(height: Self.overviewHeight)
                ZStack(alignment: .topLeading) {
                    Canvas { ctx, size in
                        draw(ctx, size: size, map: map, lanes: lanes)
                    }
                    .contentShape(Rectangle())
                    .gesture(scrub(map: map))
                    .accessibilityElement()
                    .accessibilityLabel("원본 파형")
                    .accessibilityValue(Fmt.time(clock.time))
                    .accessibilityHint("끌어서 듣는 위치를 옮겨요")
                    .accessibilityAdjustableAction { direction in
                        store.jump(by: direction == .increment ? 1 : -1)
                    }
                    flags(map: map, width: width)
                        .offset(y: Self.rulerHeight)
                }
                .clipped()
            }
        }
        .overlay(alignment: .top) { Rectangle().fill(StudioTheme.line2).frame(height: 1) }
        .overlay(alignment: .bottom) { Rectangle().fill(StudioTheme.line2).frame(height: 1) }
    }

    private func scrub(map: TimeMap) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                if dragFrom == nil { dragFrom = clock.time }
                guard let from = dragFrom, abs(v.translation.width) > 3 else { return }
                store.seek(to: from - Double(v.translation.width / Self.pointsPerSecond))
            }
            .onEnded { v in
                if abs(v.translation.width) <= 3, abs(v.translation.height) <= 3, let from = dragFrom {
                    // a tap: go where the finger is
                    let t = from + Double((v.location.x - map.x(from)) / Self.pointsPerSecond)
                    store.seek(to: t)
                }
                dragFrom = nil
            }
    }

    private func flags(map: TimeMap, width: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            Color.clear.frame(width: width, height: Self.flagHeight)
            ForEach(Array(state.marks.enumerated()), id: \.element.id) { idx, mark in
                let x = map.x(mark.start)
                if x > -220, x < width + 4 {
                    Button {
                        onOpenMark(mark)
                    } label: {
                        SongFlag(number: idx + 1, title: mark.shownTitle,
                                 look: MarkPhase.of(mark, candidates: state.candidates).look)
                            .frame(height: Self.flagHeight)
                            .contentShape(Rectangle().inset(by: -9))
                    }
                    .buttonStyle(.plain)
                    .offset(x: x)
                    .accessibilityLabel("마커 \(idx + 1), \(mark.shownTitle)")
                    .accessibilityHint("이 마커를 열어요")
                }
            }
        }
        .frame(width: width, height: Self.flagHeight, alignment: .topLeading)
    }

    private func draw(_ ctx: GraphicsContext, size: CGSize, map: TimeMap, lanes: CGFloat) {
        let w = size.width
        let duration = state.project.duration
        let rulerBottom = Self.rulerHeight
        let lanesTop = rulerBottom + Self.flagHeight
        let wordsTop = lanesTop + lanes

        // ruler
        ctx.fill(Path(CGRect(x: 0, y: 0, width: w, height: rulerBottom)), with: .color(StudioTheme.surface))
        WaveDraw.ruler(ctx, map: map, width: w, height: rulerBottom, duration: duration)
        for y in [rulerBottom, lanesTop, wordsTop] {
            ctx.fill(Path(CGRect(x: 0, y: y - 0.5, width: w, height: 1)), with: .color(StudioTheme.line2))
        }
        ctx.fill(Path(CGRect(x: 0, y: rulerBottom, width: w, height: size.height - rulerBottom)),
                 with: .color(StudioTheme.lane.opacity(0.0001)))

        // the original, where the song is
        let x0 = max(0, map.x(0)), x1 = min(w, map.x(duration))
        let region = CGRect(x: x0, y: lanesTop + 8, width: max(0, x1 - x0), height: lanes - 17)
        if region.width > 0 {
            ctx.fill(Path(region), with: .color(StudioTheme.waveFill))
            ctx.fill(Path(CGRect(x: region.minX, y: region.minY, width: region.width, height: 1)), with: .color(StudioTheme.waveEdge))
            ctx.fill(Path(CGRect(x: region.minX, y: region.maxY - 1, width: region.width, height: 1)), with: .color(StudioTheme.waveEdge))
            var clip = ctx
            clip.clip(to: Path(region))
            if let wave = store.songWave {
                let spb = wave.secondsPerBin
                let lo = max(0, Int(map.time(0) / spb) - 1), hi = min(wave.mono.count, Int(map.time(w) / spb) + 2)
                let n = wave.channels.count
                let laneH = region.height / CGFloat(n)
                for (c, bins) in wave.channels.enumerated() {
                    let top = region.minY + CGFloat(c) * laneH
                    if c > 0 {
                        ctx.fill(Path(CGRect(x: region.minX, y: top - 0.5, width: region.width, height: 1)),
                                 with: .color(StudioTheme.waveEdge))
                    }
                    if hi > lo {
                        let path = WaveDraw.path(bins, range: lo..<hi, top: wave.top, mid: top + laneH / 2,
                                                 half: laneH / 2 - 4) { map.x($0 * spb) }
                        clip.fill(path, with: .color(StudioTheme.wave))
                    }
                    if n > 1 {
                        let label = ctx.resolve(Text(verbatim: c == 0 ? "L" : "R").font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(StudioTheme.wave))
                        let plate = CGRect(x: 6, y: top + 4, width: 15, height: 15)
                        ctx.fill(Path(roundedRect: plate, cornerRadius: 3), with: .color(StudioTheme.lane))
                        ctx.draw(label, at: CGPoint(x: plate.midX, y: plate.midY), anchor: .center)
                    }
                }
            } else if let peaks = store.localPeaks ?? state.peaks, peaks.mins.count == peaks.maxs.count, !peaks.mins.isEmpty,
                      duration > 0 {
                // before the audio is decoded the phone has only the Mac's mixed outline of the whole song
                let bins = WaveBins(mins: peaks.mins, maxs: peaks.maxs)
                let per = duration / Double(bins.count)
                let lo = max(0, Int(map.time(0) / per) - 1), hi = min(bins.count, Int(map.time(w) / per) + 2)
                if hi > lo {
                    let path = WaveDraw.path(bins, range: lo..<hi, top: max(peaks.top, 1e-6), mid: region.midY,
                                             half: region.height / 2 - 6) { map.x($0 * per) }
                    clip.fill(path, with: .color(StudioTheme.wave.opacity(0.55)))
                }
                if store.loadingAssetIDs.contains("original") {
                    ctx.draw(Text("원본 불러오는 중…").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(StudioTheme.sub),
                             at: CGPoint(x: 10, y: region.minY + 6), anchor: .topLeading)
                }
            }
        }

        // the sung words
        if let lines = state.lyrics?.lines {
            WaveDraw.words(ctx, lines: lines, offset: state.lyrics_offset, map: map, width: w, top: wordsTop, now: clock.time)
        }

        // markers: a range is tinted from the ruler down, a point is a line
        for mark in state.marks {
            let a = map.x(mark.start), b = map.x(mark.end)
            guard b >= 0, a <= w else { continue }
            let done = mark.status == "resolved"
            if mark.isPoint {
                ctx.fill(Path(CGRect(x: a - 0.75, y: rulerBottom, width: 1.5, height: size.height - rulerBottom)),
                         with: .color(done ? StudioTheme.dim : StudioTheme.markTone))
            } else {
                ctx.fill(Path(CGRect(x: a, y: 0, width: b - a, height: size.height)),
                         with: .color(done ? StudioTheme.selection : StudioTheme.markSoft))
            }
        }

        WaveDraw.playhead(ctx, x: w / 2, top: 0, bottom: size.height)
    }
}

/// A marker's flag on the song: its number and its name, starting where the marker starts.
private struct SongFlag: View {
    let number: Int
    let title: String
    let look: StudioFlag.Look

    var body: some View {
        let shape = UnevenRoundedRectangle(topLeadingRadius: 0, bottomLeadingRadius: 0, bottomTrailingRadius: 5,
                                           topTrailingRadius: 5, style: .continuous)
        let ink = look == .choose ? StudioTheme.markInk : look == .done ? StudioTheme.canvas : StudioTheme.markTone
        HStack(spacing: 6) {
            Text(verbatim: "\(number)").font(.system(size: 12, weight: .bold).monospacedDigit())
            Text(title).font(.system(size: 12, weight: .bold)).lineLimit(1)
        }
        .foregroundStyle(ink)
        .padding(.leading, 6).padding(.trailing, 8)
        .frame(height: 20)
        .frame(maxWidth: 200, alignment: .leading)
        .fixedSize()
        .background(shape.fill(look == .choose ? StudioTheme.markTone : look == .done ? StudioTheme.dim : StudioTheme.lane))
        .overlay(shape.strokeBorder(look == .hollow ? StudioTheme.markTone : Color.clear, lineWidth: 1.5))
    }
}

/// The whole song as a strip: where the screen is looking (the bracket) and where the markers are (the dots).
private struct SongOverview: View {
    @ObservedObject var store: MobileAppStore
    let state: LinkProjectState
    let now: Double
    let visible: Double

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let duration = max(state.project.duration, 0.001)
            Canvas { ctx, size in
                ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(StudioTheme.surface))
                let inset: CGFloat = 0
                let usable = size.width - inset * 2
                if let peaks = store.localPeaks ?? state.peaks, peaks.mins.count == peaks.maxs.count, !peaks.mins.isEmpty {
                    let bars = max(1, Int(usable / 3.4))
                    let top = max(peaks.top, 1e-6)
                    for b in 0..<bars {
                        let a = b * peaks.mins.count / bars, e = max(a + 1, (b + 1) * peaks.mins.count / bars)
                        var v: Float = 0
                        for i in a..<min(e, peaks.mins.count) { v = max(v, abs(peaks.mins[i]), abs(peaks.maxs[i])) }
                        let h = max(2, CGFloat(min(1, v / top)) * 30)
                        let x = inset + CGFloat(b) * usable / CGFloat(bars)
                        ctx.fill(Path(roundedRect: CGRect(x: x, y: 28 - h / 2 - 2, width: 2, height: h), cornerRadius: 1),
                                 with: .color(StudioTheme.faint))
                    }
                } else {
                    ctx.fill(Path(CGRect(x: 0, y: 25.5, width: size.width, height: 1)), with: .color(StudioTheme.faint))
                }
                // where the screen is looking
                let vw = max(10, CGFloat(visible / duration) * usable)
                let vx = min(max(0, inset + CGFloat(now / duration) * usable - vw / 2), size.width - vw)
                let view = CGRect(x: vx, y: 10, width: vw, height: 32)
                ctx.fill(Path(roundedRect: view, cornerRadius: 5), with: .color(StudioTheme.sub.opacity(0.16)))
                ctx.stroke(Path(roundedRect: view.insetBy(dx: 0.75, dy: 0.75), cornerRadius: 5), with: .color(StudioTheme.ink),
                           lineWidth: 1.5)
                // the markers
                for mark in state.marks {
                    let look = MarkPhase.of(mark, candidates: state.candidates).look
                    let dot = CGRect(x: inset + CGFloat(mark.start / duration) * usable - 3, y: 38, width: 6, height: 6)
                    switch look {
                    case .choose: ctx.fill(Path(ellipseIn: dot), with: .color(StudioTheme.markTone))
                    case .done: ctx.fill(Path(ellipseIn: dot), with: .color(StudioTheme.dim))
                    case .hollow:
                        ctx.fill(Path(ellipseIn: dot), with: .color(StudioTheme.surface))
                        ctx.stroke(Path(ellipseIn: dot.insetBy(dx: 0.75, dy: 0.75)), with: .color(StudioTheme.markTone), lineWidth: 1.5)
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                store.seek(to: Double(min(max(0, v.location.x / w), 1)) * duration)
            })
            .accessibilityElement()
            .accessibilityLabel("곡 전체")
            .accessibilityHint("누르거나 끌어서 듣는 위치를 옮겨요")
        }
    }
}

/// The lyrics as lines: the one being sung large with its word in ink, the others smaller. Tap a line to go there.
/// Hold a line to start a marker over lines, then tap the line it ends on (the same line marks that line alone).
private struct LyricLines: View {
    @ObservedObject var store: MobileAppStore
    @ObservedObject var clock: MobilePlayClock
    let state: LinkProjectState

    @State private var rangeStart: (index: Int, start: Double)?

    var body: some View {
        let lines = state.lyrics?.lines ?? []
        if lines.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("가사가 없어요").font(.system(size: 16, weight: .semibold)).foregroundStyle(StudioTheme.sub)
                Text("파형을 끌어 위치를 옮기고 마커 추가로 걸리는 곳을 남길 수 있어요.")
                    .font(.system(size: 13.5)).foregroundStyle(StudioTheme.sub)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 18).padding(.top, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            let off = state.lyrics_offset
            let current = store.lyricLine(at: clock.time)?.index
            VStack(spacing: 0) {
                if let anchor = rangeStart, anchor.index < lines.count {
                    HStack(spacing: 10) {
                        Text("\(anchor.index + 1)번째 줄부터예요. 끝 줄을 눌러 주세요.")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(StudioTheme.ink)
                            .lineLimit(2)
                        Spacer(minLength: 4)
                        Button("취소") { rangeStart = nil }
                            .buttonStyle(StudioTextButtonStyle())
                    }
                    .padding(.leading, 18).padding(.trailing, 12)
                    .background(StudioTheme.markSoft)
                }
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(lines.enumerated()), id: \.offset) { idx, line in
                                lineText(line, isNow: idx == current, off: off)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.vertical, 3)
                                    .padding(.horizontal, 18)
                                    .background(rangeStart?.index == idx ? StudioTheme.markSoft : Color.clear)
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        if rangeStart != nil {
                                            markFromLine(idx, lines: lines, offset: off)
                                        } else {
                                            store.seek(to: max(0, line.start + off))
                                        }
                                    }
                                    .onLongPressGesture {
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                        rangeStart = (idx, line.start + off)
                                    }
                                    .id(idx)
                                    .accessibilityAddTraits(.isButton)
                                    .accessibilityHint("눌러서 이 줄로 가요. 길게 누르면 여기서부터 마커를 잡아요")
                            }
                        }
                        .padding(.top, 11)
                        .padding(.bottom, 24)
                    }
                    .onChange(of: current) { _, next in
                        guard let next else { return }
                        withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(max(0, next - 1), anchor: .top) }
                    }
                    .onAppear {
                        if let current { proxy.scrollTo(max(0, current - 1), anchor: .top) }
                    }
                    .onChange(of: state.lyrics) { _, _ in rangeStart = nil }
                    // the list runs on under the time: its last line fades out instead of being cut through
                    .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.8),
                                                 .init(color: .clear, location: 1)],
                                         startPoint: .top, endPoint: .bottom))
                }
            }
        }
    }

    private func lineText(_ line: LyricLine, isNow: Bool, off: Double) -> Text {
        guard isNow else {
            return Text(line.text).font(.system(size: 16, weight: .medium)).foregroundStyle(StudioTheme.sub)
        }
        guard !line.words.isEmpty else {
            return Text(line.text).font(.system(size: 20, weight: .bold)).foregroundStyle(StudioTheme.ink)
        }
        let t = clock.time - off
        let sung = line.words.lastIndex { $0.s <= t }
        var out = Text(verbatim: "")
        for (i, w) in line.words.enumerated() {
            let piece = Text(verbatim: i == 0 ? w.w : " " + w.w)
            out = out + (i == sung
                ? piece.font(.system(size: 20, weight: .bold)).foregroundStyle(StudioTheme.ink)
                : piece.font(.system(size: 20, weight: .semibold)).foregroundStyle(StudioTheme.sub))
        }
        return out
    }

    private func markFromLine(_ idx: Int, lines: [LyricLine], offset: Double) {
        guard lines.indices.contains(idx) else {
            rangeStart = nil
            return
        }
        if let anchor = rangeStart, lines.indices.contains(anchor.index),
           abs((lines[anchor.index].start + offset) - anchor.start) < 0.05 {
            let lo = min(anchor.index, idx)
            let hi = max(anchor.index, idx)
            let s = max(0, lines[lo].start + offset)
            let e = max(s, lines[hi].end + offset)
            store.markLyricRange(start: s, end: e, kind: store.quickKind)
        }
        rangeStart = nil
    }
}

// MARK: - Marker list

/// Every marker of the song by where it stands: 고를 것, 요청 대기, 새 마커, 끝남.
struct MarkListView: View {
    @ObservedObject var store: MobileAppStore
    let slug: String
    @Binding var path: [StudioRoute]
    @Environment(\.dismiss) private var dismiss
    @State private var infoMarkID: String?

    private struct Group: Identifiable {
        let id: Int
        let title: String
        var rows: [(number: Int, mark: Mark, phase: MarkPhase)]
    }

    var body: some View {
        VStack(spacing: 0) {
            StudioNavRow(back: shownState?.project.title ?? "곡", onBack: { dismiss() }) {
                if let next = store.nextToChoose(), shownState != nil {
                    Button {
                        path.append(.marker(slug: slug, markID: next.id, back: "마커 목록"))
                    } label: {
                        StudioChip(text: "다음 고를 곳 ›")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("다음 고를 곳")
                }
            }
            if let state = shownState {
                let phases = state.marks.map { MarkPhase.of($0, candidates: state.candidates) }
                let done = phases.filter(\.isDone).count
                StudioHeader(title: "마커 목록", lead: {}, tail: { SyncNote(store: store, slug: slug) })
                VStack(alignment: .leading, spacing: 10) {
                    Text(state.marks.isEmpty ? "마커 없음" : "\(state.marks.count)곳 중 \(done)곳 끝남")
                        .font(StudioTheme.digits(13.5))
                        .foregroundStyle(StudioTheme.sub)
                    if !state.marks.isEmpty {
                        HStack(spacing: 4) {
                            ForEach(0..<state.marks.count, id: \.self) { i in
                                Capsule().fill(i < done ? StudioTheme.fixed : StudioTheme.faint).frame(height: 5)
                            }
                        }
                        .accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 18)
                .padding(.top, 4)
                .padding(.bottom, 12)

                if state.marks.isEmpty {
                    VStack(spacing: 6) {
                        Spacer()
                        Text("아직 마커가 없어요").font(.system(size: 17, weight: .bold)).foregroundStyle(StudioTheme.ink)
                        Text("들으면서 걸리는 순간에 마커 추가를 눌러 보세요. Mac으로 바로 보내져요.")
                            .font(.system(size: 14.5)).foregroundStyle(StudioTheme.sub)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                    }
                    .padding(.horizontal, 32)
                } else {
                    list(state: state, phases: phases)
                }
                MiniPlayerBar(store: store, clock: store.clock, state: state)
            } else {
                LoadingSong()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(StudioTheme.canvas.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .studioToast(store)
        .task(id: slug) {
            if store.activeSlug != slug || store.projectState == nil { await store.loadProject(slug: slug) }
            #if DEBUG
            if store.demoScreen == "list" { store.applyDemoPose() }
            #endif
        }
        .sheet(item: Binding(get: { infoMarkID.map(IdentifiableMarkID.init) }, set: { infoMarkID = $0?.id })) { item in
            MarkInfoSheet(store: store, markID: item.id)
        }
    }

    private var shownState: LinkProjectState? { store.activeSlug == slug ? store.projectState : nil }

    private func groups(state: LinkProjectState, phases: [MarkPhase]) -> [Group] {
        var out = [Group(id: 0, title: "고를 것", rows: []), Group(id: 1, title: "요청 대기", rows: []),
                   Group(id: 2, title: "새 마커", rows: []), Group(id: 3, title: "끝남", rows: [])]
        for (i, mark) in state.marks.enumerated() {
            let phase = phases[i]
            let g: Int
            switch phase {
            case .choose: g = 0
            case .waiting: g = 1
            case .fresh: g = 2
            case .chosen, .keptOriginal: g = 3
            }
            out[g].rows.append((i + 1, mark, phase))
        }
        return out.filter { !$0.rows.isEmpty }
    }

    private func list(state: LinkProjectState, phases: [MarkPhase]) -> some View {
        List {
            ForEach(groups(state: state, phases: phases)) { group in
                Text(verbatim: "\(group.title) \(group.rows.count)")
                    .font(StudioTheme.digits(13, weight: .semibold))
                    .foregroundStyle(StudioTheme.sub)
                    .padding(.top, 10)
                    .listRowInsets(EdgeInsets(top: 0, leading: 18, bottom: 6, trailing: 18))
                    .listRowSeparator(.hidden)
                    .listRowBackground(StudioTheme.canvas)
                    .accessibilityAddTraits(.isHeader)
                ForEach(group.rows, id: \.mark.id) { row in
                    MarkRow(number: row.number, mark: row.mark, phase: row.phase, place: store.place(of: row.mark),
                            selected: row.mark.id == store.selectedMarkID)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            path.append(.marker(slug: slug, markID: row.mark.id, back: "마커 목록"))
                        }
                        .listRowInsets(EdgeInsets())
                        .listRowSeparator(.hidden)
                        .listRowBackground(row.mark.id == store.selectedMarkID ? StudioTheme.selected : StudioTheme.canvas)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                store.deleteMark(row.mark.id)
                            } label: {
                                Label("삭제", systemImage: "trash")
                            }
                            .tint(StudioTheme.accent)
                            Button {
                                infoMarkID = row.mark.id
                            } label: {
                                Label("자세히", systemImage: "slider.horizontal.3")
                            }
                            .tint(StudioTheme.dim)
                        }
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            if row.phase.isDone {
                                Button {
                                    store.reopenMark(row.mark.id)
                                } label: {
                                    Label("다시 열기", systemImage: "arrow.uturn.backward")
                                }
                                .tint(StudioTheme.dim)
                            } else {
                                Button {
                                    store.chooseCandidate(markID: row.mark.id, candidateID: nil)
                                } label: {
                                    Label("원본 유지", systemImage: "checkmark")
                                }
                                .tint(StudioTheme.fixed)
                            }
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.isButton)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 10)
        .background(StudioTheme.canvas)
    }
}

private struct IdentifiableMarkID: Identifiable {
    let id: String
}

/// One marker in the list: its flag, its name, its kind and place, when it is, and where it stands.
private struct MarkRow: View {
    let number: Int
    let mark: Mark
    let phase: MarkPhase
    let place: String
    let selected: Bool

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(StudioTheme.line2).frame(height: 1)
            HStack(spacing: 12) {
                StudioFlag(number: number, look: phase.look, size: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(mark.shownTitle)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(StudioTheme.ink)
                        .lineLimit(1)
                    Text(verbatim: "\(mark.kind.label), \(place)")
                        .font(.system(size: 13))
                        .foregroundStyle(StudioTheme.sub)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(Fmt.time(mark.start))
                        .font(StudioTheme.digits(13))
                        .foregroundStyle(StudioTheme.sub)
                    Text(status)
                        .font(StudioTheme.digits(13, weight: .semibold))
                        .foregroundStyle(statusColor)
                }
            }
            .padding(.horizontal, 18)
            .frame(minHeight: 61)
        }
    }

    private var status: String {
        switch phase {
        case .choose(let n): return "수정본 \(n)개"
        case .waiting: return "요청 대기"
        case .fresh: return "새 마커"
        case .chosen: return "선택됨"
        case .keptOriginal: return "원본 유지"
        }
    }

    private var statusColor: Color {
        switch phase {
        case .choose: return StudioTheme.ink
        case .waiting, .fresh: return StudioTheme.sub
        case .chosen: return StudioTheme.heardText
        case .keptOriginal: return StudioTheme.sub
        }
    }
}

/// The small player under the marker list: play, the line being sung, the time, and 마커 추가.
private struct MiniPlayerBar: View {
    @ObservedObject var store: MobileAppStore
    @ObservedObject var clock: MobilePlayClock
    let state: LinkProjectState

    var body: some View {
        HStack(spacing: 12) {
            PlayKey(store: store, width: 48, height: 48)
            VStack(alignment: .leading, spacing: 2) {
                Text(store.lyricLine(at: clock.time)?.line.text ?? state.project.title)
                    .font(.system(size: 14.5, weight: .bold))
                    .foregroundStyle(StudioTheme.ink)
                    .lineLimit(1)
                Text(verbatim: "\(Fmt.time(clock.time)) / \(Fmt.clock(state.project.duration))")
                    .font(StudioTheme.digits(12.5))
                    .foregroundStyle(StudioTheme.sub)
            }
            Spacer(minLength: 4)
            Button("마커 추가") {
                store.quickMarkHere(kind: store.quickKind)
            }
            .buttonStyle(StudioPrimaryButtonStyle(compact: true))
            .accessibilityLabel("지금 위치에 \(store.quickKind.label) 마커 추가")
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .background(StudioTheme.surface.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) { Rectangle().fill(StudioTheme.hairline).frame(height: 1) }
    }
}

// MARK: - Marker screen

/// One marker: the original around it with what the heard fixed version took away right under it, the one switch
/// between 원본 and a fixed version, a row per fixed version, and the choice.
struct MarkView: View {
    @ObservedObject var store: MobileAppStore
    let slug: String
    let back: String
    @Environment(\.dismiss) private var dismiss
    @State private var markID: String
    @State private var showInfo = false

    init(store: MobileAppStore, slug: String, markID: String, back: String) {
        self.store = store
        self.slug = slug
        self.back = back
        _markID = State(initialValue: markID)
    }

    var body: some View {
        VStack(spacing: 0) {
            StudioNavRow(back: back, onBack: { dismiss() }) {
                if let next = store.nextToChoose(after: markID), shownState != nil {
                    Button {
                        markID = next.id
                    } label: {
                        Text("다음 고를 곳 ›")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(StudioTheme.ink)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("다음 고를 곳")
                }
            }
            if let state = shownState, let mark = state.marks.first(where: { $0.id == markID }) {
                content(state: state, mark: mark)
            } else if shownState != nil {
                VStack(spacing: 8) {
                    Spacer()
                    Text("이 마커는 지워졌어요").font(.system(size: 16, weight: .semibold)).foregroundStyle(StudioTheme.sub)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                LoadingSong()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(StudioTheme.canvas.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .studioToast(store)
        .task(id: markID) {
            if store.activeSlug != slug || store.projectState == nil { await store.loadProject(slug: slug) }
            if let mark = shownState?.marks.first(where: { $0.id == markID }) { store.openMark(mark) }
            #if DEBUG
            if store.demoScreen == "marker" || store.demoScreen == "info" { store.applyDemoPose() }
            if store.demoScreen == "info" { showInfo = true }
            #endif
        }
        .onChange(of: shownState?.marks.first { $0.id == markID }) { _, _ in store.prepareFixWaves() }
        .onChange(of: shownState?.candidates) { _, _ in store.prepareFixWaves() }
        .onDisappear { store.closeMark() }
        .sheet(isPresented: $showInfo) {
            MarkInfoSheet(store: store, markID: markID)
        }
    }

    private var shownState: LinkProjectState? { store.activeSlug == slug ? store.projectState : nil }

    @ViewBuilder
    private func content(state: LinkProjectState, mark: Mark) -> some View {
        let fixes = store.fixes(for: mark.id).filter { f in state.assets.contains { $0.asset_id == "cand:\(f.fix.id)" } }
        let phase = MarkPhase.of(mark, candidates: state.candidates)
        let heard = fixes.first { "cand:\($0.fix.id)" == store.selectedAssetID }
        let compare = heard ?? fixes.first { "cand:\($0.fix.id)" == store.comparisonAssetID }
            ?? fixes.first { $0.fix.id == mark.chosen_candidate_id } ?? fixes.first
        let window = store.markWindow(mark)

        StudioHeader(title: mark.shownTitle, lead: {
            StudioFlag(number: store.number(of: mark), look: phase.look, size: 26)
        }, tail: {
            Button {
                showInfo = true
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(StudioTheme.ink)
                    .frame(width: 36, height: 32)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(StudioTheme.button))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("더 보기")
            .accessibilityHint("위치, 유형, 메모, 삭제")
        })
        HStack(spacing: 8) {
            Text(facts(mark))
                .font(StudioTheme.digits(13.5))
                .foregroundStyle(StudioTheme.sub)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            if !mark.isPoint && (mark.end - mark.start) < 3.0 && store.looping {
                Button("앞뒤 3초 포함") {
                    store.setPadShortLoop(!store.padShortLoop)
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(store.padShortLoop ? StudioTheme.heardInk : StudioTheme.ink)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Capsule().fill(store.padShortLoop ? StudioTheme.fixed : StudioTheme.button))
                .buttonStyle(.plain)
                .accessibilityAddTraits(store.padShortLoop ? .isSelected : [])
            }
            Spacer(minLength: 4)
            SyncNote(store: store, slug: slug)
        }
        .padding(.horizontal, 18)
        .padding(.top, 2)
        .padding(.bottom, 10)

        MarkTimeline(store: store, clock: store.clock, state: state, mark: mark, window: window,
                     compare: compare.map { (number: $0.number, assetID: "cand:\($0.fix.id)") },
                     allAssetIDs: fixes.map { "cand:\($0.fix.id)" })
            .frame(height: MarkTimeline.height(comparing: compare != nil))

        Color.clear.frame(height: 14)
        hearSwitch(compare: compare)
            .padding(.horizontal, 16)

        // the switch already says "수정본 없음": no second line for it
        if !fixes.isEmpty {
            HStack(spacing: 8) {
                Text("수정본 \(fixes.count)개")
                    .font(StudioTheme.digits(13, weight: .semibold))
                    .foregroundStyle(StudioTheme.sub)
                // what is chosen now: hearing something else is not choosing it
                if let chosen = chosenLine(mark: mark, phase: phase, fixes: fixes) {
                    Text(chosen)
                        .font(StudioTheme.digits(13, weight: .bold))
                        .foregroundStyle(phase == .chosen ? StudioTheme.heardText : StudioTheme.soft)
                        .lineLimit(1)
                }
                Spacer()
                if let compare {
                    let on = store.hearDifference && heard != nil
                    Button("차이 듣기") {
                        if heard == nil { store.selectSource(assetID: "cand:\(compare.fix.id)") }
                        store.hearDifference = !on
                    }
                    .buttonStyle(DiffKeyStyle(on: on))
                    .accessibilityAddTraits(on ? .isSelected : [])
                    .accessibilityHint("원본과 수정본 \(compare.number)의 차이만 들어요")
                }
            }
            .padding(.leading, 18).padding(.trailing, 12)
            .frame(height: 42)
        } else {
            Color.clear.frame(height: 12)
        }

        Rectangle().fill(StudioTheme.line2).frame(height: 1)
        ScrollView {
            VStack(spacing: 0) {
                ForEach(fixes, id: \.fix.id) { item in
                    let assetID = "cand:\(item.fix.id)"
                    FixRow(number: item.number, fix: item.fix, heard: heard?.fix.id == item.fix.id,
                           chosen: mark.chosen_candidate_id == item.fix.id,
                           loading: store.loadingAssetIDs.contains(assetID),
                           wave: store.fixWaves[assetID].flatMap { $0.span == window ? $0 : nil },
                           top: windowTop(window))
                        .contentShape(Rectangle())
                        .onTapGesture { store.selectSource(assetID: assetID) }
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(heard?.fix.id == item.fix.id ? [.isButton, .isSelected] : .isButton)
                        .accessibilityHint("눌러서 들어요")
                }
                moreFixes(mark: mark, empty: fixes.isEmpty)
            }
        }

        bottomBar(mark: mark, phase: phase, heard: heard, hasFixes: !fixes.isEmpty)
    }

    private func chosenLine(mark: Mark, phase: MarkPhase, fixes: [(number: Int, fix: Candidate)]) -> String? {
        switch phase {
        case .chosen:
            if let n = fixes.first(where: { $0.fix.id == mark.chosen_candidate_id })?.number { return "선택됨: 수정본 \(n)" }
            return "선택됨"
        case .keptOriginal: return "선택됨: 원본 유지"
        default: return nil
        }
    }

    private func facts(_ mark: Mark) -> String {
        let range = mark.isPoint ? Fmt.cs(mark.start)
            : "\(Fmt.cs(mark.start)) – \(Fmt.cs(mark.end)) (\(Fmt.seconds(mark.end - mark.start)))"
        return "\(mark.kind.label), \(store.place(of: mark)), \(range)"
    }

    private func windowTop(_ window: ClosedRange<Double>) -> Float {
        guard let wave = store.songWave else { return 1 }
        let spb = wave.secondsPerBin
        return max(1e-4, WaveDraw.top(wave.mono, range: Int(window.lowerBound / spb)..<Int(window.upperBound / spb) + 1))
    }

    /// The one switch: 원본 on the left, the fixed version being compared on the right.
    private func hearSwitch(compare: (number: Int, fix: Candidate)?) -> some View {
        let hearsOriginal = store.selectedAssetID == "original" || compare == nil
        return HStack(spacing: 3) {
            Button {
                store.selectSource(assetID: "original")
            } label: {
                switchCell("원본", on: hearsOriginal, fill: StudioTheme.wave, ink: StudioTheme.primaryInk,
                           loading: store.loadingAssetIDs.contains("original"))
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(hearsOriginal ? [.isButton, .isSelected] : .isButton)

            if let compare {
                let assetID = "cand:\(compare.fix.id)"
                Button {
                    store.selectSource(assetID: assetID)
                } label: {
                    switchCell("수정본 \(compare.number)", on: !hearsOriginal, fill: StudioTheme.fixed, ink: StudioTheme.heardInk,
                               loading: store.loadingAssetIDs.contains(assetID))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(!hearsOriginal ? [.isButton, .isSelected] : .isButton)
            } else {
                Text("수정본 없음")
                    .font(.system(size: 15.5, weight: .semibold))
                    .foregroundStyle(StudioTheme.faint)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(3)
        .frame(height: 46)
        .studioWell(radius: 12)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("비교 듣기")
    }

    private func switchCell(_ title: String, on: Bool, fill: Color, ink: Color, loading: Bool) -> some View {
        HStack(spacing: 6) {
            if loading { ProgressView().controlSize(.mini).tint(on ? ink : StudioTheme.sub) }
            Text(title)
                .font(StudioTheme.digits(15.5, weight: on ? .bold : .semibold))
                .foregroundStyle(on ? ink : StudioTheme.sub)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(on ? fill : Color.clear))
        .contentShape(Rectangle())
    }

    /// Under the rows: asking the Mac for more fixed versions. With none yet, this is all the list holds.
    private func moreFixes(mark: Mark, empty: Bool) -> some View {
        let requested = mark.requested != nil
        return VStack(alignment: .leading, spacing: 10) {
            if empty {
                Text(requested ? "AI에게 맡겼어요. 수정본이 오면 여기에 보여요." : "아직 이 마커의 수정본이 없어요.")
                    .font(.system(size: 14.5))
                    .foregroundStyle(StudioTheme.sub)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("수정본 더 만들기").studioSectionTitle()
            }
            HStack(spacing: 8) {
                Button(requested ? "AI에게 맡김, 취소" : "AI에게 맡기기") {
                    store.toggleRequestAI(mark.id, requested: !requested)
                }
                .buttonStyle(StudioRaisedButtonStyle(on: requested, fullWidth: true, compact: true))
                Button("Mac에서 이펙트 수정본") {
                    store.triggerRender(markID: mark.id)
                }
                .buttonStyle(StudioRaisedButtonStyle(fullWidth: true, compact: true))
                .accessibilityLabel("Mac에서 이펙트 수정본 만들기")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 16)
    }

    private func bottomBar(mark: Mark, phase: MarkPhase, heard: (number: Int, fix: Candidate)?, hasFixes: Bool) -> some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                PlayKey(store: store, width: 60, height: 44)
                BigTime(clock: store.clock, size: 20)
                Spacer(minLength: 4)
                Button("구간 반복") {
                    if store.looping {
                        store.looping = false
                    } else {
                        store.selectMark(mark, seekToStart: false, loop: true)
                    }
                }
                .buttonStyle(StudioToggleButtonStyle(on: store.looping, height: 44))
                .disabled(mark.isPoint)
                .accessibilityAddTraits(store.looping ? .isSelected : [])
            }
            .padding(.horizontal, 18)

            HStack(spacing: 8) {
                let heardIsChosen = heard != nil && mark.chosen_candidate_id == heard?.fix.id
                // picked to hear is not yet heard: until its audio has loaded (the version the Mac lists now) the
                // phone plays the original, so it cannot be chosen
                let heardReady = heard.map { store.isCandidateReadyToChoose($0.fix.id) } ?? false
                let heardLoading = heard != nil && !heardReady && !heardIsChosen
                // with no fixed version there is nothing to choose: 원본 유지 stands alone
                if hasFixes {
                    Button(heardIsChosen ? "선택됨" : heardLoading ? "불러오는 중…" : "이걸로 선택") {
                        if let heard { store.chooseCandidate(markID: mark.id, candidateID: heard.fix.id) }
                    }
                    .buttonStyle(StudioPrimaryButtonStyle(fullWidth: true))
                    .disabled(heard == nil || heardIsChosen || !heardReady)
                    .accessibilityLabel(heard.map { "수정본 \($0.number), 이걸로 선택" } ?? "이걸로 선택")
                    .accessibilityHint(heard == nil ? "수정본을 들으면 고를 수 있어요"
                                       : heardLoading ? "수정본을 불러오는 중이에요. 다 불러와 들은 뒤에 고를 수 있어요" : "")
                }

                if phase.isDone {
                    Button("다시 열기") { store.reopenMark(mark.id) }
                        .buttonStyle(DecisionKeyStyle(wide: !hasFixes))
                        .accessibilityHint("고른 것을 취소해요")
                } else {
                    // the next step while the original is the one heard (as on the Mac). With no fixed version yet it
                    // stays grey: the next step there is asking for one, and an ink key would invite closing the marker
                    Button("원본 유지") { store.chooseCandidate(markID: mark.id, candidateID: nil) }
                        .buttonStyle(DecisionKeyStyle(primary: heard == nil && hasFixes, wide: !hasFixes))
                }

                // 보관 puts the heard fixed version away (the same order as the Mac: 이걸로 선택, 원본 유지, 보관)
                if hasFixes {
                    Button("보관") {
                        if let heard { store.archiveCandidate(markID: mark.id, candidateID: heard.fix.id) }
                    }
                    .buttonStyle(DecisionKeyStyle())
                    .disabled(heard == nil || heardIsChosen)
                    .accessibilityLabel(heard.map { "수정본 \($0.number) 보관" } ?? "보관")
                    .accessibilityHint(heard == nil ? "수정본을 들으면 보관할 수 있어요"
                                       : heardIsChosen ? "고른 수정본은 보관할 수 없어요" : "이 목록에서 치워요. Mac에서 다시 꺼낼 수 있어요")
                }
            }
            .padding(.horizontal, 16)
        }
        .padding(.top, 10)
        .padding(.bottom, 8)
        .overlay(alignment: .top) { Rectangle().fill(StudioTheme.line2).frame(height: 1) }
    }
}

/// 원본 유지, 다시 열기: a grey key as tall as the ink one beside it.
private struct DecisionKeyStyle: ButtonStyle {
    /// The ink key: 원본 유지 while the original is the one being heard.
    var primary = false
    /// Fills the row: the only key of a marker with nothing to compare.
    var wide = false
    func makeBody(configuration: Configuration) -> some View {
        StudioDimmed(pressed: configuration.isPressed) {
            configuration.label
                .font(.system(size: primary ? 17 : 15.5, weight: primary ? .bold : .semibold))
                .foregroundStyle(primary ? StudioTheme.primaryInk : StudioTheme.ink)
                .lineLimit(1)
                .padding(.horizontal, 18)
                .frame(height: 54)
                .frame(maxWidth: wide ? .infinity : nil)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(primary ? StudioTheme.ink : StudioTheme.button))
        }
    }
}

/// 차이 듣기: ink on a faint plate; active blue while it is on.
private struct DiffKeyStyle: ButtonStyle {
    var on: Bool
    func makeBody(configuration: Configuration) -> some View {
        StudioDimmed(pressed: configuration.isPressed) {
            configuration.label
                .font(.system(size: 14, weight: on ? .bold : .semibold))
                .foregroundStyle(on ? StudioTheme.fixed : StudioTheme.ink)
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(on ? StudioTheme.fixed.opacity(0.14) : StudioTheme.selection))
                .frame(minHeight: 44)
        }
    }
}

/// The marker's stretch of the song, still: the ruler with the loop's brace, the original, what the compared fixed
/// version took away on the same time axis, and the sung words. Only the playhead moves.
private struct MarkTimeline: View {
    @ObservedObject var store: MobileAppStore
    @ObservedObject var clock: MobilePlayClock
    let state: LinkProjectState
    let mark: Mark
    let window: ClosedRange<Double>
    let compare: (number: Int, assetID: String)?
    let allAssetIDs: [String]

    static let rulerHeight: CGFloat = 24
    static let originalHeight: CGFloat = 84
    static let removedHeight: CGFloat = 40
    static let wordHeight: CGFloat = 38
    /// With nothing to compare there is no 차이 lane: an empty lane would promise a sound that is not there.
    static func height(comparing: Bool) -> CGFloat {
        rulerHeight + originalHeight + (comparing ? removedHeight : 0) + wordHeight
    }
    private var removedHeight: CGFloat { compare == nil ? 0 : Self.removedHeight }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let map = TimeMap(start: window.lowerBound,
                              pointsPerSecond: w / CGFloat(max(0.1, window.upperBound - window.lowerBound)))
            ZStack(alignment: .topLeading) {
                Canvas { ctx, size in drawStill(ctx, size: size, map: map) }
                Canvas { ctx, size in
                    if let lines = state.lyrics?.lines {
                        WaveDraw.words(ctx, lines: lines, offset: state.lyrics_offset, map: map, width: size.width,
                                       top: Self.rulerHeight + Self.originalHeight + removedHeight, now: clock.time)
                    }
                    let x = map.x(clock.time)
                    if x >= -1, x <= size.width + 1 { WaveDraw.playhead(ctx, x: x, top: 0, bottom: size.height) }
                }
                .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                store.seek(to: min(window.upperBound, max(window.lowerBound, map.time(v.location.x))))
            })
            .accessibilityElement()
            .accessibilityLabel(compare.map { "원본과 수정본 \($0.number)의 차이" } ?? "원본 파형")
            .accessibilityValue(Fmt.time(clock.time))
            .accessibilityHint("누르거나 끌어서 듣는 위치를 옮겨요")
        }
        .overlay(alignment: .top) { Rectangle().fill(StudioTheme.line2).frame(height: 1) }
        .overlay(alignment: .bottom) { Rectangle().fill(StudioTheme.line2).frame(height: 1) }
    }

    private func drawStill(_ ctx: GraphicsContext, size: CGSize, map: TimeMap) {
        let w = size.width
        let originalTop = Self.rulerHeight
        let removedTop = originalTop + Self.originalHeight
        let wordsTop = removedTop + removedHeight

        ctx.fill(Path(CGRect(x: 0, y: 0, width: w, height: Self.rulerHeight)), with: .color(StudioTheme.surface))
        WaveDraw.ruler(ctx, map: map, width: w, height: Self.rulerHeight, duration: state.project.duration)
        for y in Set([originalTop, removedTop, wordsTop]) {
            ctx.fill(Path(CGRect(x: 0, y: y - 0.5, width: w, height: 1)), with: .color(StudioTheme.line2))
        }

        // the original
        var windowTop: Float = 1
        if let wave = store.songWave {
            let spb = wave.secondsPerBin
            let lo = max(0, Int(window.lowerBound / spb)), hi = min(wave.mono.count, Int(window.upperBound / spb) + 1)
            windowTop = max(1e-4, WaveDraw.top(wave.mono, range: lo..<hi))
            let step = max(1, (hi - lo) / Int(max(1, w * 2)))
            let path = WaveDraw.path(wave.mono, range: lo..<hi, step: step, top: windowTop,
                                     mid: originalTop + Self.originalHeight / 2, half: Self.originalHeight / 2 - 8) { map.x($0 * spb) }
            ctx.fill(path, with: .color(StudioTheme.wave))
        } else if let peaks = store.localPeaks ?? state.peaks, peaks.mins.count == peaks.maxs.count, !peaks.mins.isEmpty,
                  state.project.duration > 0 {
            let bins = WaveBins(mins: peaks.mins, maxs: peaks.maxs)
            let per = state.project.duration / Double(bins.count)
            let lo = max(0, Int(window.lowerBound / per) - 1), hi = min(bins.count, Int(window.upperBound / per) + 2)
            if hi > lo {
                let path = WaveDraw.path(bins, range: lo..<hi, top: max(peaks.top, 1e-6),
                                         mid: originalTop + Self.originalHeight / 2, half: Self.originalHeight / 2 - 8) { map.x($0 * per) }
                ctx.fill(path, with: .color(StudioTheme.wave.opacity(0.55)))
            }
        }
        label(ctx, "원본", color: StudioTheme.wave, at: CGPoint(x: 8, y: originalTop + 6))

        // what the compared fixed version took away, on the scale of the strongest one drawn so far
        let midY = removedTop + Self.removedHeight / 2
        if compare != nil {
            ctx.fill(Path(CGRect(x: 0, y: midY - 0.5, width: w, height: 1)), with: .color(StudioTheme.diff.opacity(0.55)))
        }
        if let compare, let fix = store.fixWaves[compare.assetID], fix.span == window {
            let drawn = allAssetIDs.compactMap { store.fixWaves[$0] }.filter { $0.span == window }
            let top = max(drawn.map(\.removedTop).max() ?? 0, windowTop / 8, 1e-5)
            let n = fix.removed.count
            let per = (window.upperBound - window.lowerBound) / Double(max(1, n))
            let path = WaveDraw.path(fix.removed, range: 0..<n, top: top, mid: midY, half: Self.removedHeight / 2 - 5) {
                map.x(window.lowerBound + $0 * per)
            }
            ctx.fill(path, with: .color(StudioTheme.diff))
            // the lane is drawn larger than the original above it, so a faint difference can be read: say how loud
            // it really is, as the Mac's 차이 lane does
            let pillText: String
            if fix.removedTop > 1e-6 {
                let db = Int((20 * log10(Double(fix.removedTop))).rounded())
                pillText = top < windowTop * 0.9 ? "최고 \(db) dB (확대)" : "최고 \(db) dB"
            } else {
                pillText = "차이 없음"
            }
            let resolved = ctx.resolve(Text(verbatim: pillText).font(StudioTheme.digits(10.5, weight: .semibold))
                .foregroundStyle(StudioTheme.sub))
            let box = resolved.measure(in: CGSize(width: 200, height: 20))
            let at = CGPoint(x: w - 8 - box.width, y: removedTop + 4)
            ctx.fill(Path(roundedRect: CGRect(x: at.x - 4, y: at.y - 1, width: box.width + 8, height: box.height + 2),
                          cornerRadius: 3), with: .color(StudioTheme.lane))
            ctx.draw(resolved, at: at, anchor: .topLeading)
        }
        if compare != nil { label(ctx, "차이", color: StudioTheme.diff, at: CGPoint(x: 8, y: removedTop + 3)) }

        // the marker, and the loop's brace over it
        let a = map.x(mark.start), b = map.x(mark.end)
        if mark.isPoint {
            ctx.fill(Path(CGRect(x: a - 0.75, y: 0, width: 1.5, height: size.height)), with: .color(StudioTheme.markTone))
        } else {
            ctx.fill(Path(CGRect(x: a, y: 0, width: b - a, height: size.height)), with: .color(StudioTheme.markSoft))
            if store.looping {
                let brace = UnevenRoundedRectangle(topLeadingRadius: 0, bottomLeadingRadius: 3, bottomTrailingRadius: 3,
                                                   topTrailingRadius: 0)
                    .path(in: CGRect(x: a, y: 0, width: b - a, height: 4))   // thin: the ruler's times sit right under it
                ctx.fill(brace, with: .color(StudioTheme.cycle))
            }
        }
    }

    private func label(_ ctx: GraphicsContext, _ text: String, color: Color, at point: CGPoint) {
        let resolved = ctx.resolve(Text(text).font(.system(size: 11, weight: .bold)).foregroundStyle(color))
        let size = resolved.measure(in: CGSize(width: 100, height: 20))
        ctx.fill(Path(roundedRect: CGRect(x: point.x - 4, y: point.y - 1, width: size.width + 8, height: size.height + 2),
                      cornerRadius: 3), with: .color(StudioTheme.lane))
        ctx.draw(resolved, at: point, anchor: .topLeading)
    }
}

/// One fixed version: its number, its name with its strength under it, and its sound around the marker once this
/// phone has its audio. Blue while it is the one being heard.
private struct FixRow: View {
    let number: Int
    let fix: Candidate
    let heard: Bool
    let chosen: Bool
    let loading: Bool
    let wave: FixWave?
    let top: Float

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                let box = RoundedRectangle(cornerRadius: 7, style: .continuous)
                Text(verbatim: "\(number)")
                    .font(.system(size: 14, weight: .bold).monospacedDigit())
                    .foregroundStyle(heard ? StudioTheme.heardInk : StudioTheme.soft)
                    .frame(width: 26, height: 26)
                    .background(box.fill(heard ? StudioTheme.fixed : Color.clear))
                    .overlay(box.strokeBorder(heard ? StudioTheme.fixed : StudioTheme.hairline, lineWidth: 1))
                VStack(alignment: .leading, spacing: 2) {
                    Text(fix.shownLabel)
                        .font(.system(size: 15.5, weight: .bold))
                        .foregroundStyle(StudioTheme.ink)
                        .lineLimit(1)
                    if let detail, !detail.isEmpty {
                        Text(detail)
                            .font(StudioTheme.digits(13))
                            .foregroundStyle(StudioTheme.sub)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if heard {
                    HStack(spacing: 4) {
                        Image(systemName: "speaker.wave.2.fill").font(.system(size: 11, weight: .bold))
                        Text("듣는 중").font(.system(size: 13, weight: .bold))
                    }
                    .foregroundStyle(StudioTheme.heardText)
                    .fixedSize()
                } else if chosen {
                    Text("선택됨").font(.system(size: 13, weight: .bold)).foregroundStyle(StudioTheme.heardText).fixedSize()
                } else if loading {
                    ProgressView().controlSize(.mini)
                }
                MiniWave(wave: wave, top: top, on: heard)
                    .frame(width: 96, height: 34)
            }
            .padding(.horizontal, 16)
            .frame(height: 57)
            .background(heard ? StudioTheme.selected : Color.clear)
            Rectangle().fill(StudioTheme.line2).frame(height: 1)
        }
    }

    /// The second line: the strength a recipe was made at, else what the fixed version did.
    private var detail: String? {
        if let level = fix.strengthLevel { return level.label }
        return fix.shownNote?.replacingOccurrences(of: " · ", with: ", ")
    }
}

/// A fixed version's sound in a small plate. Empty (a line) while this phone does not have its audio.
private struct MiniWave: View {
    let wave: FixWave?
    let top: Float
    let on: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        Canvas { ctx, size in
            if let wave, wave.sound.count > 0 {
                let n = wave.sound.count
                let path = WaveDraw.path(wave.sound, range: 0..<n, step: max(1, n / Int(size.width * 2)), top: top,
                                         mid: size.height / 2, half: size.height / 2 - 4) {
                    CGFloat($0) * size.width / CGFloat(n)
                }
                ctx.fill(path, with: .color(on ? StudioTheme.heardWave : StudioTheme.dim))
            } else {
                ctx.fill(Path(CGRect(x: 6, y: size.height / 2 - 0.5, width: size.width - 12, height: 1)),
                         with: .color(StudioTheme.dimEdge))
            }
        }
        .background(shape.fill(on ? StudioTheme.heardFill : StudioTheme.dimFill))
        .clipShape(shape)
        .overlay(shape.strokeBorder(on ? StudioTheme.fixed : StudioTheme.dimEdge, lineWidth: on ? 1.5 : 1))
        .accessibilityHidden(true)
    }
}

// MARK: - Marker details

/// What the marker screen has no room for: where the marker is (nudging its ends), its kind and strength, the memo,
/// reopening a choice, and deleting it.
struct MarkInfoSheet: View {
    @ObservedObject var store: MobileAppStore
    let markID: String
    @Environment(\.dismiss) private var dismiss

    @State private var noteText: String = ""
    @State private var confirmDelete = false
    @FocusState private var noteFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("마커 자세히")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(StudioTheme.ink)
                Spacer()
                Button("닫기") { dismiss() }
                    .buttonStyle(StudioRaisedButtonStyle(compact: true))
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 10)

            if let mark = store.projectState?.marks.first(where: { $0.id == markID }) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        position(mark)
                        kind(mark)
                        note(mark)
                        VStack(alignment: .leading, spacing: 8) {
                            if mark.status == "resolved" {
                                Button("고른 것 취소하고 다시 열기") { store.reopenMark(mark.id) }
                                    .buttonStyle(StudioRaisedButtonStyle(fullWidth: true))
                            }
                            Button("마커 삭제", role: .destructive) { confirmDelete = true }
                                .buttonStyle(StudioTextButtonStyle(size: 15, destructive: true))
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 6)
                    .padding(.bottom, 28)
                }
                .scrollDismissesKeyboard(.interactively)
                .confirmationDialog("이 마커를 삭제할까요?", isPresented: $confirmDelete, titleVisibility: .visible) {
                    Button("마커 삭제", role: .destructive) {
                        store.deleteMark(mark.id)
                        dismiss()
                    }
                    Button("취소", role: .cancel) {}
                }
                .onAppear { noteText = mark.note }
            } else {
                Spacer()
            }
        }
        .background(StudioTheme.canvas.ignoresSafeArea())
        .presentationDetents([.medium, .large])
    }

    private func block<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).studioSectionTitle()
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func position(_ mark: Mark) -> some View {
        block("위치") {
            Text(mark.isPoint ? Fmt.cs(mark.start) : "\(Fmt.cs(mark.start)) – \(Fmt.cs(mark.end))")
                .font(StudioTheme.digits(20, weight: .bold))
                .foregroundStyle(StudioTheme.ink)
            nudgeRow("시작",
                     minus: { store.updateMark(mark.id, start: max(0, mark.start - 0.1), end: mark.end) },
                     plus: {
                         let s = mark.start + 0.1
                         store.updateMark(mark.id, start: s, end: max(s, mark.end))
                     })
            nudgeRow("끝",
                     minus: { store.updateMark(mark.id, start: mark.start, end: max(mark.start, mark.end - 0.1)) },
                     plus: { store.updateMark(mark.id, start: mark.start, end: mark.end + 0.1) })
        }
    }

    private func nudgeRow(_ title: String, minus: @escaping () -> Void, plus: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.system(size: 15.5)).foregroundStyle(StudioTheme.ink)
            Spacer()
            Button(action: minus) { Text(verbatim: "−0.1초").frame(minWidth: 62) }
                .buttonStyle(StudioRaisedButtonStyle(compact: true))
                .accessibilityLabel("\(title) 0.1초 앞으로")
            Button(action: plus) { Text(verbatim: "+0.1초").frame(minWidth: 62) }
                .buttonStyle(StudioRaisedButtonStyle(compact: true))
                .accessibilityLabel("\(title) 0.1초 뒤로")
        }
    }

    private func kind(_ mark: Mark) -> some View {
        block("유형과 세기") {
            StudioSegmented(items: MarkKind.allCases.map { ($0, $0.label) },
                            selection: Binding(get: { mark.kind }, set: { store.updateMark(mark.id, kind: $0) }),
                            compact: true)
            StudioSegmented(items: MarkAmount.allCases.map { ($0, $0.label) },
                            selection: Binding(get: { mark.amount }, set: { store.updateMark(mark.id, amount: $0) }),
                            compact: true)
        }
    }

    private func note(_ mark: Mark) -> some View {
        block("메모") {
            TextField("예: 치찰음 세게 들림", text: $noteText, axis: .vertical)
                .lineLimit(2...4)
                .font(.system(size: 16))
                .foregroundStyle(StudioTheme.ink)
                .focused($noteFocused)
                .padding(.horizontal, 12).padding(.vertical, 10)
                .studioField(focused: noteFocused, radius: 10)
            Button("메모 저장") {
                store.updateMark(mark.id, note: noteText)
                noteFocused = false
            }
            .buttonStyle(StudioRaisedButtonStyle(fullWidth: true))
            .disabled(noteText == mark.note)
        }
    }
}

// MARK: - Swipe back without the system bar

/// The screens draw their own top row, so the system bar is hidden; this keeps the swipe from the left edge.
extension UINavigationController: @retroactive UIGestureRecognizerDelegate {
    override open func viewDidLoad() {
        super.viewDidLoad()
        interactivePopGestureRecognizer?.delegate = self
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        viewControllers.count > 1
    }
}
