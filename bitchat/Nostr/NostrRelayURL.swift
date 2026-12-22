import Foundation

enum NostrRelayURL {
    static func isOnionURL(_ rawValue: String) -> Bool {
        guard let host = URLComponents(string: rawValue)?.encodedHost?.lowercased() else {
            return false
        }
        let normalizedHost = host.hasSuffix(".") ? String(host.dropLast()) : host
        return normalizedHost.hasSuffix(".onion") && normalizedHost.count > 6
    }

    static func normalized(_ rawValue: String, defaultScheme: String? = nil) -> String? {
        var value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 1024 else { return nil }

        if !value.contains("://"), let defaultScheme {
            value = "\(defaultScheme)://\(value)"
        }

        // `encodedHost` keeps percent escapes, so the filter rejects them, and
        // keeps international names in punycode.
        guard var components = URLComponents(string: value),
              let rawScheme = components.scheme?.lowercased(),
              let rawHost = components.encodedHost?.lowercased(),
              !rawHost.isEmpty,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              !NostrProtocol.isDisallowedRemoteHost(rawHost, allowOnion: true) else {
            return nil
        }

        let normalizedHost = rawHost.hasSuffix(".") ? String(rawHost.dropLast()) : rawHost
        let isOnion = normalizedHost.hasSuffix(".onion") && normalizedHost.count > 6
        switch rawScheme {
        case "wss", "https":
            components.scheme = "wss"
            if components.port == 443 {
                components.port = nil
            }
        case "ws", "http":
            // Cleartext WebSockets are disallowed on the public internet (exit
            // nodes and local networks would see all Nostr metadata/content).
            // Only Tor `.onion` services carry end-to-end encryption without TLS.
            guard isOnion else { return nil }
            components.scheme = "ws"
            if components.port == 80 {
                components.port = nil
            }
        default:
            return nil
        }

        components.encodedHost = rawHost
        if components.path == "/" {
            components.path = ""
        }
        components.fragment = nil

        return components.string
    }
}
