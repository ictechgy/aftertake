import AfterTakeCore
import Foundation

enum StemEstimateTarget: Equatable {
    case localVocals
    case localFour(model: String)
    case localSix
    case deformerM
    case deformerS
    case demucsCLI
    case audioSeparator
    case customGeneric

    static func fromPendingAction(_ action: AppModel.PendingStemAction, fourStemModel: String) -> StemEstimateTarget? {
        switch action {
        case .restoreBackup:
            return nil
        case .localVocals:
            return .localVocals
        case .localFourStems:
            return .localFour(model: fourStemModel)
        case .localSixStems:
            return .localSix
        }
    }

    static func fromLocalMode(_ mode: String, fourStemModel: String?) -> StemEstimateTarget {
        switch mode {
        case "4stems":
            return .localFour(model: fourStemModel ?? "subroformer")
        case "6stems":
            return .localSix
        default:
            return .localVocals
        }
    }

    static func fromManagedRunner(id: String) -> StemEstimateTarget {
        switch id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "deformer-m":
            return .deformerM
        case "deformer-s":
            return .deformerS
        case "demucs-cli":
            return .demucsCLI
        case "audio-separator":
            return .audioSeparator
        default:
            return .customGeneric
        }
    }

    static func fromCustomRunner(_ runner: CustomStemRunner) -> StemEstimateTarget {
        let haystack = "\(runner.id) \(runner.name) \(runner.executable) \(runner.args.joined(separator: " "))"
            .lowercased()
        if haystack.contains("deformer-s") || haystack.contains("deformer_s") {
            return .deformerS
        }
        if haystack.contains("deformer") {
            return .deformerM
        }
        if haystack.contains("demucs") {
            return .demucsCLI
        }
        if haystack.contains("audio-separator") || haystack.contains("audio_separator") {
            return .audioSeparator
        }
        return .customGeneric
    }
}

struct StemTimeEstimate: Equatable {
    let minSeconds: Int
    let maxSeconds: Int
    let weightsCached: Bool
    let usesReferenceSongDuration: Bool
    let rangeText: String

    var compactBadgeText: String { rangeText }

    var hudInitialHintText: String {
        String(localized: "예상 \(rangeText)")
    }

    var formSummaryText: String {
        if !weightsCached {
            return String(localized: "예상 소요 시간 \(rangeText) · 최초 다운로드 별도")
        }
        if usesReferenceSongDuration {
            return String(localized: "예상 소요 시간 \(rangeText) (3분 곡 기준)")
        }
        return String(localized: "예상 소요 시간 \(rangeText)")
    }

    var consentPrimaryText: String {
        usesReferenceSongDuration
            ? String(localized: "예상 소요 시간 \(rangeText) (3분 곡 기준)")
            : rangeText
    }

    var runnerCardText: String {
        usesReferenceSongDuration
            ? String(localized: "3분 곡 기준 예상 소요 시간: \(rangeText)")
            : String(localized: "현재 곡 예상 소요 시간: \(rangeText)")
    }
}

enum StemTimeEstimator {
    static let referenceSongDuration: Double = 180.0

    static func modelCacheRoot(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        if let raw = environment["AFTERTAKE_MODEL_CACHE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
        }
        return home.appendingPathComponent("Library/Caches/AfterTake/models", isDirectory: true)
    }

    static func requiredCacheRelativePaths(for target: StemEstimateTarget, isAppleSilicon: Bool) -> [String] {
        switch target {
        case .localVocals:
            return isAppleSilicon
                ? ["kim-melband-roformer/model.safetensors", "kim-melband-roformer/config.json"]
                : ["kim-melband-roformer-onnx/mel-roformer.fp16.onnx", "kim-melband-roformer-onnx/LICENSE"]
        case .localFour(let model):
            switch model {
            case "subroformer":
                return [
                    "subroformer/subroformer_base_4stem_1400000_ema_perceptual_finetuned_200000_fp16.safetensors",
                    "subroformer/LICENSE",
                ]
            case "scnet":
                return ["scnet-onnx/scnet.int8.onnx", "scnet-onnx/LICENSE"]
            case "hybrid":
                return requiredCacheRelativePaths(for: .localVocals, isAppleSilicon: isAppleSilicon)
                    + ["scnet-large-onnx/scnet-large.int8.onnx", "scnet-large-onnx/LICENSE"]
            default:
                return ["htdemucs/htdemucs.safetensors", "htdemucs/htdemucs_config.json"]
            }
        case .localSix:
            return ["htdemucs_6s/htdemucs_6s.safetensors", "htdemucs_6s/htdemucs_6s_config.json"]
        case .deformerM, .deformerS, .demucsCLI, .audioSeparator, .customGeneric:
            return []
        }
    }

    static func areWeightsCached(
        for target: StemEstimateTarget,
        isAppleSilicon: Bool,
        cacheRoot: URL = modelCacheRoot(),
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> Bool {
        let required = requiredCacheRelativePaths(for: target, isAppleSilicon: isAppleSilicon)
        guard !required.isEmpty else { return true }
        return required.allSatisfy { fileExists(cacheRoot.appendingPathComponent($0).path) }
    }

    static func parseDeFormerOverrides(from args: [String]) -> (overlap: Double?, forcesCPU: Bool) {
        let valueFlags: Set<String> = ["-o", "--out", "--ckpt", "--stems", "--format", "--batch-size", "--device", "--overlap"]
        var overlap: Double? = nil
        var forcesCPU = false
        var i = 0
        while i < args.count {
            let tok = args[i].trimmingCharacters(in: .whitespacesAndNewlines)
            if tok == "--" { break }
            if tok == "--device" {
                if i + 1 < args.count {
                    let val = args[i + 1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    forcesCPU = (val == "cpu")
                }
                i += 2
                continue
            }
            if tok.hasPrefix("--device=") {
                let val = String(tok.dropFirst("--device=".count)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                forcesCPU = (val == "cpu")
                i += 1
                continue
            }
            if tok == "--overlap" {
                if i + 1 < args.count, let parsed = Double(args[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)),
                   parsed >= 0.0, parsed < 0.96 {
                    overlap = parsed
                }
                i += 2
                continue
            }
            if tok.hasPrefix("--overlap=") {
                let raw = String(tok.dropFirst("--overlap=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if let parsed = Double(raw), parsed >= 0.0, parsed < 0.96 {
                    overlap = parsed
                }
                i += 1
                continue
            }
            if valueFlags.contains(tok) {
                i += 2
                continue
            }
            i += 1
        }
        return (overlap, forcesCPU)
    }

    static func estimate(
        target: StemEstimateTarget,
        songDuration: Double?,
        quality: String,
        isAppleSilicon: Bool,
        runnerArgs: [String] = [],
        cacheRoot: URL = modelCacheRoot(),
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> StemTimeEstimate {
        let usesRef = (songDuration == nil || (songDuration ?? 0) <= 0)
        let dur = usesRef ? referenceSongDuration : max(15.0, songDuration!)
        let qMult: Double = (quality == "precise") ? 1.95 : 1.0
        let deformerOverrides = parseDeFormerOverrides(from: runnerArgs)
        let deformerOverlap = deformerOverrides.overlap ?? 0.25
        let overlapScale = (1.0 - 0.25) / max(0.05, 1.0 - deformerOverlap)
        let deformerUsesMPS = isAppleSilicon && !deformerOverrides.forcesCPU

        let (lowRate, highRate, lowFixed, highFixed, appliesQuality): (Double, Double, Double, Double, Bool) = {
            switch target {
            case .localVocals:
                return isAppleSilicon ? (0.15, 0.28, 4.0, 7.0, true) : (0.75, 1.15, 5.0, 9.0, true)
            case .localFour(let model):
                switch model {
                case "subroformer":
                    return isAppleSilicon ? (0.22, 0.38, 5.0, 8.0, true) : (0.90, 1.45, 6.0, 10.0, true)
                case "scnet":
                    return isAppleSilicon ? (0.22, 0.36, 4.0, 7.0, true) : (0.45, 0.75, 5.0, 8.0, true)
                case "hybrid":
                    return isAppleSilicon ? (0.80, 1.25, 6.0, 10.0, true) : (1.50, 2.20, 8.0, 12.0, true)
                default:
                    return (0.07, 0.14, 4.0, 7.0, true)
                }
            case .localSix:
                return (0.08, 0.16, 5.0, 8.0, true)
            case .deformerM:
                let base: (Double, Double, Double, Double) = deformerUsesMPS
                    ? (4.2, 7.5, 10.0, 20.0)
                    : (14.0, 24.0, 15.0, 30.0)
                return (base.0 * overlapScale, base.1 * overlapScale, base.2, base.3, false)
            case .deformerS:
                let base: (Double, Double, Double, Double) = deformerUsesMPS
                    ? (1.4, 2.6, 8.0, 15.0)
                    : (4.5, 8.0, 10.0, 20.0)
                return (base.0 * overlapScale, base.1 * overlapScale, base.2, base.3, false)
            case .demucsCLI:
                return (0.40, 0.80, 5.0, 9.0, false)
            case .audioSeparator:
                return (0.55, 1.30, 6.0, 10.0, false)
            case .customGeneric:
                return (0.45, 1.35, 5.0, 10.0, false)
            }
        }()

        let mult = appliesQuality ? qMult : 1.0
        let rawLow = dur * lowRate * mult + lowFixed
        let rawHigh = max(rawLow + 10.0, dur * highRate * mult + highFixed)
        let low = roundEstimateSeconds(rawLow)
        let high = max(low, roundEstimateSeconds(rawHigh))
        let cached = areWeightsCached(for: target, isAppleSilicon: isAppleSilicon, cacheRoot: cacheRoot, fileExists: fileExists)
        return StemTimeEstimate(
            minSeconds: low,
            maxSeconds: high,
            weightsCached: cached,
            usesReferenceSongDuration: usesRef,
            rangeText: formatRange(minSeconds: low, maxSeconds: high)
        )
    }

    static func roundEstimateSeconds(_ seconds: Double) -> Int {
        if seconds < 60.0 {
            return max(10, Int((seconds / 5.0).rounded()) * 5)
        }
        if seconds < 180.0 {
            return Int((seconds / 30.0).rounded()) * 30
        }
        return Int((seconds / 60.0).rounded()) * 60
    }

    static func formatToken(_ seconds: Int) -> String {
        if seconds < 60 {
            return String(localized: "\(seconds)초")
        }
        let m = seconds / 60
        let rem = seconds % 60
        if rem == 0 {
            return String(localized: "\(m)분")
        }
        return String(localized: "\(m)분 \(rem)초")
    }

    static func formatRange(minSeconds low: Int, maxSeconds high: Int) -> String {
        if low == high {
            if low < 60 {
                return String(localized: "약 \(low)초")
            }
            let m = low / 60
            let rem = low % 60
            return rem == 0
                ? String(localized: "약 \(m)분")
                : String(localized: "약 \(m)분 \(rem)초")
        }
        if low < 60 && high < 60 {
            return String(localized: "약 \(low)~\(high)초")
        }
        if low >= 60 && low % 60 == 0 && high % 60 == 0 {
            return String(localized: "약 \(low / 60)~\(high / 60)분")
        }
        let lowTok = formatToken(low)
        let highTok = formatToken(high)
        return String(localized: "약 \(lowTok)~\(highTok)")
    }
}

struct StemProgressTiming: Equatable {
    var jobID: UUID
    var baselineDate: Date
    var baselineFraction: Double
    var lastFraction: Double
    var lastSampleDate: Date
    var smoothedRemainingSeconds: Double?
    var enteredPostProgressPhase: Bool = false

    init(jobID: UUID, now: Date = Date()) {
        self.jobID = jobID
        self.baselineDate = now
        self.baselineFraction = 0
        self.lastFraction = 0
        self.lastSampleDate = now
        self.smoothedRemainingSeconds = nil
        self.enteredPostProgressPhase = false
    }

    mutating func observe(fraction: Double?, now: Date = Date()) {
        guard let fraction else {
            if lastFraction >= 0.90 {
                smoothedRemainingSeconds = nil
                enteredPostProgressPhase = true
            }
            return
        }
        let clamped = min(1.0, max(0.0, fraction))
        enteredPostProgressPhase = false
        if clamped <= 0.005 || clamped < lastFraction - 0.04 {
            baselineDate = now
            baselineFraction = clamped
            lastFraction = clamped
            lastSampleDate = now
            smoothedRemainingSeconds = nil
            return
        }
        if clamped >= 0.995 {
            lastFraction = clamped
            lastSampleDate = now
            smoothedRemainingSeconds = 0
            return
        }
        let elapsed = now.timeIntervalSince(baselineDate)
        let delta = clamped - baselineFraction
        if elapsed >= 2.0 && delta >= 0.02 {
            let raw = min(7200.0, max(0.0, elapsed * (1.0 - clamped) / delta))
            if let prev = smoothedRemainingSeconds {
                let dt = max(0.0, now.timeIntervalSince(lastSampleDate))
                let aged = max(0.0, prev - dt)
                smoothedRemainingSeconds = 0.65 * aged + 0.35 * raw
            } else {
                smoothedRemainingSeconds = raw
            }
        }
        lastFraction = max(lastFraction, clamped)
        lastSampleDate = now
    }

    static func formatRemaining(seconds: Double) -> String {
        if seconds < 6.0 {
            return String(localized: "곧 완료")
        }
        if seconds < 57.5 {
            let s = max(5, Int((seconds / 5.0).rounded()) * 5)
            return String(localized: "약 \(s)초 남음")
        }
        if seconds < 180.0 {
            let total = max(60, Int((seconds / 15.0).rounded()) * 15)
            let m = total / 60
            let rem = total % 60
            return rem == 0
                ? String(localized: "약 \(m)분 남음")
                : String(localized: "약 \(m)분 \(rem)초 남음")
        }
        let m = max(3, Int((seconds / 60.0).rounded()))
        return String(localized: "약 \(m)분 남음")
    }
}
