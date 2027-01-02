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
    case stemFissionSmall
    case stemFissionLargeVocals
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
        let norm = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if norm == "deformer-m" || norm == "managed-deformer-m" || norm.hasPrefix("managed-deformer-m-") {
            return .deformerM
        }
        if norm == "deformer-s" || norm == "managed-deformer-s" || norm.hasPrefix("managed-deformer-s-") {
            return .deformerS
        }
        for (runnerID, target) in [
            ("stem-fission-small", StemEstimateTarget.stemFissionSmall),
            ("stem-fission-large-vocals", .stemFissionLargeVocals),
        ] where norm == runnerID || norm == "managed-\(runnerID)" || norm.hasPrefix("managed-\(runnerID)-") {
            return target
        }
        switch norm {
        case "demucs-cli":
            return .demucsCLI
        case "audio-separator":
            return .audioSeparator
        default:
            return .customGeneric
        }
    }

    private static func matchesRegex(_ text: String, _ pattern: String) -> Bool {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return re.firstMatch(in: text, options: [], range: range) != nil
    }

    static func fromCustomRunner(_ runner: CustomStemRunner) -> StemEstimateTarget {
        let sPattern = #"(?<![a-z0-9])deformer[_-]s(?![a-z0-9])"#
        let mPattern = #"(?<![a-z0-9])deformer[_-]m(?![a-z0-9])"#
        let argsText = runner.args.joined(separator: " ")
        if matchesRegex(argsText, sPattern) { return .deformerS }
        if matchesRegex(argsText, mPattern) { return .deformerM }

        let idAndName = "\(runner.id) \(runner.name)"
        if matchesRegex(idAndName, sPattern) { return .deformerS }
        if matchesRegex(idAndName, mPattern) { return .deformerM }

        let all = "\(runner.id) \(runner.name) \(runner.executable) \(argsText)".lowercased()
        if all.contains("stem-fission") || all.contains("stem_fission") || all.contains("stem fission") {
            // `--model` decides; a runner without it goes by its id and name
            let args = argsText.lowercased()
            if args.contains("v1-large") { return .stemFissionLargeVocals }
            if args.contains("v1-small") { return .stemFissionSmall }
            return idAndName.lowercased().contains("large") ? .stemFissionLargeVocals : .stemFissionSmall
        }
        if all.contains("deformer") { return .deformerM }
        if all.contains("demucs") { return .demucsCLI }
        if all.contains("audio-separator") || all.contains("audio_separator") { return .audioSeparator }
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

    func exceedsTimeoutWarning(timeoutSeconds: Int) -> String? {
        guard timeoutSeconds > 0, maxSeconds > timeoutSeconds else { return nil }
        let mins = max(1, (timeoutSeconds + 30) / 60)
        return String(localized: "제한 시간(\(mins)분)을 넘길 수 있어요 · 설정에서 제한 시간을 늘려 주세요")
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
        case .deformerM, .deformerS, .demucsCLI, .audioSeparator, .stemFissionSmall, .stemFissionLargeVocals, .customGeneric:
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

    static func managedRunnersRoot(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let raw = environment["AFTERTAKE_RUNNER_ROOT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
        }
        return Paths.stemRunnersURL.deletingLastPathComponent().appendingPathComponent("runners", isDirectory: true)
    }

    static func isManagedDeFormerExecutable(
        _ executable: String?,
        runnersRoot: URL = managedRunnersRoot()
    ) -> Bool {
        isManagedExecutable(executable, named: "deformer-separate", venvGroup: "deformer", runnersRoot: runnersRoot)
    }

    static func isManagedStemFissionExecutable(
        _ executable: String?,
        runnersRoot: URL = managedRunnersRoot()
    ) -> Bool {
        isManagedExecutable(executable, named: "aftertake-stem-fission", venvGroup: "stem-fission", runnersRoot: runnersRoot)
    }

    /// A managed install whose arguments and device AfterTake knows (DeFormer, Stem Fission).
    static func isManagedRunnerExecutable(
        _ executable: String?,
        runnersRoot: URL = managedRunnersRoot()
    ) -> Bool {
        isManagedDeFormerExecutable(executable, runnersRoot: runnersRoot)
            || isManagedStemFissionExecutable(executable, runnersRoot: runnersRoot)
    }

    private static func isManagedExecutable(
        _ executable: String?,
        named entrypoint: String,
        venvGroup: String,
        runnersRoot: URL
    ) -> Bool {
        guard let raw = executable?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return false
        }
        let exeURL = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath()
        var stem = exeURL.lastPathComponent.lowercased()
        if stem.hasSuffix(".exe") { stem = String(stem.dropLast(4)) }
        guard stem == entrypoint else { return false }
        let venvRoot = runnersRoot.appendingPathComponent("_venvs/\(venvGroup)", isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath().path
        let prefix = venvRoot.hasSuffix("/") ? venvRoot : venvRoot + "/"
        return exeURL.path.hasPrefix(prefix)
    }

    private static let deformerLongOpts = ["--ckpt", "--out", "--stems", "--overlap", "--batch-size", "--device", "--format", "--help"]

    static func parseDeFormerOverrides(from args: [String]) -> (overlap: Double?, device: String?) {
        var overlap: Double? = nil
        var device: String? = nil
        var i = 0
        while i < args.count {
            let tok = args[i].trimmingCharacters(in: .whitespacesAndNewlines)
            if tok == "--" { break }
            if tok == "-o" {
                i += 2
                continue
            }
            if tok.hasPrefix("-o") && !tok.hasPrefix("--") && tok.count > 2 {
                i += 1
                continue
            }
            if tok == "-h" || tok == "--help" {
                i += 1
                continue
            }
            if tok.hasPrefix("--") && tok.count > 2 {
                let eqIdx = tok.firstIndex(of: "=")
                let name = eqIdx.map { String(tok[..<$0]) } ?? tok
                let matches = deformerLongOpts.filter { $0.hasPrefix(name) }
                if matches.count == 1 {
                    let canon = matches[0]
                    let inlineVal = eqIdx.map { String(tok[tok.index(after: $0)...]).trimmingCharacters(in: .whitespacesAndNewlines) }
                    let val: String? = inlineVal ?? (i + 1 < args.count ? args[i + 1].trimmingCharacters(in: .whitespacesAndNewlines) : nil)
                    if canon == "--device", let val, !val.isEmpty {
                        device = val.lowercased()
                    } else if canon == "--overlap", let val, let parsed = Double(val), parsed >= 0.0, parsed < 1.0 {
                        overlap = parsed
                    }
                    if canon != "--help" && eqIdx == nil {
                        i += 2
                        continue
                    }
                }
            }
            i += 1
        }
        return (overlap, device)
    }

    static func estimate(
        target: StemEstimateTarget,
        songDuration: Double?,
        quality: String,
        isAppleSilicon: Bool,
        runnerArgs: [String] = [],
        isManagedRunner: Bool = true,
        cacheRoot: URL = modelCacheRoot(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> StemTimeEstimate {
        let usesRef = (songDuration == nil || (songDuration ?? 0) <= 0)
        let dur = usesRef ? referenceSongDuration : max(15.0, songDuration!)
        let qMult: Double = (quality == "precise") ? 1.95 : 1.0
        let deformerOverrides = parseDeFormerOverrides(from: runnerArgs)
        let seg = 176_400.0
        let defaultOverlap = isManagedRunner ? 0.25 : 0.5
        let deformerOverlap = min(0.9999999, max(0.0, deformerOverrides.overlap ?? defaultOverlap))
        let effectiveHop = Double(max(1, Int((seg * (1.0 - deformerOverlap)).rounded())))
        let refHop = seg * (1.0 - 0.25)
        let overlapScale = refHop / effectiveHop
        let deformerUsesMPS = isAppleSilicon && (
            isManagedRunner
                ? (deformerOverrides.device == nil || deformerOverrides.device == "mps")
                : (deformerOverrides.device == "mps")
        )
        // the Stem Fission wrapper picks the GPU by itself (`--device auto`), registered by AfterTake or by hand,
        // unless AFTERTAKE_RUNNER_DEVICE=cpu keeps it off
        let stemFissionDevice = deformerOverrides.device ?? "auto"
        let autoMeansCPU = environment["AFTERTAKE_RUNNER_DEVICE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "cpu"
        let stemFissionUsesMPS = isAppleSilicon
            && (stemFissionDevice == "mps" || (stemFissionDevice == "auto" && !autoMeansCPU))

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
            case .stemFissionSmall:
                return stemFissionUsesMPS ? (0.27, 0.45, 8.0, 20.0, false) : (1.0, 1.8, 10.0, 25.0, false)
            case .stemFissionLargeVocals:
                return stemFissionUsesMPS ? (2.4, 4.0, 15.0, 35.0, false) : (6.0, 10.0, 20.0, 45.0, false)
            case .customGeneric:
                return (0.45, 1.35, 5.0, 10.0, false)
            }
        }()

        let mult = appliesQuality ? qMult : 1.0
        let maxEstimateSeconds = 86_400.0 * 365.0
        let rawLow = min(maxEstimateSeconds, dur * lowRate * mult + lowFixed)
        let rawHigh = min(maxEstimateSeconds, max(rawLow + 10.0, dur * highRate * mult + highFixed))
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
