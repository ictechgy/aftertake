import AppKit
import SwiftUI

struct BeatMixerView: View {
    @ObservedObject var beat: BeatModel
    @State private var showAutomation = false
    @State private var auEffects: [AUPluginDescriptor] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button {
                    showAutomation.toggle()
                    beat.giveKeysBack()
                } label: {
                    Label("오토메이션", systemImage: "point.3.connected.trianglepath.dotted")
                }
                .buttonStyle(OutlineButtonStyle(on: showAutomation))
                Spacer()
            }
            HStack(alignment: .top, spacing: 10) {
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 8) {
                        ForEach(beat.activeDoc.mixerRowIDs, id: \.self) { row in
                            BeatMixerChannelView(beat: beat, row: row, effects: auEffects)
                        }
                        BeatRoomReturn(beat: beat)
                        BeatDelayReturn(beat: beat)
                    }
                    .padding(.bottom, 8)
                }
                BeatMasterStrip(beat: beat, effects: auEffects)
            }
            if showAutomation { AutomationLaneView(beat: beat) }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .onAppear { auEffects = BeatAUHost.components(instrument: false) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            auEffects = BeatAUHost.components(instrument: false)
        }
    }
}

private struct BeatMixerChannelView: View {
    let beat: BeatModel
    let row: String
    let effects: [AUPluginDescriptor]

    var body: some View {
        let muted = beat.mixerMuted(row)
        let solo = beat.solo.contains(row)
        mixerCard(width: 128) {
            Text(beat.mixerName(row))
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .help(beat.mixerName(row))
            if let track = beat.activeDoc.audioTrack(row) {
                BeatAudioTrackControls(beat: beat, track: track, compact: true)
            }
            BeatStripEffectButtons(beat: beat, row: row)
            BeatAUInsertSlots(beat: beat, row: row, effects: effects)
            HStack(alignment: .bottom, spacing: 12) {
                MixerParameterSlider(beat: beat, title: String(localized: "채널 음량"), value: beat.mixerGain(row),
                                     range: -24...12, step: 0.5, unit: "dB", vertical: true,
                                     automated: beat.hasMixerAutomation(row, .gain_db),
                                     midiRoute: .init(target: row, parameter: .gain_db)) { value, gesture in
                    beat.setMixerGain(row, value: value, gesture: gesture)
                }
                BeatChannelMeters(meters: beat.meters, row: row)
            }
            MixerParameterSlider(beat: beat, title: String(localized: "팬"), value: beat.mixerPan(row),
                                 range: -1...1, step: 0.02, automated: beat.hasMixerAutomation(row, .pan),
                                 midiRoute: .init(target: row, parameter: .pan)) { value, gesture in
                beat.setMixerPan(row, value: value, gesture: gesture)
            }
            MixerParameterSlider(beat: beat, title: String(localized: "룸 센드"), value: beat.mixerRoomSend(row),
                                 range: 0...1, step: 0.01, percent: true,
                                 automated: beat.hasMixerAutomation(row, .room_send),
                                 midiRoute: .init(target: row, parameter: .room_send)) { value, gesture in
                beat.setMixerRoomSend(row, value: value, gesture: gesture)
            }
            MixerParameterSlider(beat: beat, title: String(localized: "딜레이 센드"), value: beat.activeDoc.mixer?[row]?.delay_send ?? 0,
                                 range: 0...1, step: 0.01, percent: true,
                                 automated: beat.hasMixerAutomation(row, .delay_send),
                                 midiRoute: .init(target: row, parameter: .delay_send)) { value, gesture in
                beat.editMixerStrip(row, gesture: gesture) { $0.delay_send = value == 0 ? nil : value }
            }
            HStack(spacing: 6) {
                Button {
                    beat.toggleMixerMute(row)
                    beat.giveKeysBack()
                } label: {
                    Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2")
                        .frame(width: 16)
                }
                .buttonStyle(OutlineButtonStyle(on: muted))
                .accessibilityLabel(Text("뮤트"))
                .accessibilityAddTraits(muted ? .isSelected : [])
                .help(Text("뮤트"))
                Button {
                    beat.toggleSolo(row)
                    beat.giveKeysBack()
                } label: {
                    Image(systemName: "headphones").frame(width: 16)
                }
                .buttonStyle(OutlineButtonStyle(on: solo))
                .accessibilityLabel(Text("솔로"))
                .accessibilityAddTraits(solo ? .isSelected : [])
                .help(Text("솔로"))
            }
        }
        .disabled(beat.unreadable || beat.isPreviewingProposal)
    }
}

private struct BeatRoomReturn: View {
    let beat: BeatModel

    var body: some View {
        mixerCard(width: 145) {
            Label("룸 리버브", systemImage: "waveform.path")
                .font(.system(size: 13, weight: .semibold))
            MixerParameterSlider(beat: beat, title: String(localized: "리턴 음량"), value: beat.activeDoc.effectiveRoom,
                                 range: 0...1, step: 0.01, percent: true,
                                 automated: beat.hasMixerAutomation("master", .room_send),
                                 midiRoute: .init(target: "master", parameter: .room_send)) { value, gesture in
                beat.setRoom(value, gesture: gesture)
            }
        }
        .disabled(beat.unreadable || beat.isPreviewingProposal)
    }
}

private struct BeatDelayReturn: View {
    let beat: BeatModel

    var body: some View {
        let fx = beat.activeDoc.delay ?? DelayFX()
        mixerCard(width: 160) {
            Label("딜레이", systemImage: "repeat")
                .font(.system(size: 13, weight: .semibold))
            Toggle("딜레이 사용", isOn: Binding(get: { fx.enabled == true }, set: { enabled in
                beat.editDelay { $0.enabled = enabled }
                beat.giveKeysBack()
            }))
            Picker("음표 길이", selection: Binding(get: { fx.division ?? "1/8" }, set: { division in
                beat.editDelay { $0.division = division }
                beat.giveKeysBack()
            })) {
                ForEach(DelayFX.divisions, id: \.self) { Text(verbatim: $0).tag($0) }
            }
            Toggle("핑퐁", isOn: Binding(get: { fx.ping_pong == true }, set: { enabled in
                beat.editDelay { $0.ping_pong = enabled }
                beat.giveKeysBack()
            }))
            delaySlider(String(localized: "피드백"), value: fx.feedback ?? 0.35, key: \.feedback,
                        range: 0...0.85, step: 0.01, percent: true)
            delaySlider(String(localized: "리턴 음량"), value: fx.mix ?? 0.25, key: \.mix,
                        range: 0...1, step: 0.01, percent: true)
            delaySlider(String(localized: "하이패스"), value: fx.hp_hz ?? 120, key: \.hp_hz, range: 40...1000, step: 5, unit: "Hz")
            delaySlider(String(localized: "로우패스"), value: fx.lp_hz ?? 6000, key: \.lp_hz,
                        range: 1000...16000, step: 100, unit: "Hz")
        }
        .font(.system(size: 11))
        .disabled(beat.unreadable || beat.isPreviewingProposal)
    }

    private func delaySlider(_ title: String, value: Double, key: WritableKeyPath<DelayFX, Double?>,
                             range: ClosedRange<Double>, step: Double, unit: String = "", percent: Bool = false) -> some View {
        MixerParameterSlider(beat: beat, title: title, value: value, range: range, step: step, unit: unit, percent: percent) { next, g in
            beat.editDelay(gesture: g) { $0[keyPath: key] = next }
        }
    }
}

private struct BeatMasterStrip: View {
    let beat: BeatModel
    let effects: [AUPluginDescriptor]

    var body: some View {
        let bus = beat.activeDoc.master ?? MasterBus()
        mixerCard(width: 196) {
            Text("마스터").font(.system(size: 13, weight: .semibold))
            BeatStripEffectButtons(beat: beat, row: "master")
                .disabled(beat.unreadable || beat.isPreviewingProposal)
            BeatAUInsertSlots(beat: beat, row: "master", effects: effects)
                .disabled(beat.unreadable || beat.isPreviewingProposal)
            HStack(alignment: .bottom, spacing: 10) {
                MixerParameterSlider(beat: beat, title: String(localized: "마스터 음량"), value: bus.gain_db ?? 0,
                                     range: -12...6, step: 0.5, unit: "dB", vertical: true,
                                     automated: beat.hasMixerAutomation("master", .gain_db),
                                     midiRoute: .init(target: "master", parameter: .gain_db)) { value, gesture in
                    beat.setMixerGain("master", value: value, gesture: gesture)
                }
                .disabled(beat.unreadable || beat.isPreviewingProposal)
                BeatChannelMeters(meters: beat.meters, row: "master")
                BeatMasterReadings(meters: beat.meters) {
                    beat.resetMixerClipHold()
                    beat.giveKeysBack()
                }
            }
            Group {
                MixerParameterSlider(beat: beat, title: String(localized: "팬"), value: bus.pan ?? 0, range: -1...1,
                                     step: 0.02, midiRoute: .init(target: "master", parameter: .pan)) { value, gesture in
                    beat.editMaster(gesture: gesture) { $0.pan = value == 0 ? nil : value }
                }
                MixerParameterSlider(beat: beat, title: String(localized: "딜레이 센드"), value: bus.delay_send ?? 1,
                                     range: 0...1, step: 0.01, percent: true,
                                     midiRoute: .init(target: "master", parameter: .delay_send)) { value, gesture in
                    beat.editMaster(gesture: gesture) { $0.delay_send = value == 1 ? nil : value }
                }
                MixerParameterSlider(beat: beat, title: String(localized: "리미터 상한"), value: bus.limiter_ceiling_db ?? -1,
                                     range: -3...0, step: 0.1, unit: "dBFS") { value, gesture in
                    beat.editMaster(gesture: gesture) { $0.limiter_ceiling_db = value }
                }
                MixerParameterSlider(beat: beat, title: String(localized: "리미터 드라이브"), value: bus.limiter_drive_db ?? 0,
                                     range: 0...12, step: 0.1, unit: "dB") { value, gesture in
                    beat.editMaster(gesture: gesture) { $0.limiter_drive_db = value }
                }
            }
            .disabled(beat.unreadable || beat.isPreviewingProposal)
        }
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(Theme.edge), lineWidth: 1))
    }
}

private struct BeatAUInsertSlots: View {
    let beat: BeatModel
    let row: String
    let effects: [AUPluginDescriptor]

    var body: some View {
        let inserts = (row == "master" ? beat.activeDoc.master?.au_inserts : beat.activeDoc.mixer?[row]?.au_inserts) ?? []
        VStack(alignment: .leading, spacing: 4) {
            ForEach(inserts.indices, id: \.self) { index in
                let plugin = inserts[index]
                HStack(spacing: 4) {
                    Button {
                        beat.auWindow.open(.insert(row, index), of: beat)
                    } label: {
                        Text(plugin.name).lineLimit(1).foregroundStyle(plugin.bypass == true ? .secondary : .primary)
                    }
                    .buttonStyle(.plain)
                    .help(Text("플러그인 창 열기"))
                    Spacer(minLength: 0)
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
                        Button("위로 이동") { move(index, to: index - 1) }.disabled(index == 0)
                        Button("아래로 이동") { move(index, to: index + 1) }.disabled(index + 1 == inserts.count)
                        Button("플러그인 제거", role: .destructive) {
                            beat.auWindow.close()
                            beat.setAUDescriptor(nil, at: .insert(row, index))
                            beat.giveKeysBack()
                        }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .accessibilityLabel(Text("AU 슬롯 편집"))
                }
            }
            if inserts.count < AUPluginDescriptor.insertLimit {
                Menu {
                    if effects.isEmpty { Text("사용할 수 있는 AU 이펙트가 없어요.") }
                    ForEach(effects, id: \.self) { plugin in
                        Button("\(plugin.name) · \(plugin.manufacturer_name)") {
                            beat.setAUDescriptor(plugin, at: .insert(row, inserts.count))
                            beat.giveKeysBack()
                        }
                    }
                } label: { Label("AU 이펙트", systemImage: "plus") }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
        .font(.system(size: 10.5))
        .disabled(beat.recordingBusy)
    }

    private func move(_ from: Int, to: Int) {
        beat.auWindow.close()
        beat.editAUInserts(row) { inserts in
            guard inserts.indices.contains(from), inserts.indices.contains(to) else { return }
            inserts.swapAt(from, to)
        }
        beat.giveKeysBack()
    }
}

private struct BeatStripEffectButtons: View {
    let beat: BeatModel
    let row: String
    @State private var showEQ = false
    @State private var showComp = false

    var body: some View {
        HStack(spacing: 6) {
            Button { showEQ.toggle() } label: { Text(verbatim: "EQ") }
                .buttonStyle(OutlineButtonStyle(on: beat.mixerEQ(row).map { $0.bypass != true } ?? false))
                .popover(isPresented: $showEQ, arrowEdge: .bottom) { BeatEQPopover(beat: beat, row: row) }
            Button("컴프") { showComp.toggle() }
                .buttonStyle(OutlineButtonStyle(on: beat.mixerComp(row).map { $0.bypass != true } ?? false))
                .popover(isPresented: $showComp, arrowEdge: .bottom) { BeatCompPopover(beat: beat, row: row) }
        }
        .onChange(of: showEQ) { _, shown in if !shown { beat.giveKeysBack() } }
        .onChange(of: showComp) { _, shown in if !shown { beat.giveKeysBack() } }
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

private struct MixerParameterSlider: View {
    let beat: BeatModel
    let title: String
    let value: Double
    let range: ClosedRange<Double>
    let step: Double
    var unit = ""
    var percent = false
    var vertical = false
    var automated = false
    var midiRoute: BeatMIDIRoute?
    let update: (Double, Int?) -> Void
    @State private var gesture: Int?
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        if vertical {
            VStack(spacing: 3) {
                verticalFader
                readout
                if let midiRoute { midiBadge(midiRoute) }
            }
            .overlay(alignment: .top) {
                if automated { automationBadge.offset(y: -7).allowsHitTesting(false) }
            }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 3) {
                    Text(title).lineLimit(1).layoutPriority(1)
                    if automated { automationBadge }
                    if let midiRoute { midiBadge(midiRoute) }
                    Spacer(minLength: 2)
                    readout
                }
                .font(.system(size: 10.5))
                slider
            }
        }
    }

    private func midiBadge(_ route: BeatMIDIRoute) -> some View {
        let learning = beat.midiLearn == route
        let mapped = beat.doc.midi_mappings?.contains { $0.target == route.target && $0.param == route.parameter.rawValue } == true
        return Button { beat.toggleMIDILearn(route.target, route.parameter) } label: {
            Image(systemName: mapped ? "link" : "dot.radiowaves.left.and.right")
                .font(.system(size: 9, weight: learning ? .bold : .regular))
                .foregroundStyle(Color(learning || mapped ? Theme.accentText : Theme.sub))
        }
        .buttonStyle(.plain)
        .help(Text("MIDI Learn"))
        .accessibilityLabel(Text("MIDI Learn"))
        .accessibilityAddTraits(learning ? .isSelected : [])
    }

    private var automationBadge: some View {
        Text("AUTO")
            .font(.system(size: 8, weight: .medium, design: .monospaced))
            .foregroundStyle(Color(Theme.sub))
            .accessibilityLabel(Text("오토메이션"))
    }

    private var verticalFader: some View {
        GeometryReader { geometry in
            let thumbHeight: CGFloat = 12
            let travel = max(1, geometry.size.height - thumbHeight)
            let fraction = (value - range.lowerBound) / (range.upperBound - range.lowerBound)
            ZStack(alignment: .bottom) {
                Capsule().fill(Color(Theme.groove)).frame(width: 4, height: travel)
                    .offset(y: -thumbHeight / 2)
                Capsule().fill(Color(Theme.accentText)).frame(width: 4, height: travel * CGFloat(fraction))
                    .offset(y: -thumbHeight / 2)
                RoundedRectangle(cornerRadius: 4).fill(Color(Theme.accentText))
                    .frame(width: 22, height: thumbHeight)
                    .offset(y: -travel * CGFloat(fraction))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    guard enabled else { return }
                    if gesture == nil { gesture = beat.beginGesture() }
                    let fraction = Double((geometry.size.height - thumbHeight / 2 - drag.location.y) / travel)
                    let position = min(1, max(0, fraction))
                    let ticks = (position * (range.upperBound - range.lowerBound) / step).rounded()
                    setVerticalValue(range.lowerBound + ticks * step)
                }
                .onEnded { _ in finishGesture() })
        }
        .frame(width: 34, height: 112)
        .help(title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(verbatim: formattedValue))
        .accessibilityAdjustableAction { direction in
            guard enabled else { return }
            switch direction {
            case .increment: setVerticalValue(value + step)
            case .decrement: setVerticalValue(value - step)
            @unknown default: break
            }
            beat.giveKeysBack()
        }
        .onDisappear { finishGesture() }
    }

    private func setVerticalValue(_ target: Double) {
        let next = min(range.upperBound, max(range.lowerBound, target))
        if next != value { update(next, gesture) }
    }

    private var slider: some View {
        Slider(value: Binding(get: { value }, set: {
            update($0, gesture)
            if gesture == nil { beat.giveKeysBack() }
        }), in: range, step: step) {
            Text(title)
        } onEditingChanged: { editing in
            if editing { gesture = beat.beginGesture() }
            else { finishGesture() }
        }
        .labelsHidden()
        .controlSize(.small)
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
        let digits = step >= 1 ? 0 : step >= 0.1 ? 1 : 2
        let text = percent ? String(format: "%.0f%%", value * 100) : String(format: "%.*f", digits, value)
        let suffix = unit.isEmpty || unit == ":1" ? unit : " " + unit
        return text + suffix
    }

    private var readout: some View {
        Text(verbatim: formattedValue)
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(Color(Theme.sub))
            .lineLimit(1)
    }
}

private struct BeatChannelMeters: View {
    @ObservedObject var meters: BeatMeters
    let row: String

    var body: some View {
        let reading = row == "master" ? meters.snapshot.master : meters.reading(for: row)
        VStack(spacing: 3) {
            HStack(spacing: 3) {
                peakBar(reading.peakL)
                peakBar(reading.peakR)
            }
            .frame(height: 93)
            .accessibilityHidden(true)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color(Theme.groove))
                    Capsule().fill(Color(Theme.accentText)).frame(width: g.size.width * CGFloat(min(1, reading.reductionDB / 24)))
                }
            }
            .frame(width: 26, height: 4)
            Text(verbatim: "GR")
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(Color(Theme.sub))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("게인 감소"))
        .accessibilityValue(Text(verbatim: String(format: "%.1f dB", -reading.reductionDB)))
        .help(String(format: "%@ %.1f dB", String(localized: "게인 감소"), -reading.reductionDB))
    }

    private func peakBar(_ peak: Float) -> some View {
        let db = 20 * log10(max(0.001, peak))
        return GeometryReader { g in
            ZStack(alignment: .bottom) {
                Capsule().fill(Color(Theme.groove))
                Capsule().fill(Color(Theme.candidate)).frame(height: g.size.height * CGFloat(min(1, max(0, (db + 60) / 60))))
            }
        }
        .frame(width: 6)
    }
}

private struct BeatMasterReadings: View {
    @ObservedObject var meters: BeatMeters
    let reset: () -> Void

    var body: some View {
        let reading = meters.snapshot
        let peak = max(reading.master.peakL, reading.master.peakR)
        VStack(alignment: .leading, spacing: 4) {
            number(String(localized: "순간 LUFS"), reading.momentary)
            number(String(localized: "단기 LUFS"), reading.shortTerm)
            number(String(localized: "피크 dBFS"), peak > 0 ? 20 * log10(peak) : -.infinity)
            Button("클립 초기화", action: reset)
                .buttonStyle(TextButtonStyle(size: 10, accent: reading.clipHold))
                .disabled(!reading.clipHold)
        }
    }

    private func number(_ label: String, _ value: Float) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.system(size: 9)).foregroundStyle(Color(Theme.sub))
            Text(verbatim: value.isFinite ? String(format: "%.1f", value) : "−∞")
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
        }
        .accessibilityElement(children: .combine)
    }
}

private func mixerCard<Content: View>(width: CGFloat, @ViewBuilder content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 8, content: content)
        .padding(10)
        .frame(width: width, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(Theme.panel)))
}
