//
// SystemPTTRemoteSpeakerTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

#if os(iOS)
import BitFoundation
import Foundation
import Testing
@testable import bitchat

extension WalkieTalkieTests {
    @Test("SystemPTTChannelManager deduplicates remote speakers, clears on leave/switch, and ignores restored or idle channels")
    @MainActor
    func test_systemPTTRemoteSpeakerLifecycleAndDeduplication() {
        var participantEvents: [(speaker: String?, uuid: UUID)] = []
        var isStealth = false
        let manager = SystemPTTChannelManager(
            isRuntimeAvailable: { true },
            isStealthModeProvider: { isStealth }
        )
        manager.setRemoteParticipantHandler = { speaker, uuid in
            participantEvents.append((speaker: speaker, uuid: uuid))
        }

        let mesh = SystemPTTChannelInfo(
            channelKey: "mesh.public",
            displayName: "Nearby (#mesh)",
            target: .publicMesh
        )
        let aliceDM = SystemPTTChannelInfo(
            channelKey: "fp-alice",
            displayName: "@alice",
            target: .privateChat(PeerID(str: "aaaabbbbcccc0001"))
        )

        // Reporting while idle caches desired speaker without dispatching to PTChannelManager.
        manager.reportRemoteSpeaker("bob")
        #expect(participantEvents.isEmpty)

        // Activating #mesh reconciles the cached speaker once; duplicate reports do not re-emit.
        manager.joinChannel(mesh)
        #expect(participantEvents.count == 1)
        #expect(participantEvents.last?.speaker == "bob")
        #expect(participantEvents.last?.uuid == mesh.channelUUID)

        manager.reportRemoteSpeaker("bob")
        #expect(participantEvents.count == 1)

        // Switching directly to @Alice clears the active speaker on #mesh before activating @Alice.
        participantEvents.removeAll()
        manager.joinChannel(aliceDM)
        #expect(participantEvents.count == 1)
        #expect(participantEvents[0].speaker == nil)
        #expect(participantEvents[0].uuid == mesh.channelUUID)

        // Duplicate `nil` reports on a quiet newly joined channel emit nothing.
        manager.reportRemoteSpeaker(nil)
        #expect(participantEvents.count == 1)

        // Reporting "alice" on @Alice emits once, and `leaveCurrentChannel()` clears `aliceDM.channelUUID`
        // BEFORE nil-ing `activeChannel` (so a post-leave `reportRemoteSpeaker(nil)` is not lost).
        participantEvents.removeAll()
        manager.reportRemoteSpeaker("alice")
        #expect(participantEvents.count == 1)
        #expect(participantEvents[0].speaker == "alice")
        #expect(participantEvents[0].uuid == aliceDM.channelUUID)

        manager.leaveCurrentChannel()
        #expect(participantEvents.count == 2)
        #expect(participantEvents[1].speaker == nil)
        #expect(participantEvents[1].uuid == aliceDM.channelUUID)

        // Post-leave `reportRemoteSpeaker(nil)` is a clean no-op.
        manager.reportRemoteSpeaker(nil)
        #expect(participantEvents.count == 2)

        // Stealth Mode redacts speaker names passed through `reportRemoteSpeaker`.
        participantEvents.removeAll()
        isStealth = true
        manager.joinChannel(aliceDM)
        manager.reportRemoteSpeaker("alice")
        #expect(participantEvents.count == 1)
        #expect(participantEvents[0].speaker == SystemPTTChannelManager.redactedSpeakerName)
        #expect(participantEvents[0].speaker?.contains("alice") == false)
        manager.leaveCurrentChannel()
        #expect(participantEvents.count == 2)
        #expect(participantEvents[1].speaker == nil)

        // iOS-restored channel (`handleDidJoin` with `activeChannel == nil`) never emits speaker names.
        participantEvents.removeAll()
        isStealth = false
        let restoredUUID = UUID()
        manager.handleDidJoin(channelUUID: restoredUUID)
        #expect(manager.isActive)
        #expect(manager.activeChannel == nil)
        manager.reportRemoteSpeaker("mallory")
        #expect(participantEvents.isEmpty)
        manager.leaveCurrentChannel()
        #expect(participantEvents.isEmpty)
    }

    @Test("Failed speaker sets and clears are retried, then deduplicated")
    @MainActor
    func test_systemPTTRetriesFailedSpeakerUpdates() {
        enum TransientFailure: Error { case update }
        let manager = SystemPTTChannelManager(isRuntimeAvailable: { true }, isStealthModeProvider: { false })
        var attempts: [String?] = []
        manager.setRemoteParticipantHandler = { speaker, _ in
            attempts.append(speaker)
            if attempts.count == 1 || attempts.count == 3 { throw TransientFailure.update }
        }
        manager.joinChannel(SystemPTTChannelInfo(
            channelKey: "mesh.public", displayName: "Nearby (#mesh)", target: .publicMesh
        ))
        manager.reportRemoteSpeaker("bob")
        manager.reportRemoteSpeaker("bob")
        manager.reportRemoteSpeaker("bob")
        manager.reportRemoteSpeaker(nil)
        manager.reportRemoteSpeaker(nil)
        manager.reportRemoteSpeaker(nil)
        #expect(attempts == ["bob", "bob", nil, nil])
    }

}
#endif
