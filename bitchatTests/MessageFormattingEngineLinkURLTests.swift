//
// MessageFormattingEngineLinkURLTests.swift
// bitchatTests
//
// Tests for the URL that a tap on a detected link opens.
// This is free and unencumbered software released into the public domain.
//

import Testing
import Foundation
@testable import bitchat

struct MessageFormattingEngineLinkURLTests {
    @Test(arguments: [
        // A web link without a scheme gets https, so a tap can open it.
        ("www.example.com", "https://www.example.com", true),
        ("Www.example.com/docs?q=1", "https://Www.example.com/docs?q=1", true),
        ("www.example.com:8443/path", "https://www.example.com:8443/path", true),
        ("Www.example.com:8080/docs?q=1", "https://Www.example.com:8080/docs?q=1", true),
        ("example.com", "https://example.com", true),
        ("example.com:8443/path", "https://example.com:8443/path", true),
        // A link with a scheme keeps it.
        ("https://example.com", "https://example.com", true),
        ("http://example.com", "http://example.com", true),
        ("HTTPS://EXAMPLE.COM", "HTTPS://EXAMPLE.COM", true),
        // Non-web schemes (including dotted reverse-DNS URIs, ftp://, and mailto:) stay blocked.
        ("com.example.app://open", "com.example.app://open", false),
        ("com.example.app:/callback", "com.example.app:/callback", false),
        ("ftp://example.com", "ftp://example.com", false),
        ("mailto:alice%40example.com", "mailto:alice%40example.com", false),
        // The detector reads an e-mail address as mailto:, so it stays as before.
        ("alice@example.com", "alice@example.com", false)
    ])
    func linkURL_addsHTTPSOnlyToWebLinksWithoutScheme(matchText: String, expected: String, opens: Bool) throws {
        let url = try #require(MessageFormattingEngine.linkURL(for: matchText))
        #expect(url.absoluteString == expected)
        #expect(MessageListExternalURLPolicy.isAllowed(url) == opens)
    }
}
