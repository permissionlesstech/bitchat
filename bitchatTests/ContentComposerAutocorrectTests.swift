//
// ContentComposerAutocorrectTests.swift
// bitchatTests
//

import Testing
@testable import bitchat

@MainActor
struct ContentComposerAutocorrectTests {
    @Test(arguments: ["", "hello world", "hey @al ", "hey @al\n", "#u4 ", "try #apple", "swift#u4"])
    func autocorrectionEnabledForProse(_ draft: String) {
        #expect(!ContentComposerView.shouldDisableAutocorrection(for: draft))
    }

    @Test(arguments: ["/nick alice", "  /nick qwerty"])
    func autocorrectionDisabledForEntireSlashCommand(_ draft: String) {
        #expect(ContentComposerView.shouldDisableAutocorrection(for: draft))
    }

    @Test(arguments: ["hey @", "hey @al", "hey @alice#1abc", "#", "try #u4", "#U4PR"])
    func autocorrectionDisabledWhileTypingLiteralTokens(_ draft: String) {
        #expect(ContentComposerView.shouldDisableAutocorrection(for: draft))
    }

    @Test(arguments: ["👋 @alice after", "location #u4pr after"])
    func autocorrectionFollowsCaretInsideDraft(_ draft: String) throws {
        let beforeProse = try #require(draft.lastIndex(of: " "))
        let insideToken = draft.index(before: beforeProse)
        #expect(ContentComposerView.shouldDisableAutocorrection(for: draft, at: insideToken))
        #expect(!ContentComposerView.shouldDisableAutocorrection(for: draft))
    }

    @Test @MainActor
    func commandReplacementMovesCaretAndSendingClearsIt() {
        guard #available(iOS 18.0, macOS 15.0, *) else { return }
        let draft = ComposerDraftModel()
        draft.replaceText("/ni")

        draft.replaceText("/nick ")
        #expect(draft.textSelection == .init(insertionPoint: draft.messageText.endIndex))

        #expect(draft.takeMessageToSend() == "/nick")
        #expect(draft.textSelection == nil)
    }
}
