//
// DuoSplitPolicyTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import SwiftUI
import XCTest
@testable import bitchat

final class DuoSplitPolicyTests: XCTestCase {
    func test_peopleSheetPresentationPolicySuppressesSheetInSplitMode() {
        let peer = PeerID(str: "0102030405060708")
        XCTAssertFalse(
            PeopleSheetPresentationPolicy.shouldPresentPeopleSheet(
                isSplitLayout: true,
                showWalkieTalkieSheet: false,
                showSidebar: true,
                selectedPrivatePeerID: peer
            )
        )
        XCTAssertTrue(
            PeopleSheetPresentationPolicy.shouldPresentPeopleSheet(
                isSplitLayout: false,
                showWalkieTalkieSheet: false,
                showSidebar: false,
                selectedPrivatePeerID: peer
            )
        )
        // While a root image lightbox is presented, ContentView must defer
        // presenting ContentPeopleSheetView so UIKit never rejects the sheet
        // and triggers endConversation() on fold or notification routing.
        XCTAssertFalse(
            PeopleSheetPresentationPolicy.shouldPresentPeopleSheet(
                isSplitLayout: false,
                showWalkieTalkieSheet: false,
                isRootImagePreviewPresented: true,
                showSidebar: false,
                selectedPrivatePeerID: peer
            )
        )

        // When a DM opened via People or a sender profile (`showSidebar == true`)
        // navigates to a Place room, dismissing Place-blocking sheet state alongside
        // clearing `selectedPrivatePeerID` dismisses the People sheet completely.
        var sheets = ContentSheetState(showSidebar: true, showPlacePeople: true)
        XCTAssertTrue(
            PeopleSheetPresentationPolicy.shouldPresentPeopleSheet(
                isSplitLayout: false,
                showWalkieTalkieSheet: false,
                showSidebar: sheets.showSidebar,
                selectedPrivatePeerID: nil
            )
        )
        sheets.dismissForPlaceRoomNavigation()
        XCTAssertFalse(sheets.showSidebar)
        XCTAssertFalse(sheets.showPlacePeople)
        XCTAssertFalse(
            PeopleSheetPresentationPolicy.shouldPresentPeopleSheet(
                isSplitLayout: false,
                showWalkieTalkieSheet: false,
                showSidebar: sheets.showSidebar,
                selectedPrivatePeerID: nil
            )
        )
    }

    func test_layoutDrivenDismissalDoesNotEndConversation() {
        XCTAssertFalse(
            PeopleSheetPresentationPolicy.shouldEndConversationOnSheetDismiss(
                scenePhase: .active,
                isBluetoothAlertPresented: false,
                isVoiceAlertPresented: false,
                isSplitLayout: true
            )
        )
        XCTAssertTrue(
            PeopleSheetPresentationPolicy.shouldEndConversationOnSheetDismiss(
                scenePhase: .active,
                isBluetoothAlertPresented: false,
                isVoiceAlertPresented: false,
                isSplitLayout: false
            )
        )
        XCTAssertFalse(
            PeopleSheetPresentationPolicy.shouldEndConversationOnSheetDismiss(
                scenePhase: .background,
                isBluetoothAlertPresented: false,
                isVoiceAlertPresented: false,
                isSplitLayout: false
            )
        )
        XCTAssertFalse(
            PeopleSheetPresentationPolicy.shouldEndConversationOnSheetDismiss(
                scenePhase: .active,
                isBluetoothAlertPresented: false,
                isVoiceAlertPresented: false,
                isShareImportAlertPresented: true,
                isSplitLayout: false
            )
        )
    }

    func test_shareImportAlertPreservesContactDetailOnSheetReconciliation() {
        let peer = PeerID(str: "0102030405060708")
        XCTAssertFalse(
            PeopleSheetPresentationPolicy.shouldClearContactDetailOnPeopleSheetDismiss(
                scenePhase: .active,
                isBluetoothAlertPresented: false,
                isVoiceAlertPresented: false,
                isShareImportAlertPresented: true,
                isSplitLayout: false,
                selectedPrivatePeerID: peer
            )
        )
    }

    func test_peopleSheetDismissClearsContactDetailExceptOnSplitUnfold() {
        let peer = PeerID(str: "0102030405060708")

        // User swipes down on the people/DM sheet: contact detail must clear so
        // it never falls through and re-presents on the root view.
        XCTAssertTrue(
            PeopleSheetPresentationPolicy.shouldClearContactDetailOnPeopleSheetDismiss(
                scenePhase: .active,
                isBluetoothAlertPresented: false,
                isVoiceAlertPresented: false,
                isSplitLayout: false,
                selectedPrivatePeerID: peer
            )
        )
        // Dismissing the People list (no DM open) always clears contact detail.
        XCTAssertTrue(
            PeopleSheetPresentationPolicy.shouldClearContactDetailOnPeopleSheetDismiss(
                scenePhase: .inactive,
                isBluetoothAlertPresented: false,
                isVoiceAlertPresented: false,
                isSplitLayout: false,
                selectedPrivatePeerID: nil
            )
        )
        // Unfolding into split layout preserves the contact detail for the inline pane.
        XCTAssertFalse(
            PeopleSheetPresentationPolicy.shouldClearContactDetailOnPeopleSheetDismiss(
                scenePhase: .active,
                isBluetoothAlertPresented: false,
                isVoiceAlertPresented: false,
                isSplitLayout: true,
                selectedPrivatePeerID: peer
            )
        )
        // Root contact sheet is suppressed while people sheet or walkie-talkie is up.
        XCTAssertFalse(
            PeopleSheetPresentationPolicy.shouldPresentRootContactDetailSheet(
                showingContactFor: peer,
                isPeopleSheetPresented: true,
                showWalkieTalkieSheet: false
            )
        )
        XCTAssertFalse(
            PeopleSheetPresentationPolicy.shouldPresentRootContactDetailSheet(
                showingContactFor: peer,
                isPeopleSheetPresented: false,
                showWalkieTalkieSheet: true
            )
        )
        XCTAssertTrue(
            PeopleSheetPresentationPolicy.shouldPresentRootContactDetailSheet(
                showingContactFor: peer,
                isPeopleSheetPresented: false,
                showWalkieTalkieSheet: false
            )
        )
    }

    func test_splitTransitionPolicyClearsDMOnRootTabSwitchOnlyWhenSplit() {
        let peer = PeerID(str: "0102030405060708")
        XCTAssertTrue(
            SplitTransitionPolicy.shouldClearPrivateConversationOnTabSwitch(
                isSplitLayout: true,
                from: .chats,
                to: .nearby,
                selectedPrivatePeerID: peer
            )
        )
        XCTAssertFalse(
            SplitTransitionPolicy.showSidebarAfterLayoutChange(
                toSplit: true,
                selectedPrivatePeerID: peer
            )
        )
        XCTAssertFalse(
            SplitTransitionPolicy.showSidebarAfterLayoutChange(
                toSplit: false,
                selectedPrivatePeerID: nil
            )
        )
        XCTAssertFalse(
            SplitTransitionPolicy.shouldClearPrivateConversationOnTabSwitch(
                isSplitLayout: false,
                from: .chats,
                to: .nearby,
                selectedPrivatePeerID: peer
            )
        )
        XCTAssertFalse(
            SplitTransitionPolicy.shouldClearPrivateConversationOnTabSwitch(
                isSplitLayout: true,
                from: .chats,
                to: .chats,
                selectedPrivatePeerID: peer
            )
        )
    }

    func test_geoDMClosesWhenPlaceChangesButMeshDMStaysOpen() {
        let geoDM = PeerID(nostr_: String(repeating: "ab", count: 32))
        let meshDM = PeerID(str: "0102030405060708")

        XCTAssertTrue(
            SplitTransitionPolicy.shouldCloseGeoDMOnPlaceChange(
                oldGeohash: "u4pruy",
                newGeohash: "9q8yyk",
                selectedPrivatePeerID: geoDM
            )
        )
        XCTAssertFalse(
            SplitTransitionPolicy.shouldCloseGeoDMOnPlaceChange(
                oldGeohash: "u4pruy",
                newGeohash: "U4PRUY",
                selectedPrivatePeerID: geoDM
            )
        )
        XCTAssertFalse(
            SplitTransitionPolicy.shouldCloseGeoDMOnPlaceChange(
                oldGeohash: "u4pruy",
                newGeohash: "9q8yyk",
                selectedPrivatePeerID: meshDM
            )
        )
    }

    func test_composerDraftKeyDerivesNoiseFingerprintFrom64HexPeerID() {
        let keyBytes = Data(repeating: 0x42, count: 32)
        let noisePeer = PeerID(hexData: keyBytes)
        let expectedFingerprint = keyBytes.sha256Fingerprint()

        let fromNoisePeer = ComposerDraftStore.Key.from(
            peerID: noisePeer,
            fingerprint: nil,
            channel: .mesh
        )
        let fromShortPeerWithFingerprint = ComposerDraftStore.Key.from(
            peerID: PeerID(str: "0102030405060708"),
            fingerprint: expectedFingerprint,
            channel: .mesh
        )
        XCTAssertEqual(fromNoisePeer, fromShortPeerWithFingerprint)
    }

    func test_conversationTargetAndMediaDestinationPermissions() {
        let geo = GeohashChannel(level: .neighborhood, geohash: "u4pruy")
        let geoDM = PeerID(nostr_: String(repeating: "cd", count: 32))
        let meshDM = PeerID(str: "0102030405060708")
        let group = PeerID(str: "group_0123456789abcdef0123456789abcdef")

        XCTAssertTrue(MediaDestination.from(selectedPeerID: nil, activeChannel: .mesh).allowsImages)
        XCTAssertFalse(MediaDestination.from(selectedPeerID: nil, activeChannel: .location(geo)).allowsImages)
        XCTAssertTrue(MediaDestination.from(selectedPeerID: meshDM, activeChannel: .location(geo)).allowsImages)
        XCTAssertFalse(MediaDestination.from(selectedPeerID: geoDM, activeChannel: .location(geo)).allowsImages)
        XCTAssertFalse(MediaDestination.from(selectedPeerID: group, activeChannel: .mesh).allowsImages)
        XCTAssertTrue(MediaDestination.from(selectedPeerID: group, activeChannel: .mesh).allowsVoice)
    }

    func test_screenshotResponseInSplitLayout() {
        // Places Town Square with GeoDM open beside Place Chat: warn locally AND forward DM notice.
        XCTAssertEqual(
            AppRuntime.resolveScreenshotResponse(
                isAppInfoPresented: false,
                hasPrivateChatOpen: true,
                isLocationChannelActive: true,
                splitLayoutShowsLocation: true
            ),
            .warnLocallyAndForwardToChat
        )
        // Places directory / Place Chat + Feed with no DM: warn locally only.
        XCTAssertEqual(
            AppRuntime.resolveScreenshotResponse(
                isAppInfoPresented: false,
                hasPrivateChatOpen: false,
                isLocationChannelActive: false,
                splitLayoutShowsLocation: true
            ),
            .warnLocally
        )
        // Nearby #mesh + DM: no location revealed, forward DM notice only.
        XCTAssertEqual(
            AppRuntime.resolveScreenshotResponse(
                isAppInfoPresented: false,
                hasPrivateChatOpen: true,
                isLocationChannelActive: false,
                splitLayoutShowsLocation: false
            ),
            .forwardToChat
        )
    }

    @MainActor
    func test_voiceRecordingControlRemovedRespectsHoldOwner() async {
        let vm = VoiceRecordingViewModel()
        final class StubSession: VoiceCaptureSession, @unchecked Sendable {
            var isLive: Bool { false }
            var onAudioLevel: (@Sendable (Float) -> Void)?
            var cancelCount = 0
            func requestPermission() async -> Bool { true }
            func start() async throws {}
            func finish() async -> URL? { nil }
            func cancel() async { cancelCount += 1 }
            func panicCancelSynchronously() { cancelCount += 1 }
        }
        let session = StubSession()
        vm.sessionProvider = { session }

        let ownerA = UUID()
        let ownerB = UUID()
        vm.start(shouldShow: true, target: .publicMesh, owner: ownerA)
        let becameActive = await TestHelpers.waitUntil({ vm.state.isActive })
        XCTAssertTrue(becameActive)
        XCTAssertTrue(vm.state.isActive)
        XCTAssertEqual(vm.holdOwner, AnyHashable(ownerA))

        // Departing control B must NOT cancel owner A's active hold.
        vm.controlRemoved(owner: ownerB)
        XCTAssertTrue(vm.state.isActive)

        // Owner A disappearing cancels its own hold.
        vm.controlRemoved(owner: ownerA)
        XCTAssertEqual(vm.state, .idle)
        XCTAssertNil(vm.holdOwner)
    }

    @MainActor
    func test_voiceRecordingDeliversReleasedNoteEvenWhenNextPressStartsButDropsOnPanic() async throws {
        let tempDir = FileManager.default.temporaryDirectory
        let firstFile = tempDir.appendingPathComponent("duo-note-1-\(UUID().uuidString).m4a")
        let secondFile = tempDir.appendingPathComponent("duo-note-2-\(UUID().uuidString).m4a")
        try Data("audio-payload".utf8).write(to: firstFile)
        try Data("audio-payload-2".utf8).write(to: secondFile)
        defer {
            try? FileManager.default.removeItem(at: firstFile)
            try? FileManager.default.removeItem(at: secondFile)
        }

        final class DelayedFinishSession: VoiceCaptureSession, @unchecked Sendable {
            var isLive: Bool { false }
            var onAudioLevel: (@Sendable (Float) -> Void)?
            let outputURL: URL
            init(outputURL: URL) { self.outputURL = outputURL }
            func requestPermission() async -> Bool { true }
            func start() async throws {}
            func finish() async -> URL? {
                try? await Task.sleep(nanoseconds: 80_000_000)
                return outputURL
            }
            func cancel() async {}
            func panicCancelSynchronously() {}
        }

        let vm = VoiceRecordingViewModel()
        var sessionQueue = [
            DelayedFinishSession(outputURL: firstFile),
            DelayedFinishSession(outputURL: secondFile)
        ]
        vm.sessionProvider = { sessionQueue.removeFirst() }
        // The test moves this clock to pass VoiceRecorder.minRecordingDuration without a sleep.
        var now = Date()
        vm.now = { now }

        var delivered: [URL] = []
        vm.start(shouldShow: true, target: .publicMesh)
        let firstIsRecording = await TestHelpers.waitUntil({ vm.state == .recording(startDate: now) })
        XCTAssertTrue(firstIsRecording)
        now = now.addingTimeInterval(2)
        vm.finish { url, _ in delivered.append(url) }

        // Start a second press immediately while the first note is finalizing.
        vm.start(shouldShow: true, target: .publicMesh)
        _ = await TestHelpers.waitUntil({ !delivered.isEmpty })
        XCTAssertEqual(delivered, [firstFile], "Released note should deliver even after a newer press starts.")

        // Now release second note and trigger panicWipe() before finalize completes: must NOT deliver.
        let secondIsRecording = await TestHelpers.waitUntil({ vm.state == .recording(startDate: now) })
        XCTAssertTrue(secondIsRecording)
        now = now.addingTimeInterval(2)
        vm.finish { url, _ in delivered.append(url) }
        vm.panicWipe()
        // A blocked finalize deletes the file. A broken one delivers it. Wait for one of the two.
        _ = await TestHelpers.waitUntil({
            delivered.count > 1 || !FileManager.default.fileExists(atPath: secondFile.path)
        })
        XCTAssertEqual(delivered, [firstFile], "Panic wipe must block in-flight note delivery.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: secondFile.path), "Panic wipe must delete the blocked note.")
    }
}
