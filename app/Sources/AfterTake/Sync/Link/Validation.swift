import CryptoKit
import Foundation
import Security

extension AfterTakeLinkServer {
    // MARK: - Crypto & Input Validation Helpers

    static func isSafeSlug(_ slug: String) -> Bool {
        !slug.isEmpty && slug != "." && slug != ".." && !slug.hasPrefix(".")
            && !slug.contains("/") && !slug.contains("\\") && !slug.contains("\0")
    }

    public static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let da = Array(SHA256.hash(data: Data(a.utf8)))
        let db = Array(SHA256.hash(data: Data(b.utf8)))
        var diff: UInt8 = 0
        for i in 0..<da.count {
            diff |= da[i] ^ db[i]
        }
        return diff == 0 && a.utf8.count == b.utf8.count
    }

    static func constantTimeLookup(_ targetHash: String, in map: [String: String]) -> String? {
        var matchedValue: String?
        for (storedHash, value) in map {
            if constantTimeEquals(targetHash, storedHash) {
                matchedValue = value
            }
        }
        return matchedValue
    }

    static func randomPIN() -> String {
        var num: UInt32 = 0
        if SecRandomCopyBytes(kSecRandomDefault, MemoryLayout<UInt32>.size, &num) != errSecSuccess {
            num = UInt32.random(in: 0...UInt32.max)
        }
        return String(format: "%06d", Int(num % 1_000_000))
    }

    static func randomTokenHex(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        if SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes) != errSecSuccess {
            for i in 0..<byteCount { bytes[i] = UInt8.random(in: 0...255) }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
