import Foundation
import Testing
@testable import bitchat
import BitFoundation

@Suite(.serialized)
@MainActor
struct ComposerDraftStoreTests {
    /// Isolate each test from leftover in-memory drafts and parallel suites.
    private func withCleanStore(_ body: @MainActor () -> Void) async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            ComposerDraftStore.replaceAllForTesting([:])
            defer { ComposerDraftStore.replaceAllForTesting([:]) }
            body()
        }
    }

    @Test func emptyDraftIsNotStored() async {
        await withCleanStore {
            ComposerDraftStore.save("hello", for: .mesh)
            ComposerDraftStore.save("   ", for: .mesh)
            // Whitespace-only is still a draft the user typed; empty string clears.
            ComposerDraftStore.save("", for: .mesh)
            #expect(ComposerDraftStore.load(.mesh).isEmpty)
            #expect(ComposerDraftStore.countForTesting() == 0)
        }
    }

    @Test func draftsAreIsolatedPerConversation() async {
        await withCleanStore {
            let peer = PeerID(str: "aabbccddeeff0011")
            ComposerDraftStore.save("mesh draft", for: .mesh)
            ComposerDraftStore.save("geo draft", for: .location(geohash: "u4pruy"))
            ComposerDraftStore.save("dm draft", for: .privateChat(stableID: peer.id))

            #expect(ComposerDraftStore.load(.mesh) == "mesh draft")
            #expect(ComposerDraftStore.load(.location(geohash: "u4pruy")) == "geo draft")
            #expect(ComposerDraftStore.load(.privateChat(stableID: peer.id)) == "dm draft")
            #expect(ComposerDraftStore.load(.location(geohash: "other")).isEmpty)
        }
    }

    @Test func geohashKeysAreCaseInsensitive() async {
        await withCleanStore {
            ComposerDraftStore.save("city chat", for: .location(geohash: "U4PRUY"))
            #expect(ComposerDraftStore.load(.location(geohash: "u4pruy")) == "city chat")
        }
    }

    @Test func keyFromPeerPrefersFingerprintWhenPresent() {
        let peer = PeerID(str: "aabbccddeeff0011")
        let withFP = ComposerDraftStore.Key.from(
            peerID: peer,
            fingerprint: "deadbeefcafebabe",
            channel: .location(GeohashChannel(level: .city, geohash: "u4pruy"))
        )
        #expect(withFP == .privateChat(stableID: "deadbeefcafebabe"))

        let withoutFP = ComposerDraftStore.Key.from(
            peerID: peer,
            fingerprint: nil,
            channel: .mesh
        )
        #expect(withoutFP == .privateChat(stableID: peer.id))
    }

    @Test func longDraftsAreTruncated() async {
        await withCleanStore {
            let long = String(repeating: "a", count: ComposerDraftStore.maxDraftLength + 50)
            ComposerDraftStore.save(long, for: .mesh)
            #expect(ComposerDraftStore.load(.mesh).count == ComposerDraftStore.maxDraftLength)
        }
    }

    @Test func privateDraftAndReplyFollowPeerAcrossBothHandoffs() {
        let model = ComposerDraftModel()
        let stable = PeerID(hexData: Data(repeating: 0x83, count: 32))
        let short = stable.toShort()
        let reply = MessageReplyTarget(messageID: "original", sender: "Pat", content: "Meet here?")
        model.switchPrivateDraft(from: nil, to: short, fingerprint: nil, channel: .mesh)
        model.replaceText("On my way")
        model.setReplyTarget(reply)

        model.switchPrivateDraft(from: short, to: stable, fingerprint: nil, channel: .mesh)
        #expect(model.messageText == "On my way")
        #expect(model.replyTarget == reply)
        model.switchPrivateDraft(from: stable, to: short, fingerprint: nil, channel: .mesh)
        #expect(model.messageText == "On my way")
        #expect(model.replyTarget == reply)

        let other = PeerID(hexData: Data(repeating: 0x72, count: 32))
        model.switchPrivateDraft(from: short, to: other, fingerprint: nil, channel: .mesh)
        #expect(model.messageText.isEmpty)
        #expect(model.replyTarget == nil)
    }

    @Test func accountHandoffWithEmptyComposerKeepsSavedDraftOfNewThread() {
        let account = PeerID(nostr_: String(repeating: "ab", count: 32))
        let stable = PeerID(hexData: Data(repeating: 0x41, count: 32))
        let model = ComposerDraftModel()
        model.switchPrivateDraft(from: nil, to: stable, fingerprint: nil, channel: .mesh)
        model.replaceText("saved on stable")
        model.switchPrivateDraft(from: stable, to: account, fingerprint: nil, channel: .mesh)
        #expect(model.messageText.isEmpty)

        model.switchPrivateDraft(
            from: account, to: stable, fingerprint: nil, channel: .mesh,
            isAuthenticatedAccountHandoff: { _, _ in true }
        )
        #expect(model.messageText == "saved on stable")
    }

    @Test func resetClearsAllDrafts() async {
        await withCleanStore {
            ComposerDraftStore.save("keep quiet", for: .mesh)
            ComposerDraftStore.reset()
            #expect(ComposerDraftStore.load(.mesh).isEmpty)
            #expect(ComposerDraftStore.countForTesting() == 0)
        }
    }

    @Test func maxDraftCountEvictsOldestKeys() async {
        await withCleanStore {
            for index in 0..<ComposerDraftStore.maxDraftCount {
                ComposerDraftStore.save(
                    "d\(index)",
                    for: .location(geohash: String(format: "gh%04d", index))
                )
            }
            ComposerDraftStore.save("newest", for: .mesh)
            #expect(ComposerDraftStore.countForTesting() == ComposerDraftStore.maxDraftCount)
            #expect(ComposerDraftStore.load(.mesh) == "newest")
        }
    }

    @Test func clearingDraftRemovesKeySoItDoesNotResurrect() async {
        await withCleanStore {
            ComposerDraftStore.save("old text", for: .mesh)
            ComposerDraftStore.save("", for: .mesh)
            #expect(ComposerDraftStore.load(.mesh).isEmpty)
        }
    }
}
