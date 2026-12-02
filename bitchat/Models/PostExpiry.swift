//
// PostExpiry.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation

/// Lifetime options for place feed posts and location/mesh notices.
enum PostExpiry: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case hours1 = "1h"
    case hours6 = "6h"
    case hours24 = "24h"
    case days7 = "7d"
    case permanent = "permanent"

    var id: String { rawValue }

    /// Default expiry when permanent posts are supported (Place Feed, Geo Notices).
    static let defaultPermanentCapable: PostExpiry = .permanent
    /// Default expiry when posts must expire (Mesh Notices).
    static let defaultMesh: PostExpiry = .days7

    /// Expiring options valid for mesh-board posts (all within `BoardWireConstants.maxLifetimeMs`).
    static let expiringOptions: [PostExpiry] = [.hours1, .hours6, .hours24, .days7]

    static func options(allowsPermanent: Bool) -> [PostExpiry] {
        allowsPermanent ? allCases : expiringOptions
    }

    var isPermanent: Bool {
        self == .permanent
    }

    /// Retention duration in seconds, or `nil` for permanent posts (no NIP-40 expiration tag).
    var duration: TimeInterval? {
        switch self {
        case .hours1: return 1 * 60 * 60
        case .hours6: return 6 * 60 * 60
        case .hours24: return 24 * 60 * 60
        case .days7: return 7 * 24 * 60 * 60
        case .permanent: return nil
        }
    }

    /// Computes the expiration timestamp relative to `date`, or `nil` for permanent posts.
    func expirationDate(from date: Date = Date()) -> Date? {
        duration.map { date.addingTimeInterval($0) }
    }

    /// Compact pill label shown in the composer dropdown trigger.
    var shortLabel: String {
        switch self {
        case .hours1:
            return String(
                format: String(localized: "board.compose.expiry_hours", defaultValue: "%lldh", comment: "Expiry picker option, number of hours abbreviated"),
                locale: .current,
                1
            )
        case .hours6:
            return String(
                format: String(localized: "board.compose.expiry_hours", defaultValue: "%lldh", comment: "Expiry picker option, number of hours abbreviated"),
                locale: .current,
                6
            )
        case .hours24:
            return String(
                format: String(localized: "board.compose.expiry_hours", defaultValue: "%lldh", comment: "Expiry picker option, number of hours abbreviated"),
                locale: .current,
                24
            )
        case .days7:
            return String(
                format: String(localized: "board.compose.expiry_days", defaultValue: "%lldd", comment: "Expiry picker option, number of days abbreviated"),
                locale: .current,
                7
            )
        case .permanent:
            return "∞"
        }
    }

    /// Descriptive label shown inside the dropdown menu.
    var menuLabel: String {
        switch self {
        case .hours1:
            return Duration.seconds(1 * 60 * 60).formatted(.units(allowed: [.hours], width: .wide))
        case .hours6:
            return Duration.seconds(6 * 60 * 60).formatted(.units(allowed: [.hours], width: .wide))
        case .hours24:
            return Duration.seconds(24 * 60 * 60).formatted(.units(allowed: [.hours], width: .wide))
        case .days7:
            return Duration.seconds(7 * 24 * 60 * 60).formatted(.units(allowed: [.days], width: .wide))
        case .permanent:
            let permanent = String(
                localized: "notices.expiry.permanent",
                defaultValue: "Permanent",
                comment: "Accessibility label for permanent post option"
            )
            return "\(permanent) (∞)"
        }
    }

    /// Accessible description for VoiceOver.
    var accessibilityLabel: String {
        switch self {
        case .permanent:
            return String(localized: "notices.expiry.permanent", defaultValue: "permanent", comment: "Accessibility label for permanent post option")
        default:
            return menuLabel
        }
    }

    // MARK: - Last-used persistence

    private static let lastUsedKey = "bitchat.postExpiry.lastUsed"
    private static let lastUsedMeshKey = "bitchat.postExpiry.lastUsedMesh"

    /// Returns the user's last-selected expiry for the given scope capability,
    /// defaulting to `.permanent` (`∞`) when permanent posts are allowed and
    /// `.days7` on mesh-only boards.
    static func lastUsed(
        allowsPermanent: Bool,
        in defaults: UserDefaults = .standard
    ) -> PostExpiry {
        if allowsPermanent {
            if let raw = defaults.string(forKey: lastUsedKey),
               let saved = PostExpiry(rawValue: raw) {
                return saved
            }
            return defaultPermanentCapable
        } else {
            if let raw = defaults.string(forKey: lastUsedMeshKey),
               let saved = PostExpiry(rawValue: raw),
               !saved.isPermanent {
                return saved
            }
            if let raw = defaults.string(forKey: lastUsedKey),
               let saved = PostExpiry(rawValue: raw),
               !saved.isPermanent {
                return saved
            }
            return defaultMesh
        }
    }

    /// Persists the user's selected expiry for future composer sessions.
    static func persistLastUsed(
        _ expiry: PostExpiry,
        allowsPermanent: Bool,
        in defaults: UserDefaults = .standard
    ) {
        if allowsPermanent {
            defaults.set(expiry.rawValue, forKey: lastUsedKey)
        } else if !expiry.isPermanent {
            defaults.set(expiry.rawValue, forKey: lastUsedMeshKey)
        }
    }

    /// Clears persisted last-used expiry preferences (e.g. during panic wipe).
    static func clearPersisted(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: lastUsedKey)
        defaults.removeObject(forKey: lastUsedMeshKey)
    }
}
