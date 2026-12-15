import Foundation
import AfterTakeCore

struct SimilarityResult: Decodable {
    struct Match: Decodable {
        let target_label, target_kind, target_path: String
        let ref_audio_path: String?
        let self_start, self_end, ref_start, ref_end, duration: Double
        let transpose_semitones: Int
        let tempo_ratio, melody_score, harmony_score, rhythm_score, overall_score: Double
        let melody_available: Bool?
        let reason: String
    }
    let note: String
    let candidates: [Match]
}

/// A read-only summary of the current song. Nothing here is persisted or constitutes a rights decision.
struct ReleaseChecklist {
    enum State { case checked, review, pending }

    let checkup, quality, loudness, codec, license, comparison: State
    let melodyWarnings, seamWarnings, unchecked: Int

    init(checkup: CheckupFile?, remaining: Int, chosen: [Candidate?], stale: Bool,
         master: MasterFile?, outdated: Bool, codec: CodecFile?, comparison: SimilarityResult?) {
        self.checkup = checkup == nil ? .pending : remaining > 0 ? .review : .checked
        melodyWarnings = chosen.filter { $0?.melody?.kept == false || $0?.melody?.differs?.isEmpty == false }.count
        seamWarnings = chosen.reduce(0) { $0 + ($1?.seams?.count ?? 0) }
        unchecked = chosen.filter { $0?.melody?.kept == nil || $0?.seams == nil }.count
        if stale || melodyWarnings > 0 || seamWarnings > 0 || chosen.contains(where: { $0 == nil }) {
            quality = .review
        } else {
            quality = unchecked > 0 || chosen.isEmpty ? .pending : .checked
        }

        let current = outdated || stale ? nil : master
        if let l = current?.loudness, let i = l.after.i, let tp = l.after.tp {
            let missed = l.on && (l.stopped_by_peak || !(l.target_met ?? (abs(i - l.target) <= 0.35)))
            let clips = (current?.diagnostics?.clip_runs ?? 0) > 0
            loudness = missed || clips || tp > l.ceiling || tp >= 0 ? .review : .checked
        } else {
            loudness = .pending
        }
        if let current, let codec, codec.master_file == current.file, codec.recipe == CodecFile.currentRecipe {
            if codec.versions.contains(where: Self.over) {
                self.codec = .review
            } else {
                let measured = Set(codec.versions.filter { $0.tp != nil }.map(\.preset))
                self.codec = measured.isSuperset(of: ["apple", "youtube", "spotify"]) ? .checked : .pending
            }
        } else {
            self.codec = .pending
        }
        if let p = current?.stem_provenance {
            let terms = (p.weights_license ?? "").lowercased()
            let restricted = p.commercial_safe == false
                || (p.commercial_safe == nil && p.model?.lowercased().contains("demucs") == true)
                || ["research", "non-commercial", "noncommercial", "non commercial", "#327", "cc-by-nc", "musdb18"]
                    .contains(where: terms.contains)
            license = restricted ? .review : p.commercial_safe == true ? .checked : .pending
        } else {
            // Older exports can lack the provenance record even when a fix used a stem.
            license = current == nil || chosen.contains(where: { $0 == nil || $0?.stem != nil }) ? .pending : .checked
        }
        self.comparison = comparison == nil ? .pending : comparison?.candidates.isEmpty == true ? .pending : .review
    }

    static func over(_ v: CodecFile.Version) -> Bool {
        v.overs.samples > 0 || v.overs.count > 0 || (v.tp ?? -.infinity) > 0 || (v.peak_db ?? -.infinity) > 0
    }
}
