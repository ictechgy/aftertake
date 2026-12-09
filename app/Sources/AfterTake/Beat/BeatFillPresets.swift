import Foundation

/// Named 1-bar drum fills and transitions inserted into a section's specific bar (`BeatSection.fills`).
struct DrumFillPreset: Identifiable {
    let id: String
    let name: String
    let hint: String
    let bars: Int
    let replace: Bool
    let hits: [String: [StepHit]]

    func makeFill(atBar startBar: Int) -> DrumFill {
        DrumFill(id: "fill-" + BeatDocument.newID(), name: name, start_bar: startBar, bars: bars, hits: hits, replace: replace)
    }

    static let all: [DrumFillPreset] = [
        DrumFillPreset(
            id: "snare-roll",
            name: String(localized: "스네어 롤"),
            hint: String(localized: "32분/래칫 스네어로 후렴 직전 텐션"),
            bars: 1,
            replace: true,
            hits: [
                "kick": [StepHit(step: 0, vel: 1.0)],
                "snare": [
                    StepHit(step: 4, vel: 0.8),
                    StepHit(step: 8, vel: 0.72),
                    StepHit(step: 10, vel: 0.78),
                    StepHit(step: 12, vel: 0.85, ratchet: 2),
                    StepHit(step: 13, vel: 0.88, ratchet: 2),
                    StepHit(step: 14, vel: 0.94, ratchet: 3),
                    StepHit(step: 15, vel: 1.0, ratchet: 4),
                ],
                "hat": [StepHit(step: 0, vel: 0.6), StepHit(step: 2, vel: 0.45), StepHit(step: 6, vel: 0.45)],
            ]
        ),
        DrumFillPreset(
            id: "trap-roll",
            name: String(localized: "트랩 하이햇 롤"),
            hint: String(localized: "3연·4연 하이햇 롤과 스네어 악센트"),
            bars: 1,
            replace: true,
            hits: [
                "kick": [StepHit(step: 0, vel: 1.0), StepHit(step: 10, vel: 0.85)],
                "snare": [StepHit(step: 8, vel: 1.0), StepHit(step: 14, vel: 0.78), StepHit(step: 15, vel: 0.9)],
                "clap": [StepHit(step: 8, vel: 0.7)],
                "hat": [
                    StepHit(step: 0, vel: 0.65),
                    StepHit(step: 2, vel: 0.55),
                    StepHit(step: 4, vel: 0.75, ratchet: 3),
                    StepHit(step: 6, vel: 0.6),
                    StepHit(step: 8, vel: 0.65),
                    StepHit(step: 10, vel: 0.8, ratchet: 4),
                    StepHit(step: 12, vel: 0.75, ratchet: 3),
                    StepHit(step: 14, vel: 0.85, ratchet: 4),
                ],
            ]
        ),
        DrumFillPreset(
            id: "tom-fill",
            name: String(localized: "탐 필인"),
            hint: String(localized: "하이 탐 → 로우 탐 하행 필"),
            bars: 1,
            replace: true,
            hits: [
                "kick": [StepHit(step: 0, vel: 0.95), StepHit(step: 14, vel: 0.8)],
                "snare": [StepHit(step: 4, vel: 0.85), StepHit(step: 8, vel: 0.9)],
                "tom-hi": [StepHit(step: 9, vel: 0.85), StepHit(step: 10, vel: 0.9), StepHit(step: 11, vel: 0.8)],
                "tom-lo": [StepHit(step: 12, vel: 0.92), StepHit(step: 14, vel: 0.96), StepHit(step: 15, vel: 1.0)],
            ]
        ),
        DrumFillPreset(
            id: "buildup",
            name: String(localized: "빌드업"),
            hint: String(localized: "점점 커지는 킥·스네어 크레센도"),
            bars: 1,
            replace: true,
            hits: [
                "kick": [
                    StepHit(step: 0, vel: 0.7), StepHit(step: 4, vel: 0.8),
                    StepHit(step: 8, vel: 0.9), StepHit(step: 12, vel: 1.0),
                ],
                "snare": [
                    StepHit(step: 0, vel: 0.45), StepHit(step: 2, vel: 0.5),
                    StepHit(step: 4, vel: 0.58), StepHit(step: 6, vel: 0.65),
                    StepHit(step: 8, vel: 0.75), StepHit(step: 10, vel: 0.82),
                    StepHit(step: 12, vel: 0.9, ratchet: 2), StepHit(step: 14, vel: 1.0, ratchet: 3),
                ],
                "clap": [StepHit(step: 12, vel: 0.75), StepHit(step: 14, vel: 0.9)],
            ]
        ),
        DrumFillPreset(
            id: "dropout",
            name: String(localized: "드롭아웃 (브레이크)"),
            hint: String(localized: "첫 박만 찍고 비운 뒤 마지막 픽업"),
            bars: 1,
            replace: true,
            hits: [
                "kick": [StepHit(step: 0, vel: 1.0)],
                "crash": [StepHit(step: 0, vel: 0.85)],
                "snare": [StepHit(step: 14, vel: 0.8), StepHit(step: 15, vel: 0.95)],
            ]
        ),
        DrumFillPreset(
            id: "crash-in",
            name: String(localized: "크래시 악센트"),
            hint: String(localized: "기존 패턴 위에 첫 박 크래시만 덧입힘"),
            bars: 1,
            replace: false,
            hits: [
                "crash": [StepHit(step: 0, vel: 0.82)],
            ]
        ),
    ]

    static func named(_ id: String) -> DrumFillPreset? { all.first { $0.id == id } }
}
