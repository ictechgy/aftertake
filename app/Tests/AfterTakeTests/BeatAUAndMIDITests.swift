import AppKit
import AudioToolbox
import AVFoundation
import CoreAudioKit
import CoreMIDI
import Darwin
import Synchronization
import XCTest
@testable import AfterTake

final class BeatAUAndMIDITests: XCTestCase {
    private func appleAU(_ subtype: UInt32, instrument: Bool) throws -> AUPluginDescriptor {
        let component = BeatAUHost.components(instrument: instrument).first {
            $0.subtype == subtype && $0.manufacturer == kAudioUnitManufacturer_Apple
        }
        return try XCTUnwrap(component, "Expected an Apple Audio Unit with subtype \(subtype)")
    }

    private func beatFixture() -> BeatDocument {
        var doc = BeatDocument.template(.empty, seed: 7)
        doc.tempo = 200
        doc.humanize = false
        doc.room = nil
        doc.sections = [BeatSection(id: "one", name: "One", bars: 1,
                                    pattern: DrumPattern(bars: 1, hits: [:]), chords: [nil], mute: ["keys", "bass"])]
        return doc
    }

    func testAppleDelayStateAndLiveOfflineStemRender() throws {
        guard BeatAUHost.components(instrument: false).contains(where: { $0.subtype == kAudioUnitSubType_Delay }) else {
            throw XCTSkip("AUDelay is absent on this host")
        }
        var descriptor = try appleAU(kAudioUnitSubType_Delay, instrument: false)
        let unit = try BeatAUHost.instantiateForRender(descriptor)
        for (parameter, value) in [(kDelayParam_WetDryMix, Float(100)), (kDelayParam_DelayTime, Float(0.05)),
                                   (kDelayParam_Feedback, Float(0))] {
            XCTAssertEqual(AudioUnitSetParameter(unit.unit.audioUnit, AudioUnitParameterID(parameter),
                                                 kAudioUnitScope_Global, 0, value, 0), noErr)
        }
        let original = try XCTUnwrap(unit.unit.auAudioUnit.fullState)
        let encoded = try XCTUnwrap(BeatAUHost.encodeState(original))
        XCTAssertEqual(try BeatAUHost.decodeState(encoded) as NSDictionary, original as NSDictionary)
        descriptor.state_b64 = encoded
        let restored = try BeatAUHost.instantiateForRender(descriptor)
        let processor = try BeatAURenderUnit(restored, instrument: false, offline: true)
        var mix: Float = 0
        XCTAssertEqual(AudioUnitGetParameter(restored.unit.audioUnit, AudioUnitParameterID(kDelayParam_WetDryMix),
                                             kAudioUnitScope_Global, 0, &mix), noErr)
        XCTAssertEqual(mix, 100)
        var impulse = [Float](repeating: 0, count: BeatMixer.capacity)
        impulse[0] = 0.5
        var other = impulse
        let status = impulse.withUnsafeMutableBufferPointer { l in
            other.withUnsafeMutableBufferPointer { r in processor.effect(l.count, l.baseAddress!, r.baseAddress!) }
        }
        XCTAssertEqual(status, noErr)
        XCTAssertLessThan(abs(impulse[0]), 0.0001)
        XCTAssertGreaterThan(impulse.map(abs).max() ?? 0, 0.001)

        var doc = beatFixture()
        doc.sections[0].pattern.hits = ["kick": [StepHit(step: 0, vel: 0.3)]]
        let scheduler = BeatScheduler()
        let dry = BeatMixer.renderAll(scheduler.build(doc))
        doc.mixer = ["kick": ChannelStrip(au_inserts: [descriptor])]
        doc.master = MasterBus(au_inserts: [descriptor])
        let snap = scheduler.build(doc)
        XCTAssertTrue(snap.warnings.isEmpty, "\(snap.warnings)")
        XCTAssertNotNil(snap.renderPlan.rowEffects)
        XCTAssertNotNil(snap.renderPlan.masterEffect)
        let wet = BeatMixer.renderAll(snap)
        XCTAssertGreaterThan(wet.map(abs).max() ?? 0, 0.001)
        XCTAssertLessThan(wet.prefix(2_000).map(abs).max() ?? 0, 0.0001)
        XCTAssertGreaterThan(zip(dry, wet).map { abs($0 - $1) }.max() ?? 0, 0.01)
        let row = try XCTUnwrap(snap.rowIDs.firstIndex(of: "kick"))
        let stem = try XCTUnwrap(BeatMixer.renderStems(snap, rows: [row]).first)
        XCTAssertEqual(stem.count, wet.count)
        XCTAssertLessThanOrEqual(zip(stem, wet).map { abs($0 - $1) }.max() ?? 0, 1e-5)

        let mixer = BeatMixer()
        mixer.install(snap)
        mixer.play()
        let block = 317
        let l = UnsafeMutablePointer<Float>.allocate(capacity: block), r = UnsafeMutablePointer<Float>.allocate(capacity: block)
        defer { l.deallocate(); r.deallocate() }
        var frame = 0
        var difference: Float = 0
        while frame < wet.count / 2 + Limiter.lookahead {
            let n = min(block, wet.count / 2 + Limiter.lookahead - frame)
            mixer.render(n, l, r)
            for i in 0..<n where frame + i >= Limiter.lookahead {
                difference = max(difference, abs(wet[(frame + i - Limiter.lookahead) * 2] - l[i]))
            }
            frame += n
        }
        XCTAssertLessThanOrEqual(difference, 1e-5)
        mixer.install(scheduler.build(beatFixture()))
        XCTAssertEqual(mixer.reclaim().0.map(\.id), [snap.id])
    }

    func testAppleInstrumentRendersPolyphonicClipAndReusesVoice() throws {
        let components = BeatAUHost.components(instrument: true)
        guard let plug = components.first(where: { $0.subtype == kAudioUnitSubType_DLSSynth })
                ?? components.first(where: { $0.subtype == kAudioUnitSubType_Sampler }) else {
            throw XCTSkip("Apple DLS Synth and Sampler are absent on this host")
        }
        var doc = beatFixture()
        doc.instruments = [InstrumentTrack(id: "au", name: plug.name, au_instrument: plug)]
        doc.clips = [MidiClip(track_id: "au", start_bar: 0, bars: 1, notes: [
            MidiNote(pitch: 57, step: 1, len: 3, vel: 0.8),
            MidiNote(pitch: 64, step: 2, len: 4, vel: 0.8),
        ])]
        let scheduler = BeatScheduler()
        let snapshot = scheduler.build(doc)
        XCTAssertTrue(snapshot.warnings.isEmpty, "\(snapshot.warnings)")
        let baked = try XCTUnwrap(snapshot.renderPlan.audio.first)
        XCTAssertEqual(baked.start, Int(snapshot.stepFrames))
        XCTAssertGreaterThan(baked.voice.frames, Int(5 * snapshot.stepFrames))
        let wave = BeatMixer.renderAll(snapshot)
        XCTAssertEqual(wave.prefix(baked.start * 2).map(abs).max(), 0)
        XCTAssertGreaterThan(wave.map(abs).max() ?? 0, 0.002)
        doc.instruments?[0].gain_db = -6
        let after = scheduler.build(doc)
        XCTAssertEqual(after.renderPlan.audio.first?.voice.data, baked.voice.data)
        XCTAssertLessThan(BeatMixer.renderAll(after).map(abs).max() ?? 1, wave.map(abs).max() ?? 0)
    }

    func testAUv3InsertPullsPreparedBuffers() throws {
        let plug = AUPluginDescriptor(type: kAudioUnitType_Effect, subtype: 0x61746678, manufacturer: 0x61747473,
                                      name: "AfterTake Test Gain", manufacturer_name: "Synthetic")
        AUAudioUnit.registerSubclass(TestGainAudioUnit.self, as: plug.componentDescription, name: plug.name, version: 1)
        let unit = try BeatAUHost.instantiateForRender(plug)
        let renderer = try BeatAURenderUnit(unit, instrument: false)
        var left = Array(repeating: Float(0.2), count: 17)
        var right = Array(repeating: Float(-0.4), count: 17)
        let status = left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in renderer.effect(l.count, l.baseAddress!, r.baseAddress!) }
        }
        XCTAssertEqual(status, noErr)
        XCTAssertEqual(left, Array(repeating: 0.1, count: 17))
        XCTAssertEqual(right, Array(repeating: -0.2, count: 17))
    }

    func testActiveAUv3AndAUv2InsertCallbacksHaveNoHostHeapAllocations() throws {
        let descriptor = TestGainAudioUnit.register(0x616c6c63)
        var doc = beatFixture()
        doc.sections[0].pattern.hits = ["kick": [StepHit(step: 0, vel: 0.3)]]
        doc.mixer = ["kick": ChannelStrip(au_inserts: [descriptor])]
        doc.master = MasterBus(au_inserts: [descriptor])
        let mixer = BeatMixer()
        let snapshot = BeatScheduler().build(doc)
        mixer.install(snapshot)
        mixer.play()
        XCTAssertTrue(snapshot.warnings.isEmpty)
        XCTAssertNotNil(snapshot.renderPlan.rowEffects)
        XCTAssertNotNil(snapshot.renderPlan.masterEffect)
        let l = UnsafeMutablePointer<Float>.allocate(capacity: 317)
        let r = UnsafeMutablePointer<Float>.allocate(capacity: 317)
        defer { l.deallocate(); r.deallocate() }
        mixer.render(317, l, r)
        let hostAllocations = try hostAUAllocations {
            var remaining = 60
            while remaining > 0 {
                mixer.render(317, l, r)
                remaining -= 1
            }
        }
        XCTAssertEqual(hostAllocations, [])

        let apple = try appleAU(kAudioUnitSubType_Delay, instrument: false)
        let auv2 = try BeatAURenderUnit(BeatAUHost.instantiateForRender(apple), instrument: false)
        auv2.effect(317, l, r)
        let legacy = try mallocCalls {
            var remaining = 60
            while remaining > 0 {
                auv2.effect(317, l, r)
                remaining -= 1
            }
        }
        XCTAssertEqual(legacy, 0)
    }

    func testMissingAUsPreserveAudioAndInvalidStatesAreDiscarded() throws {
        let effect = AUPluginDescriptor(type: kAudioUnitType_Effect, subtype: 0x5A5A5A5A, manufacturer: 0x5A5A5A5A,
                                        name: "Missing FX", manufacturer_name: "Synthetic")
        let instrument = AUPluginDescriptor(type: kAudioUnitType_MusicDevice, subtype: effect.subtype,
                                            manufacturer: effect.manufacturer, name: "Missing Synth", manufacturer_name: "Synthetic")
        var doc = beatFixture()
        doc.instruments = [InstrumentTrack(id: "inst", name: "Fallback", sound: "lead")]
        doc.clips = [MidiClip(track_id: "inst", start_bar: 0, bars: 1, notes: [MidiNote(pitch: 60, step: 0, len: 2)])]
        let dry = BeatMixer.renderAll(BeatScheduler().build(doc))
        doc.instruments?[0].au_instrument = instrument
        doc.mixer = ["inst": ChannelStrip(au_inserts: [effect])]
        let fallback = BeatScheduler().build(doc)
        XCTAssertNil(fallback.renderPlan.rowEffects)
        XCTAssertTrue(fallback.warnings.contains { $0.contains(instrument.name) })
        XCTAssertTrue(fallback.warnings.contains { $0.contains(effect.name) })
        XCTAssertEqual(BeatMixer.renderAll(fallback), dry)
        doc.mixer?["inst"]?.au_inserts?[0].bypass = true
        XCTAssertFalse(BeatScheduler().build(doc).warnings.contains { $0.contains(effect.name) })

        let oversized = Data(repeating: 1, count: AUPluginDescriptor.maxStateBytes + 1).base64EncodedString()
        for text in ["a\nA=", "%%%=", "aB==", oversized] {
            doc.instruments?[0].au_instrument?.state_b64 = text
            let encoded = try JSONEncoder().encode(doc)
            XCTAssertNil(try JSONDecoder().decode(BeatDocument.self, from: encoded).instruments?[0].au_instrument?.state_b64)
            XCTAssertNil(doc.sanitized().instruments?[0].au_instrument?.state_b64)
            XCTAssertThrowsError(try BeatAUHost.decodeState(text))
        }
        let corruptedPlist = Data("bplist00 corrupt".utf8).base64EncodedString()
        XCTAssertThrowsError(try BeatAUHost.decodeState(corruptedPlist))
        let boundary = Data(repeating: 1, count: AUPluginDescriptor.maxStateBytes).base64EncodedString()
        XCTAssertEqual(AUPluginDescriptor.stateData(boundary)?.count, AUPluginDescriptor.maxStateBytes)
        doc.mixer?["inst"]?.au_inserts = Array(repeating: effect, count: 5)
        XCTAssertEqual(doc.sanitized().mixer?["inst"]?.au_inserts?.count, 4)
    }

    @MainActor
    private func modelFixture(_ document: BeatDocument? = nil) throws -> BeatModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        try JSONEncoder().encode(document ?? beatFixture()).write(to: root.appendingPathComponent("beat.json"))
        let model = BeatModel(root: root, title: "Synthetic MIDI")
        model.player.headless = true
        return model
    }

    @MainActor
    private func eventually(_ predicate: @MainActor () -> Bool) async throws {
        for _ in 0..<1_000 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for the synthetic Beat build or edit")
    }

    @MainActor
    private func waitForPlan(_ model: BeatModel) async throws -> BeatSnapshot {
        try await eventually { model.recordingPlan != nil }
        return try XCTUnwrap(model.recordingPlan?.snap)
    }

    /// Runs what the main queue holds now. A block that was handed to it before this call has run when it returns,
    /// so "nothing came of it" can be checked without guessing how long to wait.
    @MainActor
    private func drainMain() {
        var reached = false
        DispatchQueue.main.async { reached = true }
        eventuallySync { reached }
    }

    @MainActor
    private func eventuallySync(_ predicate: @MainActor () -> Bool) {
        for _ in 0..<1_000 {
            if predicate() { return }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTFail("Timed out waiting for the synthetic Beat build or edit")
    }

    /// Sets a parameter and waits until its tree has reported the change and the main queue has taken the reports in.
    @MainActor
    private func change(_ parameter: AUParameter, to value: AUValue, in au: AUAudioUnit) throws {
        let tree = try XCTUnwrap(au.parameterTree)
        let address = parameter.address
        let told = Atomic<Bool>(false)
        let token = tree.token(byAddingParameterObserver: { changed, _ in
            if changed == address { told.store(true, ordering: .releasing) }
        })
        defer { tree.removeParameterObserver(token) }
        parameter.value = value
        eventuallySync { told.load(ordering: .acquiring) }
        drainMain()
    }

    private func level(in descriptor: AUPluginDescriptor?) -> Float? {
        guard let encoded = descriptor?.state_b64 else { return nil }
        return (try? BeatAUHost.decodeState(encoded)["level"] as? NSNumber)?.floatValue
    }

    @MainActor
    private func waitForPlanSync(_ model: BeatModel) throws -> BeatSnapshot {
        eventuallySync { model.recordingPlan != nil }
        return try XCTUnwrap(model.recordingPlan?.snap)
    }

    @MainActor
    func testInsertWindowSharesLiveUnitAndRestoresSeparateUndoGestures() throws {
        let descriptor = TestEditableAudioUnit.register(0x65646974)
        let slot = BeatAUSlot.insert("kick", 0)
        var doc = beatFixture()
        doc.mixer = ["kick": ChannelStrip(au_inserts: [descriptor])]
        let model = try modelFixture(doc)
        defer { model.close() }
        let plan = try waitForPlanSync(model)
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.attachUndo(undo)
        let window = model.auWindow
        window.open(slot, of: model)
        let live = try XCTUnwrap(model.liveAU(at: slot, matching: descriptor))
        XCTAssertTrue(window.unit === live.unit)
        let au = try XCTUnwrap(live.unit.auAudioUnit as? TestEditableAudioUnit)
        let staleReply = try XCTUnwrap(au.viewRequests.popLast())
        window.close()
        window.open(slot, of: model)
        XCTAssertNil(window.customView)
        let reply = try XCTUnwrap(au.viewRequests.popLast())
        staleReply(NSViewController())
        drainMain()
        XCTAssertNil(window.customView)
        let current = NSViewController()
        reply(current)
        eventuallySync { window.customView === current }

        let revision = window.revision
        try change(au.meter, to: 0.7, in: au)
        XCTAssertEqual(window.revision, revision)
        XCTAssertEqual(window.parameters.map(\.address), [au.level.address])
        XCTAssertEqual(au.level.value, 0.5)

        for value: AUValue in [0.2, 0.8] {
            undo.beginUndoGrouping()
            au.level.value = value
            XCTAssertEqual(model.liveAU(at: slot, matching: descriptor)?.unit.auAudioUnit.parameterTree?.parameter(withAddress: 1)?.value, value)
            eventuallySync { level(in: model.auDescriptor(at: slot)) == value }
            // The gesture ends here and not 0.28 s after the last change: how long a runner takes decides nothing.
            window.settle()
            _ = try waitForPlanSync(model)
            undo.endUndoGrouping()
        }
        let updatedPlan = try waitForPlanSync(model)
        XCTAssertGreaterThan(updatedPlan.id, plan.id)
        XCTAssertEqual(updatedPlan.renderPlan.rowEffects?[0], plan.renderPlan.rowEffects?[0])
        XCTAssertTrue(window.unit === live.unit)
        undo.undo()
        XCTAssertEqual(au.level.value, 0.2)
        undo.undo()
        XCTAssertEqual(au.level.value, 0.5)
        XCTAssertNil(model.auDescriptor(at: slot)?.state_b64)
        XCTAssertTrue(window.unit === live.unit)

        var preset = descriptor
        preset.preset_name = "Synthetic Factory"
        undo.beginUndoGrouping()
        model.setAUDescriptor(preset, at: slot)
        undo.endUndoGrouping()
        XCTAssertEqual(window.preset, 1)
        XCTAssertEqual(au.level.value, 0.35)
        XCTAssertTrue(window.unit === live.unit)

        var external = descriptor
        external.bypass = true
        external.state_b64 = try BeatAUHost.encodeState(["level": 0.3 as Float])
        undo.beginUndoGrouping()
        model.setAUDescriptor(external, at: slot)
        undo.endUndoGrouping()
        XCTAssertTrue(window.bypass)
        XCTAssertEqual(au.level.value, 0.3)
        XCTAssertTrue(window.unit === live.unit)
        _ = try waitForPlanSync(model)
        XCTAssertTrue(model.liveAU(at: slot, matching: descriptor) === live)

        undo.beginUndoGrouping()
        model.setAUDescriptor(nil, at: slot)
        undo.endUndoGrouping()
        XCTAssertNil(window.unit)
        XCTAssertNil(window.customView)
        XCTAssertEqual(model.status, String(localized: "Audio Unit 슬롯이 바뀌어 편집기를 닫았어요."))
    }

    /// Two equal states are one state however their keys were written; one that differs in a value is another.
    func testEncodedStatesAreComparedByWhatTheyHold() throws {
        func state(_ level: Float) -> [String: Any] {
            Dictionary(uniqueKeysWithValues: (0..<12).map { ("key\($0)", $0 as Any) } + [("level", level as Any)])
        }
        // Kept alive, so that no two of them share a place in memory, and with it a hash seed.
        let states = (0..<64).map { _ in state(0.25) }
        let texts = try states.map { try XCTUnwrap(BeatAUHost.encodeState($0)) }
        XCTAssertGreaterThan(Set(texts).count, 1, "A binary plist used to keep each dictionary's own key order; this test no longer covers it")
        for text in texts { XCTAssertTrue(BeatAUHost.sameState(text, texts[0])) }
        XCTAssertFalse(BeatAUHost.sameState(texts[0], try BeatAUHost.encodeState(state(0.26))))
        XCTAssertFalse(BeatAUHost.sameState(texts[0], nil))
        XCTAssertFalse(BeatAUHost.sameState(nil, texts[0]))
        XCTAssertTrue(BeatAUHost.sameState(nil, nil))
        XCTAssertFalse(BeatAUHost.sameState(texts[0], "%%%="))
    }

    /// M1: the unit reports the parameters an undo gave it, and the window reads its state again. That is the state the
    /// undo put there, so it is no edit: the redo stays, and nothing new can be undone.
    @MainActor
    func testReadingTheStateAnUndoRestoredKeepsTheRedo() throws {
        let descriptor = TestEditableAudioUnit.register(0x7265646f)
        let slot = BeatAUSlot.insert("kick", 0)
        var doc = beatFixture()
        doc.mixer = ["kick": ChannelStrip(au_inserts: [descriptor])]
        let model = try modelFixture(doc)
        defer { model.close() }
        _ = try waitForPlanSync(model)
        let undo = UndoManager()          // groups by event, as the app's does
        model.attachUndo(undo)
        let window = model.auWindow
        window.open(slot, of: model)
        let au = try XCTUnwrap(model.liveAU(at: slot, matching: descriptor)?.unit.auAudioUnit as? TestEditableAudioUnit)

        au.level.value = 0.2
        window.scheduleCapture()
        window.settle()
        XCTAssertEqual(level(in: model.auDescriptor(at: slot)), 0.2)
        drainMain()
        undo.undo()
        XCTAssertEqual(au.level.value, 0.5)
        XCTAssertNil(model.auDescriptor(at: slot)?.state_b64)
        XCTAssertTrue(undo.canRedo)

        // The key order is drawn anew for every dictionary, so one reading could agree by luck; forty do not.
        for reading in 0..<40 {
            window.scheduleCapture()
            window.settle()
            XCTAssertNil(model.auDescriptor(at: slot)?.state_b64, "reading \(reading) became an edit")
            XCTAssertTrue(undo.canRedo, "reading \(reading) threw the redo away")
            guard undo.canRedo else { return }
        }
        XCTAssertFalse(undo.canUndo)
        undo.redo()
        XCTAssertEqual(au.level.value, 0.2)
        XCTAssertEqual(level(in: model.auDescriptor(at: slot)), 0.2)
    }

    /// A parameter turned less than 0.18 s before an undo is not in the document yet. It is still the last thing done, so it
    /// is what the first undo takes back, whether that is the button (`undo()`) or ⌘Z (the key, then the window's own undo
    /// manager), and the edit before it stays.
    @MainActor
    func testUndoTakesBackAParameterChangeThatStillWaits() throws {
        for key in [false, true] {
            let descriptor = TestEditableAudioUnit.register(key ? 0x776b6579 : 0x77756e64)
            let slot = BeatAUSlot.insert("kick", 0)
            var doc = beatFixture()
            doc.mixer = ["kick": ChannelStrip(au_inserts: [descriptor])]
            let model = try modelFixture(doc)
            defer { model.close() }
            _ = try waitForPlanSync(model)
            let undo = UndoManager()          // groups by event, as the app's does
            model.attachUndo(undo)
            let window = model.auWindow
            window.open(slot, of: model)
            let au = try XCTUnwrap(model.liveAU(at: slot, matching: descriptor)?.unit.auAudioUnit as? TestEditableAudioUnit)
            let tempo = model.doc.tempo
            model.change("synthetic") { $0.tempo = tempo + 7 }
            drainMain()                       // an event of its own
            let revision = window.revision

            au.level.value = 0.2
            window.scheduleCapture()
            XCTAssertNil(model.auDescriptor(at: slot)?.state_b64, "the change is to wait here")
            if key {
                for (flags, code) in [(NSEvent.ModifierFlags([.command, .shift]), UInt16(6)), (.command, 7), ([], 6)] {
                    model.settleBeforeUndoKey(try press(code, flags))
                    XCTAssertNil(model.auDescriptor(at: slot)?.state_b64, "that is not ⌘Z")
                }
                model.settleBeforeUndoKey(try press(6, .command))
                undo.undo()
            } else {
                model.undo()
            }
            XCTAssertEqual(au.level.value, 0.5)
            XCTAssertNil(model.auDescriptor(at: slot)?.state_b64)
            XCTAssertEqual(model.doc.tempo, tempo + 7, "the edit before it was undone instead")
            XCTAssertTrue(undo.canRedo)

            // What the parameter reported, and what the undo then set, is read after this: no edit may come of it.
            eventuallySync { window.revision > revision + 1 }
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            XCTAssertTrue(undo.canRedo, "a late capture threw the redo away")
            XCTAssertEqual(au.level.value, 0.5)

            undo.redo()
            XCTAssertEqual(au.level.value, 0.2)
            XCTAssertEqual(level(in: model.auDescriptor(at: slot)), 0.2)
            XCTAssertEqual(model.doc.tempo, tempo + 7)
            model.undo()
            model.undo()
            XCTAssertEqual(model.doc.tempo, tempo)
            XCTAssertFalse(undo.canUndo)
        }
    }

    private func press(_ code: UInt16, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                       characters: code == 6 ? "ㅋ" : "x", charactersIgnoringModifiers: code == 6 ? "ㅋ" : "x",
                                       isARepeat: false, keyCode: code))
    }

    /// A change that still waits when its gesture ends belongs to that gesture, and the next one is a step of its own.
    @MainActor
    func testSettlingTakesTheWaitingChangeIntoItsOwnGesture() throws {
        let descriptor = TestEditableAudioUnit.register(0x73746c65)
        let slot = BeatAUSlot.insert("kick", 0)
        var doc = beatFixture()
        doc.mixer = ["kick": ChannelStrip(au_inserts: [descriptor])]
        let model = try modelFixture(doc)
        defer { model.close() }
        _ = try waitForPlanSync(model)
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.attachUndo(undo)
        let window = model.auWindow
        window.open(slot, of: model)
        let au = try XCTUnwrap(model.liveAU(at: slot, matching: descriptor)?.unit.auAudioUnit as? TestEditableAudioUnit)
        for value: AUValue in [0.3, 0.6] {
            undo.beginUndoGrouping()
            au.level.value = value
            window.scheduleCapture()
            window.settle()
            XCTAssertEqual(level(in: model.auDescriptor(at: slot)), value)
            window.settle()               // nothing waits any more
            undo.endUndoGrouping()
        }
        undo.undo()
        XCTAssertEqual(level(in: model.auDescriptor(at: slot)), 0.3)
        undo.undo()
        XCTAssertNil(model.auDescriptor(at: slot)?.state_b64)
        XCTAssertFalse(undo.canUndo)
    }

    @MainActor
    func testInstrumentWindowAndExternalStateChangesKeepHeldNotes() async throws {
        let descriptor = TestTailInstrument.register(0x68656c64)
        let slot = BeatAUSlot.instrument("synth")
        var doc = beatFixture()
        doc.instruments = [InstrumentTrack(id: "synth", name: "Synthetic Synth", au_instrument: descriptor)]
        let model = try modelFixture(doc)
        defer { model.close() }
        model.startMIDIHardware()
        model.toggleMIDIArm("synth")
        model.auWindow.open(slot, of: model)
        try await eventually { model.midiLive.pluginReady && model.auWindow.unit != nil }
        let instance = try XCTUnwrap(model.liveAU(at: slot, matching: descriptor))
        let synth = try XCTUnwrap(instance.unit.auAudioUnit as? TestTailInstrument)
        XCTAssertTrue(model.auWindow.unit === instance.unit)
        let port = BeatMIDIPortChannel(source: 4, channel: 0)
        let key = BeatMIDINoteKey(port: port, note: 65)
        model.receiveMIDI(.init(channel: 0, message: .noteOn(65, 100)), source: port.source, timestamp: 0)
        let token = try XCTUnwrap(model.midiLive.held[key]?.token)
        XCTAssertTrue(synth.held)

        synth.level.value = 0.7
        try await eventually { model.auDescriptor(at: slot)?.state_b64 != nil }
        _ = try await waitForPlan(model)
        XCTAssertTrue(model.liveAU(at: slot, matching: descriptor) === instance)
        XCTAssertTrue(synth.held)
        XCTAssertEqual(model.midiLive.held[key]?.token, token)

        var external = descriptor
        external.state_b64 = try BeatAUHost.encodeState(["level": 0.28 as Float])
        model.setAUDescriptor(external, at: slot)
        XCTAssertEqual(synth.level.value, 0.28)
        XCTAssertTrue(synth.held)
        XCTAssertTrue(model.auWindow.unit === instance.unit)
        XCTAssertEqual(model.midiLive.held[key]?.token, token)
    }

    @MainActor
    func testUnavailableAudioUnitsAbortBaseStemsAndSongBounceAndRetryBuild() async throws {
        let missing = TestGainAudioUnit.descriptor(0x72657472)
        var doc = beatFixture()
        doc.master = MasterBus(au_inserts: [missing])
        doc.sections[0].pattern.hits = ["kick": [StepHit(step: 0, vel: 0.5)]]
        let model = try modelFixture(doc)
        defer { model.close() }
        let expected = BeatAUExportError(plugins: [missing.name])
        model.exportBase()
        try await eventually { !model.exporting }
        XCTAssertEqual(model.status, expected.localizedDescription)
        XCTAssertNil(model.currentExportURL)
        model.exportStems()
        try await eventually { !model.exportingStems }
        XCTAssertEqual(model.status, expected.localizedDescription)
        XCTAssertFalse(FileManager.default.fileExists(atPath: model.root.appendingPathComponent("bases").path))

        let scheduler = BeatScheduler()
        let offline = scheduler.build(doc, offline: true)
        XCTAssertThrowsError(try BeatSongBridge.createSong(from: doc, beatRoot: model.root, title: "Synthetic", snapshot: offline) { _, _ in
            XCTFail("An unavailable insert should abort before MIDI generation")
        }) { XCTAssertEqual(($0 as? BeatAUExportError)?.plugins, expected.plugins) }
        XCTAssertTrue(scheduler.build(doc).warnings.contains { $0.contains(missing.name) })
        _ = TestGainAudioUnit.register(missing.subtype)
        let recovered = scheduler.build(doc)
        XCTAssertTrue(recovered.warnings.isEmpty)
        XCTAssertNotNil(recovered.renderPlan.masterEffect)

        let instrument = AUPluginDescriptor(type: kAudioUnitType_MusicDevice, subtype: 0x756e6176, manufacturer: missing.manufacturer,
                                            name: "Missing Instrument", manufacturer_name: missing.manufacturer_name)
        doc.instruments = [InstrumentTrack(id: "synth", name: "Empty Synth", au_instrument: instrument)]
        XCTAssertThrowsError(try BeatMixer.renderExport(scheduler.build(doc, offline: true))) {
            XCTAssertEqual(($0 as? BeatAUExportError)?.plugins, [instrument.name])
        }
        doc.instruments?[0].au_instrument?.bypass = true
        XCTAssertNoThrow(try BeatMixer.renderExport(scheduler.build(doc, offline: true)))
    }

    @MainActor
    func testMasterInsertNoticeAndReplacingACompleteStemExport() async throws {
        let descriptor = TestGainAudioUnit.register(0x7374656d)
        var doc = beatFixture()
        doc.master = MasterBus(au_inserts: [descriptor])
        doc.sections[0].pattern.hits = ["kick": [StepHit(step: 0, vel: 0.5)]]
        let model = try modelFixture(doc)
        defer { model.close() }
        let notice = String(localized: "마스터 Audio Unit 이펙트가 각 스템에 적용돼요.")
        let bases = model.root.appendingPathComponent("bases", isDirectory: true)
        var previous: Data?
        for _ in 0..<2 {
            model.exportStems()
            XCTAssertTrue(model.status.contains(notice))
            try await eventually { !model.exportingStems }
            XCTAssertTrue(model.status.contains(notice))
            let folders = try FileManager.default.contentsOfDirectory(at: bases, includingPropertiesForKeys: nil)
            XCTAssertEqual(folders.count, 1)
            let folder = try XCTUnwrap(folders.first)
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            let wav = try Data(contentsOf: XCTUnwrap(files.first))
            XCTAssertGreaterThan(wav.count, 44)
            if let previous { XCTAssertEqual(wav, previous) }
            previous = wav
        }
    }

    func testOfflineExportReusesPreparedInsertsAndFailsOnRenderError() throws {
        let descriptor = TestGainAudioUnit.register(0x6661696c)
        var doc = beatFixture()
        doc.master = MasterBus(au_inserts: [descriptor])
        doc.sections[0].pattern.hits = ["kick": [StepHit(step: 0, vel: 0.5)]]
        let count = TestGainAudioUnit.instances.load(ordering: .relaxed)
        let snapshot = BeatScheduler().build(doc, offline: true)
        XCTAssertEqual(TestGainAudioUnit.instances.load(ordering: .relaxed), count + 1)
        let row = try XCTUnwrap(snapshot.rowIDs.firstIndex(of: "kick"))
        XCTAssertThrowsError(try BeatMixer.renderExport(snapshot)) {
            XCTAssertEqual(($0 as? BeatAUExportError)?.plugins, [descriptor.name])
        }
        XCTAssertThrowsError(try BeatMixer.renderStemExport(snapshot, groups: [[row]]) { _, _ in
            XCTFail("The full mix's insert failed before any stem could be written")
        }) { XCTAssertEqual(($0 as? BeatAUExportError)?.plugins, [descriptor.name]) }
        XCTAssertEqual(TestGainAudioUnit.instances.load(ordering: .relaxed), count + 1)
    }

    func testAUOfflineTailAdaptsToSilenceAndFadesAtCapWithMusicalContext() throws {
        let descriptor = TestTailInstrument.register(0x7461696c)
        let instance = try BeatAUHost.instantiateForRender(descriptor)
        let synth = try XCTUnwrap(instance.unit.auAudioUnit as? TestTailInstrument)
        let renderer = try BeatAURenderUnit(instance, instrument: true, offline: true)
        let stepFrames = BeatScheduler.stepFrames(tempo: 110)
        let release = 1000
        let events = [BeatAUClipEvent(frame: 0, status: 0x90, note: 60, velocity: 100),
                      BeatAUClipEvent(frame: release, status: 0x80, note: 60, velocity: 0)]
        let cap = release + BeatVoices.frames(6)
        synth.releaseFrames = BeatVoices.frames(1.6)
        let first = BeatVoices.frames(3)
        let voice = try BeatAUHost.renderClip(events, startFrame: first, stepFrames: stepFrames, maxFrames: cap, to: renderer)
        XCTAssertEqual(voice.frames, release + synth.releaseFrames + BeatVoices.frames(0.05))
        XCTAssertEqual(voice.data[2 * (release + synth.releaseFrames - 1)], synth.level.value)
        XCTAssertEqual(voice.data[2 * (voice.frames - 1)], 0)
        XCTAssertEqual(synth.hostTempo, 110, accuracy: 1e-10)
        XCTAssertGreaterThanOrEqual(synth.hostSample, Double(first))
        XCTAssertTrue(synth.hostMoving)

        synth.releaseFrames = BeatVoices.frames(9)
        let capped = try BeatAUHost.renderClip(events, stepFrames: stepFrames, maxFrames: cap, to: renderer)
        XCTAssertEqual(capped.frames, cap)
        XCTAssertEqual(capped.data[(cap - BeatVoices.frames(0.005) - 1) * 2], synth.level.value)
        XCTAssertLessThan(capped.data[(cap - 100) * 2], synth.level.value)
        XCTAssertEqual(capped.data[(cap - 1) * 2], 0)
        XCTAssertEqual(capped.data[(cap - 1) * 2 + 1], 0)
    }

    @MainActor
    func testMIDIParsingSustainCountInQuantizeOverdubAndUndo() throws {
        XCTAssertEqual(BeatMIDIEvent.decode(status: 0xEF, data1: 127, data2: 127), .init(channel: 15, message: .pitchBend(16_383)))
        XCTAssertEqual(BeatMIDIEvent.decode(status: 0x92, data1: 60, data2: 0), .init(channel: 2, message: .noteOff(60)))
        XCTAssertNil(BeatMIDIEvent.decode(status: 0x92, data1: 128, data2: 1))
        let beat = try modelFixture()
        defer { beat.close() }
        let undo = UndoManager()
        undo.groupsByEvent = false
        beat.attachUndo(undo)

        for (quantize, onset) in [(BeatMIDIQuantize.off, 1.32), (.sixteenth, 1), (.eighth, 2)] {
            beat.midiQuantize = quantize
            undo.beginUndoGrouping()
            beat.beginMIDITake(row: "keys", startBar: 0, limitBars: 1, looping: false, stepFrames: 3600)
            beat.injectMIDIEvent(0x92, 70, 112, atStep: 0, countingIn: true)
            beat.injectMIDIEvent(0x92, 60, 100, atStep: 1.32)
            beat.injectMIDIEvent(0xB2, 64, 127, atStep: 1.5)
            beat.injectMIDIEvent(0x92, 60, 0, atStep: 2.2)
            beat.injectMIDIEvent(0xB1, 64, 0, atStep: 3)
            beat.injectMIDIEvent(0xB2, 64, 0, atStep: 5.31)
            beat.stopMIDIRecording(atStep: 7)
            undo.endUndoGrouping()
            let notes = try XCTUnwrap(beat.doc.effectiveClips.first?.notes)
            let note = try XCTUnwrap(notes.first)
            XCTAssertEqual(notes.map(\.pitch), [60])
            XCTAssertEqual(note.step, onset, accuracy: 0.0001)
            XCTAssertEqual(note.len, 3.99, accuracy: 0.0001)
            undo.undo()
            XCTAssertFalse(undo.canUndo)
            XCTAssertTrue(beat.doc.effectiveClips.isEmpty)
        }
    }

    func testOnsetQuantizationKeepsPlayedStaccatoLength() throws {
        let port = BeatMIDIPortChannel(source: 1, channel: 0)
        for (mode, start, end, snapped) in [(BeatMIDIQuantize.off, 1.9, 2.9, 1.9), (.sixteenth, 1.9, 2.9, 2),
                                           (.sixteenth, 0.6, 1.4, 1), (.eighth, 1.9, 2.9, 2)] {
            var take = BeatMIDITake(row: "keys", startBar: 0, limitBars: 1, looping: false, stepFrames: 3600,
                                  quantize: mode, mode: .overdub)
            take.receive(.init(channel: 0, message: .noteOn(60, 100)), port: port, step: start)
            take.receive(.init(channel: 0, message: .noteOff(60)), port: port, step: end)
            let note = try XCTUnwrap(take.finish(at: 4, name: "Staccato")?.notes.first)
            XCTAssertEqual(note.step, snapped, accuracy: 0.0001)
            XCTAssertEqual(note.len, end - start, accuracy: 0.0001)
        }
    }

    @MainActor
    func testTimestampedMIDICompensatesLatencyAndRecordsEarlyDownbeat() async throws {
        let model = try modelFixture()
        defer { model.close() }
        let plan = try await waitForPlan(model)
        model.midiQuantize = .off
        model.countInBars = 1
        model.toggleMIDIArm("keys")
        model.toggleRecording()
        let mixer = model.player.mixer
        let start = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 4)
        let stepFrames = Int(plan.stepFrames.rounded())
        let countIn = Int((plan.stepFrames * 16).rounded())
        let block = BeatMixer.capacity
        let l = UnsafeMutablePointer<Float>.allocate(capacity: block), r = UnsafeMutablePointer<Float>.allocate(capacity: block)
        defer { l.deallocate(); r.deallocate() }
        func stamp(_ offset: Int) -> UInt64 { start + AVAudioTime.hostTime(forSeconds: Double(offset) / BeatMixer.sampleRate) }
        for at in stride(from: 0, to: countIn - 1, by: block) {
            mixer.render(min(block, countIn - 1 - at), l, r, hostTime: stamp(at))
        }
        XCTAssertTrue(mixer.countingIn)
        let latencyFrames = Int((model.player.latency * BeatMixer.sampleRate).rounded())
        let early = stamp(countIn + latencyFrames - stepFrames / 4)
        let tooEarly = stamp(countIn + latencyFrames - stepFrames * 3 / 4)
        XCTAssertEqual(mixer.midiRecordFrame(at: early, latency: model.player.latency), 0)
        XCTAssertNil(mixer.midiRecordFrame(at: tooEarly, latency: model.player.latency))
        model.receiveMIDI(.init(channel: 0, message: .noteOn(60, 100)), source: 0, timestamp: early, audition: false)
        mixer.render(block, l, r, hostTime: stamp(countIn - 1))
        mixer.render(block, l, r, hostTime: stamp(countIn - 1 + block))
        let release = stamp(countIn + stepFrames + latencyFrames)
        XCTAssertEqual(mixer.midiRecordFrame(at: release, latency: model.player.latency), stepFrames)
        let headsetLatency = 0.105
        let headset = stamp(countIn + stepFrames / 2 + Int((headsetLatency * BeatMixer.sampleRate).rounded()))
        XCTAssertEqual(mixer.midiRecordFrame(at: headset, latency: headsetLatency), stepFrames / 2)
        model.receiveMIDI(.init(channel: 0, message: .noteOff(60)), source: 0, timestamp: release, audition: false)
        model.stopMIDIRecording(atStep: 2)
        let note = try XCTUnwrap(model.doc.effectiveClips.first?.notes.first)
        XCTAssertEqual(note.step, 0)
        XCTAssertEqual(note.len, 1, accuracy: 0.0001)
    }

    func testMIDIClockCatchesUpAndResumesAtSongPosition() throws {
        let tempo = 120.0
        let stepFrames = BeatScheduler.stepFrames(tempo: tempo)
        let mixer = BeatMixer()
        let start = mach_absolute_time()
        var doc = beatFixture()
        doc.tempo = tempo
        doc.sections[0].bars = 4
        mixer.install(BeatScheduler().build(doc))
        mixer.seek(Int(32 * stepFrames))
        mixer.play()
        var left: Float = 0, right: Float = 0
        mixer.render(1, &left, &right, hostTime: start)
        let position = try XCTUnwrap(mixer.midiClockPosition(latency: 0.08))
        XCTAssertEqual(position.step, 32, accuracy: 0.0001)
        XCTAssertEqual(position.hostTime, start + AVAudioTime.hostTime(forSeconds: 0.08))
        var clock = BeatMIDIClock(position: position)
        XCTAssertEqual(clock.startMessages, [0x10F2_2000, 0x10FB_0000])
        XCTAssertEqual(BeatMIDIClock(position: .init(id: 1, step: 272, hostTime: start, tempo: tempo)).startMessages,
                       [0x10F2_1002, 0x10FB_0000])
        XCTAssertEqual(BeatMIDIClock(position: .init(id: 2, step: 0, hostTime: start, tempo: tempo)).startMessages, [0x10FA_0000])

        let interval = AVAudioTime.hostTime(forSeconds: 60 / tempo / 24)
        let stall = position.hostTime + interval * 3 + 1
        var stamps: [UInt64] = []
        clock.sendPulses(now: start, through: position.hostTime - 1) { stamps.append($0) }
        XCTAssertTrue(stamps.isEmpty)
        clock.sendPulses(now: position.hostTime, through: position.hostTime) { stamps.append($0) }
        clock.sendPulses(now: stall, through: stall) { stamps.append($0) }
        clock.sendPulses(now: stall, through: position.hostTime + interval * 4) { stamps.append($0) }
        XCTAssertEqual(stamps, [position.hostTime, stall, stall, stall, position.hostTime + interval * 4])
    }

    func testCoreMIDIUniversalPacketVisitor() {
        let first: [UInt32] = [0x2092_3C64, 0x2082_3C0A, 0x2093_4500]
        let second: [UInt32] = [0x20B1_407F, 0x20EF_0141]
        var list = MIDIEventList()
        var events: [BeatMIDIEvent] = []
        var stamps: [UInt64] = []
        withUnsafeMutablePointer(to: &list) { list in
            let packet = MIDIEventListInit(list, ._1_0)
            let next = first.withUnsafeBufferPointer {
                MIDIEventListAdd(list, MemoryLayout<MIDIEventList>.size, packet, 10, $0.count, $0.baseAddress!)
            }
            second.withUnsafeBufferPointer {
                _ = MIDIEventListAdd(list, MemoryLayout<MIDIEventList>.size, next, 11, $0.count, $0.baseAddress!)
            }
            BeatMIDIController.receiveEvents(in: list, from: 9) { event, time, source in
                XCTAssertEqual(source, 9)
                events.append(event)
                stamps.append(time)
            }
        }
        XCTAssertEqual(events, [.init(channel: 2, message: .noteOn(60, 100)), .init(channel: 2, message: .noteOff(60)),
                                .init(channel: 3, message: .noteOff(69)), .init(channel: 1, message: .control(64, 127)),
                                .init(channel: 15, message: .pitchBend(8_321))])
        XCTAssertEqual(stamps, [10, 10, 10, 11, 11])
    }

    @MainActor
    func testChannelModeReleasesLiveAndRecordedNotesWithoutLearningPanicOrPedal() throws {
        let model = try modelFixture()
        defer { model.close() }
        model.startMIDIHardware()
        model.beginMIDITake(row: "keys", startBar: 0, limitBars: 1, looping: false, stepFrames: 3600)
        model.toggleMIDILearn("kick", .gain_db)
        func send(_ channel: UInt8, _ message: BeatMIDIEvent.Message, _ step: Double) {
            model.receiveMIDI(.init(channel: channel, message: message), source: 1, timestamp: 0, injectedStep: step)
        }
        send(2, .noteOn(60, 100), 1)
        send(2, .control(64, 127), 2)
        send(2, .noteOff(60), 3)
        send(2, .noteOn(62, 100), 3)
        send(3, .noteOn(65, 100), 3)
        send(2, .control(123, 0), 5)
        XCTAssertEqual(model.midiLive.held.keys.map(\.note), [65])
        send(3, .control(120, 0), 6)
        XCTAssertTrue(model.midiLive.held.isEmpty)
        XCTAssertNotNil(model.midiLearn)
        XCTAssertNil(model.doc.midi_mappings)
        model.stopMIDIRecording(atStep: 12)
        let notes = try XCTUnwrap(model.doc.effectiveClips.first?.notes)
        XCTAssertEqual(notes.map(\.pitch), [60, 62, 65])
        XCTAssertEqual(notes.map(\.len), [4, 2, 3])
    }

    @MainActor
    func testMIDIOverdubAndReplaceUndoPreservesOriginalClip() throws {
        var doc = beatFixture()
        let original = MidiClip(id: "original", track_id: "bass", start_bar: 0, bars: 1,
                                notes: [MidiNote(pitch: 48, step: 0, len: 2)])
        doc.clips = [original]
        let beat = try modelFixture(doc)
        defer { beat.close() }
        let undo = UndoManager()
        undo.groupsByEvent = false
        beat.attachUndo(undo)

        for mode in BeatMIDIRecordMode.allCases {
            beat.midiRecordMode = mode
            undo.beginUndoGrouping()
            beat.beginMIDITake(row: "bass", startBar: 0, limitBars: 1, looping: false, stepFrames: 3600)
            beat.injectMIDIEvent(0x90, 52, 90, atStep: 2)
            beat.injectMIDIEvent(0x80, 52, 0, atStep: 3)
            beat.stopMIDIRecording(atStep: 4)
            undo.endUndoGrouping()
            XCTAssertEqual(beat.doc.effectiveClips.count, 1)
            XCTAssertEqual(beat.doc.effectiveClips.first?.notes.map(\.pitch), mode == .overdub ? [48, 52] : [52])
            undo.undo()
            XCTAssertFalse(undo.canUndo)
            XCTAssertEqual(beat.doc.effectiveClips, [original])
        }
    }

    @MainActor
    func testRecordButtonUsesMixerCountInAndCapturesElapsedFrames() async throws {
        let beat = try modelFixture()
        defer { beat.close() }
        beat.midiQuantize = .off
        beat.countInBars = 1
        try await eventually { beat.recordingPlan != nil }
        let plan = try XCTUnwrap(beat.recordingPlan)
        let barFrames = Int((plan.snap.stepFrames * 16).rounded())
        let size = 512
        let l = UnsafeMutablePointer<Float>.allocate(capacity: size), r = UnsafeMutablePointer<Float>.allocate(capacity: size)
        defer { l.deallocate(); r.deallocate() }
        func render(_ frames: Int) {
            for start in stride(from: 0, to: frames, by: size) {
                beat.player.mixer.render(min(size, frames - start), l, r)
            }
        }
        beat.toggleMIDIArm("keys")
        beat.toggleRecording()
        XCTAssertTrue(beat.player.mixer.countingIn)
        beat.injectMIDIEvent(0x90, 62, 97)
        render(barFrames)
        XCTAssertFalse(beat.player.mixer.countingIn)
        render(Int(plan.snap.stepFrames.rounded()))
        beat.injectMIDIEvent(0x90, 60, 97)
        render(Int((plan.snap.stepFrames * 2).rounded()))
        beat.injectMIDIEvent(0x80, 60, 0)
        beat.toggleRecording()
        let notes = try XCTUnwrap(beat.doc.effectiveClips.first?.notes)
        XCTAssertEqual(notes.map(\.pitch), [60])
        XCTAssertEqual(notes.first?.step, 1)
        XCTAssertEqual(notes.first?.len, 2)
    }

    @MainActor
    func testMIDILearnRoutesBoundsOmniAndDebouncedUndo() throws {
        let beat = try modelFixture()
        defer { beat.close() }
        let undo = UndoManager()
        undo.groupsByEvent = false
        beat.attachUndo(undo)

        beat.toggleMIDILearn("kick", .gain_db)
        undo.beginUndoGrouping()
        beat.injectMIDIEvent(0xB3, 7, 0)
        undo.endUndoGrouping()
        XCTAssertEqual(beat.doc.track("kick")?.gain_db, -24)
        XCTAssertEqual(beat.doc.midi_mappings?.first?.channel, 3)
        beat.injectMIDIEvent(0xB3, 7, 127)
        XCTAssertEqual(beat.doc.track("kick")?.gain_db, 12)
        beat.injectMIDIEvent(0xB2, 7, 0)
        XCTAssertEqual(beat.doc.track("kick")?.gain_db, 12)
        undo.undo()
        XCTAssertFalse(undo.canUndo)
        XCTAssertNil(beat.doc.midi_mappings)

        undo.beginUndoGrouping()
        beat.toggleMIDILearn("kick", .gain_db)
        beat.injectMIDIEvent(0xB3, 7, 10)
        beat.toggleMIDILearn("kick", .pan)
        beat.injectMIDIEvent(0xB3, 7, 127)
        XCTAssertEqual(beat.doc.midi_mappings?.map(\.param), ["pan"])
        XCTAssertEqual(beat.doc.track("kick")?.pan, 1)
        beat.injectMIDIEvent(0xB3, 7, 0)
        XCTAssertEqual(beat.doc.track("kick")?.pan, -1)
        beat.toggleMIDILearn("master", .hp_hz)
        beat.injectMIDIEvent(0xB3, 8, 127)
        XCTAssertEqual(beat.doc.master?.eq?.hp_hz, 500)
        beat.injectMIDIEvent(0xB3, 8, 0)
        XCTAssertEqual(beat.doc.master?.eq?.hp_hz, 20)
        beat.change("Omni fixture") { doc in
            doc.midi_mappings?.append(MidiMapping(id: "omni", cc: 8, target: "master", param: "gain_db", min_val: -6, max_val: 3))
        }
        beat.injectMIDIEvent(0xB2, 8, 127)
        XCTAssertEqual(beat.doc.master?.gain_db, 3)
        beat.injectMIDIEvent(0xB2, 8, 0)
        XCTAssertEqual(beat.doc.master?.gain_db, -6)
        undo.endUndoGrouping()
    }

    func testLegacyEmptyPhase4HashDryMixAndZeroHeap() throws {
        let json = """
        {"schema_version":1,"tempo":120,"swing":0.5,"key":{"root":0,"mode":"major"},
        "tracks":[{"id":"kick","name":"Kick","sound":"kick","gain_db":0,"pan":0}],
        "sections":[{"id":"a","name":"One","bars":1,"pattern":{"bars":1,"hits":{}},"chords":[null],"mute":[]}],
        "keys":{"sound":"ep","rhythm":"comp","gain_db":0},"bass":{"sound":"808","rhythm":"kick","gain_db":0},
        "humanize":false,"seed":7,"updated":"old"}
        """
        var doc = try JSONDecoder().decode(BeatDocument.self, from: Data(json.utf8))
        XCTAssertEqual(BeatModel.hash(doc), "159074523662")
        doc.mixer = ["kick": ChannelStrip(au_inserts: [])]
        doc.master = MasterBus(au_inserts: [])
        doc.midi_mappings = []
        XCTAssertEqual(BeatModel.hash(doc), "159074523662")
        let encoded = try XCTUnwrap(String(data: JSONEncoder().encode(doc), encoding: .utf8))
        for key in ["au_instrument", "au_inserts", "midi_mappings"] { XCTAssertFalse(encoded.contains(key)) }
        doc.sections[0].pattern.hits = ["kick": [StepHit(step: 0, vel: 0.5)]]
        let snap = BeatScheduler().build(doc)
        XCTAssertFalse(snap.renderPlan.useDSP)
        let dry = BeatMixer.renderAll(snap)
        let audioHash = BeatModel.hash(doc)
        doc.midi_mappings = [MidiMapping(id: "map", cc: 4, target: "kick", param: "pan")]
        XCTAssertEqual(BeatModel.hash(doc), audioHash)
        XCTAssertEqual(BeatMixer.renderAll(BeatScheduler().build(doc)), dry)
        let mixer = BeatMixer()
        mixer.install(snap)
        mixer.play()
        let l = UnsafeMutablePointer<Float>.allocate(capacity: 512), r = UnsafeMutablePointer<Float>.allocate(capacity: 512)
        defer { l.deallocate(); r.deallocate() }
        mixer.render(512, l, r)
        let allocations = try mallocCalls { mixer.render(512, l, r) }
        XCTAssertEqual(allocations, 0)
    }

    func testAUStateStillChangesAudioHashAndEncodesOpaqueStateInDocuments() throws {
        var doc = beatFixture()
        var descriptor = TestGainAudioUnit.descriptor(0x68617368)
        let state = Data(repeating: 1, count: AUPluginDescriptor.maxStateBytes).base64EncodedString()
        descriptor.state_b64 = state
        doc.master = MasterBus(au_inserts: [descriptor])
        let hash = BeatModel.hash(doc)
        let decoded = try JSONDecoder().decode(BeatDocument.self, from: JSONEncoder().encode(doc))
        XCTAssertEqual(decoded.master?.au_inserts?.first?.state_b64, state)
        XCTAssertEqual(BeatModel.hash(decoded), hash)
        doc.master?.au_inserts?[0].state_b64 = try BeatAUHost.encodeState(["level": 0.25])
        XCTAssertNotEqual(BeatModel.hash(doc), hash)
    }
}

private class TestGainAudioUnit: AUAudioUnit {
    private var inputs: AUAudioUnitBusArray!
    private var outputs: AUAudioUnitBusArray!
    static let instances = Atomic<Int>(0)

    class func descriptor(_ subtype: UInt32) -> AUPluginDescriptor {
        AUPluginDescriptor(type: kAudioUnitType_Effect, subtype: subtype, manufacturer: 0x61747473,
                           name: "Synthetic Gain \(subtype)", manufacturer_name: "Synthetic")
    }

    class func register(_ subtype: UInt32) -> AUPluginDescriptor {
        let plugin = descriptor(subtype)
        AUAudioUnit.registerSubclass(self, as: plugin.componentDescription, name: plugin.name, version: 1)
        return plugin
    }

    override init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let input = try AUAudioUnitBus(format: format), output = try AUAudioUnitBus(format: format)
        try super.init(componentDescription: componentDescription, options: options)
        Self.instances.wrappingAdd(1, ordering: .relaxed)
        inputs = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [input])
        outputs = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [output])
    }

    override var inputBusses: AUAudioUnitBusArray { inputs }
    override var outputBusses: AUAudioUnitBusArray { outputs }

    override var internalRenderBlock: AUInternalRenderBlock {
        let failsRender = componentDescription.componentSubType == 0x6661696c
        return { flags, timestamp, count, _, list, _, pull in
            if failsRender { return kAudioUnitErr_CannotDoInCurrentContext }
            guard let pull else { return kAudioUnitErr_NoConnection }
            let status = pull(flags, timestamp, count, 0, list)
            guard status == noErr else { return status }
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            var channel = 0
            while channel < buffers.count {
                guard let samples = buffers[channel].mData?.assumingMemoryBound(to: Float.self) else {
                    return kAudioUnitErr_InvalidPropertyValue
                }
                var frame = 0
                while frame < Int(count) {
                    samples[frame] *= 0.5
                    frame += 1
                }
                channel += 1
            }
            return noErr
        }
    }
}

private func testAUParameter(_ address: AUParameterAddress, _ flags: AudioUnitParameterOptions) -> AUParameter {
    AUParameterTree.createParameter(withIdentifier: "p\(address)", name: "Parameter \(address)", address: address,
                                    min: 0, max: 1, unit: .generic, unitName: nil, flags: flags,
                                    valueStrings: nil, dependentParameters: nil)
}

private final class TestEditableAudioUnit: TestGainAudioUnit {
    let level = testAUParameter(1, [.flag_IsReadable, .flag_IsWritable])
    let meter = testAUParameter(2, [.flag_IsReadable, .flag_IsWritable, .flag_MeterReadOnly])
    private lazy var tree = AUParameterTree.createTree(withChildren: [level, meter])
    private let factory = AUAudioUnitPreset()
    private var selectedPreset: AUAudioUnitPreset?
    var viewRequests: [(NSViewController?) -> Void] = []
    /// A dictionary's key order comes from where it lies in memory. One that is freed gives its place, and with it its
    /// order, to the next; these stay, so that each reading of the state is as different as readings get.
    private var issued: [[String: Any]] = []

    override init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions) throws {
        try super.init(componentDescription: componentDescription, options: options)
        level.value = 0.5
        factory.number = 1
        factory.name = "Synthetic Factory"
    }

    override var parameterTree: AUParameterTree? {
        get { tree }
        set { if let newValue { tree = newValue } }
    }

    override var fullState: [String: Any]? {
        get {
            let state: [String: Any] = ["level": level.value, "preset": selectedPreset?.number ?? 0]
            issued.append(state)
            return state
        }
        set {
            if let value = newValue?["level"] as? NSNumber { level.value = value.floatValue }
            selectedPreset = newValue?["preset"] as? Int == factory.number ? factory : nil
        }
    }

    override var factoryPresets: [AUAudioUnitPreset]? { [factory] }

    override var currentPreset: AUAudioUnitPreset? {
        get { selectedPreset }
        set {
            selectedPreset = newValue
            if newValue?.number == factory.number { level.value = 0.35 }
        }
    }

    override func requestViewController(completionHandler: @escaping (NSViewController?) -> Void) {
        viewRequests.append(completionHandler)
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        let level = self.level
        return { flags, timestamp, count, _, list, _, pull in
            guard let pull else { return kAudioUnitErr_NoConnection }
            let status = pull(flags, timestamp, count, 0, list)
            guard status == noErr else { return status }
            let gain = level.value
            for buffer in UnsafeMutableAudioBufferListPointer(list) {
                guard let samples = buffer.mData?.assumingMemoryBound(to: Float.self) else { return kAudioUnitErr_InvalidPropertyValue }
                for i in 0..<Int(count) { samples[i] *= gain }
            }
            return noErr
        }
    }
}

private final class TestTailInstrument: AUAudioUnit {
    private var inputs: AUAudioUnitBusArray!
    private var outputs: AUAudioUnitBusArray!
    let level = testAUParameter(1, [.flag_IsReadable, .flag_IsWritable])
    private lazy var tree = AUParameterTree.createTree(withChildren: [level])
    var releaseFrames = 0
    private var remaining = 0
    private(set) var held = false
    private(set) var hostTempo = 0.0
    private(set) var hostSample = 0.0
    private(set) var hostMoving = false

    static func register(_ subtype: UInt32) -> AUPluginDescriptor {
        let plugin = AUPluginDescriptor(type: kAudioUnitType_MusicDevice, subtype: subtype, manufacturer: 0x61747473,
                                       name: "Synthetic Instrument \(subtype)", manufacturer_name: "Synthetic")
        AUAudioUnit.registerSubclass(self, as: plugin.componentDescription, name: plugin.name, version: 1)
        return plugin
    }

    override init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: BeatMixer.sampleRate, channels: 2)!
        let output = try AUAudioUnitBus(format: format)
        try super.init(componentDescription: componentDescription, options: options)
        inputs = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [])
        outputs = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [output])
        level.value = 0.5
    }

    override var inputBusses: AUAudioUnitBusArray { inputs }
    override var outputBusses: AUAudioUnitBusArray { outputs }
    override var parameterTree: AUParameterTree? {
        get { tree }
        set { if let newValue { tree = newValue } }
    }
    override var fullState: [String: Any]? {
        get { ["level": level.value] }
        set { if let value = newValue?["level"] as? NSNumber { level.value = value.floatValue } }
    }

    override func reset() {
        super.reset()
        held = false
        remaining = 0
    }

    override var scheduleMIDIEventBlock: AUScheduleMIDIEventBlock? {
        { [unowned self] _, _, _, bytes in
            switch bytes[0] & 0xF0 {
            case 0x90: held = true
            case 0x80:
                held = false
                remaining = releaseFrames
            default: break
            }
        }
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        let musical = musicalContextBlock
        let transport = transportStateBlock
        return { [unowned self] _, _, count, _, list, _, _ in
            _ = musical?(&hostTempo, nil, nil, nil, nil, nil)
            var flags: AUHostTransportStateFlags = []
            _ = transport?(&flags, &hostSample, nil, nil)
            hostMoving = flags.contains(.moving)
            let active = held ? Int(count) : min(Int(count), remaining)
            for buffer in UnsafeMutableAudioBufferListPointer(list) {
                let samples = buffer.mData!.assumingMemoryBound(to: Float.self)
                samples.update(repeating: level.value, count: active)
                (samples + active).update(repeating: 0, count: Int(count) - active)
            }
            if !held { remaining -= active }
            return noErr
        }
    }
}

private typealias AUTraceLogger = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void
private let auTraceThread = Atomic<UInt32>(0)
private let auTraceCount = Atomic<Int>(0)
private let auTraceDepth = 32
private let auTraceSlots = 512
private let auTraces = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: auTraceDepth * auTraceSlots)

private func hostAUAllocations(during render: () -> Void) throws -> [String] {
    let slot = try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger")?
        .assumingMemoryBound(to: AUTraceLogger?.self))
    try XCTSkipIf(slot.pointee != nil, "A heap profiler already owns malloc_logger")
    auTraces.initialize(repeating: nil, count: auTraceDepth * auTraceSlots)
    _ = backtrace(auTraces, Int32(auTraceDepth))
    auTraces.update(repeating: nil, count: auTraceDepth)
    auTraceThread.store(pthread_mach_thread_np(pthread_self()), ordering: .relaxed)
    auTraceCount.store(0, ordering: .relaxed)
    slot.pointee = { type, _, _, _, _, _ in
        guard type & 2 != 0, auTraceThread.load(ordering: .relaxed) == pthread_mach_thread_np(pthread_self()) else { return }
        let index = auTraceCount.wrappingAdd(1, ordering: .relaxed).oldValue
        if index < auTraceSlots { _ = backtrace(auTraces + index * auTraceDepth, Int32(auTraceDepth)) }
    }
    render()
    slot.pointee = nil
    let traces = auTraceCount.load(ordering: .relaxed)
    XCTAssertLessThanOrEqual(traces, auTraceSlots, "Allocation trace storage overflowed")
    return (0..<min(traces, auTraceSlots)).compactMap { trace in
        var frames: [String] = []
        for i in 0..<auTraceDepth {
            guard let address = auTraces[trace * auTraceDepth + i] else { break }
            var info = Dl_info()
            if dladdr(address, &info) != 0, let symbol = info.dli_sname { frames.append(String(cString: symbol)) }
        }
        guard let host = frames.firstIndex(where: { $0.contains("BeatAURenderUnit") || $0.contains("BeatAUEffectChain") }) else {
            XCTFail("An AU render allocation had no identifiable host frame")
            return frames.joined(separator: " ← ")
        }
        // The synthetic Swift AU can allocate in its own ObjC-to-Swift render adapter.
        if frames[..<host].contains(where: { $0.contains("-[AUAudioUnit renderBlock]") || $0.contains("TestGainAudioUnit") }) {
            return nil
        }
        return frames.joined(separator: " ← ")
    }
}
