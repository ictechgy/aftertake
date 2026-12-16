import AppKit
import Foundation

extension AppModel {
    // MARK: asking Claude

    /// 고쳐 달라고 하기: the mark is flagged in marks.json; Claude Code finds it with get_requests.
    func request(_ id: String) {
        updateMark(id) { $0.requested = ISO.now() }
        status = String(localized: "요청 목록에 추가함")
    }

    func cancelRequest(_ id: String) {
        updateMark(id) { $0.requested = nil }
        status = String(localized: "요청 목록에서 뺌")
    }

    /// The same request as a sentence to paste into Claude Code.
    func requestText(for m: Mark) -> String {
        let range = m.isPoint ? Fmt.time(m.start) : "\(Fmt.time(m.start))–\(Fmt.time(m.end))"
        var s = String(localized: "AfterTake 「\(title)」의 \(number(of: m))번 마커를 수정해 줘.\n")
        s += String(localized: "위치: \(describe(m)) (\(range))\n")
        s += String(localized: "유형: \(m.kind.label), 강도: \(m.amount.label)\n")
        if !m.note.isEmpty { s += String(localized: "메모: \(m.note)\n") }
        if let p = m.pitch, let part = m.pitch_part {
            let name = melody?.track(part)?.shown ?? stems?.parts.first { $0.part == part }?.shown ?? Names.part(part, fallback: part)
            s += String(localized: "음: \(name)의 \(MelodyTrack.name(p)) 한 음\n")
        }
        if let b = m.band { s += String(localized: "주파수: \(Fmt.band(b)) (이 대역만 수정해 줘. extract_region의 band_path, add_candidate의 band_only)\n") }
        if m.harmonics == "partials" { s += String(localized: "배음 제한: 배음만 (그 음의 배음만 고쳐 줘. render_chain은 마커의 배음 제한을 따라요)\n") }
        if m.harmonics == "gaps" { s += String(localized: "배음 제한: 배음 사이 (음의 배음은 두고 그 사이만 고쳐 줘. render_chain은 마커의 배음 제한을 따라요)\n") }
        s += String(localized: "aftertake MCP에서 프로젝트 \(root?.path ?? meta?.slug ?? "")의 마커 \(m.id)를 읽고, 멜로디는 그대로 둔 채 ")
        s += String(localized: "수정본을 add_candidate로 넣어 줘.")
        return s
    }

    func copyRequest(_ m: Mark) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(requestText(for: m), forType: .string)
        status = String(localized: "요청문 복사됨. AI에 붙여 넣으세요")
    }

    /// What a mark is waiting for, for the list on the right.
    enum MarkState: Equatable { case fresh, requested, fixes(Int), chosen, keptOriginal, chosenMissing }

    func state(of m: Mark) -> MarkState {
        if m.status == "resolved" {
            if m.chosen_candidate_id == "original" { return .keptOriginal }
            // the chosen fix was removed (by an AI, or by hand): it needs a choice again, it is not finished
            return candidates.contains { $0.id == m.chosen_candidate_id } ? .chosen : .chosenMissing
        }
        let n = Self.listenItems(shownCandidates(for: m.id)).count   // three strengths count once; put away ones not
        if n > 0 { return .fixes(n) }
        return m.requested == nil ? .fresh : .requested
    }

    /// Fixed versions for a mark made after the user asked (none yet means Claude has not answered).
    func answers(to m: Mark) -> Int {
        guard let asked = m.requested.flatMap({ ISO.parse($0) }) else { return 0 }
        return shownCandidates(for: m.id).filter { c in c.created.flatMap { ISO.parse($0) }.map { $0 >= asked } ?? false }.count
    }

    /// Where a mark is, in words: "「어느새」 바로 앞", "「어느새」 0.4초 뒤", "「어느새」에서".
    func describe(_ m: Mark) -> String {
        let place = describePlace(m)
        guard let p = m.pitch else { return place }
        return "\(place) · \(MelodyTrack.name(p))"
    }

    private func describePlace(_ m: Mark) -> String {
        guard let a = m.anchor else { return Fmt.clock(m.start) }
        let off = a.offset
        if !m.isPoint, m.end >= a.word_start, m.start <= a.word_start + 0.05 {
            return String(localized: "「\(a.text)」에서")
        }
        if abs(off) < 0.15 { return off < 0 ? String(localized: "「\(a.text)」 바로 앞") : String(localized: "「\(a.text)」 시작") }
        if off > 0, let w = words.first(where: { $0.line == a.line && $0.index == a.word }), m.start < w.e {
            return String(localized: "「\(a.text)」 중간")
        }
        return String(format: String(localized: "「%@」 %.1f초 %@"), a.text, abs(off), off < 0 ? String(localized: "앞") : String(localized: "뒤"))
    }

    func number(of m: Mark) -> Int { (marks.firstIndex { $0.id == m.id } ?? 0) + 1 }
}
