//
// ConnectivityStatusTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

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

    @Test("The people sheet leaves Tor to an open DM that routes over Nostr, so a blocked Tor shows once")
    func peopleSheetLeavesTorToNostrRoutedChat() {
        #expect(ConnectivityIssue.resolveForPeopleSheet(bluetoothState: .poweredOn, torBlocked: true, openChatAvailability: .nostrQueued) == nil)
        #expect(ConnectivityIssue.resolveForPeopleSheet(bluetoothState: .poweredOn, torBlocked: true, openChatAvailability: .nostrAvailable) == nil)
        // Mesh chats and the people list keep the mirrored Tor banner: nothing else shows it there.
        #expect(ConnectivityIssue.resolveForPeopleSheet(bluetoothState: .poweredOn, torBlocked: true, openChatAvailability: .meshReachable) == .torBlocked)
        #expect(ConnectivityIssue.resolveForPeopleSheet(bluetoothState: .poweredOn, torBlocked: true, openChatAvailability: .bluetoothConnected) == .torBlocked)
        #expect(ConnectivityIssue.resolveForPeopleSheet(bluetoothState: .poweredOn, torBlocked: true, openChatAvailability: nil) == .torBlocked)
        // Bluetooth problems still show in a Nostr-routed DM.
        #expect(ConnectivityIssue.resolveForPeopleSheet(bluetoothState: .poweredOff, torBlocked: true, openChatAvailability: .nostrQueued) == .bluetoothOff)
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
