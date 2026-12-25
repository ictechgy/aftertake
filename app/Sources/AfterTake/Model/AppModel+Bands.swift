import Foundation

extension AppModel {
    // MARK: frequency bands

    /// The band 이 대역만 듣기 plays: a box being selected, else the open mark's band.
    var soloBand: ClosedRange<Double>? { selectionBand ?? selectedMark?.band }

    func toggleBandSolo() {
        if bandSolo { bandSolo = false; applyBand(); status = String(localized: "전체 대역 재생"); return }
        guard let b = soloBand else {
            status = String(localized: "대역이 있는 마커나 스펙트로그램에서 그린 네모에서 쓸 수 있어요")
            return
        }
        bandSolo = true
        applyBand()
        status = String(localized: "\(Fmt.band(b))만 재생 중 (B로 해제)")
    }

    /// The player follows the band; with no band left (another mark, the box cleared) solo turns itself off.
    func applyBand() {
        if bandSolo, soloBand == nil { bandSolo = false }
        player?.setBand(bandSolo ? soloBand : nil)
    }

    func clearBand(_ id: String) {
        setMarkBand(id, fmin: nil, fmax: nil, actionName: String(localized: "대역 지우기"), toast: String(localized: "대역 지움"))
    }

    func clearSpectrogramSelection() {
        selection = nil
        selectionBand = nil
        applyBand()
        selectionChanged()
    }

    private func setMarkBand(_ id: String, fmin: Double?, fmax: Double?, actionName: String, toast: String? = nil) {
        guard let cur = marks.first(where: { $0.id == id }) else { return }
        let oldMin = cur.fmin, oldMax = cur.fmax
        guard oldMin != fmin || oldMax != fmax else { return }
        updateMark(id) { $0.fmin = fmin; $0.fmax = fmax }
        if let toast { status = toast }
        // the effects fix was made for the band: make it again for the whole range (or say why it can't be)
        if let m = marks.first(where: { $0.id == id }), cardCandidate(for: id) != nil || m.chain != nil,
           cards(for: m).contains(where: \.isActive) {
            scheduleRender(id)
        }
        registerFieldUndo(named: actionName) { model in
            let revertToast = oldMin != nil ? String(localized: "대역 복원됨") : String(localized: "대역 지움")
            model.setMarkBand(id, fmin: oldMin, fmax: oldMax, actionName: actionName, toast: revertToast)
        }
    }
}
