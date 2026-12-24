//
// NostrRelaySettings.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitLogger
import Foundation

/// Relays someone has added by hand, alongside the built-in set.
///
/// The built-in relays are four well-known clearnet hostnames, so a censor
/// blocking four names ends internet-delivered private messages for everyone.
/// Adding relays — including `.onion` addresses, or a relay run by whoever
/// needs it — is the escape hatch that does not require shipping a new build.
///
/// Stored normalized so comparisons against connection keys and the built-in
/// set are exact, and bounded so a long list cannot turn every send into a
/// fan-out across dozens of sockets.
enum NostrRelaySettings {
    /// Enough to add a personal relay, an onion address, and a couple of
    /// regional fallbacks without letting the connection fan-out grow unbounded.
    static let maxCustomRelays = 8

    private static let storageKey = "nostr.customRelays"
    private static let publishCustomRelaysInDMListKey = "nostr.publishCustomRelaysInDMList"

    static let didChangeNotification = Notification.Name("bitchat.nostrRelaySettingsDidChange")

    /// Whether hand-added custom relays may be advertised publicly in the
    /// account's signed NIP-17 kind-10050 DM relay list. Defaults to `false`
    /// because custom relays are sensitive routing metadata (personal relays,
    /// private communities, censorship-bypass endpoints) that should not be
    /// published under the user's Nostr identity without explicit opt-in.
    static func shouldPublishCustomRelaysInDMList(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: publishCustomRelaysInDMListKey)
    }

    static func setPublishCustomRelaysInDMList(
        _ enabled: Bool,
        in defaults: UserDefaults = .standard,
        notificationCenter: NotificationCenter = .default
    ) {
        defaults.set(enabled, forKey: publishCustomRelaysInDMListKey)
        notificationCenter.post(name: didChangeNotification, object: nil)
    }

    enum AddFailure: Error, Equatable {
        case malformed
        /// A well-formed relay address that the relay URL filter refuses: a
        /// local or private host, plain `ws://` outside `.onion`, a query, or
        /// a user name. Saved relays like this drop out of the list on read.
        case notAllowed
        case alreadyPresent
        case limitReached
    }

    /// Normalized relay URLs, in the order they were added.
    static func customRelays(in defaults: UserDefaults = .standard) -> [String] {
        let stored = defaults.stringArray(forKey: storageKey) ?? []
        // Re-normalize on read: a value written by an older build, or edited
        // outside the app, must not reach the connection layer unchecked.
        var seen = Set<String>()
        return stored.compactMap { NostrRelayURL.normalized($0) }
            .filter { seen.insert($0).inserted }
    }

    /// Adds a relay, returning the normalized URL or why it was rejected.
    @discardableResult
    static func add(
        _ rawValue: String,
        builtIn: Set<String>,
        in defaults: UserDefaults = .standard
    ) -> Result<String, AddFailure> {
        // Bare hostnames are the common way people quote a relay: default to
        // `ws` for Tor `.onion` hidden services (end-to-end encrypted by v3
        // onion circuits without WebPKI CA certs) and `wss` for clearnet hosts.
        let scheme = defaultScheme(for: rawValue)
        guard let normalized = NostrRelayURL.normalized(rawValue, defaultScheme: scheme) else {
            return .failure(hasRelayShape(rawValue, defaultScheme: scheme) ? .notAllowed : .malformed)
        }

        var current = customRelays(in: defaults)
        guard !current.contains(normalized), !builtIn.contains(normalized) else {
            return .failure(.alreadyPresent)
        }
        guard current.count < maxCustomRelays else {
            return .failure(.limitReached)
        }

        current.append(normalized)
        write(current, in: defaults)
        return .success(normalized)
    }

    static func remove(_ url: String, in defaults: UserDefaults = .standard) {
        // Same default scheme as `add`, so a relay entered as a bare hostname
        // can be removed the way it was typed.
        guard let normalized = NostrRelayURL.normalized(url, defaultScheme: defaultScheme(for: url)) else { return }
        let remaining = customRelays(in: defaults).filter { $0 != normalized }
        write(remaining, in: defaults)
    }

    /// True when the input parses as a ws/wss/http/https address with a host.
    /// If the relay URL filter still refused it, the address is not allowed,
    /// not malformed, and the person should hear that.
    private static func hasRelayShape(_ rawValue: String, defaultScheme: String) -> Bool {
        var value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.contains("://") {
            value = "\(defaultScheme)://\(value)"
        }
        guard let components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(),
              ["ws", "wss", "http", "https"].contains(scheme),
              let host = components.host,
              !host.isEmpty else {
            return false
        }
        return true
    }

    private static func defaultScheme(for rawValue: String) -> String {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains("://"),
              let components = URLComponents(string: "ws://\(trimmed)"),
              let host = components.host?.lowercased(),
              host.hasSuffix(".onion") else {
            return "wss"
        }
        return "ws"
    }

    /// Panic-wipe hook: an added relay names somewhere someone chose to route
    /// through, which is exactly the kind of trace a wipe should not leave.
    static func reset(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: storageKey)
        defaults.removeObject(forKey: publishCustomRelaysInDMListKey)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    private static func write(_ relays: [String], in defaults: UserDefaults) {
        defaults.set(relays, forKey: storageKey)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }
}
