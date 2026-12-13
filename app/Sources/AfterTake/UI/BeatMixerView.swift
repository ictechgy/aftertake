import AppKit
import SwiftUI

/// 믹서 (the DAW form of 2026-12-12): channel strips side by side with their rows in line (이펙트, 센드, 팬, the
/// fader with its dB scale and the measured level, 솔로 and 뮤트, the name at the foot), the returns after them,
/// and the master pinned at the right. The selected strip is lit, and BeatMixerInspector beside the mixer shows it.
struct BeatMixerView: View {
    @ObservedObject var beat: BeatModel
    /// A narrow window: narrower strips and columns.
    var narrow = false
    @State private var auEffects: [AUPluginDescriptor] = []

    /// The widths of the columns and the heights of the rows every strip shares.
    struct Layout {
        var labelW: CGFloat = 96, stripW: CGFloat = 108, returnsW: CGFloat = 190, masterW: CGFloat = 160
        var fx: CGFloat = 86, sends: CGFloat = 58, pan: CGFloat = 62, fader: CGFloat = 246
        var value: CGFloat = 30, buttons: CGFloat = 40, name: CGFloat = 34
        var total: CGFloat { fx + sends + pan + fader + value + buttons + name }
    }

    static func inserts(_ beat: BeatModel, _ row: String) -> [AUPluginDescriptor] {
        (row == "master" ? beat.activeDoc.master?.au_inserts : beat.activeDoc.mixer?[row]?.au_inserts) ?? []
    }

    /// Where the strips are scrolled to. Not view state: a scroll does not redraw the mixer.
    private final class StripScroll { var x: CGFloat = 0 }
    @State private var strips = StripScroll()

    /// The picked strip in sight, as the mixer opens and when it is picked from elsewhere (a track's header).
    /// One rule for both: a strip already whole in sight moves nothing (picking a strip in the mixer does not
    /// scroll it), one to the left comes to the left edge, one to the right comes in with a whole strip at the left
    /// edge (the first strip that still leaves room for it), since a half strip under the row names reads as cut off.
    private func reveal(_ row: String, _ proxy: ScrollViewProxy, room: CGFloat, stripW: CGFloat, animated: Bool) {
        let rows = beat.activeDoc.mixerRowIDs
        guard let i = rows.firstIndex(of: row), stripW > 0 else { return }
        let left = CGFloat(i) * stripW, x = strips.x
        if left >= x - 0.5, left + stripW <= x + room + 0.5 { return }
        let fit = max(1, Int(room / stripW))
        let first = left < x ? row : rows[max(0, i - fit + 1)]
        // after this layout pass: asked for earlier, the strip can stop short of the pinned master
        DispatchQueue.main.async {
            if animated { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(first, anchor: .leading) } }
            else { proxy.scrollTo(first, anchor: .leading) }
        }
    }

    /// The effect slots a strip shows: EQ, 컴프, its AU effects, and the empty one that adds.
    private func slots(_ row: String) -> Int {
        let filled = (beat.mixerEQ(row) != nil ? 1 : 0) + (beat.mixerComp(row) != nil ? 1 : 0) + Self.inserts(beat, row).count
        return min(filled + 1, 2 + AUPluginDescriptor.insertLimit)
    }

    var body: some View {
        GeometryReader { geo in
            let rows = beat.activeDoc.mixerRowIDs
            let most = (rows + ["master"]).map(slots).max() ?? 1
            let fx = max(86, CGFloat(most) * 26 + 14)
            let fixed = Layout(fx: fx, fader: 0).total
            let widths = narrow ? Layout(labelW: 58, stripW: 96, returnsW: 172, masterW: 142) : Layout()
            // a scroll bar that is always shown takes its height from the strips: the faders give it up
            let overflows = CGFloat(rows.count) * widths.stripW + widths.returnsW > geo.size.width - widths.labelW - widths.masterW
            let scroller = overflows && NSScroller.preferredScrollerStyle == .legacy
                ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
            // with 오토메이션 on its lane shows under the strips: the faders are shorter
            let fader = max(150, geo.size.height - fixed - scroller - (beat.showAutomation ? 250 : 0))
            let layout = narrow
                ? Layout(labelW: 58, stripW: 96, returnsW: 172, masterW: 142, fx: fx, fader: fader)
                : Layout(fx: fx, fader: fader)
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .top, spacing: 0) {
                        labels(layout)
                        ScrollViewReader { proxy in
                            ScrollView(.horizontal) {
                                HStack(alignment: .top, spacing: 0) {
                                    ForEach(rows, id: \.self) { row in
                                        BeatMixerStrip(beat: beat, row: row, effects: auEffects, layout: layout)
                                            .id(row)
                                    }
                                    BeatMixerReturns(beat: beat, layout: layout)
                                }
                                .frame(height: layout.total)
                                .scrollTargetLayout()
                            }
                            // strips stop whole at the left edge: a half strip under the row names reads as a cut-off one
                            .scrollTargetBehavior(.viewAligned)
                            .frame(height: layout.total + scroller)
                            // the strip the panel shows is in sight (picked from a track's header, or as the mixer opens)
                            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.x } action: { _, x in strips.x = x }
                            .onChange(of: beat.mixerRow) { _, row in
                                if let row { reveal(row, proxy, room: geo.size.width - layout.labelW - layout.masterW, stripW: layout.stripW, animated: true) }
                            }
                            // only a strip that was picked: with none picked the mixer opens at its first strip
                            .onAppear {
                                strips.x = 0
                                if let row = beat.mixerRow { reveal(row, proxy, room: geo.size.width - layout.labelW - layout.masterW, stripW: layout.stripW, animated: false) }
                            }
                        }
                        BeatMixerMaster(beat: beat, effects: auEffects, layout: layout)
                    }
                    .frame(height: layout.total + scroller, alignment: .top)
                    if beat.showAutomation {
                        Rectangle().fill(Color(Theme.hairline)).frame(height: 1)
                        AutomationLaneView(beat: beat)
                            .padding(.horizontal, 16).padding(.vertical, 12)
                    }
                }
            }
        }
        .background(Color(Theme.panel))
        .onAppear { auEffects = BeatAUHost.components(instrument: false) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            auEffects = BeatAUHost.components(instrument: false)
        }
    }

    /// The rows' names, down the left.
    private func labels(_ layout: Layout) -> some View {
        func name(_ s: String, _ h: CGFloat) -> some View {
            Text(s).font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub)).lineLimit(1)
                .padding(.leading, 14).padding(.top, 10)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .frame(height: h, alignment: .topLeading)
                .overlay(alignment: .bottom) { Rectangle().fill(Color(Theme.line2)).frame(height: 1) }
        }
        return VStack(spacing: 0) {
            name(String(localized: "이펙트"), layout.fx)
            name(String(localized: "센드"), layout.sends)
            name(String(localized: "팬"), layout.pan)
            name(String(localized: "음량"), layout.fader + layout.value + layout.buttons + layout.name)
        }
        .frame(width: layout.labelW)
        .overlay(alignment: .trailing) { Rectangle().fill(Color(Theme.line2)).frame(width: 1) }
    }
}

/// A row of a strip: as tall as that row is on every strip, with the line under it.
private func mixerCell<Content: View>(_ height: CGFloat, alignment: Alignment = .center,
                                      @ViewBuilder content: () -> Content) -> some View {
    content()
        .frame(maxWidth: .infinity)
        .frame(height: height, alignment: alignment)
        .overlay(alignment: .bottom) { Rectangle().fill(Color(Theme.line2)).frame(height: 1).allowsHitTesting(false) }
}

private struct BeatMixerStrip: View {
    // watched, not only held: with nothing else of the strip changing, SwiftUI kept the old drawing (the
    // picked mark stayed on the strip before, 2026-12-13)
    @ObservedObject var beat: BeatModel
    let row: String
    let effects: [AUPluginDescriptor]
    let layout: BeatMixerView.Layout

    var body: some View {
        let muted = beat.mixerMuted(row)
        let solo = beat.solo.contains(row)
        let on = beat.shownMixerRow == row
        let gain = beat.mixerGain(row), pan = beat.mixerPan(row)
        let name = beat.mixerName(row)
        VStack(spacing: 0) {
            mixerCell(layout.fx, alignment: .top) {
                BeatEffectSlots(beat: beat, row: row, effects: effects)
                    .padding(.horizontal, 8).padding(.top, 8)
            }
            mixerCell(layout.sends) {
                VStack(spacing: 6) {
                    BeatSendLine(title: String(localized: "룸"), value: beat.mixerRoomSend(row))
                    BeatSendLine(title: String(localized: "딜레이"), value: beat.activeDoc.mixer?[row]?.delay_send ?? 0)
                }
                .padding(.horizontal, 9)
            }
            mixerCell(layout.pan) {
                VStack(spacing: 5) {
                    BeatPanKnob(beat: beat, title: String(localized: "팬"), value: pan, onSelected: on, touch: { beat.mixerRow = row }) { value, gesture in
                        beat.setMixerPan(row, value: value, gesture: gesture)
                    }
                    Text(BeatFmt.pan(pan)).font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub)).lineLimit(1)
                }
            }
            mixerCell(layout.fader) {
                HStack(spacing: 7) {
                    BeatFader(beat: beat, title: String(localized: "채널 음량"), value: gain, range: -24...12,
                              automated: beat.hasMixerAutomation(row, .gain_db), dimmed: muted,
                              touch: { beat.mixerRow = row }) { value, gesture in
                        beat.setMixerGain(row, value: value, gesture: gesture)
                    }
                    BeatStripMeters(meters: beat.meters, row: row)
                }
                .padding(.vertical, 10)
            }
            mixerCell(layout.value) { BeatGainValue(db: gain) }
            mixerCell(layout.buttons) {
                HStack(spacing: 6) {
                    BeatWordToggle(title: String(localized: "솔로"), on: solo, tint: Theme.loop, onInk: .white, size: 12, onSelected: on) {
                        beat.toggleSolo(row)
                        beat.giveKeysBack()
                    }
                    BeatWordToggle(title: String(localized: "뮤트"), on: muted, size: 12, onSelected: on) {
                        beat.toggleMixerMute(row)
                        beat.giveKeysBack()
                    }
                }
            }
            Text(name)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color(muted ? Theme.sub : Theme.ink))
                .lineLimit(1)
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity)
                .frame(height: layout.name)
                .help(name)
        }
        .disabled(beat.unreadable || beat.isPreviewingProposal)
        .frame(width: layout.stripW)
        .background(Color(Theme.selected).opacity(on ? 1 : 0))
        .overlay(alignment: .top) { Rectangle().fill(Color(Theme.ink)).frame(height: 3).opacity(on ? 1 : 0).allowsHitTesting(false) }
        .overlay(alignment: .trailing) { Rectangle().fill(Color(Theme.line2)).frame(width: 1).allowsHitTesting(false) }
        .contentShape(Rectangle())
        .onTapGesture { beat.mixerRow = row }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(name)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// A send on a strip, read at a glance: its name, a short bar and the percent. The panel beside the mixer sets it.
private struct BeatSendLine: View {
    let title: String
    let value: Double

    var body: some View {
        HStack(spacing: 4) {
            Text(title).font(.system(size: 11)).foregroundStyle(Color(Theme.sub)).lineLimit(1).fixedSize()
            Spacer(minLength: 0)
            ZStack(alignment: .leading) {
                Capsule().fill(Color(Theme.hairline)).frame(width: 14, height: 3)
                Capsule().fill(Color(Theme.wave)).frame(width: 14 * CGFloat(min(1, max(0, value))), height: 3)
            }
            Text(verbatim: String(format: "%.0f%%", value * 100))
                .font(Theme.digits(11))
                .foregroundStyle(Color(value > 0 ? Theme.soft : Theme.sub))
                .frame(width: 28, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A fader's value under it: −6.0 dB.
private struct BeatGainValue: View {
    let db: Double
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(verbatim: BeatFmt.db(db)).font(Theme.digits(13, weight: .semibold)).foregroundStyle(Color(Theme.ink))
            Text(verbatim: "dB").font(.system(size: 11)).foregroundStyle(Color(Theme.sub))
        }
        .lineLimit(1)
    }
}

/// 팬 as a knob: drag sideways or up and down, double-click for the middle.
private struct BeatPanKnob: View {
    let beat: BeatModel
    let title: String
    let value: Double
    /// On the selected strip, whose ground is the knob's own grey.
    var onSelected = false
    var touch: () -> Void = {}
    let update: (Double, Int?) -> Void
    @State private var drag: (start: Double, gesture: Int)?
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Circle().fill(Color(onSelected ? Theme.lane : Theme.button))
            .frame(width: 24, height: 24)
            .overlay {
                Capsule().fill(Color(Theme.ink)).frame(width: 2, height: 8).offset(y: -5.5)
                    .rotationEffect(.degrees(min(1, max(-1, value)) * 135))
            }
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 2)
                .onChanged { v in
                    guard enabled else { return }
                    if drag == nil {
                        drag = (value, beat.beginGesture())
                        touch()
                    }
                    guard let d = drag else { return }
                    let next = d.start + Double(v.translation.width - v.translation.height) / 120
                    let snapped = (min(1, max(-1, next)) * 50).rounded() / 50
                    if snapped != value { update(snapped, d.gesture) }
                }
                .onEnded { _ in
                    guard drag != nil else { return }
                    drag = nil
                    beat.endGesture()
                    beat.giveKeysBack()
                })
            .onTapGesture(count: 2) {
                guard enabled else { return }
                update(0, nil)
                beat.giveKeysBack()
            }
            .help(String(localized: "팬: 옆이나 위아래로 끌어요. 두 번 누르면 가운데로 가요"))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(title))
            .accessibilityValue(Text(BeatFmt.pan(value)))
            .accessibilityAdjustableAction { direction in
                guard enabled else { return }
                switch direction {
                case .increment: update(min(1, value + 0.02), nil)
                case .decrement: update(max(-1, value - 0.02), nil)
                @unknown default: break
                }
                beat.giveKeysBack()
            }
            .onDisappear { if drag != nil { drag = nil; beat.endGesture() } }
    }
}

/// A channel's fader: its dB scale at the left (a mark every 6 dB over the fader's real range, a line at 0 dB) and
/// the cap on its track. As tall as its row.
private struct BeatFader: View {
    let beat: BeatModel
    let title: String
    let value: Double
    let range: ClosedRange<Double>
    var step = 0.5
    var automated = false
    var dimmed = false
    var touch: () -> Void = {}
    let update: (Double, Int?) -> Void
    @State private var gesture: Int?
    @Environment(\.isEnabled) private var enabled
    private static let cap: CGFloat = 12, labelW: CGFloat = 26, trackW: CGFloat = 30

    var body: some View {
        GeometryReader { geo in
            let travel = max(1, geo.size.height - Self.cap)
            let span = range.upperBound - range.lowerBound
            let fraction = CGFloat((min(range.upperBound, max(range.lowerBound, value)) - range.lowerBound) / span)
            let top = range.upperBound, bottom = range.lowerBound
            ZStack(alignment: .topLeading) {
                Canvas { ctx, size in
                    let x = Self.labelW + Self.trackW / 2
                    ctx.fill(Path(roundedRect: CGRect(x: x - 1.5, y: Self.cap / 2 - 2, width: 3, height: travel + 4), cornerRadius: 1.5),
                             with: .color(Color(Theme.rail)))
                    var mark = (top / 6).rounded(.down) * 6
                    while mark >= bottom {
                        let y = Self.cap / 2 + travel * CGFloat((top - mark) / span)
                        let text = mark > 0 ? "+\(Int(mark))" : (mark < 0 ? "−\(Int(-mark))" : "0")
                        ctx.draw(Text(verbatim: text).font(Theme.digits(10)).foregroundColor(Color(Theme.sub)),
                                 at: CGPoint(x: Self.labelW - 5, y: y), anchor: .trailing)
                        if mark == 0 {
                            ctx.fill(Path(CGRect(x: Self.labelW, y: y - 0.5, width: Self.trackW, height: 1)),
                                     with: .color(Color(Theme.faint)))
                        }
                        mark -= 6
                    }
                }
                .allowsHitTesting(false)
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(Color(dimmed ? Theme.dim : Theme.ink))
                    .frame(width: 26, height: Self.cap)
                    .overlay { Rectangle().fill(Color(automated ? Theme.loop : Theme.primaryInk)).frame(width: 14, height: automated ? 2 : 1.5) }
                    .offset(x: Self.labelW + 2, y: travel * (1 - fraction))
                    .allowsHitTesting(false)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    guard enabled else { return }
                    if gesture == nil {
                        gesture = beat.beginGesture()
                        touch()
                    }
                    let position = min(1, max(0, Double(1 - (drag.location.y - Self.cap / 2) / travel)))
                    let ticks = (position * span / step).rounded()
                    set(range.lowerBound + ticks * step)
                }
                .onEnded { _ in finish() })
        }
        .frame(width: Self.labelW + Self.trackW)
        .help(title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(verbatim: "\(BeatFmt.db(value)) dB"))
        .accessibilityAdjustableAction { direction in
            guard enabled else { return }
            switch direction {
            case .increment: set(value + step)
            case .decrement: set(value - step)
            @unknown default: break
            }
            beat.giveKeysBack()
        }
        .onDisappear { finish() }
    }

    private func set(_ target: Double) {
        let next = min(range.upperBound, max(range.lowerBound, target))
        if next != value { update(next, gesture) }
    }

    private func finish() {
        guard gesture != nil else { return }
        gesture = nil
        beat.endGesture()
        beat.giveKeysBack()
    }
}

/// A strip's measured level, left and right (−60 ... 0 dBFS up the bar: green to −12 dB, amber to −3 dB, red
/// above, and a red top while the peak is at full scale), and beside them how much its compressor is taking off,
/// down from the top.
private struct BeatStripMeters: View {
    @ObservedObject var meters: BeatMeters
    let row: String

    var body: some View {
        let reading = row == "master" ? meters.snapshot.master : meters.reading(for: row)
        HStack(spacing: 3) {
            peakBar(reading.peakL)
            peakBar(reading.peakR)
            GeometryReader { g in
                Rectangle().fill(Color(Theme.caution))
                    .frame(height: g.size.height * CGFloat(min(1, max(0, reading.reductionDB / 24))))
            }
            .frame(width: 2)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("게인 감소"))
        .accessibilityValue(Text(verbatim: String(format: "%.1f dB", -reading.reductionDB)))
        .help(String(format: "%@ %.1f dB", String(localized: "게인 감소"), -reading.reductionDB))
    }

    private func peakBar(_ peak: Float) -> some View {
        let db = 20 * log10(max(0.001, peak))
        return GeometryReader { g in
            ZStack(alignment: .top) {
                Rectangle().fill(Color(Theme.rail))
                Rectangle().fill(Self.ladder)
                    .mask(alignment: .bottom) {
                        Rectangle().frame(height: g.size.height * CGFloat(min(1, max(0, (db + 60) / 60))))
                    }
                Rectangle().fill(Color(Theme.accent)).frame(height: 3).opacity(peak >= 1 ? 1 : 0)
            }
        }
        .frame(width: 5)
        .clipShape(RoundedRectangle(cornerRadius: 1.5, style: .continuous))
    }

    /// −60…0 dBFS bottom to top: 0.8 of the height is −12 dB, 0.95 is −3 dB.
    static let ladder = LinearGradient(stops: [
        .init(color: Color(Theme.candidate), location: 0), .init(color: Color(Theme.candidate), location: 0.8),
        .init(color: Color(Theme.caution), location: 0.8), .init(color: Color(Theme.caution), location: 0.95),
        .init(color: Color(Theme.accent), location: 0.95), .init(color: Color(Theme.accent), location: 1),
    ], startPoint: .bottom, endPoint: .top)
}

/// The returns, after the strips: 룸 리버브 and 딜레이, each with all it has.
private struct BeatMixerReturns: View {
    @ObservedObject var beat: BeatModel
    let layout: BeatMixerView.Layout

    var body: some View {
        let fx = beat.activeDoc.delay ?? DelayFX()
        VStack(alignment: .leading, spacing: 9) {
            Text("리턴").font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub))
            Text("룸 리버브").font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Color(Theme.ink))
            MixerParameterSlider(beat: beat, title: String(localized: "리턴 음량"), value: beat.activeDoc.effectiveRoom,
                                 range: 0...1, step: 0.01, percent: true,
                                 automated: beat.hasMixerAutomation("master", .room_send),
                                 midiRoute: .init(target: "master", parameter: .room_send)) { value, gesture in
                beat.setRoom(value, gesture: gesture)
            }
            Rectangle().fill(Color(Theme.line2)).frame(height: 1).padding(.vertical, 3)
            Toggle(isOn: Binding(get: { fx.enabled == true }, set: { enabled in
                beat.editDelay { $0.enabled = enabled }
                beat.giveKeysBack()
            })) {
                Text("딜레이").font(.system(size: 13.5, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .tint(Color(Theme.candidate))
            .accessibilityLabel(Text("딜레이 사용"))
            .help(Text("딜레이 사용"))
            HStack(spacing: 6) {
                Text("음표 길이").font(.system(size: 11)).foregroundStyle(Color(Theme.sub)).lineLimit(1)
                Spacer(minLength: 2)
                Picker("음표 길이", selection: Binding(get: { fx.division ?? "1/8" }, set: { division in
                    beat.editDelay { $0.division = division }
                    beat.giveKeysBack()
                })) {
                    ForEach(DelayFX.divisions, id: \.self) { Text(verbatim: $0).tag($0) }
                }
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            }
            Toggle("핑퐁", isOn: Binding(get: { fx.ping_pong == true }, set: { enabled in
                beat.editDelay { $0.ping_pong = enabled }
                beat.giveKeysBack()
            }))
            .controlSize(.small)
            delaySlider(String(localized: "피드백"), value: fx.feedback ?? 0.35, key: \.feedback,
                        range: 0...0.85, step: 0.01, percent: true)
            delaySlider(String(localized: "리턴 음량"), value: fx.mix ?? 0.25, key: \.mix,
                        range: 0...1, step: 0.01, percent: true)
            delaySlider(String(localized: "하이패스"), value: fx.hp_hz ?? 120, key: \.hp_hz, range: 40...1000, step: 5, unit: "Hz")
            delaySlider(String(localized: "로우패스"), value: fx.lp_hz ?? 6000, key: \.lp_hz,
                        range: 1000...16000, step: 100, unit: "Hz")
            Spacer(minLength: 0)
        }
        .font(.system(size: 11))
        .padding(.horizontal, 14).padding(.top, 10)
        .frame(width: layout.returnsW, height: layout.total, alignment: .topLeading)
        .clipped()
        .overlay(alignment: .trailing) { Rectangle().fill(Color(Theme.line2)).frame(width: 1) }
        .disabled(beat.unreadable || beat.isPreviewingProposal)
    }

    private func delaySlider(_ title: String, value: Double, key: WritableKeyPath<DelayFX, Double?>,
                             range: ClosedRange<Double>, step: Double, unit: String = "", percent: Bool = false) -> some View {
        MixerParameterSlider(beat: beat, title: title, value: value, range: range, step: step, unit: unit, percent: percent) { next, g in
            beat.editDelay(gesture: g) { $0[keyPath: key] = next }
        }
    }
}

/// The master, pinned at the right: its effects, the measured loudness and peak with the limiter's ceiling under
/// them, its fader and level. A click shows the rest of it (팬, 딜레이 센드, the limiter) in the panel.
private struct BeatMixerMaster: View {
    @ObservedObject var beat: BeatModel
    let effects: [AUPluginDescriptor]
    let layout: BeatMixerView.Layout

    var body: some View {
        let bus = beat.activeDoc.master ?? MasterBus()
        let on = beat.shownMixerRow == "master"
        let locked = beat.unreadable || beat.isPreviewingProposal
        VStack(spacing: 0) {
            mixerCell(layout.fx, alignment: .top) {
                BeatEffectSlots(beat: beat, row: "master", effects: effects)
                    .padding(.horizontal, 10).padding(.top, 8)
                    .disabled(locked)
            }
            mixerCell(layout.sends + layout.pan) {
                BeatMasterReadings(meters: beat.meters, ceiling: bus.limiter_ceiling_db ?? -1)
                    .padding(.horizontal, 12)
            }
            mixerCell(layout.fader) {
                HStack(spacing: 9) {
                    BeatFader(beat: beat, title: String(localized: "마스터 음량"), value: bus.gain_db ?? 0, range: -12...6,
                              automated: beat.hasMixerAutomation("master", .gain_db),
                              touch: { beat.mixerRow = "master" }) { value, gesture in
                        beat.setMixerGain("master", value: value, gesture: gesture)
                    }
                    .disabled(locked)
                    BeatStripMeters(meters: beat.meters, row: "master")
                }
                .padding(.vertical, 10)
            }
            mixerCell(layout.value) { BeatGainValue(db: bus.gain_db ?? 0) }
            mixerCell(layout.buttons) {
                BeatClipReset(meters: beat.meters) {
                    beat.resetMixerClipHold()
                    beat.giveKeysBack()
                }
            }
            Text("마스터")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color(Theme.ink))
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .frame(height: layout.name)
        }
        .frame(width: layout.masterW)
        .background(Color(Theme.selected).opacity(on ? 1 : 0))
        .overlay(alignment: .top) { Rectangle().fill(Color(Theme.ink)).frame(height: 3).opacity(on ? 1 : 0).allowsHitTesting(false) }
        .overlay(alignment: .leading) { Rectangle().fill(Color(Theme.hairline)).frame(width: 1).allowsHitTesting(false) }
        .contentShape(Rectangle())
        .onTapGesture { beat.mixerRow = "master" }
    }
}

/// The master's measured loudness (ITU-R BS.1770-4) and peak, and under a line the limiter's ceiling as it is set.
private struct BeatMasterReadings: View {
    @ObservedObject var meters: BeatMeters
    let ceiling: Double

    var body: some View {
        let reading = meters.snapshot
        let peak = max(reading.master.peakL, reading.master.peakR)
        VStack(spacing: 7) {
            line(String(localized: "순간"), Self.number(reading.momentary), unit: "LUFS", color: Theme.ink)
            line(String(localized: "단기"), Self.number(reading.shortTerm), unit: "LUFS", color: Theme.ink)
            line(String(localized: "피크"), Self.number(peak > 0 ? 20 * log10(peak) : -.infinity), unit: "dBFS",
                 color: reading.clipHold ? Theme.accentText : Theme.ink)
            Rectangle().fill(Color(Theme.line2)).frame(height: 1)
            line(String(localized: "리미터 상한"), BeatFmt.db(ceiling), unit: "dBFS", color: Theme.ink)
        }
        .help(Text(verbatim: "ITU-R BS.1770-4"))
    }

    private static func number(_ value: Float) -> String { value.isFinite ? BeatFmt.db(Double(value)) : "−∞" }

    private func line(_ label: String, _ value: String, unit: String, color: NSColor) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(label).font(.system(size: 11)).foregroundStyle(Color(Theme.sub)).lineLimit(1)
            Spacer(minLength: 2)
            Text(verbatim: value).font(Theme.digits(12, weight: .semibold)).foregroundStyle(Color(color)).lineLimit(1)
            Text(verbatim: unit).font(.system(size: 10)).foregroundStyle(Color(Theme.sub)).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

/// 클립 초기화: lit after the master went over full scale, until it is pressed.
private struct BeatClipReset: View {
    @ObservedObject var meters: BeatMeters
    let reset: () -> Void

    var body: some View {
        let held = meters.snapshot.clipHold
        HStack(spacing: 5) {
            LED(color: Theme.accent, on: held, size: 7)
            Button("클립 초기화", action: reset)
                .buttonStyle(TextButtonStyle(size: 11, accent: held))
                .disabled(!held)
        }
    }
}

/// A strip's effect slots: EQ and 컴프 once they are added, its AU effects, and an empty slot that adds one. A
/// filled slot opens its editor; its menu takes it out.
private struct BeatEffectSlots: View {
    let beat: BeatModel
    let row: String
    let effects: [AUPluginDescriptor]
    @State private var showEQ = false
    @State private var showComp = false

    var body: some View {
        let eq = beat.mixerEQ(row), comp = beat.mixerComp(row)
        let inserts = BeatMixerView.inserts(beat, row)
        VStack(spacing: 4) {
            if let eq {
                let on = eq.bypass != true
                Button { showEQ = true } label: {
                    slot(on: on) {
                        Text(verbatim: "EQ")
                        EQCurveThumb(eq: eq, on: on).frame(maxWidth: .infinity).frame(height: 12)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: "EQ"))
                .accessibilityAddTraits(on ? .isSelected : [])
                .contextMenu {
                    Button("EQ 제거", role: .destructive) { beat.setMixerEQ(row, nil); beat.giveKeysBack() }
                }
            }
            if let comp {
                let on = comp.bypass != true
                Button { showComp = true } label: {
                    slot(on: on) {
                        Text("컴프")
                        Spacer(minLength: 0)
                        if let source = comp.sidechain_source {
                            // keyed from another strip
                            Image(systemName: "arrow.triangle.branch").font(.system(size: 9, weight: .bold))
                                .foregroundStyle(Color(Theme.caution))
                                .help(beat.mixerName(source))
                                .accessibilityLabel(Text("사이드체인"))
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
                .contextMenu {
                    Button("컴프 제거", role: .destructive) { beat.setMixerComp(row, nil); beat.giveKeysBack() }
                }
            }
            ForEach(inserts.indices, id: \.self) { index in
                let plugin = inserts[index]
                slot(on: plugin.bypass != true) {
                    Button {
                        beat.auWindow.open(.insert(row, index), of: beat)
                    } label: {
                        Text(plugin.name).lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(Text("플러그인 창 열기"))
                    BeatAUSlotMenu(beat: beat, row: row, index: index, count: inserts.count)
                }
                .disabled(beat.recordingBusy)
            }
            if eq == nil || comp == nil || inserts.count < AUPluginDescriptor.insertLimit {
                Menu {
                    if eq == nil {
                        Button { beat.setMixerEQ(row, ChannelEQ()); DispatchQueue.main.async { showEQ = true } } label: {
                            Text(verbatim: "EQ")
                        }
                    }
                    if comp == nil {
                        Button("컴프") { beat.setMixerComp(row, ChannelComp()); DispatchQueue.main.async { showComp = true } }
                    }
                    if inserts.count < AUPluginDescriptor.insertLimit {
                        Section("AU 이펙트") {
                            if effects.isEmpty { Text("사용할 수 있는 AU 이펙트가 없어요.") }
                            ForEach(effects, id: \.self) { plugin in
                                Button("\(plugin.name), \(plugin.manufacturer_name)") {
                                    beat.setAUDescriptor(plugin, at: .insert(row, inserts.count))
                                    beat.giveKeysBack()
                                }
                            }
                        }
                        .disabled(beat.recordingBusy)
                    }
                } label: {
                    Image(systemName: "plus").font(.system(size: 10, weight: .semibold)).foregroundStyle(Color(Theme.sub))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .frame(maxWidth: .infinity).frame(height: 22)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(Color(Theme.edge), style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
                .help(String(localized: "이펙트 추가"))
                .accessibilityLabel(String(localized: "이펙트 추가"))
            }
        }
        .popover(isPresented: $showEQ, arrowEdge: .trailing) { BeatEQPopover(beat: beat, row: row) }
        .background {
            Color.clear.popover(isPresented: $showComp, arrowEdge: .trailing) { BeatCompPopover(beat: beat, row: row) }
        }
        .onChange(of: showEQ) { _, shown in if !shown { beat.giveKeysBack() } }
        .onChange(of: showComp) { _, shown in if !shown { beat.giveKeysBack() } }
    }

    /// A filled slot: blue while its effect is on, grey while it is bypassed.
    private func slot<Content: View>(on: Bool, @ViewBuilder content: () -> Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        return HStack(spacing: 5, content: content)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(Color(on ? Theme.ink : Theme.sub))
            .padding(.horizontal, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 22)
            .background(shape.fill(Color(on ? Theme.waveFill : Theme.dimFill)))
            .overlay(shape.strokeBorder(Color(on ? Theme.waveEdge : Theme.dimEdge), lineWidth: 1))
            .contentShape(Rectangle())
    }
}

/// What can be done with an AU effect in its slot: open its window, bypass it, move it, take it out.
private struct BeatAUSlotMenu: View {
    let beat: BeatModel
    let row: String
    let index: Int
    let count: Int

    var body: some View {
        Menu {
            Button("플러그인 창 열기") { beat.auWindow.open(.insert(row, index), of: beat) }
            Toggle("바이패스", isOn: Binding(get: { beat.auDescriptor(at: .insert(row, index))?.bypass == true },
                                             set: { bypass in
                beat.auWindow.close()
                if var current = beat.auDescriptor(at: .insert(row, index)) {
                    current.bypass = bypass ? true : nil
                    beat.setAUDescriptor(current, at: .insert(row, index))
                }
                beat.giveKeysBack()
            }))
            Button("위로 이동") { move(to: index - 1) }.disabled(index == 0)
            Button("아래로 이동") { move(to: index + 1) }.disabled(index + 1 == count)
            Button("플러그인 제거", role: .destructive) {
                beat.auWindow.close()
                beat.setAUDescriptor(nil, at: .insert(row, index))
                beat.giveKeysBack()
            }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 10, weight: .bold))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(Text("AU 슬롯 편집"))
    }

    private func move(to: Int) {
        beat.auWindow.close()
        beat.editAUInserts(row) { inserts in
            guard inserts.indices.contains(index), inserts.indices.contains(to) else { return }
            inserts.swapAt(index, to)
        }
        beat.giveKeysBack()
    }
}

/// Beside the mixer: the selected strip. Its 음량 and 팬 as they stand, its effects as switches, its sends as
/// sliders; for the master, its pan, its send to the delay and the limiter. 되돌리기 at the foot.
struct BeatMixerInspector: View {
    @ObservedObject var beat: BeatModel
    @State private var auEffects: [AUPluginDescriptor] = []
    @State private var showEQ = false
    @State private var showComp = false

    var body: some View {
        let d = beat.activeDoc
        VStack(spacing: 0) {
            HStack {
                Text("트랙").font(.system(size: 14, weight: .bold)).foregroundStyle(Color(Theme.ink)).lineLimit(1)
                Spacer(minLength: 6)
                Text("\(d.mixerRowIDs.count)개").font(.system(size: 12.5)).foregroundStyle(Color(Theme.sub)).lineLimit(1)
            }
            .padding(.horizontal, 16)
            .frame(height: 40)
            .overlay(alignment: .bottom) { Rectangle().fill(Color(Theme.line2)).frame(height: 1) }
            ScrollView(.vertical) {
                if let row = beat.shownMixerRow {
                    content(row, d)
                        .disabled(beat.unreadable || beat.isPreviewingProposal)
                }
            }
            BeatUndoBar(beat: beat)
        }
        .background(Color(Theme.panel))
        .overlay(alignment: .leading) { Rectangle().fill(Color(Theme.hairline)).frame(width: 1) }
        .onAppear { auEffects = BeatAUHost.components(instrument: false) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            auEffects = BeatAUHost.components(instrument: false)
        }
        .onChange(of: showEQ) { _, shown in if !shown { beat.giveKeysBack() } }
        .onChange(of: showComp) { _, shown in if !shown { beat.giveKeysBack() } }
    }

    private var divider: some View { Rectangle().fill(Color(Theme.line2)).frame(height: 1) }

    private func title(_ s: String) -> some View {
        Text(s).font(.system(size: 11.5)).foregroundStyle(Color(Theme.sub)).lineLimit(1)
    }

    private func content(_ row: String, _ d: BeatDocument) -> some View {
        let master = row == "master"
        let bus = d.master ?? MasterBus()
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text(beat.mixerName(row))
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(Color(Theme.ink))
                    .lineLimit(1)
                    .padding(.bottom, 2)
                fact(String(localized: "음량"), "\(BeatFmt.db(beat.mixerGain(row))) dB", row: row, parameter: .gain_db)
                if !master {
                    fact(String(localized: "팬"), BeatFmt.pan(beat.mixerPan(row)), row: row, parameter: .pan)
                }
                if let track = d.audioTrack(row) {
                    HStack(spacing: 8) {
                        title(String(localized: "녹음")).frame(width: 62, alignment: .leading)
                        BeatAudioTrackControls(beat: beat, track: track)
                    }
                    .padding(.top, 2)
                }
            }
            .padding(16)
            divider
            VStack(alignment: .leading, spacing: 11) {
                title(String(localized: "이펙트"))
                effect("EQ", verbatim: true, on: beat.mixerEQ(row).map { $0.bypass != true } ?? false, edit: { showEQ = true }) { on in
                    let had = beat.mixerEQ(row)
                    guard on || had != nil else { return }
                    var eq = had ?? ChannelEQ()
                    eq.bypass = on ? nil : true
                    beat.setMixerEQ(row, eq)
                }
                .popover(isPresented: $showEQ, arrowEdge: .leading) { BeatEQPopover(beat: beat, row: row) }
                effect(String(localized: "컴프"), verbatim: false, on: beat.mixerComp(row).map { $0.bypass != true } ?? false,
                       edit: { showComp = true }) { on in
                    let had = beat.mixerComp(row)
                    guard on || had != nil else { return }
                    var comp = had ?? ChannelComp()
                    comp.bypass = on ? nil : true
                    beat.setMixerComp(row, comp)
                }
                .popover(isPresented: $showComp, arrowEdge: .leading) { BeatCompPopover(beat: beat, row: row) }
                BeatAUInsertSlots(beat: beat, row: row, effects: auEffects)
            }
            .padding(16)
            divider
            VStack(alignment: .leading, spacing: 12) {
                title(String(localized: "센드"))
                if master {
                    MixerParameterSlider(beat: beat, title: String(localized: "딜레이 센드"), value: bus.delay_send ?? 1,
                                         range: 0...1, step: 0.01, percent: true, inline: true,
                                         midiRoute: .init(target: "master", parameter: .delay_send)) { value, gesture in
                        beat.editMaster(gesture: gesture) { $0.delay_send = value == 1 ? nil : value }
                    }
                } else {
                    MixerParameterSlider(beat: beat, title: String(localized: "룸 센드"), value: beat.mixerRoomSend(row),
                                         range: 0...1, step: 0.01, percent: true, inline: true,
                                         automated: beat.hasMixerAutomation(row, .room_send),
                                         midiRoute: .init(target: row, parameter: .room_send)) { value, gesture in
                        beat.setMixerRoomSend(row, value: value, gesture: gesture)
                    }
                    MixerParameterSlider(beat: beat, title: String(localized: "딜레이 센드"), value: d.mixer?[row]?.delay_send ?? 0,
                                         range: 0...1, step: 0.01, percent: true, inline: true,
                                         automated: beat.hasMixerAutomation(row, .delay_send),
                                         midiRoute: .init(target: row, parameter: .delay_send)) { value, gesture in
                        beat.editMixerStrip(row, gesture: gesture) { $0.delay_send = value == 0 ? nil : value }
                    }
                }
            }
            .padding(16)
            if master {
                divider
                VStack(alignment: .leading, spacing: 12) {
                    title(String(localized: "팬과 리미터"))
                    MixerParameterSlider(beat: beat, title: String(localized: "팬"), value: bus.pan ?? 0, range: -1...1,
                                         step: 0.02, display: BeatFmt.pan(bus.pan ?? 0), inline: true,
                                         midiRoute: .init(target: "master", parameter: .pan)) { value, gesture in
                        beat.editMaster(gesture: gesture) { $0.pan = value == 0 ? nil : value }
                    }
                    MixerParameterSlider(beat: beat, title: String(localized: "리미터 상한"), value: bus.limiter_ceiling_db ?? -1,
                                         range: -3...0, step: 0.1, unit: "dBFS", inline: true) { value, gesture in
                        beat.editMaster(gesture: gesture) { $0.limiter_ceiling_db = value }
                    }
                    MixerParameterSlider(beat: beat, title: String(localized: "리미터 드라이브"), value: bus.limiter_drive_db ?? 0,
                                         range: 0...12, step: 0.1, unit: "dB", inline: true) { value, gesture in
                        beat.editMaster(gesture: gesture) { $0.limiter_drive_db = value }
                    }
                }
                .padding(16)
            }
        }
    }

    /// 음량 or 팬 as it stands (the strip's fader and knob set them), with its MIDI Learn key and whether an
    /// automation lane drives it.
    private func fact(_ label: String, _ value: String, row: String, parameter: AutomationParameter) -> some View {
        HStack(spacing: 6) {
            title(label).frame(width: 62, alignment: .leading)
            Text(verbatim: value).font(Theme.digits(13, weight: .semibold)).foregroundStyle(Color(Theme.ink)).lineLimit(1)
            if beat.hasMixerAutomation(row, parameter) { BeatAutomationMark() }
            Spacer(minLength: 4)
            BeatMIDILearnBadge(beat: beat, route: .init(target: row, parameter: parameter))
        }
    }

    private func effect(_ name: String, verbatim: Bool, on: Bool, edit: @escaping () -> Void,
                        set: @escaping (Bool) -> Void) -> some View {
        HStack(spacing: 8) {
            (verbatim ? Text(verbatim: name) : Text(name))
                .font(.system(size: 13.5, weight: .bold)).foregroundStyle(Color(Theme.ink)).lineLimit(1)
            Spacer(minLength: 4)
            Button("고치기", action: edit)
                .buttonStyle(OutlineButtonStyle())
            Toggle(isOn: Binding(get: { on }, set: { value in
                set(value)
                beat.giveKeysBack()
            })) { verbatim ? Text(verbatim: name) : Text(name) }
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .tint(Color(Theme.candidate))
        }
    }
}

/// An automation lane drives this control.
struct BeatAutomationMark: View {
    var body: some View {
        Image(systemName: "point.3.connected.trianglepath.dotted")
            .font(.system(size: 9.5, weight: .bold))
            .foregroundStyle(Color(Theme.loop))
            .help(Text("오토메이션"))
            .accessibilityLabel(Text("오토메이션"))
    }
}

/// MIDI Learn for one control: press it, then move a hardware control.
struct BeatMIDILearnBadge: View {
    let beat: BeatModel
    let route: BeatMIDIRoute

    var body: some View {
        let learning = beat.midiLearn == route
        let mapped = beat.doc.midi_mappings?.contains { $0.target == route.target && $0.param == route.parameter.rawValue } == true
        Button { beat.toggleMIDILearn(route.target, route.parameter) } label: {
            Image(systemName: mapped ? "link" : "dot.radiowaves.left.and.right")
                .font(.system(size: 9, weight: learning ? .bold : .regular))
                .foregroundStyle(Color(learning ? Theme.accent : mapped ? Theme.loop : Theme.sub))
        }
        .buttonStyle(.plain)
        .help(Text("MIDI Learn"))
        .accessibilityLabel(Text("MIDI Learn"))
        .accessibilityAddTraits(learning ? .isSelected : [])
    }
}

/// A strip's AU effects in the panel: a row each (its lamp, its name to open its window, its menu), and 이펙트 추가.
private struct BeatAUInsertSlots: View {
    let beat: BeatModel
    let row: String
    let effects: [AUPluginDescriptor]

    var body: some View {
        let inserts = BeatMixerView.inserts(beat, row)
        VStack(alignment: .leading, spacing: 6) {
            ForEach(inserts.indices, id: \.self) { index in
                let plugin = inserts[index]
                HStack(spacing: 6) {
                    LED(color: Theme.candidate, on: plugin.bypass != true, size: 6)
                    Button {
                        beat.auWindow.open(.insert(row, index), of: beat)
                    } label: {
                        Text(plugin.name).lineLimit(1)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Color(plugin.bypass == true ? Theme.sub : Theme.ink))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(Text("플러그인 창 열기"))
                    BeatAUSlotMenu(beat: beat, row: row, index: index, count: inserts.count)
                }
                .padding(.horizontal, 9).frame(height: 28)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color(Theme.lane)))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color(Theme.hairline), lineWidth: 1))
            }
            if inserts.count < AUPluginDescriptor.insertLimit {
                Menu {
                    if effects.isEmpty { Text("사용할 수 있는 AU 이펙트가 없어요.") }
                    ForEach(effects, id: \.self) { plugin in
                        Button("\(plugin.name), \(plugin.manufacturer_name)") {
                            beat.setAUDescriptor(plugin, at: .insert(row, inserts.count))
                            beat.giveKeysBack()
                        }
                    }
                } label: {
                    Text("이펙트 추가").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Color(Theme.ink))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .padding(.horizontal, 11).padding(.vertical, 5.5)
                .background(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).fill(Color(Theme.button)))
                .help(String(localized: "AU 이펙트를 넣어요"))
            }
        }
        .disabled(beat.recordingBusy)
    }
}

private struct BeatEQPopover: View {
    @ObservedObject var beat: BeatModel
    let row: String

    var body: some View {
        let eq = beat.mixerEQ(row) ?? ChannelEQ()
        VStack(alignment: .leading, spacing: 10) {
            Toggle("EQ 사용", isOn: Binding(get: { beat.mixerEQ(row) != nil && eq.bypass != true }, set: { on in
                update(eq) { $0.bypass = on ? nil : true }
                beat.giveKeysBack()
            }))
            Toggle("하이패스", isOn: Binding(get: { eq.hp_hz != nil }, set: { on in
                update(eq) { $0.hp_hz = on ? 80 : nil }
                beat.giveKeysBack()
            }))
            eqSlider(String(localized: "하이패스 주파수"), value: eq.hp_hz ?? 20, in: 20...500, step: 1, unit: "Hz",
                     midi: .hp_hz) { $0.hp_hz = $1 }
            eqSlider(String(localized: "저음"), value: eq.low_db, in: -12...12, step: 0.1, unit: "dB", midi: .eq_low_db) { $0.low_db = $1 }
            eqSlider(String(localized: "저음 주파수"), value: eq.low_hz ?? 100, in: 40...400, step: 1, unit: "Hz") { $0.low_hz = $1 }
            eqSlider(String(localized: "중음"), value: eq.mid_db, in: -12...12, step: 0.1, unit: "dB", midi: .eq_mid_db) { $0.mid_db = $1 }
            eqSlider(String(localized: "중음 주파수"), value: eq.mid_hz ?? 1000, in: 250...6000, step: 5, unit: "Hz") { $0.mid_hz = $1 }
            eqSlider(String(localized: "중음 Q"), value: eq.mid_q ?? 1, in: 0.3...8, step: 0.1) { $0.mid_q = $1 }
            eqSlider(String(localized: "고음"), value: eq.high_db, in: -12...12, step: 0.1, unit: "dB", midi: .eq_high_db) { $0.high_db = $1 }
            eqSlider(String(localized: "고음 주파수"), value: eq.high_hz ?? 6000, in: 2000...16000, step: 100, unit: "Hz") { $0.high_hz = $1 }
        }
        .padding(14)
        .frame(width: 268)
    }

    private func update(_ eq: ChannelEQ, gesture: Int? = nil, _ edit: (inout ChannelEQ) -> Void) {
        var next = eq
        edit(&next)
        beat.setMixerEQ(row, next, gesture: gesture)
    }

    private func eqSlider(_ title: String, value: Double, in range: ClosedRange<Double>, step: Double,
                          unit: String = "", midi: AutomationParameter? = nil,
                          _ edit: @escaping (inout ChannelEQ, Double) -> Void) -> some View {
        MixerParameterSlider(beat: beat, title: title, value: value, range: range, step: step, unit: unit,
                             midiRoute: midi.map { BeatMIDIRoute(target: row, parameter: $0) }) { next, g in
            update(beat.mixerEQ(row) ?? ChannelEQ(), gesture: g) { edit(&$0, next) }
        }
    }
}

private struct BeatCompPopover: View {
    @ObservedObject var beat: BeatModel
    let row: String

    var body: some View {
        let comp = beat.mixerComp(row) ?? ChannelComp()
        VStack(alignment: .leading, spacing: 10) {
            Toggle("컴프 사용", isOn: Binding(get: { beat.mixerComp(row) != nil && comp.bypass != true }, set: { on in
                update { $0.bypass = on ? nil : true }
                beat.giveKeysBack()
            }))
            Picker("사이드체인", selection: Binding(get: { comp.sidechain_source ?? "" }, set: { source in
                update { $0.sidechain_source = source.isEmpty ? nil : source }
                beat.giveKeysBack()
            })) {
                Text("자체 신호").tag("")
                ForEach(beat.activeDoc.mixerRowIDs.filter { $0 != row }, id: \.self) { id in
                    Text(beat.mixerName(id)).tag(id)
                }
            }
            compSlider(String(localized: "임계값"), value: comp.threshold_db, in: -48...0, step: 0.5, unit: "dB") { $0.threshold_db = $1 }
            compSlider(String(localized: "압축비"), value: comp.ratio, in: 1...20, step: 0.1, unit: ":1") { $0.ratio = $1 }
            compSlider(String(localized: "어택"), value: comp.attack_ms, in: 0.5...100, step: 0.5, unit: "ms") { $0.attack_ms = $1 }
            compSlider(String(localized: "릴리스"), value: comp.release_ms, in: 20...1000, step: 5, unit: "ms") { $0.release_ms = $1 }
            compSlider(String(localized: "메이크업 게인"), value: comp.makeup_db ?? 0, in: 0...24, step: 0.1, unit: "dB") { $0.makeup_db = $1 }
        }
        .padding(14)
        .frame(width: 268)
    }

    private func update(gesture: Int? = nil, _ edit: (inout ChannelComp) -> Void) {
        var comp = beat.mixerComp(row) ?? ChannelComp()
        edit(&comp)
        beat.setMixerComp(row, comp, gesture: gesture)
    }

    private func compSlider(_ title: String, value: Double, in range: ClosedRange<Double>, step: Double,
                            unit: String, _ edit: @escaping (inout ChannelComp, Double) -> Void) -> some View {
        MixerParameterSlider(beat: beat, title: title, value: value, range: range, step: step, unit: unit) { next, g in
            update(gesture: g) { edit(&$0, next) }
        }
    }
}

/// A mixer setting as a slider: its name (with what drives it: an automation lane, a MIDI control) and its value
/// over the slider, or `inline` on one line with it.
private struct MixerParameterSlider: View {
    let beat: BeatModel
    let title: String
    let value: Double
    let range: ClosedRange<Double>
    let step: Double
    var unit = ""
    var percent = false
    /// The value in words, where a number says less ("왼쪽 10").
    var display: String?
    var inline = false
    var automated = false
    var midiRoute: BeatMIDIRoute?
    let update: (Double, Int?) -> Void
    @State private var gesture: Int?

    var body: some View {
        if inline {
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Text(title).lineLimit(1).layoutPriority(1)
                    if automated { BeatAutomationMark() }
                    if let midiRoute { BeatMIDILearnBadge(beat: beat, route: midiRoute) }
                    Spacer(minLength: 0)
                }
                .font(.system(size: 12))
                .foregroundStyle(Color(Theme.sub))
                .frame(width: 98, alignment: .leading)
                slider
                Text(verbatim: formattedValue)
                    .font(Theme.digits(12.5, weight: .semibold))
                    .foregroundStyle(Color(Theme.ink))
                    .lineLimit(1)
                    .frame(width: 72, alignment: .trailing)
            }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 3) {
                    Text(title).lineLimit(1).layoutPriority(1)
                    if automated { BeatAutomationMark() }
                    if let midiRoute { BeatMIDILearnBadge(beat: beat, route: midiRoute) }
                    Spacer(minLength: 2)
                    Text(verbatim: formattedValue)
                        .font(Theme.digits(11, weight: .semibold))
                        .foregroundStyle(Color(Theme.soft))
                        .lineLimit(1)
                }
                .font(.system(size: 11))
                .foregroundStyle(Color(Theme.sub))
                slider
            }
        }
    }

    private var slider: some View {
        BeatFlatSlider(value: value, range: range, step: step, title: title, formatted: formattedValue,
                       begin: { gesture = beat.beginGesture() },
                       change: { update($0, gesture) },
                       end: { finishGesture() },
                       nudge: { update($0, nil); beat.giveKeysBack() })
            .help(title)
            .onDisappear { finishGesture() }
    }

    private func finishGesture() {
        guard gesture != nil else { return }
        gesture = nil
        beat.endGesture()
        beat.giveKeysBack()
    }

    private var formattedValue: String {
        if let display { return display }
        let digits = step >= 1 ? 0 : step >= 0.1 ? 1 : 2
        let text = percent ? String(format: "%.0f%%", value * 100) : String(format: "%.*f", digits, value)
        let suffix = unit.isEmpty || unit == ":1" ? unit : " " + unit
        return (text + suffix).replacingOccurrences(of: "-", with: "−")
    }
}

/// A flat slider: a thin line, filled to the knob (from the middle when the range runs either side of zero), and
/// a round knob. One undo step per drag.
struct BeatFlatSlider: View {
    let value: Double
    let range: ClosedRange<Double>
    let step: Double
    let title: String
    let formatted: String
    let begin: () -> Void
    let change: (Double) -> Void
    let end: () -> Void
    /// A step from the keyboard or VoiceOver, outside a drag.
    let nudge: (Double) -> Void
    @State private var dragging = false
    @Environment(\.isEnabled) private var enabled
    private static let knob: CGFloat = 12

    var body: some View {
        let span = range.upperBound - range.lowerBound
        let shown = min(range.upperBound, max(range.lowerBound, value))
        GeometryReader { geo in
            let travel = max(1, geo.size.width - Self.knob)
            let at = travel * CGFloat((shown - range.lowerBound) / span)
            let zero = range.lowerBound < 0 && range.upperBound > 0 ? travel * CGFloat(-range.lowerBound / span) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(Color(Theme.hairline)).frame(width: travel, height: 3).offset(x: Self.knob / 2)
                Capsule().fill(Color(Theme.wave)).frame(width: abs(at - zero), height: 3).offset(x: Self.knob / 2 + min(at, zero))
                Circle().fill(Color(Theme.ink)).frame(width: Self.knob, height: Self.knob).offset(x: at)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    guard enabled else { return }
                    if !dragging {
                        dragging = true
                        begin()
                    }
                    let position = min(1, max(0, Double((drag.location.x - Self.knob / 2) / travel)))
                    let next = min(range.upperBound, max(range.lowerBound, range.lowerBound + (position * span / step).rounded() * step))
                    if next != value { change(next) }
                }
                .onEnded { _ in finish() })
        }
        .frame(height: 16)
        .opacity(enabled ? 1 : 0.5)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(verbatim: formatted))
        .accessibilityAdjustableAction { direction in
            guard enabled else { return }
            let jump = max(step, span / 50)
            switch direction {
            case .increment: nudge(min(range.upperBound, value + jump))
            case .decrement: nudge(max(range.lowerBound, value - jump))
            @unknown default: break
            }
        }
        .onDisappear { finish() }
    }

    private func finish() {
        guard dragging else { return }
        dragging = false
        end()
    }
}

/// What a strip's EQ does, as a small curve: the high-pass's slope, the low and high shelves and the mid bell over
/// 20 Hz – 20 kHz. A picture of the settings, not a measurement.
private struct EQCurveThumb: View {
    let eq: ChannelEQ
    let on: Bool

    var body: some View {
        Canvas { ctx, size in
            let mid = size.height / 2
            ctx.fill(Path(CGRect(x: 0, y: mid - 0.5, width: size.width, height: 1)), with: .color(Color(Theme.hairline)))
            var curve = Path()
            let n = 28
            for i in 0...n {
                let t = Double(i) / Double(n)
                let hz = 20 * pow(1000, t)
                let y = mid - CGFloat(max(-12, min(12, Self.gain(eq, hz))) / 12) * (mid - 1.5)
                if i == 0 { curve.move(to: CGPoint(x: 0, y: y)) } else { curve.addLine(to: CGPoint(x: size.width * CGFloat(t), y: y)) }
            }
            ctx.stroke(curve, with: .color(Color(on ? Theme.loop : Theme.sub).opacity(on ? 1 : 0.6)),
                       style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
        }
        .accessibilityHidden(true)
    }

    static func gain(_ eq: ChannelEQ, _ hz: Double) -> Double {
        let octaves = { (f: Double) in log2(hz / f) }
        var db = eq.low_db / (1 + exp(octaves(eq.low_hz ?? 100) * 2.2))
        db += eq.high_db / (1 + exp(-octaves(eq.high_hz ?? 6000) * 2.2))
        let width = 1.4 / max(0.3, eq.mid_q ?? 1)
        db += eq.mid_db * exp(-pow(octaves(eq.mid_hz ?? 1000) / width, 2))
        if let hp = eq.hp_hz, hz < hp { db += 12 * octaves(hp) }
        return db
    }
}
