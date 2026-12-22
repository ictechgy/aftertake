import AppKit
import AudioToolbox
import AVFoundation
import CoreAudioKit
import SwiftUI

enum BeatAUSlot: Equatable {
    case instrument(String)
    case insert(String, Int)

    var isInstrument: Bool {
        if case .instrument = self { return true }
        return false
    }
}

@MainActor
final class BeatAUWindow: NSObject, NSWindowDelegate, ObservableObject {
    @Published var bypass = false
    @Published private(set) var customView: NSViewController?
    @Published private(set) var preset: Int?
    @Published private(set) var revision = 0
    var unit: AVAudioUnit? { instance?.unit }
    private(set) var parameters: [AUParameter] = []
    private(set) var presets: [AUAudioUnitPreset] = []
    private weak var beat: BeatModel?
    private var instance: BeatAUInstance?
    private var panel: NSPanel?
    private var opening: Task<Void, Never>?
    private var edit: DispatchWorkItem?
    private var idle: DispatchWorkItem?
    private var slot: BeatAUSlot?
    private var expected: AUPluginDescriptor?
    private var observer: AUParameterObserverToken?
    private var observedTree: AUParameterTree?
    private var lastState: String?
    private var lastPreset: Int?
    private var gesture: Int?
    private var generation = 0

    deinit {}

    func open(_ slot: BeatAUSlot, of beat: BeatModel) {
        guard !beat.isPreviewingProposal, let descriptor = beat.auDescriptor(at: slot) else { return }
        if self.slot == slot, self.beat === beat {
            panel?.makeKeyAndOrderFront(nil)
            return
        }
        close()
        self.beat = beat
        self.slot = slot
        expected = descriptor
        liveAUChanged(waitForBuild: true)
    }

    /// A window opened during a build can adopt the new live instance when the mixer installs it.
    func liveAUChanged(waitForBuild: Bool = false) {
        guard let beat, let slot, let descriptor = expected, !beat.isPreviewingProposal else { return }
        if let live = beat.liveAU(at: slot, matching: descriptor) {
            guard instance !== live else { return }
            if instance != nil { capture() }
            opening?.cancel()
            opening = nil
            guard let expected else { return }
            beat.player.mixer.accessAU { live.synchronize(expected) }
            present(live, descriptor: expected, slot: slot)
            return
        }
        guard instance == nil, opening == nil,
              !beat.isPreparingAU(at: slot, matching: descriptor, waitForBuild: waitForBuild) else { return }
        let token = generation
        opening = Task { [weak self, weak beat] in
            do {
                let loaded = try await BeatAUHost.instantiate(descriptor)
                guard let self, let beat, !Task.isCancelled, !beat.isClosed,
                      self.generation == token, self.slot == slot, let expected = self.expected else { return }
                self.opening = nil
                let instance = beat.liveAU(at: slot, matching: expected) ?? loaded
                beat.player.mixer.accessAU { instance.synchronize(expected) }
                self.present(instance, descriptor: expected, slot: slot)
            } catch {
                guard let self, !Task.isCancelled, self.generation == token else { return }
                self.close()
                beat?.showSoundWarnings([BeatAUHost.warning(descriptor, instrument: slot.isInstrument)])
            }
        }
    }

    func documentDidChange() {
        guard let beat, let slot, let expected, beat.auDescriptor(at: slot) != expected else { return }
        guard let descriptor = beat.auDescriptor(at: slot), descriptor.matches(expected) else {
            close()
            beat.status = String(localized: "Audio Unit 슬롯이 바뀌어 편집기를 닫았어요.")
            return
        }
        edit?.cancel()
        edit = nil
        endGesture()
        self.expected = descriptor
        if let instance {
            beat.player.mixer.accessAU { instance.synchronize(descriptor) }
            updateEditor(descriptor)
            revision &+= 1
        }
        liveAUChanged(waitForBuild: true)
    }

    private func present(_ instance: BeatAUInstance, descriptor: AUPluginDescriptor, slot: BeatAUSlot) {
        generation &+= 1
        let token = generation
        customView = nil
        removeObserver()
        self.instance = instance
        expected = descriptor
        let unit = instance.unit
        presets = unit.auAudioUnit.factoryPresets ?? []
        updateEditor(descriptor)
        let tree = unit.auAudioUnit.parameterTree
        parameters = tree?.allParameters.filter {
            $0.flags.contains(.flag_IsWritable) && !$0.flags.contains(.flag_MeterReadOnly)
                && $0.minValue.isFinite && $0.maxValue.isFinite && $0.minValue < $0.maxValue
        } ?? []
        let writable = Set(parameters.map(\.address))
        observedTree = tree
        observer = tree?.token(byAddingParameterObserver: { [weak self] address, _ in
            guard writable.contains(address) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == token else { return }
                self.scheduleCapture()
            }
        })
        if panel == nil, beat?.player.headless == false {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 450, height: 330),
                                styleMask: [.titled, .closable, .resizable, .utilityWindow],
                                backing: .buffered, defer: false)
            panel.title = descriptor.name
            panel.isFloatingPanel = true
            panel.isReleasedWhenClosed = false
            panel.delegate = self
            panel.contentViewController = NSHostingController(rootView: BeatAUInspector(editor: self))
            panel.center()
            panel.makeKeyAndOrderFront(nil)
            self.panel = panel
        }
        unit.auAudioUnit.requestViewController { [weak self] controller in
            DispatchQueue.main.async {
                guard let self, self.generation == token, self.slot == slot else { return }
                self.customView = controller
            }
        }
    }

    private func updateEditor(_ descriptor: AUPluginDescriptor) {
        guard let beat, let au = unit?.auAudioUnit else { return }
        let (state, current) = beat.player.mixer.accessAU { (au.fullState, au.currentPreset?.number) }
        bypass = descriptor.bypass == true
        lastState = try? BeatAUHost.encodeState(state)
        preset = presets.first { $0.number == current }?.number
        lastPreset = preset
    }

    func close() {
        if let panel { panel.close() }
        else { finishClosing() }
    }

    func windowWillClose(_ notification: Notification) { finishClosing() }

    private func finishClosing() {
        guard slot != nil else { return }
        generation &+= 1
        opening?.cancel()
        opening = nil
        captureNow()
        removeObserver()
        endGesture()
        customView = nil
        parameters = []
        presets = []
        panel = nil
        instance = nil
        slot = nil
        expected = nil
        lastState = nil
        lastPreset = nil
        beat?.giveKeysBack()
        beat = nil
    }

    private func removeObserver() {
        if let observer { observedTree?.removeParameterObserver(observer) }
        observer = nil
        observedTree = nil
    }

    private func endGesture() {
        idle?.cancel()
        idle = nil
        if let gesture { beat?.endGesture(gesture) }
        gesture = nil
    }

    /// What the two timers below still owe, done now and in their order: the change that waits, then the end of the
    /// gesture it belongs to. A busy main thread can run both timers late, and a gesture that ended before its own
    /// last change would leave that change in a gesture nothing ends (the next one would then undo together with it).
    func settle() {
        if edit != nil { captureNow() }
        endGesture()
    }

    private func scheduleGestureEnd() {
        idle?.cancel()
        let pending = DispatchWorkItem { [weak self] in self?.settle() }
        idle = pending
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28, execute: pending)
    }

    func choosePreset(_ number: Int?) {
        guard let beat, let number, let selection = presets.first(where: { $0.number == number }) else { return }
        beat.player.mixer.accessAU { unit?.auAudioUnit.currentPreset = selection }
        preset = number
        scheduleCapture()
    }

    func setBypass(_ value: Bool) {
        bypass = value
        capture()
        scheduleGestureEnd()
    }

    func scheduleCapture() {
        revision &+= 1
        edit?.cancel()
        let pending = DispatchWorkItem { [weak self] in self?.captureNow() }
        edit = pending
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: pending)
        scheduleGestureEnd()
    }

    private func captureNow() {
        edit?.cancel()
        edit = nil
        capture()
    }

    private func capture() {
        guard let beat, let instance, let slot, let expected, !beat.isPreviewingProposal,
              beat.auDescriptor(at: slot) == expected else { return }
        var next = expected
        if bypass != (expected.bypass == true) { next.bypass = bypass ? true : nil }
        let au = instance.unit.auAudioUnit
        let (stored, current) = beat.player.mixer.accessAU { (au.fullState, au.currentPreset?.number) }
        let factory = presets.first { $0.number == current }
        if factory?.number != lastPreset {
            preset = factory?.number
            next.preset_name = factory?.name
        }
        do {
            let state = try BeatAUHost.encodeState(stored)
            // An undo sets the unit's parameters, the unit reports them and a capture follows: the same settings
            // written in another key order must not become an edit, which would throw the redo away.
            if !BeatAUHost.sameState(state, lastState) { next.state_b64 = state }
        } catch {
            beat.showSoundWarnings([String(localized: "AU 상태를 저장할 수 없어요. 상태 파일 한도는 2 MiB예요.")])
        }
        guard next != expected else { return }
        if gesture == nil { gesture = beat.beginGesture() }
        self.expected = next
        beat.player.mixer.accessAU { instance.didEdit(next) }
        beat.setAUDescriptor(next, at: slot, gesture: gesture)
        if beat.auDescriptor(at: slot) == next {
            lastPreset = preset
            if next.state_b64 != expected.state_b64 { lastState = next.state_b64 }
        } else {
            self.expected = expected
            beat.player.mixer.accessAU { instance.didEdit(expected) }
        }
    }
}

private struct BeatAUInspector: View {
    @ObservedObject var editor: BeatAUWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // the plug-in's own header: a lamp that is lit while it processes, bypass and its factory presets
            HStack(spacing: 8) {
                LED(color: Theme.candidate, on: !editor.bypass)
                Toggle("바이패스", isOn: Binding(get: { editor.bypass }, set: editor.setBypass))
                    .toggleStyle(.switch).controlSize(.small).tint(Color(Theme.caution))
                    .font(.system(size: 12, weight: .medium))
                Spacer()
                if !editor.presets.isEmpty {
                    Picker("팩토리 프리셋", selection: Binding(get: { editor.preset }, set: editor.choosePreset)) {
                        Text("사용자 설정").tag(Int?.none)
                        ForEach(editor.presets, id: \.number) { Text($0.name).tag(Optional($0.number)) }
                    }
                    .fixedSize()
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .studioBar()
            if let controller = editor.customView {
                BeatAUCustomView(controller: controller)
                    .id(ObjectIdentifier(controller))
                    .frame(minHeight: 250)
            } else if editor.parameters.isEmpty {
                Text("조절할 파라미터가 없어요.").font(.system(size: 12.5)).foregroundStyle(Color(Theme.sub))
                    .padding(14)
                Spacer()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(editor.parameters, id: \.address) { parameter in
                            HStack {
                                Text(parameter.displayName).font(.system(size: 12)).foregroundStyle(Color(Theme.ink)).lineLimit(1)
                                Slider(value: Binding(get: { Double(parameter.value.isFinite ? parameter.value : parameter.minValue) }, set: {
                                    parameter.value = AUValue($0)
                                    editor.scheduleCapture()
                                }), in: Double(parameter.minValue)...Double(parameter.maxValue))
                                .controlSize(.small)
                                .tint(Color(Theme.loop))
                                .accessibilityLabel(Text(parameter.displayName))
                                Text(parameter.string(fromValue: nil))
                                    .font(Theme.readout(10.5, weight: .regular)).foregroundStyle(Color(Theme.sub))
                                    .frame(minWidth: 46, alignment: .trailing)
                            }
                        }
                    }
                    .padding(12)
                    .studioCard(shadow: false)
                    .padding(14)
                }
            }
        }
        .frame(minWidth: 350, minHeight: 180)
        .background(Color(Theme.canvas))
    }
}

private struct BeatAUCustomView: NSViewControllerRepresentable {
    let controller: NSViewController
    func makeNSViewController(context: Context) -> NSViewController { controller }
    func updateNSViewController(_ nsViewController: NSViewController, context: Context) {}
}

extension BeatModel {
    func liveAU(at slot: BeatAUSlot, matching descriptor: AUPluginDescriptor) -> BeatAUInstance? {
        if case .instrument(let row) = slot, midiLive.route?.row != row { return nil }
        return player.mixer.liveAU(at: slot, matching: descriptor)
    }

    func auInserts(_ row: String) -> [AUPluginDescriptor] {
        (row == "master" ? doc.master?.au_inserts : doc.mixer?[row]?.au_inserts) ?? []
    }

    func auDescriptor(at slot: BeatAUSlot) -> AUPluginDescriptor? {
        switch slot {
        case .instrument(let row): return doc.instrument(row)?.au_instrument
        case let .insert(row, index):
            let inserts = auInserts(row)
            return inserts.indices.contains(index) ? inserts[index] : nil
        }
    }

    func setAUDescriptor(_ descriptor: AUPluginDescriptor?, at slot: BeatAUSlot, gesture: Int? = nil) {
        switch slot {
        case .instrument(let row):
            guard !recordingBusy, let index = doc.instruments?.firstIndex(where: { $0.id == row }) else { return }
            let clean = descriptor?.sanitized(instrument: true)
            guard doc.instruments?[index].au_instrument != clean else { return }
            if doc.instruments?[index].au_instrument?.renderIdentity != clean?.renderIdentity { pendingCrossfade = true }
            change(String(localized: "AU 악기 바꾸기"), gesture: gesture) {
                $0.instruments?[index].au_instrument = clean
            }
        case let .insert(row, index):
            editAUInserts(row, gesture: gesture) { inserts in
                if inserts.indices.contains(index) {
                    if let descriptor { inserts[index] = descriptor }
                    else { inserts.remove(at: index) }
                } else if index == inserts.count, index < AUPluginDescriptor.insertLimit, let descriptor {
                    inserts.append(descriptor)
                }
            }
        }
    }

    func editAUInserts(_ row: String, gesture: Int? = nil, _ edit: (inout [AUPluginDescriptor]) -> Void) {
        var inserts = auInserts(row)
        edit(&inserts)
        let clean = AUPluginDescriptor.inserts(inserts)
        if row == "master" { editMaster(gesture: gesture) { $0.au_inserts = clean } }
        else { editMixerStrip(row, gesture: gesture) { $0.au_inserts = clean } }
    }
}
