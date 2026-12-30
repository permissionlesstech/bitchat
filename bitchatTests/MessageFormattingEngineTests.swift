//
// MessageFormattingEngineTests.swift
// bitchatTests
//
// Tests for MessageFormattingEngine regex patterns and utility functions.
// This is free and unencumbered software released into the public domain.
//

import Testing
import Foundation
import SwiftUI
import BitFoundation
@testable import bitchat

struct MessageFormattingEngineTests {
    // MARK: - Regex Pattern Tests

    @Test func hashtagPattern_standaloneHashtag() {
        let content = "#bitcoin is great"
        let nsContent = content as NSString
        let range = NSRange(location: 0, length: nsContent.length)
        let matches = MessageFormattingEngine.Patterns.hashtag.matches(in: content, options: [], range: range)
        #expect(matches.count == 1)
    }

    @Test func hashtagPattern_multipleHashtags() {
        let content = "#bitcoin #lightning #nostr"
        let nsContent = content as NSString
        let range = NSRange(location: 0, length: nsContent.length)
        let matches = MessageFormattingEngine.Patterns.hashtag.matches(in: content, options: [], range: range)
        #expect(matches.count == 3)
    }

    @Test func hashtagPattern_hashInMiddleOfWord() {
        let content = "test#notahashtag"
        let nsContent = content as NSString
        let range = NSRange(location: 0, length: nsContent.length)
        let matches = MessageFormattingEngine.Patterns.hashtag.matches(in: content, options: [], range: range)
        // This will match because the regex doesn't check for word boundaries
        #expect(matches.count == 1)
    }

    @Test func bolt11Pattern_mainnet() {
        let content = "Pay this: lnbc10u1pjexampleinvoice0000000000000000000000000000000000000000000"
        let nsContent = content as NSString
        let range = NSRange(location: 0, length: nsContent.length)
        let matches = MessageFormattingEngine.Patterns.bolt11.matches(in: content, options: [], range: range)
        #expect(matches.count == 1)
    }

    @Test func bolt11Pattern_testnet() {
        let content = "Test: lntb10u1pjexampleinvoice0000000000000000000000000000000000000000000"
        let nsContent = content as NSString
        let range = NSRange(location: 0, length: nsContent.length)
        let matches = MessageFormattingEngine.Patterns.bolt11.matches(in: content, options: [], range: range)
        #expect(matches.count == 1)
    }

    @Test func lnurlPattern_valid() {
        let content = "LNURL: lnurl1dp68gurn8ghj7um9wfmxjcm99e3k7mf0v9cxj0m385ekvcenxc6r2c35xvukxefcv5mkvv34x5ekzd3ev56nyd3hxqurzepexejxxepnxscrvwfnv9nxzcn9xq6xyefhvgcxxcmyxymnserx"
        let nsContent = content as NSString
        let range = NSRange(location: 0, length: nsContent.length)
        let matches = MessageFormattingEngine.Patterns.lnurl.matches(in: content, options: [], range: range)
        #expect(matches.count == 1)
    }

    @Test func lightningSchemePattern_valid() {
        let content = "Click: lightning:lnbc10u1example"
        let nsContent = content as NSString
        let range = NSRange(location: 0, length: nsContent.length)
        let matches = MessageFormattingEngine.Patterns.lightningScheme.matches(in: content, options: [], range: range)
        #expect(matches.count == 1)
    }

    @Test func cashuPattern_valid() {
        let content = "Token: cashuAeyJwcm9vZnMiOlt7ImlkIjoiMDAwMDAwMDAwMDAwMDAwMCJ9XX0="
        let nsContent = content as NSString
        let range = NSRange(location: 0, length: nsContent.length)
        let matches = MessageFormattingEngine.Patterns.cashu.matches(in: content, options: [], range: range)
        #expect(matches.count == 1)
    }

    @Test func cashuPattern_endsOnTheTokenNotOnPunctuationAfterIt() {
        func matchedText(_ content: String) -> [String] {
            let nsContent = content as NSString
            let range = NSRange(location: 0, length: nsContent.length)
            return MessageFormattingEngine.Patterns.cashu.matches(in: content, options: [], range: range)
                .map { nsContent.substring(with: $0.range) }
        }

        let body = "cashuB" + String(repeating: "x", count: 39)
        // A token may end in any base64url character, `-` included.
        for token in [body + "Q", body + "_", body + "-"] {
            for content in [token, "pay \(token)", "pay \(token).", "(\(token))", "\(token)..."] {
                #expect(matchedText(content) == [token], "\(content)")
            }
        }
        // The minimum is still 40 characters after the prefix.
        #expect(matchedText(body).isEmpty)
        #expect(matchedText(body + ".").isEmpty)
    }

    // MARK: - URL Detection Tests

    @Test func linkDetector_httpURL() {
        let content = "Check out http://example.com"
        let nsContent = content as NSString
        let range = NSRange(location: 0, length: nsContent.length)
        let matches = MessageFormattingEngine.Patterns.linkDetector?.matches(in: content, options: [], range: range) ?? []
        #expect(matches.count == 1)
    }

    @Test func linkDetector_httpsURL() {
        let content = "Visit https://example.com/path?query=value"
        let nsContent = content as NSString
        let range = NSRange(location: 0, length: nsContent.length)
        let matches = MessageFormattingEngine.Patterns.linkDetector?.matches(in: content, options: [], range: range) ?? []
        #expect(matches.count == 1)
    }

    @Test func linkDetector_multipleURLs() {
        let content = "See https://a.com and http://b.com"
        let nsContent = content as NSString
        let range = NSRange(location: 0, length: nsContent.length)
        let matches = MessageFormattingEngine.Patterns.linkDetector?.matches(in: content, options: [], range: range) ?? []
        #expect(matches.count == 2)
    }

    @Test func scanContentHints_matchesURLPrefixesCaseInsensitively() {
        let urlInputs = [
            "www.example.com",
            "Www.example.com",
            "WWW.EXAMPLE.COM",
            "Visit WwW.example.com/docs",
            "Https://example.com",
            "HTTP://example.com"
        ]
        for content in urlInputs {
            let hints = MessageFormattingEngine.scanContentHints(in: content)
            #expect(hints.hasURLs, "Expected URL hint for \(content)")
            #expect(hints.any)
        }

        let plainInputs = [
            "hello world",
            "What a day",
            "Www",
            "WWW",
            "Www ",
            "ww.",
            "HTTP 404 on example.com",
            "hTtP example.com"
        ]
        for content in plainInputs {
            let hints = MessageFormattingEngine.scanContentHints(in: content)
            #expect(!hints.hasURLs, "Did not expect URL hint for \(content)")
            #expect(!hints.any)
        }
    }

    // MARK: - Interaction Codec

    @Test func parseReply_acceptsCRLFAfterTheHeader() throws {
        let parsed = try #require(MessageInteractionCodec.parseReply(from: "> @alice: see you there\r\non my way"))
        #expect(parsed.quotedSender == "alice")
        #expect(parsed.quotedSnippet == "see you there")
        #expect(parsed.body == "on my way")
        let crOnly = try #require(MessageInteractionCodec.parseReply(from: "> @alice: see you there\ron my way"))
        #expect(crOnly.body == "on my way")
        let unicode = try #require(
            MessageInteractionCodec.parseReply(from: "> @alice: left\u{2028}right\nactual reply")
        )
        #expect(unicode.quotedSnippet == "left\u{2028}right")
        #expect(unicode.body == "actual reply")
    }

    @Test func search_doesNotMatchARawMediaMarkerAfterLeadingWhitespace() {
        #expect(!MessageInteractionCodec.matchesFormattedPreview(content: "[image] 3f2a-photo.jpg", trimmedQuery: "3f2a"))
        #expect(MessageInteractionCodec.formattedPreview(for: "[image] 3f2a-photo.jpg") == MessageInteractionCodec.formattedPreview(for: "[image] x"))
        for prefix in [" ", "\t", "\u{0B}", "\u{0C}", "\u{00A0}"] {
            let content = "\(prefix)[image] 3f2a-photo.jpg"
            #expect(MessageInteractionCodec.matchesFormattedPreview(content: content, trimmedQuery: "3f2a"))
            #expect(MessageInteractionCodec.formattedPreview(for: content) != MessageInteractionCodec.formattedPreview(for: "[image] x"))
        }
        #expect(MessageInteractionCodec.matchesFormattedPreview(content: "  plain text", trimmedQuery: "plain"))
        #expect(MessageInteractionCodec.matchesFormattedPreview(content: " [file] report.pdf", trimmedQuery: "report"))
    }

    // MARK: - String Extension Tests

    @Test func splitSuffix_withSuffix() {
        let name = "alice#a1b2"
        let (base, suffix) = name.splitSuffix()
        #expect(base == "alice")
        #expect(suffix == "#a1b2")
    }

    @Test func splitSuffix_withoutSuffix() {
        let name = "alice"
        let (base, suffix) = name.splitSuffix()
        #expect(base == "alice")
        #expect(suffix == "")
    }

    @Test func splitSuffix_withAtPrefix() {
        let name = "@alice#a1b2"
        let (base, suffix) = name.splitSuffix()
        #expect(base == "alice")
        #expect(suffix == "#a1b2")
    }

    @Test func hasVeryLongToken_noLongToken() {
        let content = "Short words only here"
        #expect(!content.hasVeryLongToken(threshold: 50))
    }

    @Test func hasVeryLongToken_withLongToken() {
        let longToken = String(repeating: "a", count: 100)
        let content = "Here is a \(longToken) token"
        #expect(content.hasVeryLongToken(threshold: 50))
    }

    @Test func hasVeryLongToken_exactThreshold() {
        let exactToken = String(repeating: "a", count: 50)
        let content = "Token: \(exactToken)"
        // Exactly at threshold DOES trigger (uses >= comparison)
        #expect(content.hasVeryLongToken(threshold: 50))
    }

    @Test func isLongForDisplay_doesNotIgnoreCashuLinks() {
        let cashu = "cashuA" + String(repeating: "a", count: 40)
        let content = String(repeating: "a", count: TransportConfig.uiLongMessageLengthThreshold + 1) + " " + cashu

        #expect(content.extractCashuLinks().count == 1)
        #expect(content.isLongForDisplay())
    }

    @Test @MainActor func contentScan_matchesTheStringScansAndIsCachedInRenderCache() {
        let cashu = "cashuA" + String(repeating: "a", count: 40)
        let invoice = "lnbc1" + String(repeating: "q", count: 60)
        let long = String(repeating: "a", count: TransportConfig.uiLongMessageLengthThreshold + 1)
        let contents = [
            "plain words",
            "pay \(cashu) or lightning:\(invoice) or \(invoice)",
            "\(long) \(cashu)",
            "same \(cashu) twice \(cashu)"
        ]

        for content in contents {
            let message = BitchatMessage(sender: "alice", content: content, timestamp: Date(), isRelay: false)
            #expect(MessageRenderCache.shared.contentScan(for: message) == nil)

            let scan = message.contentScan
            #expect(scan.cashuLinks == content.extractCashuLinks())
            #expect(scan.lightningLinks == content.extractLightningLinks())
            #expect(scan.isLongForDisplay == content.isLongForDisplay())
            #expect(MessageRenderCache.shared.contentScan(for: message) == scan)
        }
    }

    @Test @MainActor func contentScan_servesTheCachedScanWithoutRescanning() {
        let cashu = "cashuA" + String(repeating: "a", count: 40)
        let message = BitchatMessage(sender: "alice", content: "pay \(cashu)", timestamp: Date(), isRelay: false)
        // A sentinel no scan of this content could produce.
        let sentinel = BitchatMessage.ContentScan(cashuLinks: [], lightningLinks: ["lightning:sentinel"], isLongForDisplay: true)

        MessageRenderCache.shared.setContentScan(sentinel, for: message)

        #expect(message.contentScan == sentinel)
    }

    @Test @MainActor func renderCache_evictsBoundedEntriesInvalidatesEditedContentAndClearsOnPanic() {
        let cache = MessageRenderCache(formattedTextCapacity: 2, contentScanCapacity: 2)
        let ts = Date(timeIntervalSince1970: 1_700_000_000)
        let m1 = BitchatMessage(id: "cache-1", sender: "alice", content: "first", timestamp: ts, isRelay: false)
        let m2 = BitchatMessage(id: "cache-2", sender: "alice", content: "second", timestamp: ts, isRelay: false)
        let m3 = BitchatMessage(id: "cache-3", sender: "alice", content: "third", timestamp: ts, isRelay: false)

        cache.setFormattedText(AttributedString("one"), for: m1, isDark: true, isSelf: false, variant: "v")
        cache.setFormattedText(AttributedString("two"), for: m2, isDark: true, isSelf: false, variant: "v")
        cache.setFormattedText(AttributedString("three"), for: m3, isDark: true, isSelf: false, variant: "v")

        #expect(cache.formattedText(for: m1, isDark: true, isSelf: false, variant: "v") == nil)
        #expect(cache.formattedText(for: m2, isDark: true, isSelf: false, variant: "v") == AttributedString("two"))
        #expect(cache.formattedText(for: m3, isDark: true, isSelf: false, variant: "v") == AttributedString("three"))

        // Reusing the same message ID with different content must never hit a stale entry.
        let editedM2 = BitchatMessage(id: "cache-2", sender: "alice", content: "second-edited", timestamp: ts, isRelay: false)
        #expect(cache.formattedText(for: editedM2, isDark: true, isSelf: false, variant: "v") == nil)

        let scan1 = BitchatMessage.ContentScan(cashuLinks: [], lightningLinks: [], isLongForDisplay: false)
        cache.setContentScan(scan1, for: m2)
        #expect(cache.contentScan(for: m2) == scan1)
        #expect(cache.contentScan(for: editedM2) == nil)

        cache.resetForPanic()
        #expect(cache.formattedText(for: m2, isDark: true, isSelf: false, variant: "v") == nil)
        #expect(cache.contentScan(for: m2) == nil)
    }

    // MARK: - Lightning Link Extraction Tests

    @Test @MainActor func extractLightningLinks_deduplicatesSchemeWithBolt11() {
        let invoice = "lnbc10u1pjexampleinvoice0000000000000000000000000000000000000000000"
        let uriContent = "Pay lightning:\(invoice)"
        let mixedContent = "Pay lightning:\(invoice) or \(invoice)"
        let bareFirstContent = "\(invoice) or lightning:\(invoice)"

        #expect(uriContent.extractLightningLinks() == ["lightning:\(invoice)"])
        #expect(mixedContent.extractLightningLinks() == ["lightning:\(invoice)"])
        #expect(bareFirstContent.extractLightningLinks() == ["lightning:\(invoice)"])

        let message = BitchatMessage(sender: "alice", content: mixedContent, timestamp: Date(), isRelay: false)
        #expect(message.contentScan.lightningLinks == ["lightning:\(invoice)"])
    }

    @Test func extractLightningLinks_normalizesAndDeduplicatesUppercaseInputs() {
        let invoice = "lnbc10u1pjexampleinvoice0000000000000000000000000000000000000000000"
        let upperURI = "LIGHTNING:\(invoice.uppercased())"
        let mixedCaseContent = "\(upperURI) and Lightning:\(invoice.uppercased()) and LIGHTNING:\(invoice) and lightning:\(invoice)"
        let mixedBareContent = "\(invoice.uppercased()) or \(invoice)"
        let signet = "lntbs10u1pjsignetinvoice0000000000000000000000000000000000000000000"
        let bolt12Offer = "lno1qgsqvgnwgcg35z6ee2h3yczraddm72xrfua9uve2rlrm9deu7xyfzrc2q"
        let bolt12Req = "lnr1qgsqvgnwgcg35z6ee2h3yczraddm72xrfua9uve2rlrm9deu7xyfzrc2q"
        let bolt12Inv = "lni1qgsqvgnwgcg35z6ee2h3yczraddm72xrfua9uve2rlrm9deu7xyfzrc2q"

        #expect(upperURI.extractLightningLinks() == ["lightning:\(invoice)"])
        #expect(mixedCaseContent.extractLightningLinks() == ["lightning:\(invoice)"])
        #expect(mixedBareContent.extractLightningLinks() == ["lightning:\(invoice)"])
        #expect("LIGHTNING:\(signet.uppercased()) and lightning:\(signet)".extractLightningLinks() == ["lightning:\(signet)"])
        #expect("LIGHTNING:\(bolt12Offer.uppercased()) and LIGHTNING:\(bolt12Req.uppercased()) and LIGHTNING:\(bolt12Inv.uppercased())".extractLightningLinks() == [
            "lightning:\(bolt12Offer)",
            "lightning:\(bolt12Req)",
            "lightning:\(bolt12Inv)"
        ])
    }

    @Test func extractLightningLinks_deduplicatesSchemeWithLnurl() {
        let lnurl = "lnurl1dp68gurn8ghj7um9wfmxjcm99e3k7mf0v9cxj0m385ekvcenxc6r2c35xvukxefcv5mkvv34x5ekzd3ev56nyd3hxqurzepexejxxepnxscrvwfnv9nxzcn9xq6xyefhvgcxxcmyxymnserx"
        let uriContent = "Tap lightning:\(lnurl)"
        let mixedContent = "LIGHTNING:\(lnurl.uppercased()) or \(lnurl)"

        #expect(uriContent.extractLightningLinks() == ["lightning:\(lnurl)"])
        #expect(mixedContent.extractLightningLinks() == ["lightning:\(lnurl)"])
    }

    @Test func extractLightningLinks_deduplicatesRepeatedBareInvoices() {
        let invoice = "lnbc10u1pjexampleinvoice0000000000000000000000000000000000000000000"
        let content = "\(invoice) \(invoice) \(invoice)"

        #expect(content.extractLightningLinks() == ["lightning:\(invoice)"])
    }

    @Test func extractLightningLinks_keepsThreeDistinctLinksAndCapsAtMax() {
        let invoice1 = "lnbc10u1pjfirstinvoice00000000000000000000000000000000000000000000"
        let invoice2 = "lntb10u1pjsecondinvoice0000000000000000000000000000000000000000000"
        let lnurl = "lnurl1dp68gurn8ghj7um9wfmxjcm99e3k7mf0v9cxj0m385ekvcenxc6r2c35xvukxefcv5mkvv34x5ekzd3ev56nyd3hxqurzepexejxxepnxscrvwfnv9nxzcn9xq6xyefhvgcxxcmyxymnserx"
        let invoice3 = "lnbc10u1pjfourthinvoice0000000000000000000000000000000000000000000"

        let threeWithDups = "lightning:\(invoice1) \(invoice1) \(invoice2) \(lnurl)"
        #expect(threeWithDups.extractLightningLinks() == [
            "lightning:\(invoice1)",
            "lightning:\(invoice2)",
            "lightning:\(lnurl)"
        ])

        let fourDistinct = "lightning:\(invoice1) \(invoice2) \(lnurl) \(invoice3)"
        #expect(fourDistinct.extractLightningLinks() == [
            "lightning:\(invoice1)",
            "lightning:\(invoice2)",
            "lightning:\(lnurl)"
        ])
    }

    @Test func extractLightningLinks_handlesPunctuationFallbackQueryAndZeroMax() {
        let invoice = "lnbc10u1pjexampleinvoice0000000000000000000000000000000000000000000"
        let lnurl = "lnurl1dp68gurn8ghj7um9wfmxjcm99e3k7mf0v9cxj0m385ekvcenxc6r2c35xvukxefcv5mkvv34x5ekzd3ev56nyd3hxqurzepexejxxepnxscrvwfnv9nxzcn9xq6xyefhvgcxxcmyxymnserx"

        #expect("Pay lightning:\(invoice).".extractLightningLinks() == ["lightning:\(invoice)"])
        #expect("Pay (lightning:\(invoice)), or \(invoice)".extractLightningLinks() == ["lightning:\(invoice)"])
        #expect("Pay “lightning:\(invoice)” or \(invoice)".extractLightningLinks() == ["lightning:\(invoice)"])
        #expect("Pay <lightning:\(invoice)>".extractLightningLinks() == ["lightning:\(invoice)"])
        #expect("Pay `lightning:\(invoice)`".extractLightningLinks() == ["lightning:\(invoice)"])
        #expect("Pay lightning:\(invoice)…".extractLightningLinks() == ["lightning:\(invoice)"])
        #expect("Pay lightning:\(invoice)?lightning=\(lnurl)".extractLightningLinks() == [
            "lightning:\(invoice)?lightning=\(lnurl)"
        ])
        #expect("Pay lightning:https://example.com/wiki/Lightning_(Bitcoin)".extractLightningLinks() == [
            "lightning:https://example.com/wiki/Lightning_(Bitcoin)"
        ])
        #expect("Pay (lightning:https://example.com/wiki/Lightning_(Bitcoin))".extractLightningLinks() == [
            "lightning:https://example.com/wiki/Lightning_(Bitcoin)"
        ])
        #expect("Pay lightning:\(invoice)?label=Coffee(1)".extractLightningLinks() == [
            "lightning:\(invoice)?label=Coffee(1)"
        ])
        #expect("Pay lightning:https://example.com/pay?x=a[0]".extractLightningLinks() == [
            "lightning:https://example.com/pay?x=a[0]"
        ])
        #expect("Pay lightning:\(invoice)?lightning=https://example.com/Pay_(1)".extractLightningLinks() == [
            "lightning:\(invoice)?lightning=https://example.com/Pay_(1)"
        ])
        #expect("lightning:\(invoice)".extractLightningLinks(max: 0).isEmpty)
        #expect("lightning:!".extractLightningLinks().isEmpty)
        #expect("lightning:>".extractLightningLinks().isEmpty)
        #expect("lightning:”".extractLightningLinks().isEmpty)
        #expect("lightning:`".extractLightningLinks().isEmpty)
        #expect("lightning:…".extractLightningLinks().isEmpty)
        let repeatedClosingParens = "lightning:" + String(repeating: ")", count: 59_990)
        #expect(repeatedClosingParens.extractLightningLinks().isEmpty)

        let nestedFallback = "lightning:a" + String(repeating: "?lightning=", count: 5_453)
        #expect(nestedFallback.extractLightningLinks() == [nestedFallback])

        let mixedSchemeAndBare = String(repeating: "lightning:x ", count: 2_000) + lnurl
        #expect(mixedSchemeAndBare.extractLightningLinks() == ["lightning:x", "lightning:\(lnurl)"])
    }

    @Test func extractLightningLinks_preservesCaseSensitiveNonBech32PathsQueriesAndLocalParts() {
        let invoice = "lnbc10u1pjexampleinvoice0000000000000000000000000000000000000000000"
        let lnurl = "lnurl1dp68gurn8ghj7um9wfmxjcm99e3k7mf0v9cxj0m385ekvcenxc6r2c35xvukxefcv5mkvv34x5ekzd3ev56nyd3hxqurzepexejxxepnxscrvwfnv9nxzcn9xq6xyefhvgcxxcmyxymnserx"

        #expect("LIGHTNING:https://Example.COM/PayTokenAbC".extractLightningLinks() == [
            "lightning:https://example.com/PayTokenAbC"
        ])
        #expect("LIGHTNING:lnurlp://Example.COM/u/AliceSmith".extractLightningLinks() == [
            "lightning:lnurlp://example.com/u/AliceSmith"
        ])
        #expect("LIGHTNING:Alice@Example.COM and lightning:Alice@example.com".extractLightningLinks() == [
            "lightning:Alice@example.com"
        ])
        let queryContent = "LIGHTNING:\(invoice.uppercased())?callback=https://Example.COM/CbAbC&label=CoffeeForAlice&LIGHTNING=\(lnurl.uppercased())"
        #expect(queryContent.extractLightningLinks() == [
            "lightning:\(invoice)?callback=https://Example.COM/CbAbC&label=CoffeeForAlice&lightning=\(lnurl)"
        ])
    }

    @Test func extractLightningLinks_handlesMarkdownAndCorruptedSchemePayloads() {
        let invoice = "lnbc10u1pjexampleinvoice0000000000000000000000000000000000000000000"
        let lnurl = "lnurl1dp68gurn8ghj7um9wfmxjcm99e3k7mf0v9cxj0m385ekvcenxc6r2c35xvukxefcv5mkvv34x5ekzd3ev56nyd3hxqurzepexejxxepnxscrvwfnv9nxzcn9xq6xyefhvgcxxcmyxymnserx"

        #expect("**lightning:\(lnurl)**".extractLightningLinks() == ["lightning:\(lnurl)"])
        #expect("**LIGHTNING:\(lnurl.uppercased())**".extractLightningLinks() == ["lightning:\(lnurl)"])
        #expect("*lightning:\(lnurl)*".extractLightningLinks() == ["lightning:\(lnurl)"])
        #expect("lightning:\(invoice)_".extractLightningLinks() == ["lightning:\(invoice)"])
        #expect("~~lightning:\(invoice)~~".extractLightningLinks() == ["lightning:\(invoice)"])
        #expect("Did you pay lightning:\(invoice)?".extractLightningLinks() == ["lightning:\(invoice)"])
        let bolt12Offer = "lno1qgsqvgnwgcg35z6ee2h3yczraddm72xrfua9uve2rlrm9deu7xyfzrc2q"
        let signet = "lntbs10u1pjsignetinvoice0000000000000000000000000000000000000000000"

        #expect("lightning:\(lnurl)—check".extractLightningLinks() == ["lightning:\(lnurl)"])
        #expect("lightning:\(invoice)⚡".extractLightningLinks() == ["lightning:\(invoice)"])
        #expect("lightning:\(bolt12Offer)⚡".extractLightningLinks() == ["lightning:\(bolt12Offer)"])
        #expect("lightning:\(signet)—check".extractLightningLinks() == ["lightning:\(signet)"])
        #expect("lightning:\(invoice)—@alice".extractLightningLinks() == ["lightning:\(invoice)"])
        #expect("[lightning:\(invoice)](https://example.com)".extractLightningLinks() == ["lightning:\(invoice)"])
        #expect("[lightning:https://example.com/pay](https://example.com)".extractLightningLinks() == [
            "lightning:https://example.com/pay"
        ])
        #expect("[Pay](lightning:https://example.com/pay)⚡".extractLightningLinks() == [
            "lightning:https://example.com/pay"
        ])
        #expect("(lightning:https://example.com/pay),".appending(invoice).extractLightningLinks() == [
            "lightning:https://example.com/pay",
            "lightning:\(invoice)"
        ])
        #expect("(lightning:alice@example.com),".appending(invoice).extractLightningLinks() == [
            "lightning:alice@example.com",
            "lightning:\(invoice)"
        ])
        #expect("<lightning:https://example.com/pay>,\(invoice)".extractLightningLinks() == [
            "lightning:https://example.com/pay",
            "lightning:\(invoice)"
        ])
        #expect("lightning:https://Alice@Example.COM:badport/PayToken".extractLightningLinks() == [
            "lightning:https://Alice@Example.COM:badport/PayToken"
        ])
        #expect("lightning:***".extractLightningLinks().isEmpty)
        #expect("lightning:?".extractLightningLinks().isEmpty)
    }

    @Test func extractLightningLinks_preservesLegalPunctuationInURLFormPayloads() {
        let invoice = "lnbc10u1pjexampleinvoice0000000000000000000000000000000000000000000"
        let lnurl = "lnurl1dp68gurn8ghj7um9wfmxjcm99e3k7mf0v9cxj0m385ekvcenxc6r2c35xvukxefcv5mkvv34x5ekzd3ev56nyd3hxqurzepexejxxepnxscrvwfnv9nxzcn9xq6xyefhvgcxxcmyxymnserx"
        let bangURL = "lightning:lnurlp://example.com/pay?token=AbC!"
        let plainURL = "lightning:lnurlp://example.com/pay?token=AbC"

        #expect("Pay \(bangURL)".extractLightningLinks() == [bangURL])
        #expect("\(bangURL) and \(plainURL)".extractLightningLinks() == [bangURL, plainURL])
        #expect("Pay (\(bangURL))".extractLightningLinks() == [bangURL])
        #expect("Pay (\(bangURL)).".extractLightningLinks() == [bangURL])
        #expect("Pay <\(bangURL)>".extractLightningLinks() == [bangURL])
        #expect("Pay <\(bangURL)>.".extractLightningLinks() == [bangURL])
        #expect("Pay <LIGHTNING:HTTPS://Example.COM/pay>.".extractLightningLinks() == [
            "lightning:https://example.com/pay"
        ])
        #expect("Pay `lightning:https://example.com/pay`.".extractLightningLinks() == [
            "lightning:https://example.com/pay"
        ])
        #expect("Pay \"lightning:https://example.com/pay\".".extractLightningLinks() == [
            "lightning:https://example.com/pay"
        ])
        #expect("Pay “lightning:https://example.com/pay”.".extractLightningLinks() == [
            "lightning:https://example.com/pay"
        ])
        #expect("Pay (lightning:https://example.com/wiki/Lightning_(Bitcoin)).".extractLightningLinks() == [
            "lightning:https://example.com/wiki/Lightning_(Bitcoin)"
        ])
        #expect("Pay (lightning:lnurlp://example.com/pay), or lightning:lnurlp://example.com/pay".extractLightningLinks() == [
            "lightning:lnurlp://example.com/pay"
        ])
        #expect("Pay (lightning:\(invoice)?label=Coffee).".extractLightningLinks() == [
            "lightning:\(invoice)?label=Coffee"
        ])
        #expect("Pay `lightning:\(invoice)?lightning=\(lnurl.uppercased())`.".extractLightningLinks() == [
            "lightning:\(invoice)?lightning=\(lnurl)"
        ])
        #expect("Pay lightning:lnurlp://example.com/pay?token=AbC.".extractLightningLinks() == [
            "lightning:lnurlp://example.com/pay?token=AbC."
        ])
        #expect("Pay lightning:\(invoice)?label=Coffee!".extractLightningLinks() == [
            "lightning:\(invoice)?label=Coffee!"
        ])
    }

    @Test func extractLightningLinks_preservesCaseSensitiveQueryKeysInURLFormPayloads() {
        let lnurl = "lnurl1dp68gurn8ghj7um9wfmxjcm99e3k7mf0v9cxj0m385ekvcenxc6r2c35xvukxefcv5mkvv34x5ekzd3ev56nyd3hxqurzepexejxxepnxscrvwfnv9nxzcn9xq6xyefhvgcxxcmyxymnserx"
        let upperKeyURL = "lightning:lnurlp://example.com/pay?LIGHTNING=AbC"
        let lowerKeyURL = "lightning:lnurlp://example.com/pay?lightning=AbC"

        #expect(upperKeyURL.extractLightningLinks() == [upperKeyURL])
        #expect("\(upperKeyURL) \(lowerKeyURL)".extractLightningLinks() == [upperKeyURL, lowerKeyURL])
        #expect("LIGHTNING:LNURLP://Example.COM/pay?LIGHTNING=AbC \(upperKeyURL)".extractLightningLinks() == [
            upperKeyURL
        ])
        #expect("lightning:https://example.com/pay?LIGHTNING=AbC".extractLightningLinks() == [
            "lightning:https://example.com/pay?LIGHTNING=AbC"
        ])
        #expect("lightning:Alice@Example.COM?LIGHTNING=AbC".extractLightningLinks() == [
            "lightning:Alice@example.com?LIGHTNING=AbC"
        ])
        #expect("lightning:?LIGHTNING=\(lnurl.uppercased())".extractLightningLinks() == [
            "lightning:?lightning=\(lnurl)"
        ])
    }

    // MARK: - Mention Starter & Combining Mark Tests

    @Test @MainActor
    func mentionPatterns_requireStarterBeforeCombiningMarksAndPreserveBareMarkText() throws {
        let validMentions = ["@cafe\u{0301}#ab12", "@q\u{0301}", "@नमस्ते", "@สวัสดี", "@_a\u{0300}"]
        for token in validMentions {
            let ns = token as NSString
            let fullRange = NSRange(location: 0, length: ns.length)
            let mentionMatches = MessageFormattingEngine.Patterns.mention.matches(in: token, options: [], range: fullRange)
            #expect(mentionMatches.count == 1, "Expected Patterns.mention match for \(token.debugDescription)")
            #expect(mentionMatches.first?.range(at: 0) == fullRange)
        }

        let autocompleteValid = ["@", "@cafe\u{0301}", "@नमस्ते"]
        for draft in autocompleteValid {
            #expect(AutocompleteService.mentionPrefix(in: draft, cursorPosition: draft.count) != nil)
        }

        // Bare combining mark or grapheme extender (e.g. U+0301, U+FF9E/U+FF9F) attached
        // directly to `@` must not match as a mention, diverge between `mentionPrefix`
        // and `getSuggestions`, or render `@@` in ChatMessageFormatter.
        for barePrefix in ["\u{0301}", "\u{FF9E}", "\u{FF9F}"] {
            let bareMark = "@\(barePrefix)"
            let bareWithLetters = "hi @\(barePrefix)alice"
            let nsBare = bareWithLetters as NSString
            let bareMatches = MessageFormattingEngine.Patterns.mention.matches(
                in: bareWithLetters,
                options: [],
                range: NSRange(location: 0, length: nsBare.length)
            )
            #expect(bareMatches.isEmpty, "Unexpected mention match for \(bareWithLetters.debugDescription)")
            #expect(AutocompleteService.mentionPrefix(in: bareMark, cursorPosition: bareMark.count) == nil)
            #expect(
                AutocompleteService().getSuggestions(
                    for: bareMark,
                    peers: ["\(barePrefix)alice", "alice"],
                    cursorPosition: bareMark.count
                ).suggestions.isEmpty
            )
        }

        // A combining mark attached to the last hex digit of `#abcd` must not split
        // the grapheme cluster after `#ab12`; matching stops cleanly at `@alice`.
        let markedSuffix = "@alice#ab12\u{0301}"
        let nsMarked = markedSuffix as NSString
        let markedMatch = try #require(
            MessageFormattingEngine.Patterns.mention.firstMatch(
                in: markedSuffix,
                options: [],
                range: NSRange(location: 0, length: nsMarked.length)
            )
        )
        #expect(nsMarked.substring(with: markedMatch.range(at: 1)) == "alice")

        let bareWithLetters = "hi @\u{FF9E}alice and @\u{0301}bob"

        let keychain = MockKeychain()
        let suiteName = "MessageFormattingEngineTests.\(UUID().uuidString)"
        let storage = UserDefaults(suiteName: suiteName) ?? .standard
        defer { storage.removePersistentDomain(forName: suiteName) }
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            transport: MockTransport(),
            locationManager: LocationChannelManager(storage: storage),
            userDefaults: storage,
            panicMediaWipe: {}
        )
        let formatter = ChatMessageFormatter(viewModel: viewModel)
        let msg = BitchatMessage(sender: "bob", content: bareWithLetters, timestamp: Date(), isRelay: false)
        let body = formatter.formatMessageBody(msg, colorScheme: .dark, theme: .liquidGlass)
        #expect(Array(String(body.characters).unicodeScalars) == Array(bareWithLetters.unicodeScalars))
    }
}
