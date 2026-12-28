//
// CommandSuggestionNavigationTests.swift
// bitchatTests
//

import BitFoundation
import Foundation
import SwiftUI
import Testing
#if os(macOS)
import AppKit
#endif
@testable import bitchat

@MainActor
struct CommandSuggestionNavigationTests {
    @Test("Up and Down arrows wrap around filtered command suggestions")
    func wrapAroundNavigation() {
        let draft = ComposerDraftModel()
        draft.messageText = "/"

        let commands = draft.visibleCommandSuggestions()
        #expect(commands.count == 12)
        #expect(draft.selectedCommandSuggestionIndex == 0)
        #expect(draft.highlightedCommandSuggestionIndex() == 0)

        // Up from top wraps to last command.
        draft.moveCommandSuggestionSelection(by: -1)
        #expect(draft.selectedCommandSuggestionIndex == commands.count - 1)
        #expect(draft.highlightedCommandSuggestionIndex() == commands.count - 1)

        // Down from last wraps back to 0.
        draft.moveCommandSuggestionSelection(by: 1)
        #expect(draft.selectedCommandSuggestionIndex == 0)

        // Narrowed filter wraps across its own subset.
        draft.messageText = "/h"
        let hCommands = draft.visibleCommandSuggestions()
        #expect(hCommands == [.help, .hug])
        #expect(draft.selectedCommandSuggestionIndex == 0)

        draft.moveCommandSuggestionSelection(by: 1)
        #expect(draft.selectedCommandSuggestionIndex == 1)
        draft.moveCommandSuggestionSelection(by: 1)
        #expect(draft.selectedCommandSuggestionIndex == 0)
        draft.moveCommandSuggestionSelection(by: -1)
        #expect(draft.selectedCommandSuggestionIndex == 1)
    }

    @Test("Tab and Return complete partial prefixes and move caret to end")
    func partialPrefixCompletion() {
        let draft = ComposerDraftModel()
        draft.messageText = "/m"

        #expect(draft.isCommandSuggestionsKeyboardActive())
        #expect(draft.acceptSelectedCommandSuggestion(key: .returnKey))
        #expect(draft.messageText == "/msg ")
        #expect(draft.textSelection == .init(insertionPoint: draft.messageText.endIndex))
        #expect(draft.selectedCommandSuggestionIndex == 0)

        // Tab on highlighted suggestion after arrow movement inserts that suggestion.
        draft.messageText = "/h"
        draft.moveCommandSuggestionSelection(by: 1)
        #expect(draft.selectedCommandSuggestionIndex == 1)
        #expect(draft.acceptSelectedCommandSuggestion(key: .tab))
        #expect(draft.messageText == "/hug ")
        #expect(draft.textSelection == .init(insertionPoint: draft.messageText.endIndex))
    }

    @Test(
        "Return passes through on exact command matches while Tab appends a space",
        arguments: ["/clear", "/CLEAR", "/help", "/who", "/block", "/msg", "/pay", "/group"]
    )
    func exactMatchReturnPassesThroughWhileTabCompletes(typed: String) {
        let draft = ComposerDraftModel()
        draft.messageText = typed

        #expect(draft.isCommandSuggestionsKeyboardActive())
        // Return passes through when text already matches the alias.
        #expect(!draft.acceptSelectedCommandSuggestion(key: .returnKey))
        #expect(draft.messageText == typed)

        // Tab accepts the command and appends a trailing space.
        #expect(draft.acceptSelectedCommandSuggestion(key: .tab))
        #expect(draft.messageText == typed.lowercased() + " ")
    }

    @Test("Usage-reminder mode after the first space keeps reminder visible without intercepting keys")
    func usageReminderModeIsInformationalOnly() {
        let draft = ComposerDraftModel()
        draft.messageText = "/msg "

        #expect(CommandSuggestions.isUsageReminder(in: draft.messageText))
        #expect(draft.visibleCommandSuggestions() == [.message])
        #expect(draft.highlightedCommandSuggestionIndex() == nil)
        #expect(!draft.isCommandSuggestionsKeyboardActive())

        // Arrow, Tab, Return, and Escape are all no-ops while typing arguments.
        draft.messageText = "/msg @alice hello"
        #expect(draft.visibleCommandSuggestions() == [.message])
        #expect(!draft.isCommandSuggestionsKeyboardActive())
        draft.moveCommandSuggestionSelection(by: 1)
        #expect(draft.selectedCommandSuggestionIndex == 0)
        #expect(!draft.acceptSelectedCommandSuggestion(key: .returnKey))
        #expect(!draft.acceptSelectedCommandSuggestion(key: .tab))
        #expect(!draft.dismissCommandSuggestions())
        #expect(draft.messageText == "/msg @alice hello")

        // Zero-arg commands have no placeholder, so no usage reminder stays open after a space.
        draft.messageText = "/clear "
        #expect(draft.visibleCommandSuggestions().isEmpty)
        #expect(!draft.isCommandSuggestionsKeyboardActive())
    }

    @Test("Escape dismisses command suggestions without clearing draft and re-opens on edit")
    func escapeDismissAndReopenOnEdit() {
        let draft = ComposerDraftModel()
        draft.messageText = "/c"
        draft.moveCommandSuggestionSelection(by: 1)

        #expect(draft.isCommandSuggestionsKeyboardActive())
        #expect(draft.dismissCommandSuggestions())
        #expect(draft.isCommandSuggestionsDismissed)
        #expect(draft.messageText == "/c")
        #expect(draft.visibleCommandSuggestions().isEmpty)
        #expect(draft.highlightedCommandSuggestionIndex() == nil)
        #expect(!draft.isCommandSuggestionsKeyboardActive())

        // While dismissed, Return passes through so the user can submit raw text.
        #expect(!draft.acceptSelectedCommandSuggestion(key: .returnKey))
        #expect(!draft.acceptSelectedCommandSuggestion(key: .tab))

        // Direct text edit re-opens the panel and resets selection to 0.
        draft.messageText = "/cl"
        #expect(!draft.isCommandSuggestionsDismissed)
        #expect(draft.selectedCommandSuggestionIndex == 0)
        #expect(draft.visibleCommandSuggestions() == [.clear])
        #expect(draft.isCommandSuggestionsKeyboardActive())
    }

    @Test("Direct text edits, redundant binding writes, and draft transitions maintain clean selection index")
    func indexResetOnDirectEditsAndDraftTransitions() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            ComposerDraftStore.replaceAllForTesting([:])
            defer { ComposerDraftStore.replaceAllForTesting([:]) }

            let draft = ComposerDraftModel()
            draft.messageText = "/"
            draft.moveCommandSuggestionSelection(by: 5)
            #expect(draft.selectedCommandSuggestionIndex == 5)

            // Same-value write-back from a SwiftUI TextField binding must not clobber selection.
            draft.messageText = "/"
            #expect(draft.selectedCommandSuggestionIndex == 5)

            // Direct text edit via $draftModel.messageText resets index to 0.
            draft.messageText = "/h"
            #expect(draft.selectedCommandSuggestionIndex == 0)

            draft.moveCommandSuggestionSelection(by: 1)
            #expect(draft.selectedCommandSuggestionIndex == 1)

            // Backspacing back to "/" also resets index to 0.
            draft.messageText = "/"
            #expect(draft.selectedCommandSuggestionIndex == 0)

            // Switching drafts between two conversations that both hold "/h" resets selection and dismissal.
            draft.messageText = "/h"
            ComposerDraftStore.save("/h", for: .location(geohash: "9q8yy"), scope: draft.id)
            draft.moveCommandSuggestionSelection(by: 1)
            _ = draft.dismissCommandSuggestions()
            #expect(draft.isCommandSuggestionsDismissed)

            draft.switchDraft(to: .location(geohash: "9q8yy"))
            #expect(draft.messageText == "/h")
            #expect(draft.selectedCommandSuggestionIndex == 0)
            #expect(!draft.isCommandSuggestionsDismissed)
        }
    }

    @Test("Unfocused composer never activates or handles command suggestion keys")
    func focusGating() {
        let draft = ComposerDraftModel()
        draft.messageText = "/h"

        #expect(!draft.isCommandSuggestionsKeyboardActive(isFocused: false))

        draft.moveCommandSuggestionSelection(by: 1, isFocused: false)
        #expect(draft.selectedCommandSuggestionIndex == 0)

        #expect(!draft.acceptSelectedCommandSuggestion(key: .returnKey, isFocused: false))
        #expect(!draft.acceptSelectedCommandSuggestion(key: .tab, isFocused: false))
        #expect(!draft.dismissCommandSuggestions(isFocused: false))
        #expect(!draft.isCommandSuggestionsDismissed)
        #expect(draft.messageText == "/h")
    }

    @Test("GeoPublic and GeoDM contexts filter commands and clamp navigation bounds")
    func channelContextFiltering() {
        let draft = ComposerDraftModel()
        draft.messageText = "/p"

        // Mesh includes /pay and /ping.
        #expect(draft.visibleCommandSuggestions(isGeoPublic: false, isGeoDM: false) == [.pay, .ping])
        // GeoDM includes /pay only (no /ping).
        #expect(draft.visibleCommandSuggestions(isGeoPublic: false, isGeoDM: true) == [.pay])
        // GeoPublic includes neither /pay nor /ping.
        #expect(draft.visibleCommandSuggestions(isGeoPublic: true, isGeoDM: false).isEmpty)
        #expect(!draft.isCommandSuggestionsKeyboardActive(isFocused: true, isGeoPublic: true, isGeoDM: false))
    }

    #if os(macOS)
    private final class TestHostWindow: NSWindow {
        var simulatedAttachedSheet: NSWindow?
        override var attachedSheet: NSWindow? {
            simulatedAttachedSheet ?? super.attachedSheet
        }
    }

    @Test("macOS key monitor coordinator gates events on host window, active field editor, and absence of sheets")
    func macOSWindowAndSheetScoping() throws {
        _ = NSApplication.shared
        let hostWindow = TestHostWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        let otherWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        otherWindow.isReleasedWhenClosed = false
        let sheetWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 100),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        sheetWindow.isReleasedWhenClosed = false
        defer {
            hostWindow.simulatedAttachedSheet = nil
            hostWindow.contentView = nil
            hostWindow.close()
            otherWindow.close()
            sheetWindow.close()
        }

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
        let anchorView = NSView(frame: .zero)
        let textField = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        container.addSubview(anchorView)
        container.addSubview(textField)
        hostWindow.contentView = container

        let draft = ComposerDraftModel()
        draft.messageText = "/h"

        let coordinator = AutocompleteKeyMonitorCoordinator()
        coordinator.anchorView = anchorView
        coordinator.isFocused = true
        coordinator.updateCallbacks(
            isActive: {
                draft.isCommandSuggestionsKeyboardActive()
            },
            onMove: { delta in
                draft.moveCommandSuggestionSelection(by: delta)
            },
            onAccept: { key in
                draft.acceptSelectedCommandSuggestion(key: key)
            },
            onDismiss: {
                draft.dismissCommandSuggestions()
            }
        )

        func makeKeyDown(keyCode: UInt16, in window: NSWindow) throws -> NSEvent {
            try #require(
                NSEvent.keyEvent(
                    with: .keyDown,
                    location: .zero,
                    modifierFlags: [],
                    timestamp: 0,
                    windowNumber: window.windowNumber,
                    context: nil,
                    characters: "",
                    charactersIgnoringModifiers: "",
                    isARepeat: false,
                    keyCode: keyCode
                )
            )
        }

        // Before a text field becomes first responder, events pass through.
        hostWindow.makeFirstResponder(nil)
        let downUnfocusedWindow = try makeKeyDown(keyCode: 125, in: hostWindow)
        #expect(coordinator.handleKeyDown(downUnfocusedWindow) === downUnfocusedWindow)
        #expect(draft.selectedCommandSuggestionIndex == 0)

        // Make the text field first responder to activate the field editor.
        #expect(hostWindow.makeFirstResponder(textField))

        // Down arrow in the focused composer moves the highlight.
        let downInHost = try makeKeyDown(keyCode: 125, in: hostWindow)
        #expect(coordinator.handleKeyDown(downInHost) == nil)
        #expect(draft.selectedCommandSuggestionIndex == 1)

        // Events for another window pass through untouched.
        let returnInOther = try makeKeyDown(keyCode: 36, in: otherWindow)
        #expect(coordinator.handleKeyDown(returnInOther) === returnInOther)
        #expect(draft.messageText == "/h")

        // Events pass through when another field in the same window takes focus.
        coordinator.isFocused = false
        let returnInSearchBar = try makeKeyDown(keyCode: 36, in: hostWindow)
        #expect(coordinator.handleKeyDown(returnInSearchBar) === returnInSearchBar)
        let escapeInSearchBar = try makeKeyDown(keyCode: 53, in: hostWindow)
        #expect(coordinator.handleKeyDown(escapeInSearchBar) === escapeInSearchBar)
        #expect(draft.messageText == "/h")
        #expect(!draft.isCommandSuggestionsDismissed)

        // Events pass through while a modal sheet is attached.
        coordinator.isFocused = true
        hostWindow.simulatedAttachedSheet = sheetWindow
        #expect(hostWindow.attachedSheet === sheetWindow)
        let returnWhileSheetUp = try makeKeyDown(keyCode: 36, in: hostWindow)
        #expect(coordinator.handleKeyDown(returnWhileSheetUp) === returnWhileSheetUp)
        let returnInSheetWindow = try makeKeyDown(keyCode: 36, in: sheetWindow)
        #expect(coordinator.handleKeyDown(returnInSheetWindow) === returnInSheetWindow)
        #expect(draft.messageText == "/h")

        // Closing the sheet restores keyboard navigation in the focused composer.
        hostWindow.simulatedAttachedSheet = nil
        #expect(hostWindow.attachedSheet == nil)
        #expect(hostWindow.makeFirstResponder(textField))
        let returnAfterSheet = try makeKeyDown(keyCode: 36, in: hostWindow)
        #expect(coordinator.handleKeyDown(returnAfterSheet) == nil)
        #expect(draft.messageText == "/hug ")

        // Exact matches pass Return and Keypad Enter through, while Tab appends a space.
        draft.messageText = "/clear"
        let exactReturn = try makeKeyDown(keyCode: 36, in: hostWindow)
        #expect(coordinator.handleKeyDown(exactReturn) === exactReturn)
        let exactKeypadEnter = try makeKeyDown(keyCode: 76, in: hostWindow)
        #expect(coordinator.handleKeyDown(exactKeypadEnter) === exactKeypadEnter)
        #expect(draft.messageText == "/clear")

        let exactTab = try makeKeyDown(keyCode: 48, in: hostWindow)
        #expect(coordinator.handleKeyDown(exactTab) == nil)
        #expect(draft.messageText == "/clear ")

        // Escape hides the panel without clearing text, and the next Return passes through.
        draft.messageText = "/c"
        let escapeEvent = try makeKeyDown(keyCode: 53, in: hostWindow)
        #expect(coordinator.handleKeyDown(escapeEvent) == nil)
        #expect(draft.isCommandSuggestionsDismissed)
        #expect(draft.messageText == "/c")

        let returnAfterEscape = try makeKeyDown(keyCode: 36, in: hostWindow)
        #expect(coordinator.handleKeyDown(returnAfterEscape) === returnAfterEscape)
        #expect(draft.messageText == "/c")
    }
    #endif

    @Test("Command suggestion acceptance hands off cleanly to @mention autocomplete for arguments")
    func handoffFromCommandToMentionAutocomplete() async {
        let keychain = MockKeychain()
        let transport = MockTransport()
        let peerID = PeerID(str: "0011223344556677")
        transport.peerNicknames[peerID] = "alice"
        transport.updatePeerSnapshots([
            TransportPeerSnapshot(
                peerID: peerID,
                nickname: "alice",
                isConnected: true,
                noisePublicKey: Data(repeating: 0x23, count: 32),
                lastSeen: Date()
            )
        ])
        let defaults = UserDefaults(suiteName: "CommandSuggestionNavigationTests.\(UUID().uuidString)")!
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            transport: transport,
            locationManager: LocationChannelManager(storage: defaults),
            userDefaults: defaults,
            panicMediaWipe: {}
        )
        let autocompleteModel = ComposerAutocompleteModel(chatViewModel: viewModel)
        let draft = ComposerDraftModel()

        // Step 1: Type "/m" and accept via Return -> "/msg ".
        draft.messageText = "/m"
        #expect(draft.isCommandSuggestionsKeyboardActive())
        #expect(!autocompleteModel.isShowingAutocomplete(for: draft.id))
        #expect(draft.acceptSelectedCommandSuggestion(key: .returnKey))
        #expect(draft.messageText == "/msg ")

        // Step 2: Type "@a" after "/msg " -> usage reminder stays visible, mention panel takes keyboard control.
        draft.messageText = "/msg @a"
        autocompleteModel.updateAutocomplete(
            for: draft.messageText,
            cursorPosition: draft.messageText.count,
            ownerID: draft.id
        )
        #expect(await TestHelpers.waitUntil { autocompleteModel.isShowingAutocomplete(for: draft.id) })
        #expect(draft.visibleCommandSuggestions() == [.message])
        #expect(!draft.isCommandSuggestionsKeyboardActive())
        #expect(autocompleteModel.isShowingAutocomplete(for: draft.id))
        #expect(autocompleteModel.completeSelectedSuggestion(in: draft))
        #expect(draft.messageText == "/msg @alice")
    }
}
