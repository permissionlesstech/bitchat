//
// String+Sanitization.swift
// BitLogger
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation

extension String {
    /// Sanitize strings to remove potentially sensitive data
    func sanitized() -> String {
        // Fast ASCII pre-check: avoid NSCache locking and 4 Swift Regex passes
        // when the string cannot possibly contain a 40+ char token, "password", or "peerID:".
        let utf8Count = utf8.count
        let mightHaveLongToken = utf8Count >= 40
        let mightHavePassword = utf8Count >= 8 && self.contains("password")
        let mightHavePeerID = utf8Count >= 16 && self.contains("peerID:")
        if !mightHaveLongToken && !mightHavePassword && !mightHavePeerID {
            return self
        }

        let key = self as NSString

        // Check cache first (NSCache is thread-safe)
        if let cached = Self.cache.object(forKey: key) {
            return cached as String
        }

        var sanitized = self

        if mightHaveLongToken {
            // Remove full fingerprints (keep first 8 chars for debugging)
            if utf8Count >= 64 {
                let fingerprintPattern = #/[a-fA-F0-9]{64}/#
                sanitized = sanitized.replacing(fingerprintPattern) { match in
                    let fingerprint = String(match.output)
                    return String(fingerprint.prefix(8)) + "..."
                }
            }

            // Remove base64 encoded data that might be keys
            let base64Pattern = #/[A-Za-z0-9+/]{40,}={0,2}/#
            sanitized = sanitized.replacing(base64Pattern) { _ in
                "<base64-data>"
            }
        }

        if mightHavePassword {
            // Remove potential passwords (assuming they're in quotes or after "password:")
            let passwordPattern = #/password["\s:=]+["']?[^"'\s]+["']?/#
            sanitized = sanitized.replacing(passwordPattern) { _ in
                "password: <redacted>"
            }
        }

        if mightHavePeerID {
            // Truncate peer IDs to first 8 characters
            let peerIDPattern = #/peerID: ([a-zA-Z0-9]{8})[a-zA-Z0-9]+/#
            sanitized = sanitized.replacing(peerIDPattern) { match in
                "peerID: \(match.1)..."
            }
        }

        // Cache the result (NSCache is thread-safe)
        Self.cache.setObject(sanitized as NSString, forKey: key)

        return sanitized
    }
}

// MARK: - Cache Helpers

private final class SanitizedStringCache: @unchecked Sendable {
    // NSCache is documented by Foundation as thread-safe.
    private let cache: NSCache<NSString, NSString>

    init(countLimit: Int) {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = countLimit
        self.cache = cache
    }

    func object(forKey key: NSString) -> NSString? {
        cache.object(forKey: key)
    }

    func setObject(_ obj: NSString, forKey key: NSString) {
        cache.setObject(obj, forKey: key)
    }
}

private extension String {
    static let cache = SanitizedStringCache(countLimit: 100) // Keep last 100 sanitized strings
}
