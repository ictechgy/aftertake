import Combine
import Foundation

@MainActor
final class BeatMeters: ObservableObject {
    @Published private(set) var snapshot = BeatMeterSnapshot()
    @Published private(set) var inputPeaks: [String: Float] = [:]
    @Published private(set) var recording = BeatRecordingReading()
    private var rowIDs: [String] = []

    func publish(_ next: BeatMeterSnapshot, rowIDs: [String]) {
        self.rowIDs = rowIDs
        if next != snapshot { snapshot = next }
    }

    func reading(for row: String) -> BeatRowMeter {
        guard let index = rowIDs.firstIndex(of: row), snapshot.rows.indices.contains(index) else {
            return BeatRowMeter()
        }
        return snapshot.rows[index]
    }

    func clearClip() {
        if snapshot.clipHold { snapshot.clipHold = false }
    }

    func publishInput(_ peaks: [String: Float], recording next: BeatRecordingReading) {
        if peaks != inputPeaks { inputPeaks = peaks }
        if next != recording { recording = next }
    }
}

extension BeatModel {
    func mixerName(_ row: String) -> String {
        if row == "master" { return String(localized: "마스터") }
        if let track = activeDoc.track(row) { return track.name }
        return trackName(for: row)
    }

    func mixerGain(_ row: String) -> Double {
        if row == "master" { return activeDoc.master?.gain_db ?? 0 }
        return activeDoc.track(row)?.gain_db ?? activeDoc.audioTrack(row)?.gain_db ?? gainDBForTrack(row)
    }

    func mixerPan(_ row: String) -> Double {
        switch row {
        case "keys": return activeDoc.keys.pan ?? 0
        case "bass": return activeDoc.bass.pan ?? 0
        default: return activeDoc.track(row)?.pan ?? activeDoc.instrument(row)?.pan ?? activeDoc.audioTrack(row)?.pan ?? 0
        }
    }

    func mixerRoomSend(_ row: String) -> Double {
        switch row {
        case "keys": return activeDoc.keys.room_send ?? 0.35
        case "bass": return activeDoc.bass.room_send ?? 0
        default:
            guard let track = activeDoc.track(row) else { return activeDoc.instrument(row)?.room_send ?? activeDoc.audioTrack(row)?.room_send ?? 0 }
            return track.room_send ?? track.defaultRoomSend
        }
    }

    func setMixerGain(_ row: String, value: Double, gesture: Int?) {
        let db = mixerClamp(value, AutomationParameter.gain_db.range(master: row == "master"), 0)
        if row == "master" {
            editMaster(gesture: gesture) { $0.gain_db = db }
        } else if doc.instrument(row) != nil {
            setInstrumentGain(row, db, gesture: gesture)
        } else if doc.audioTrack(row) != nil {
            editAudioTrack(row, name: String(localized: "채널 음량"), gesture: gesture) { $0.gain_db = db }
        } else {
            setGain(row, db, gesture: gesture)
        }
    }

    func setMixerPan(_ row: String, value: Double, gesture: Int?) {
        let pan = mixerClamp(value, -1...1, 0)
        if row == "keys" || row == "bass" {
            change(String(localized: "팬 바꾸기"), gesture: gesture) {
                if row == "keys" { $0.keys.pan = pan == 0 ? nil : pan }
                else { $0.bass.pan = pan == 0 ? nil : pan }
            }
        } else if doc.instrument(row) != nil {
            setInstrumentPan(row, pan, gesture: gesture)
        } else if doc.audioTrack(row) != nil {
            editAudioTrack(row, name: String(localized: "팬 바꾸기"), gesture: gesture) { $0.pan = pan }
        } else {
            setTrackPan(row, pan, gesture: gesture)
        }
    }

    func setMixerRoomSend(_ row: String, value: Double, gesture: Int?) {
        let send = mixerClamp(value, 0...1, 0)
        if row == "keys" || row == "bass" {
            change(String(localized: "룸 센드 바꾸기"), gesture: gesture) {
                if row == "keys" { $0.keys.room_send = send == 0.35 ? nil : send }
                else { $0.bass.room_send = send == 0 ? nil : send }
            }
        } else if doc.instrument(row) != nil {
            setInstrumentRoomSend(row, send, gesture: gesture)
        } else if doc.audioTrack(row) != nil {
            editAudioTrack(row, name: String(localized: "룸 센드 바꾸기"), gesture: gesture) { $0.room_send = send }
        } else {
            setTrackRoomSend(row, send, gesture: gesture)
        }
    }

    func mixerMuted(_ row: String) -> Bool {
        activeDoc.mixer?[row]?.mute == true || activeDoc.instrument(row)?.muted == true || activeDoc.audioTrack(row)?.muted == true
    }

    func hasMixerAutomation(_ row: String, _ parameter: AutomationParameter) -> Bool {
        activeDoc.automation?.contains {
            $0.target == row && $0.param == parameter.rawValue && $0.muted != true && !$0.points.isEmpty
        } == true
    }

    func toggleMixerMute(_ row: String) {
        guard doc.mixerRowIDs.contains(row) else { return }
        let mute = !mixerMuted(row)
        change(String(localized: "채널 뮤트 바꾸기")) { d in
            var strip = d.mixer?[row] ?? ChannelStrip()
            strip.mute = mute ? true : nil
            d.mixer = d.mixer ?? [:]
            d.mixer?[row] = strip
            if let index = d.instruments?.firstIndex(where: { $0.id == row }) {
                d.instruments?[index].muted = nil
            }
            if let index = d.audio_tracks?.firstIndex(where: { $0.id == row }) {
                d.audio_tracks?[index].muted = nil
            }
        }
    }

    /// The strip the mixer's side panel shows: the picked one while it exists, else the keys, else the first row.
    var shownMixerRow: String? {
        let ids = activeDoc.mixerRowIDs
        if let row = mixerRow, row == "master" || ids.contains(row) { return row }
        return ids.contains("keys") ? "keys" : ids.first
    }

    func mixerEQ(_ row: String) -> ChannelEQ? {
        row == "master" ? activeDoc.master?.eq : activeDoc.mixer?[row]?.eq
    }

    func mixerComp(_ row: String) -> ChannelComp? {
        row == "master" ? activeDoc.master?.comp : activeDoc.mixer?[row]?.comp
    }

    func setMixerEQ(_ row: String, _ eq: ChannelEQ?, gesture: Int? = nil) {
        if row == "master" { editMaster(gesture: gesture) { $0.eq = eq } }
        else { editMixerStrip(row, gesture: gesture) { $0.eq = eq } }
    }

    func setMixerComp(_ row: String, _ comp: ChannelComp?, gesture: Int? = nil) {
        if row == "master" { editMaster(gesture: gesture) { $0.comp = comp } }
        else { editMixerStrip(row, gesture: gesture) { $0.comp = comp } }
    }

    func editMixerStrip(_ row: String, gesture: Int? = nil, _ edit: (inout ChannelStrip) -> Void) {
        guard doc.mixerRowIDs.contains(row) else { return }
        change(String(localized: "믹서 바꾸기"), gesture: gesture) { d in
            var strip = d.mixer?[row] ?? ChannelStrip()
            edit(&strip)
            d.mixer = d.mixer ?? [:]
            d.mixer?[row] = strip
        }
    }

    func editDelay(gesture: Int? = nil, _ edit: (inout DelayFX) -> Void) {
        change(String(localized: "딜레이 바꾸기"), gesture: gesture) { d in
            var delay = d.delay ?? DelayFX()
            edit(&delay)
            d.delay = delay
        }
    }

    func editMaster(gesture: Int? = nil, _ edit: (inout MasterBus) -> Void) {
        change(String(localized: "마스터 바꾸기"), gesture: gesture) { d in
            var bus = d.master ?? MasterBus()
            edit(&bus)
            d.master = bus
        }
    }

    func resetMixerClipHold() {
        player.mixer.clearClipHold()
        meters.clearClip()
    }

    func addAutomationLane(target: String, parameter: AutomationParameter) -> String {
        if let existing = doc.automation?.last(where: { $0.target == target && $0.param == parameter.rawValue }) {
            return existing.id
        }
        let id = BeatDocument.newID()
        let lane = AutomationLane(id: id, target: target, param: parameter.rawValue, points: [])
        change(String(localized: "오토메이션 레인 추가")) { $0.automation = ($0.automation ?? []) + [lane] }
        return id
    }

    func editAutomationLane(_ id: String, gesture: Int? = nil, _ edit: (inout AutomationLane) -> Void) {
        change(String(localized: "오토메이션 바꾸기"), gesture: gesture) { d in
            guard let i = d.automation?.firstIndex(where: { $0.id == id }) else { return }
            if var lane = d.automation?[i] {
                edit(&lane)
                d.automation?[i] = lane
            }
        }
    }

    func removeAutomationLane(_ id: String) {
        change(String(localized: "오토메이션 레인 삭제")) { $0.automation?.removeAll { $0.id == id } }
    }
}
