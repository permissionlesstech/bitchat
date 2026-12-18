//
// ConnectivityStatusTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CoreBluetooth
import Testing
@testable import bitchat

struct ConnectivityIssueTests {

    @Test("Bluetooth problems outrank tor stall and transient tor states; healthy state shows nothing")
    func resolvePrioritizesBluetoothOverTor() {
        #expect(ConnectivityIssue.resolve(bluetoothState: .poweredOff, torBlocked: true, torTransientStatus: .restarting) == .bluetoothOff)
        #expect(ConnectivityIssue.resolve(bluetoothState: .unauthorized, torBlocked: false, torTransientStatus: .starting) == .bluetoothDenied)
        #expect(ConnectivityIssue.resolve(bluetoothState: .unsupported, torBlocked: false, torTransientStatus: .restarting) == .bluetoothUnsupported)
        #expect(ConnectivityIssue.resolve(bluetoothState: .poweredOn, torBlocked: true, torTransientStatus: .restarting) == .torBlocked)
        #expect(ConnectivityIssue.resolve(bluetoothState: .poweredOn, torBlocked: false, torTransientStatus: .starting) == .torStarting)
        #expect(ConnectivityIssue.resolve(bluetoothState: .poweredOn, torBlocked: false, torTransientStatus: .restarting) == .torRestarting)
        #expect(ConnectivityIssue.resolve(bluetoothState: .poweredOn, torBlocked: false) == nil)
    }

    @Test("A starting radio must not flash a false 'bluetooth is off' banner")
    func resolveStaysQuietWhileRadioIsStarting() {
        #expect(ConnectivityIssue.resolve(bluetoothState: .unknown, torBlocked: false) == nil)
        #expect(ConnectivityIssue.resolve(bluetoothState: .resetting, torBlocked: false) == nil)
        // A tor stall or active reconnect still surfaces once known, even while the radio starts.
        #expect(ConnectivityIssue.resolve(bluetoothState: .unknown, torBlocked: true) == .torBlocked)
        #expect(ConnectivityIssue.resolve(bluetoothState: .unknown, torBlocked: false, torTransientStatus: .restarting) == .torRestarting)
    }

    @Test("Tor-only resolution prefers blocked over transient connecting states")
    func resolveTorOnlyPriority() {
        #expect(ConnectivityIssue.resolveTorOnly(torBlocked: true, torTransientStatus: .restarting) == .torBlocked)
        #expect(ConnectivityIssue.resolveTorOnly(torBlocked: false, torTransientStatus: .starting) == .torStarting)
        #expect(ConnectivityIssue.resolveTorOnly(torBlocked: false, torTransientStatus: .restarting) == .torRestarting)
        #expect(ConnectivityIssue.resolveTorOnly(torBlocked: false, torTransientStatus: nil) == nil)
    }

    @Test("The people sheet leaves Tor to an open DM or hybrid group that routes over Nostr, so a blocked Tor shows once")
    func peopleSheetLeavesTorToNostrRoutedChat() {
        #expect(ConnectivityIssue.resolveForPeopleSheet(bluetoothState: .poweredOn, torBlocked: true, openChatRoutesOverNostr: true) == nil)
        // Mesh-only chats and the people list keep the mirrored Tor banner: nothing else shows it there.
        #expect(ConnectivityIssue.resolveForPeopleSheet(bluetoothState: .poweredOn, torBlocked: true, openChatRoutesOverNostr: false) == .torBlocked)
        // Bluetooth problems still show in a Nostr-routed DM or hybrid group.
        #expect(ConnectivityIssue.resolveForPeopleSheet(bluetoothState: .poweredOff, torBlocked: true, openChatRoutesOverNostr: true) == .bluetoothOff)

        let groupID = PeerID(groupID: Data(repeating: 0x11, count: 16))
        let hybridQueuedGroup = PrivateConversationHeaderState(
            conversationPeerID: groupID,
            headerPeerID: groupID,
            displayName: "#Ops (4)",
            availability: .bluetoothConnected,
            encryptionStatus: nil,
            groupMeshReachableCount: 1,
            groupNostrReachableCount: 0,
            groupNostrQueuedCount: 2,
            groupOtherMemberCount: 3
        )
        #expect(hybridQueuedGroup.routesOverNostr)

        let hybridReachableGroup = PrivateConversationHeaderState(
            conversationPeerID: groupID,
            headerPeerID: groupID,
            displayName: "#Ops (4)",
            availability: .bluetoothConnected,
            encryptionStatus: nil,
            groupMeshReachableCount: 1,
            groupNostrReachableCount: 2,
            groupNostrQueuedCount: 0,
            groupOtherMemberCount: 3
        )
        #expect(hybridReachableGroup.routesOverNostr)

        let meshOnlyGroup = PrivateConversationHeaderState(
            conversationPeerID: groupID,
            headerPeerID: groupID,
            displayName: "#Local (3)",
            availability: .bluetoothConnected,
            encryptionStatus: nil,
            groupMeshReachableCount: 2,
            groupNostrReachableCount: 0,
            groupNostrQueuedCount: 0,
            groupOtherMemberCount: 2
        )
        #expect(!meshOnlyGroup.routesOverNostr)

        let nostrDM = PrivateConversationHeaderState(
            conversationPeerID: PeerID(str: "0123456789abcdef"),
            headerPeerID: PeerID(str: "0123456789abcdef"),
            displayName: "Alice",
            availability: .nostrQueued,
            encryptionStatus: nil
        )
        #expect(nostrDM.routesOverNostr)
    }

    @Test("Transient flag distinguishes informational progress states from degraded alerts")
    func transientClassification() {
        #expect(ConnectivityIssue.torStarting.isTransient)
        #expect(ConnectivityIssue.torRestarting.isTransient)
        #expect(!ConnectivityIssue.torBlocked.isTransient)
        #expect(!ConnectivityIssue.bluetoothOff.isTransient)
        #expect(!ConnectivityIssue.bluetoothDenied.isTransient)
        #expect(!ConnectivityIssue.bluetoothUnsupported.isTransient)
        #expect(!ConnectivityIssue.panicWipeBlocked.isTransient)
    }

    @Test("Banner actions route Bluetooth issues to Settings, Tor stalls to retry, and transient states to none")
    func resolveBannerActions() {
        #expect(ConnectivityBannerAction.resolve(for: .bluetoothOff) == .openSettings(.bluetoothPower))
        #expect(ConnectivityBannerAction.resolve(for: .bluetoothDenied) == .openSettings(.bluetooth))
        #expect(ConnectivityBannerAction.resolve(for: .torBlocked) == .retryTor)
        #expect(ConnectivityBannerAction.resolve(for: .torStarting) == .none)
        #expect(ConnectivityBannerAction.resolve(for: .torRestarting) == .none)
        #expect(ConnectivityBannerAction.resolve(for: .bluetoothUnsupported) == .none)
        #expect(ConnectivityBannerAction.resolve(for: .panicWipeBlocked) == .none)
    }
}
