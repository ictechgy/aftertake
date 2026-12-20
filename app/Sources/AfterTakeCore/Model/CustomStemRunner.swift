import Darwin
import Foundation

/// A user-configured external stem separation runner stored globally in `stem_runners.json`.
///
/// Mirrors `engine/src/aftertake_engine/stems_custom.py` and `windows/core/src/files/runners.rs` so
/// Mac, Windows, and CLI share one registry and validation contract.
public struct CustomStemRunner: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var executable: String
    public var args: [String]
    public var sample_locked: String
    public var terms_url: String
    public var commercial_cleared: Bool
    public var timeout_seconds: Int

    public init(
        id: String = "",
        name: String,
        executable: String,
        args: [String],
        sample_locked: String = "auto",
        terms_url: String = "",
        commercial_cleared: Bool = false,
        timeout_seconds: Int = CustomStemRunnerStore.defaultTimeoutSeconds
    ) {
        self.id = id
        self.name = name
        self.executable = executable
        self.args = args
        self.sample_locked = sample_locked
        self.terms_url = terms_url
        self.commercial_cleared = commercial_cleared
        self.timeout_seconds = timeout_seconds
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, executable, args, sample_locked, terms_url, commercial_cleared, timeout_seconds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        executable = try c.decodeIfPresent(String.self, forKey: .executable) ?? ""
        args = try c.decodeIfPresent([String].self, forKey: .args) ?? []
        sample_locked = try c.decodeIfPresent(String.self, forKey: .sample_locked) ?? "auto"
        terms_url = try c.decodeIfPresent(String.self, forKey: .terms_url) ?? ""
        commercial_cleared = try c.decodeIfPresent(Bool.self, forKey: .commercial_cleared) ?? false
        timeout_seconds = try c.decodeIfPresent(Int.self, forKey: .timeout_seconds) ?? CustomStemRunnerStore.defaultTimeoutSeconds
    }

    public static let audioSeparatorPreset = CustomStemRunner(
        id: "",
        name: "audio-separator",
        executable: "audio-separator",
        args: ["--output_format", "WAV", "--output_dir", "{output_dir}", "{input}"],
        sample_locked: "auto"
    )

    public static let demucsPreset = CustomStemRunner(
        id: "",
        name: "Demucs CLI",
        executable: "demucs",
        args: ["-o", "{output_dir}", "{input}"],
        sample_locked: "auto"
    )

    public static let pythonScriptPreset = CustomStemRunner(
        id: "",
        name: "Python 스크립트",
        executable: "python3",
        args: ["/path/to/my_split.py", "{input}", "{output_dir}"],
        sample_locked: "auto"
    )

    public static let deformerPreset = CustomStemRunner(
        id: "",
        name: "DeFormer CLI (비상업·연구용)",
        executable: "deformer-separate",
        args: [
            "--ckpt", "/path/to/deformer_m.pt",
            "--format", "wav",
            "{input}",
            "-o", "{output_dir}",
        ],
        sample_locked: "auto",
        terms_url: "https://huggingface.co/facebook/DeFormer",
        commercial_cleared: false
    )
}

/// Install and registration state of one managed external runner (`stems-runner-list --json`).
public struct ManagedStemRunnerStatus: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var stems_label: String
    public var code_license: String
    public var weights_license: String
    public var license_tier: String
    public var non_commercial_only: Bool
    public var approx_size_mb: Int
    public var venv_group: String
    public var entrypoint: String
    public var terms_url: String
    public var source_url: String
    public var summary: String
    public var installed: Bool
    public var registered: Bool
    public var executable: String?
    public var checkpoint_path: String?
    public var default_args: [String]
    public var installed_bytes: Int
    public var installed_at: String?
    public var system_executable: String?

    public init(
        id: String,
        name: String,
        stems_label: String,
        code_license: String,
        weights_license: String,
        license_tier: String,
        non_commercial_only: Bool,
        approx_size_mb: Int,
        venv_group: String,
        entrypoint: String,
        terms_url: String,
        source_url: String,
        summary: String,
        installed: Bool,
        registered: Bool,
        executable: String? = nil,
        checkpoint_path: String? = nil,
        default_args: [String] = [],
        installed_bytes: Int = 0,
        installed_at: String? = nil,
        system_executable: String? = nil
    ) {
        self.id = id
        self.name = name
        self.stems_label = stems_label
        self.code_license = code_license
        self.weights_license = weights_license
        self.license_tier = license_tier
        self.non_commercial_only = non_commercial_only
        self.approx_size_mb = approx_size_mb
        self.venv_group = venv_group
        self.entrypoint = entrypoint
        self.terms_url = terms_url
        self.source_url = source_url
        self.summary = summary
        self.installed = installed
        self.registered = registered
        self.executable = executable
        self.checkpoint_path = checkpoint_path
        self.default_args = default_args
        self.installed_bytes = installed_bytes
        self.installed_at = installed_at
        self.system_executable = system_executable
    }
}

public enum CustomStemRunnerError: LocalizedError, Equatable, Sendable {
    case symlinkRefused(String)
    case invalidName
    case invalidID(String)
    case invalidExecutable
    case emptyArgs
    case invalidArgControlChar
    case missingPlaceholders
    case invalidSampleLocked(String)
    case invalidTermsURL(String)
    case invalidTimeout(Int, Int)
    case duplicateID(String)
    case unsupportedSchema(Int)
    /// A preset's `/path/to/...` example is still in the executable or an argument.
    case placeholderPath(String)

    public var errorDescription: String? {
        switch self {
        case .symlinkRefused(let path):
            return String(localized: "심볼릭 링크는 다룰 수 없어요: \(path)")
        case .invalidName:
            return String(localized: "러너 이름은 1~80자의 한 줄 텍스트여야 해요.")
        case .invalidID(let rid):
            return String(localized: "러너 ID는 영문 소문자·숫자·._-만 쓸 수 있어요: \(rid)")
        case .invalidExecutable:
            return String(localized: "실행 파일 경로 또는 명령을 입력해 주세요.")
        case .emptyArgs:
            return String(localized: "실행 인자를 한 줄 이상 입력해 주세요.")
        case .invalidArgControlChar:
            return String(localized: "실행 인자에 사용할 수 없는 문자가 있어요.")
        case .missingPlaceholders:
            return String(localized: "실행 인자에는 {input}과 {output_dir} 자리표시자가 모두 포함되어야 해요.")
        case .invalidSampleLocked(let value):
            return String(localized: "샘플 동기화 모드는 auto, require, off 중 하나여야 해요: \(value)")
        case .invalidTermsURL(let url):
            return String(localized: "이용 약관 URL은 http:// 또는 https://로 시작해야 해요: \(url)")
        case .invalidTimeout(let lo, let hi):
            return String(localized: "제한 시간은 \(lo)~\(hi)초 사이의 정수여야 해요.")
        case .duplicateID(let rid):
            return String(localized: "중복된 러너 ID가 있어요: \(rid)")
        case .unsupportedSchema(let version):
            return String(localized: "이 버전이 지원하지 않는 커스텀 러너 설정 버전이에요: \(version)")
        case .placeholderPath(let value):
            return String(localized: "예시 경로(/path/to/…)를 본인 컴퓨터의 실제 경로로 바꿔 주세요: \(value)")
        }
    }
}

public enum CustomStemRunnerStore {
    public static let schemaVersion = 1
    public static let sampleLockedModes = ["auto", "require", "off"]
    public static let defaultTimeoutSeconds = 1800
    public static let minTimeoutSeconds = 10
    public static let maxTimeoutSeconds = 7200

    private struct FileDoc: Codable {
        var schema_version: Int?
        var runners: [CustomStemRunner]?
    }

    private struct OutputDoc: Encodable {
        var schema_version: Int
        var runners: [CustomStemRunner]
    }

    public static func ensureNoSymlink(at url: URL) throws {
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            if let fileType = attrs[.type] as? FileAttributeType, fileType == .typeSymbolicLink {
                throw CustomStemRunnerError.symlinkRefused(url.path)
            }
        } catch let error as CustomStemRunnerError {
            throw error
        } catch let nsError as NSError where nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoSuchFileError {
            return
        } catch {
            let ns = error as NSError
            if ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT) { return }
            throw error
        }
    }

    public static func isValidID(_ id: String) -> Bool {
        let bytes = Array(id.utf8)
        guard !bytes.isEmpty, bytes.count <= 64 else { return false }
        let isStart: (UInt8) -> Bool = { ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) }
        let isRest: (UInt8) -> Bool = { isStart($0) || $0 == 0x2E || $0 == 0x5F || $0 == 0x2D }
        guard isStart(bytes[0]) else { return false }
        return bytes.allSatisfy(isRest)
    }

    public static func slugify(_ name: String) -> String {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var out = ""
        var prevDash = true
        for scalar in lower.unicodeScalars {
            let v = scalar.value
            let allowed = (v >= 0x61 && v <= 0x7A) || (v >= 0x30 && v <= 0x39) || v == 0x2E || v == 0x5F || v == 0x2D
            if allowed {
                out.unicodeScalars.append(scalar)
                prevDash = false
            } else if !prevDash {
                out.append("-")
                prevDash = true
            }
        }
        let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: "._-"))
        if trimmed.isEmpty { return "custom-runner" }
        let limited = String(trimmed.prefix(64))
        return isValidID(limited) ? limited : "custom-runner"
    }

    /// The preset examples that still stand in for the user's own paths (`/path/to/DeFormer/pixi.toml` …):
    /// a runner with one of them is neither saved nor run.
    public static let placeholderMarker = "/path/to/"

    public static func placeholderPaths(executable: String, args: [String]) -> [String] {
        ([executable] + args).filter { $0.contains(placeholderMarker) }
    }

    /// `rejectPlaceholders`: a runner being saved or run must not keep a preset's `/path/to/...`; one already in
    /// `stem_runners.json` from an earlier version still loads (and is refused when it is run or saved again).
    public static func validate(_ raw: CustomStemRunner, existingIDs: Set<String> = [],
                                rejectPlaceholders: Bool = true) throws -> CustomStemRunner {
        let name = raw.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty || name.count > 80 || name.contains("\0") || name.contains("\r") || name.contains("\n") {
            throw CustomStemRunnerError.invalidName
        }

        var rid = raw.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if rid.isEmpty {
            rid = slugify(name)
            if !existingIDs.isEmpty {
                let base = String(rid.prefix(56))
                var n = 2
                while existingIDs.contains(rid) {
                    rid = "\(base)-\(n)"
                    n += 1
                }
            }
        }
        guard isValidID(rid) else { throw CustomStemRunnerError.invalidID(rid) }

        let executable = raw.executable.trimmingCharacters(in: .whitespacesAndNewlines)
        if executable.isEmpty || executable.contains("\0") || executable.contains("\r") || executable.contains("\n") {
            throw CustomStemRunnerError.invalidExecutable
        }

        guard !raw.args.isEmpty else { throw CustomStemRunnerError.emptyArgs }
        for item in raw.args {
            if item.contains("\0") { throw CustomStemRunnerError.invalidArgControlChar }
        }
        let joined = raw.args.joined(separator: " ")
        guard joined.contains("{input}"), joined.contains("{output_dir}") else {
            throw CustomStemRunnerError.missingPlaceholders
        }
        if rejectPlaceholders, let example = placeholderPaths(executable: executable, args: raw.args).first {
            throw CustomStemRunnerError.placeholderPath(example)
        }

        let slRaw = raw.sample_locked.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let sl = slRaw.isEmpty ? "auto" : slRaw
        guard sampleLockedModes.contains(sl) else {
            throw CustomStemRunnerError.invalidSampleLocked(sl)
        }

        let terms = raw.terms_url.trimmingCharacters(in: .whitespacesAndNewlines)
        if !terms.isEmpty && !terms.hasPrefix("http://") && !terms.hasPrefix("https://") {
            throw CustomStemRunnerError.invalidTermsURL(terms)
        }

        guard (minTimeoutSeconds...maxTimeoutSeconds).contains(raw.timeout_seconds) else {
            throw CustomStemRunnerError.invalidTimeout(minTimeoutSeconds, maxTimeoutSeconds)
        }

        return CustomStemRunner(
            id: rid,
            name: name,
            executable: executable,
            args: raw.args,
            sample_locked: sl,
            terms_url: terms,
            commercial_cleared: raw.commercial_cleared,
            timeout_seconds: raw.timeout_seconds
        )
    }

    private static func withRunnersLock<T>(for url: URL, _ body: () throws -> T) throws -> T {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let lockURL = dir.appendingPathComponent(".stem_runners.lock")
        try ensureNoSymlink(at: lockURL)
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        if fd < 0 {
            let err = errno
            if err == ELOOP {
                throw CustomStemRunnerError.symlinkRefused(lockURL.path)
            }
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            throw CustomStemRunnerError.symlinkRefused(lockURL.path)
        }
        while flock(fd, LOCK_EX) != 0 {
            let err = errno
            if err == EINTR { continue }
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        defer {
            _ = flock(fd, LOCK_UN)
            Darwin.close(fd)
        }
        return try body()
    }

    private static func loadUnlocked(from url: URL) throws -> [CustomStemRunner] {
        try ensureNoSymlink(at: url)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data = try Data(contentsOf: url)
        let doc = try JSONDecoder().decode(FileDoc.self, from: data)
        if let v = doc.schema_version, v < 1 || v > schemaVersion {
            throw CustomStemRunnerError.unsupportedSchema(v)
        }
        var seen: Set<String> = []
        var out: [CustomStemRunner] = []
        for entry in doc.runners ?? [] {
            let clean = try validate(entry, rejectPlaceholders: false)
            guard seen.insert(clean.id).inserted else { throw CustomStemRunnerError.duplicateID(clean.id) }
            out.append(clean)
        }
        return out
    }

    @discardableResult
    private static func saveUnlocked(_ runners: [CustomStemRunner], to url: URL) throws -> [CustomStemRunner] {
        try ensureNoSymlink(at: url)
        var seen: Set<String> = []
        var cleanList: [CustomStemRunner] = []
        for entry in runners {
            let clean = try validate(entry, rejectPlaceholders: false)   // the one being saved: checked by upsert
            guard seen.insert(clean.id).inserted else { throw CustomStemRunnerError.duplicateID(clean.id) }
            cleanList.append(clean)
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try enc.encode(OutputDoc(schema_version: schemaVersion, runners: cleanList))
        data.append(0x0A)
        try data.write(to: url, options: .atomic)
        return cleanList
    }

    public static func load(from url: URL) throws -> [CustomStemRunner] {
        try loadUnlocked(from: url)
    }

    @discardableResult
    public static func save(_ runners: [CustomStemRunner], to url: URL) throws -> [CustomStemRunner] {
        try ensureNoSymlink(at: url)
        return try withRunnersLock(for: url) {
            try saveUnlocked(runners, to: url)
        }
    }

    public static func upsert(_ runner: CustomStemRunner, to url: URL) throws -> CustomStemRunner {
        try ensureNoSymlink(at: url)
        return try withRunnersLock(for: url) {
            var current = try loadUnlocked(from: url)
            let existing = Set(current.map(\.id))
            let clean = try validate(runner, existingIDs: existing)
            if let idx = current.firstIndex(where: { $0.id == clean.id }) {
                current[idx] = clean
            } else {
                current.append(clean)
            }
            try saveUnlocked(current, to: url)
            return clean
        }
    }

    @discardableResult
    public static func remove(id: String, from url: URL) throws -> Bool {
        let rid = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !rid.isEmpty else { return false }
        try ensureNoSymlink(at: url)
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        return try withRunnersLock(for: url) {
            var current = try loadUnlocked(from: url)
            let before = current.count
            current.removeAll { $0.id == rid }
            guard current.count != before else { return false }
            try saveUnlocked(current, to: url)
            return true
        }
    }
}
