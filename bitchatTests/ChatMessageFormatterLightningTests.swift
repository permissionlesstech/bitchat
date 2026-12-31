//
// ChatMessageFormatterLightningTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import SwiftUI
import Testing
@testable import bitchat

@MainActor
struct ChatMessageFormatterLightningTests {
    private let invoice1 = "lnbc10u1pjfirstinvoice00000000000000000000000000000000000000000000"
    private let invoice2 = "lntb10u1pjsecondinvoice0000000000000000000000000000000000000000000"
    private let invoice3 = "lnbc10u1pjthirdinvoice00000000000000000000000000000000000000000000"
    private let invoice4 = "lntb10u1pjfourthinvoice0000000000000000000000000000000000000000000"

    @Test func rejectedLightningSchemeTokensRemainVisibleInBothThemes() {
        let (viewModel, formatter) = makeFormatter()
        _ = viewModel
        let content = "Use lightning:? or lightning:*** or _lightning:100%_ or __lightning:pay__ or {\"type\":\"lightning:pay\"} or lightning:100%"
        let message = makeMessage(id: "fmt-ln-rejected", content: content)

        #expect(message.contentScan.lightningLinks.isEmpty)

        let glassBody = String(formatter.formatMessageBody(message, colorScheme: .dark, theme: .liquidGlass).characters)
        #expect(glassBody == content)

        let matrixText = String(formatter.formatMessageAsText(message, colorScheme: .dark, theme: .matrix).characters)
        #expect(matrixText == "<@alice> \(content) [\(message.formattedTimestamp)]")
    }

    @Test func trimmedProseWrappersAndMarkdownTargetsRemainVisibleAroundChippedLinks() {
        let (viewModel, formatter) = makeFormatter()
        _ = viewModel
        let cases: [(id: String, content: String, expectedBody: String, expectedLinks: [String])] = [
            (
                "fmt-ln-parens",
                "Pay (lightning:\(invoice1)), please.",
                "Pay ( ), please.",
                ["lightning:\(invoice1)"]
            ),
            (
                "fmt-ln-dash",
                "Check lightning:\(invoice1)—sent",
                "Check  —sent",
                ["lightning:\(invoice1)"]
            ),
            (
                "fmt-ln-mdlink",
                "See [lightning:\(invoice1)](https://example.com) now",
                "See [ ](https://example.com) now",
                ["lightning:\(invoice1)"]
            ),
            (
                "fmt-ln-bold-url",
                "Pay **lightning:https://Example.COM/pay**.",
                "Pay ** **.",
                ["lightning:https://example.com/pay"]
            ),
            (
                "fmt-ln-addr",
                "Tip lightning:Alice@Example.COM.",
                "Tip  .",
                ["lightning:Alice@example.com"]
            ),
            (
                "fmt-ln-emoji-vs16",
                "\u{26A1}\u{FE0F}lightning:Alice@Example.COM.",
                "\u{26A1}\u{FE0F} .",
                ["lightning:Alice@example.com"]
            ),
            (
                "fmt-ln-literal-comma-scheme",
                "<lightning:lnurlp://example.com/pay?token=abc,lightning:Alice@Example.COM>.",
                "< >.",
                ["lightning:lnurlp://example.com/pay?token=abc,lightning:Alice@Example.COM"]
            ),
            (
                "fmt-ln-enclosing-url-scheme",
                "Open https://example.com/pay?uri=lightning:\(invoice1) now",
                "Open https://example.com/pay?uri=lightning:\(invoice1) now",
                ["lightning:\(invoice1)"]
            ),
            (
                "fmt-ln-enclosing-url-bare",
                "Open https://example.com/pay?invoice=\(invoice1) now",
                "Open https://example.com/pay?invoice=\(invoice1) now",
                ["lightning:\(invoice1)"]
            )
        ]

        for testCase in cases {
            let message = makeMessage(id: testCase.id, content: testCase.content)
            #expect(message.contentScan.lightningLinks == testCase.expectedLinks)

            let glass = formatter.formatMessageBody(message, colorScheme: .dark, theme: .liquidGlass)
            #expect(String(glass.characters) == testCase.expectedBody)

            let matrix = formatter.formatMessageAsText(message, colorScheme: .dark, theme: .matrix)
            #expect(String(matrix.characters) == "<@alice> \(testCase.expectedBody) [\(message.formattedTimestamp)]")

            if testCase.id == "fmt-ln-mdlink" {
                let urls = glass.runs.compactMap { $0.attributes[AttributeScopes.FoundationAttributes.LinkAttribute.self] }
                #expect(urls == [URL(string: "https://example.com")!])
            } else if testCase.id == "fmt-ln-enclosing-url-scheme" {
                let expectedURL = URL(string: "https://example.com/pay?uri=lightning:\(invoice1)")!
                let glassURLs = glass.runs.compactMap { $0.attributes[AttributeScopes.FoundationAttributes.LinkAttribute.self] }
                let matrixURLs = matrix.runs.compactMap { $0.attributes[AttributeScopes.FoundationAttributes.LinkAttribute.self] }
                #expect(glassURLs == [expectedURL])
                #expect(matrixURLs.contains(expectedURL))
            } else if testCase.id == "fmt-ln-enclosing-url-bare" {
                let expectedURL = URL(string: "https://example.com/pay?invoice=\(invoice1)")!
                let glassURLs = glass.runs.compactMap { $0.attributes[AttributeScopes.FoundationAttributes.LinkAttribute.self] }
                let matrixURLs = matrix.runs.compactMap { $0.attributes[AttributeScopes.FoundationAttributes.LinkAttribute.self] }
                #expect(glassURLs == [expectedURL])
                #expect(matrixURLs.contains(expectedURL))
            }
        }
    }

    @Test func blanksDuplicatesOfRenderedChipsWhileKeepingUnchippedFourthAndReplyOverflowVisible() {
        let (viewModel, formatter) = makeFormatter()
        _ = viewModel

        // Duplicate occurrences of a rendered chip both collapse to spacers.
        let duplicated = makeMessage(
            id: "fmt-ln-dup",
            content: "Pay lightning:\(invoice1) or \(invoice1)."
        )
        #expect(duplicated.contentScan.lightningLinks == ["lightning:\(invoice1)"])
        #expect(String(formatter.formatMessageBody(duplicated, colorScheme: .dark).characters) == "Pay   or  .")

        // A 4th distinct invoice has no chip (`max = 3`), so its text stays readable in the bubble.
        let fourInvoices = makeMessage(
            id: "fmt-ln-four",
            content: "\(invoice1) \(invoice2) \(invoice3) \(invoice4)"
        )
        #expect(fourInvoices.contentScan.lightningLinks.count == 3)
        #expect(String(formatter.formatMessageBody(fourInvoices, colorScheme: .dark).characters) == "      \(invoice4)")

        // When a quoted reply snippet already occupies one of the 3 chip slots,
        // the 3rd distinct invoice in the reply body has no chip and remains visible.
        let replyTarget = MessageReplyTarget(
            messageID: "orig-msg-12345678",
            sender: "bob",
            content: "lightning:https://example.com/quoted"
        )
        let replyWire = MessageInteractionCodec.encodeReply(
            to: replyTarget,
            body: "\(invoice1) \(invoice2) \(invoice3)"
        )
        let replyMsg = makeMessage(id: "fmt-ln-reply", content: replyWire)
        #expect(replyMsg.contentScan.lightningLinks == [
            "lightning:https://example.com/quoted",
            "lightning:\(invoice1)",
            "lightning:\(invoice2)"
        ])
        #expect(String(formatter.formatMessageBody(replyMsg, colorScheme: .dark).characters) == "    \(invoice3)")
    }

    // MARK: - Helpers

    private func makeMessage(id: String, content: String) -> BitchatMessage {
        BitchatMessage(
            id: id,
            sender: "alice",
            content: content,
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            isRelay: false,
            senderPeerID: PeerID(str: "0123456789abcdef")
        )
    }

    private func makeFormatter() -> (ChatViewModel, ChatMessageFormatter) {
        let keychain = MockKeychain()
        let suiteName = "ChatMessageFormatterLightningTests.\(UUID().uuidString)"
        let storage = UserDefaults(suiteName: suiteName) ?? .standard
        storage.removePersistentDomain(forName: suiteName)
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            transport: MockTransport(),
            locationManager: LocationChannelManager(storage: storage),
            userDefaults: storage,
            panicMediaWipe: {}
        )
        return (viewModel, ChatMessageFormatter(viewModel: viewModel))
    }
}
