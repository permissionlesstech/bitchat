//
// PlaceFeedDraftTests.swift
// bitchatTests
//
// The unsent Place Feed post must outlive the feed view, stay with its place,
// and disappear on a panic wipe or an identity change.
//

import Foundation
import Testing
@testable import bitchat

@MainActor
struct PlaceFeedDraftTests {
    private func makePhoto(_ name: String = "a") throws -> NostrProtocol.MediaAttachment {
        NostrProtocol.MediaAttachment(
            url: try #require(URL(string: "https://media.example/\(name).jpg")),
            mimeType: "image/jpeg",
            sha256Hex: String(repeating: "a", count: 64),
            sizeBytes: 10,
            dimensions: nil
        )
    }

    /// A post with no field at its default value.
    private func fill(_ draft: PlaceFeedDraft, text: String = "market at noon") throws {
        draft.text.text = text
        draft.expiry = .hours1
        draft.identityMode = .publicHandle
        draft.attachments = [try makePhoto()]
    }

    private func expectDefaults(_ draft: PlaceFeedDraft, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(draft.text.text.isEmpty, sourceLocation: sourceLocation)
        #expect(draft.expiry == .permanent, sourceLocation: sourceLocation)
        #expect(draft.identityMode == .placePersona, sourceLocation: sourceLocation)
        #expect(draft.attachments.isEmpty, sourceLocation: sourceLocation)
    }

    @Test("A rebuilt feed view shows the same post")
    func rebuiltViewKeepsThePost() throws {
        let draft = PlaceFeedDraft()
        draft.open("u2", isPublicHandleEnabled: true)
        try fill(draft)

        // On a layout change, the new view appears before the old one leaves.
        draft.open("u2", isPublicHandleEnabled: true)
        draft.resetIfEmpty()

        #expect(draft.text.text == "market at noon")
        #expect(draft.expiry == .hours1)
        #expect(draft.identityMode == .publicHandle)
        #expect(draft.attachments == [try makePhoto()])
    }

    @Test("Each place has its own post")
    func eachPlaceHasItsOwnPost() throws {
        let draft = PlaceFeedDraft()
        draft.open("u2", isPublicHandleEnabled: true)
        try fill(draft)

        draft.open("9q", isPublicHandleEnabled: true)
        expectDefaults(draft)
        draft.text.text = "other place"

        draft.open("u2", isPublicHandleEnabled: true)
        #expect(draft.text.text == "market at noon")
        #expect(draft.expiry == .hours1)
        #expect(draft.identityMode == .publicHandle)
        #expect(draft.attachments == [try makePhoto()])

        draft.open("9q", isPublicHandleEnabled: true)
        #expect(draft.text.text == "other place")
        #expect(draft.identityMode == .placePersona)
    }

    @Test("Without a post, the next visit starts with the place persona")
    func emptyPostGoesBackToDefaults() {
        let draft = PlaceFeedDraft()
        draft.open("u2", isPublicHandleEnabled: true)
        draft.text.text = " \n"
        draft.expiry = .hours1
        draft.identityMode = .publicHandle

        draft.open("9q", isPublicHandleEnabled: true)
        draft.open("u2", isPublicHandleEnabled: true)
        expectDefaults(draft)

        draft.expiry = .hours1
        draft.identityMode = .publicHandle
        draft.resetIfEmpty()
        expectDefaults(draft)
    }

    @Test("A photo without text is a post")
    func photoAloneIsKept() throws {
        let draft = PlaceFeedDraft()
        draft.open("u2", isPublicHandleEnabled: false)
        draft.attachments = [try makePhoto()]

        draft.resetIfEmpty()
        #expect(draft.attachments.count == 1)

        draft.open("9q", isPublicHandleEnabled: false)
        draft.open("u2", isPublicHandleEnabled: false)
        #expect(draft.attachments.count == 1)
    }

    @Test("A new identity drops the photos that the old one signed")
    func identityChangeDropsPhotos() throws {
        let draft = PlaceFeedDraft()
        draft.open("u2", isPublicHandleEnabled: true)
        try fill(draft)

        draft.identityMode = .publicHandle
        #expect(draft.attachments.count == 1)

        draft.identityMode = .placePersona
        #expect(draft.attachments.isEmpty)
        #expect(draft.text.text == "market at noon")
    }

    @Test("With the public handle off, a post goes back to the place persona", arguments: [true, false])
    func disabledHandleDropsPublicIdentity(whileOpen: Bool) throws {
        let draft = PlaceFeedDraft()
        draft.open("u2", isPublicHandleEnabled: true)
        try fill(draft)
        if !whileOpen {
            draft.open("9q", isPublicHandleEnabled: true)
        }

        draft.open("u2", isPublicHandleEnabled: false)

        #expect(draft.identityMode == .placePersona)
        #expect(draft.attachments.isEmpty)
        #expect(draft.text.text == "market at noon")
        #expect(draft.expiry == .hours1)
    }

    @Test("A panic wipe clears the open post and the posts of other places")
    func panicWipeClearsEveryPlace() throws {
        let window = ComposerDraftModel()
        window.placeFeed.open("u2", isPublicHandleEnabled: true)
        try fill(window.placeFeed)
        window.placeFeed.open("9q", isPublicHandleEnabled: true)
        try fill(window.placeFeed)

        window.resetForPanic()

        expectDefaults(window.placeFeed)
        #expect(window.placeFeed.place == nil)
        for place in ["u2", "9q"] {
            window.placeFeed.open(place, isPublicHandleEnabled: true)
            expectDefaults(window.placeFeed)
        }
    }

    @Test("A new identity clears the posts, only for its own source")
    func identityReplacementClearsEveryPlace() throws {
        let center = NotificationCenter()
        let source = NSObject()
        let window = ComposerDraftModel(notificationCenter: center, identityResetSource: source)
        window.placeFeed.open("u2", isPublicHandleEnabled: true)
        try fill(window.placeFeed)
        window.placeFeed.open("9q", isPublicHandleEnabled: true)
        try fill(window.placeFeed)

        center.post(name: ComposerDraftModel.resetForIdentityChangeNotification, object: NSObject())
        #expect(window.placeFeed.text.text == "market at noon")

        center.post(name: ComposerDraftModel.resetForIdentityChangeNotification, object: source)
        expectDefaults(window.placeFeed)

        // The feed can still be on screen, so its place stays open.
        #expect(window.placeFeed.place == "9q")
        window.placeFeed.open("u2", isPublicHandleEnabled: true)
        expectDefaults(window.placeFeed)
    }

    @Test("Two windows do not share a post")
    func windowsAreSeparate() {
        let windowA = ComposerDraftModel()
        let windowB = ComposerDraftModel()
        windowA.placeFeed.open("u2", isPublicHandleEnabled: true)
        windowB.placeFeed.open("u2", isPublicHandleEnabled: true)

        windowA.placeFeed.text.text = "window A"

        #expect(windowB.placeFeed.text.text.isEmpty)
    }
}
