//
// VoiceHoldUIOwnershipTests.swift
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
private final class ControllableVoiceCaptureSession: VoiceCaptureSession {
    let isLive: Bool
    private let startError: Error?
    private let gatePermission: Bool
    private let gateStart: Bool
    private let outputURL: URL?
    private(set) var permissionStarted = false
    private(set) var startCalled = false
    private(set) var finishCount = 0
    private(set) var cancelCount = 0
    private var permissionContinuation: CheckedContinuation<Bool, Never>?
    private var startContinuation: CheckedContinuation<Void, Never>?

    init(
        isLive: Bool = true,
        startError: Error? = nil,
        gatePermission: Bool = false,
        gateStart: Bool = false,
        outputURL: URL? = nil
    ) {
        self.isLive = isLive
        self.startError = startError
        self.gatePermission = gatePermission
        self.gateStart = gateStart
        self.outputURL = outputURL
    }

    func requestPermission() async -> Bool {
        permissionStarted = true
        guard gatePermission else { return true }
        return await withCheckedContinuation { continuation in
            permissionContinuation = continuation
        }
    }

    func start() async throws {
        startCalled = true
        if gateStart {
            await withCheckedContinuation { continuation in
                startContinuation = continuation
            }
        }
        if let startError {
            throw startError
        }
    }

    func finish() async -> URL? {
        finishCount += 1
        return outputURL
    }

    func cancel() async {
        cancelCount += 1
    }

    func panicCancelSynchronously() {
        cancelCount += 1
    }

    func resolvePermission(_ granted: Bool) {
        let continuation = permissionContinuation
        permissionContinuation = nil
        continuation?.resume(returning: granted)
    }

    func resolveStart() {
        let continuation = startContinuation
        startContinuation = nil
        continuation?.resume()
    }
}

@MainActor
struct VoiceHoldUIOwnershipTests {
    private static func isRecording(_ state: VoiceRecordingViewModel.State) -> Bool {
        if case .recording = state { return true }
        return false
    }

    @Test("Locked Walkie-Talkie pad hold can be stopped and sent from ContentComposerView after sheet dismissal")
    func lockedWalkieHoldCanStopAndSendFromComposerAfterSheetDismissal() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-ui-locked-send-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let noteURL = tempDir.appendingPathComponent("locked.m4a")
        try Data([0x01, 0x02, 0x03]).write(to: noteURL)

        var currentTime = Date()
        let session = ControllableVoiceCaptureSession(outputURL: noteURL)
        let vm = VoiceRecordingViewModel()
        vm.now = { currentTime }
        vm.sessionProvider = { session }

        let composerOwner = UUID()
        var padGeneration: UInt64?
        vm.start(shouldShow: true, target: .publicMesh, owner: WalkieTalkieOwner.pad)
        padGeneration = vm.holdGeneration
        let recordingStarted = await TestHelpers.waitUntil(
            { Self.isRecording(vm.state) },
            timeout: TestConstants.settleTimeout
        )
        #expect(recordingStarted)
        #expect(vm.capturedTarget == .publicMesh)

        vm.lockRecording(owner: WalkieTalkieOwner.pad)
        WalkieTalkieSheetView.handlePadDisappear(
            voiceRecordingVM: vm,
            activePadHoldGeneration: &padGeneration
        )
        #expect(vm.isLockedRecording)
        #expect(vm.isOwned(by: WalkieTalkieOwner.pad))

        // Composer HUD exposes a stop/send owner alongside cancel, and same-target mic button can stop & send.
        #expect(ContentComposerView.activeLockedStopOwner(in: vm) == AnyHashable(WalkieTalkieOwner.pad))
        #expect(
            ContentComposerView.isMicButtonShowingActiveRecording(
                in: vm,
                micOwnerID: composerOwner,
                currentTarget: .publicMesh
            )
        )

        currentTime = currentTime.addingTimeInterval(2)
        var delivered: [(URL, VoiceNoteTarget?)] = []
        ContentComposerView.handleMicTapEnded(
            in: vm,
            micOwnerID: composerOwner,
            currentTarget: .publicMesh,
            shouldCancel: false
        ) { url, target in
            delivered.append((url, target))
        }

        let deliveredNote = await TestHelpers.waitUntil(
            { delivered.count == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(deliveredNote)
        #expect(delivered.first?.0 == noteURL)
        #expect(delivered.first?.1 == .publicMesh)
        #expect(vm.state == .idle)
        #expect(vm.capturedTarget == nil)
    }

    @Test("Composer mic stays neutral during foreign holds and VoiceOver toggle cancels pending permission")
    func composerMicNeutralDuringForeignHoldsAndVoiceOverCancelsPendingPermission() async {
        let alice = PeerID(str: "aaaabbbbcccc0001")
        let composerOwner = UUID()

        // 1. System PTT or unlocked Walkie-Talkie pad hold does not paint composer mic button as active recording.
        let systemSession = ControllableVoiceCaptureSession()
        let vm = VoiceRecordingViewModel()
        vm.sessionProvider = { systemSession }

        ContentView.handleSystemPTTTransmitBegan(target: .publicMesh, voiceRecordingVM: vm)
        let startedSystem = await TestHelpers.waitUntil(
            { Self.isRecording(vm.state) },
            timeout: TestConstants.settleTimeout
        )
        #expect(startedSystem)
        #expect(
            !ContentComposerView.isMicButtonShowingActiveRecording(
                in: vm,
                micOwnerID: composerOwner,
                currentTarget: .publicMesh
            )
        )
        #expect(ContentComposerView.activeLockedStopOwner(in: vm) == nil)
        vm.cancel(owner: ContentView.SystemPTTOwner.channel)
        _ = await TestHelpers.waitUntil({ vm.state == .idle }, timeout: TestConstants.settleTimeout)

        // Unlocked Walkie pad hold (Duo split view) keeps composer mic button neutral; cross-chat locked pad also keeps @Alice mic button neutral.
        let padSession = ControllableVoiceCaptureSession()
        vm.sessionProvider = { padSession }
        vm.start(shouldShow: true, target: .publicMesh, owner: WalkieTalkieOwner.pad)
        _ = await TestHelpers.waitUntil({ Self.isRecording(vm.state) }, timeout: TestConstants.settleTimeout)
        #expect(
            !ContentComposerView.isMicButtonShowingActiveRecording(
                in: vm,
                micOwnerID: composerOwner,
                currentTarget: .publicMesh
            )
        )

        vm.lockRecording(owner: WalkieTalkieOwner.pad)
        #expect(
            !ContentComposerView.isMicButtonShowingActiveRecording(
                in: vm,
                micOwnerID: composerOwner,
                currentTarget: .privateChat(alice)
            )
        )
        vm.cancel(owner: WalkieTalkieOwner.pad)
        _ = await TestHelpers.waitUntil({ vm.state == .idle }, timeout: TestConstants.settleTimeout)

        // 2. VoiceOver accessibility toggle on composer mic cancels an owned hold still in .requestingPermission.
        let gatedPermissionSession = ControllableVoiceCaptureSession(gatePermission: true)
        vm.sessionProvider = { gatedPermissionSession }
        ContentComposerView.handleMicAccessibilityAction(
            in: vm,
            micOwnerID: composerOwner,
            canSendVoice: true,
            currentTarget: .privateChat(alice),
            completion: { _, _ in }
        )
        _ = await TestHelpers.waitUntil(
            { gatedPermissionSession.permissionStarted },
            timeout: TestConstants.settleTimeout
        )
        #expect(vm.state == .requestingPermission)
        #expect(vm.capturedTarget == .privateChat(alice))

        ContentComposerView.handleMicAccessibilityAction(
            in: vm,
            micOwnerID: composerOwner,
            canSendVoice: true,
            currentTarget: .privateChat(alice),
            completion: { _, _ in }
        )
        #expect(vm.state == .idle)
        #expect(vm.holdOwner == nil)
        #expect(vm.capturedTarget == nil)
    }

    @Test("Walkie-Talkie pad isolates locked and active presentation to capturedTarget and blocks mid-hold channel switches")
    func walkiePadIsolatesActiveAndLockedPresentationToCapturedTarget() async {
        let alice = PeerID(str: "aaaabbbbcccc0002")
        let session = ControllableVoiceCaptureSession(isLive: true)
        let vm = VoiceRecordingViewModel()
        vm.sessionProvider = { session }

        #expect(WalkieTalkieSheetView.canSwitchChannel(for: vm, allowsChannelSwitching: true))

        vm.start(shouldShow: true, target: .publicMesh, owner: WalkieTalkieOwner.pad)
        _ = await TestHelpers.waitUntil({ Self.isRecording(vm.state) }, timeout: TestConstants.settleTimeout)
        vm.lockRecording(owner: WalkieTalkieOwner.pad)

        // Channel switching is blocked while a hold is active/locked.
        #expect(!WalkieTalkieSheetView.canSwitchChannel(for: vm, allowsChannelSwitching: true))

        // Same-target Walkie-Talkie deck (.publicMesh) shows active transmission and locked controls.
        #expect(WalkieTalkieSheetView.isPadShowingActiveTransmission(for: vm, currentTarget: .publicMesh))
        #expect(WalkieTalkieSheetView.isLockedPadHoldInTarget(for: vm, currentTarget: .publicMesh))
        #expect(WalkieTalkieSheetView.secondaryControl(for: vm, currentTarget: .publicMesh) == .lockedCancel)

        // Different-target Walkie-Talkie deck (@Alice DM) must NOT disguise the public-mesh hold as @Alice's transmission or allow tap-to-send under @Alice's header.
        #expect(!WalkieTalkieSheetView.isPadShowingActiveTransmission(for: vm, currentTarget: .privateChat(alice)))
        #expect(!WalkieTalkieSheetView.isLockedPadHoldInTarget(for: vm, currentTarget: .privateChat(alice)))
        #expect(WalkieTalkieSheetView.secondaryControl(for: vm, currentTarget: .privateChat(alice)) == .foreignActiveHidden)

        var tracker = WalkiePadGestureTracker()
        var alicePadGen: UInt64?
        var offset: CGSize = .zero
        var canceling = false
        var approachingLock = false
        WalkieTalkieSheetView.handlePadDragEnded(
            canTalk: true,
            currentTarget: .privateChat(alice),
            voiceRecordingVM: vm,
            tracker: &tracker,
            activePadHoldGeneration: &alicePadGen,
            padDragOffset: &offset,
            isSlideCanceling: &canceling,
            isApproachingLock: &approachingLock,
            completion: { _, _ in }
        )
        WalkieTalkieSheetView.handlePadAccessibilityAction(
            canTalk: true,
            currentTarget: .privateChat(alice),
            voiceRecordingVM: vm,
            activePadHoldGeneration: &alicePadGen,
            completion: { _, _ in }
        )
        #expect(Self.isRecording(vm.state))
        #expect(vm.isLockedRecording)
        #expect(session.finishCount == 0)

        // Composer hold in Duo split view keeps Walkie-Talkie pad visually neutral even on the same target.
        vm.cancel(owner: WalkieTalkieOwner.pad)
        _ = await TestHelpers.waitUntil({ vm.state == .idle }, timeout: TestConstants.settleTimeout)

        let composerOwner = UUID()
        let composerSession = ControllableVoiceCaptureSession(isLive: false)
        vm.sessionProvider = { composerSession }
        vm.start(shouldShow: true, target: .publicMesh, owner: composerOwner)
        _ = await TestHelpers.waitUntil({ Self.isRecording(vm.state) }, timeout: TestConstants.settleTimeout)
        #expect(!WalkieTalkieSheetView.isPadShowingActiveTransmission(for: vm, currentTarget: .publicMesh))

        vm.cancel(owner: composerOwner)
        _ = await TestHelpers.waitUntil({ vm.state == .idle }, timeout: TestConstants.settleTimeout)
    }

    @Test("Walkie-Talkie pad rejects mid-drag auto-start after foreign hold ends and ignores idle second-pad touch-up")
    func walkiePadRejectsMidDragAutoStartAndSecondPadClobber() async {
        let vm = VoiceRecordingViewModel()
        let composerOwner = UUID()
        let sessionA = ControllableVoiceCaptureSession()
        vm.sessionProvider = { sessionA }

        // 1. Finger lands on Walkie pad while composer owns recording; releasing composer must NOT auto-start Walkie mid-drag.
        vm.start(shouldShow: true, target: .publicMesh, owner: composerOwner)
        _ = await TestHelpers.waitUntil({ Self.isRecording(vm.state) }, timeout: TestConstants.settleTimeout)

        var tracker = WalkiePadGestureTracker()
        var activeGen: UInt64?
        var dragOffset: CGSize = .zero
        var slideCancel = false
        var approachingLock = false

        WalkieTalkieSheetView.handlePadDragChanged(
            translation: .zero,
            layoutDirection: .leftToRight,
            canTalk: true,
            currentTarget: .publicMesh,
            voiceRecordingVM: vm,
            tracker: &tracker,
            activePadHoldGeneration: &activeGen,
            padDragOffset: &dragOffset,
            isSlideCanceling: &slideCancel,
            isApproachingLock: &approachingLock
        )
        #expect(activeGen == nil)

        vm.cancel(owner: composerOwner)
        _ = await TestHelpers.waitUntil({ vm.state == .idle }, timeout: TestConstants.settleTimeout)

        let sessionB = ControllableVoiceCaptureSession()
        vm.sessionProvider = { sessionB }
        WalkieTalkieSheetView.handlePadDragChanged(
            translation: CGSize(width: 2, height: -3),
            layoutDirection: .leftToRight,
            canTalk: true,
            currentTarget: .publicMesh,
            voiceRecordingVM: vm,
            tracker: &tracker,
            activePadHoldGeneration: &activeGen,
            padDragOffset: &dragOffset,
            isSlideCanceling: &slideCancel,
            isApproachingLock: &approachingLock
        )
        #expect(vm.state == .idle)
        #expect(!sessionB.permissionStarted)

        WalkieTalkieSheetView.handlePadDragEnded(
            canTalk: true,
            currentTarget: .publicMesh,
            voiceRecordingVM: vm,
            tracker: &tracker,
            activePadHoldGeneration: &activeGen,
            padDragOffset: &dragOffset,
            isSlideCanceling: &slideCancel,
            isApproachingLock: &approachingLock,
            completion: { _, _ in }
        )

        // 2. Pad #1 holds an active unlocked recording; an idle Pad #2 touch-up cannot terminate Pad #1's hold.
        WalkieTalkieSheetView.handlePadDragChanged(
            translation: .zero,
            layoutDirection: .leftToRight,
            canTalk: true,
            currentTarget: .publicMesh,
            voiceRecordingVM: vm,
            tracker: &tracker,
            activePadHoldGeneration: &activeGen,
            padDragOffset: &dragOffset,
            isSlideCanceling: &slideCancel,
            isApproachingLock: &approachingLock
        )
        _ = await TestHelpers.waitUntil({ Self.isRecording(vm.state) }, timeout: TestConstants.settleTimeout)
        #expect(activeGen == vm.holdGeneration)

        var secondPadTracker = WalkiePadGestureTracker()
        var secondPadGen: UInt64?
        var secondOffset: CGSize = .zero
        var secondCancel = false
        var secondLock = false
        WalkieTalkieSheetView.handlePadDragChanged(
            translation: .zero,
            layoutDirection: .leftToRight,
            canTalk: true,
            currentTarget: .publicMesh,
            voiceRecordingVM: vm,
            tracker: &secondPadTracker,
            activePadHoldGeneration: &secondPadGen,
            padDragOffset: &secondOffset,
            isSlideCanceling: &secondCancel,
            isApproachingLock: &secondLock
        )
        WalkieTalkieSheetView.handlePadDragEnded(
            canTalk: true,
            currentTarget: .publicMesh,
            voiceRecordingVM: vm,
            tracker: &secondPadTracker,
            activePadHoldGeneration: &secondPadGen,
            padDragOffset: &secondOffset,
            isSlideCanceling: &secondCancel,
            isApproachingLock: &secondLock,
            completion: { _, _ in }
        )

        #expect(Self.isRecording(vm.state))
        #expect(vm.isOwned(by: WalkieTalkieOwner.pad))
        #expect(sessionB.finishCount == 0)

        vm.cancel(owner: WalkieTalkieOwner.pad)
        _ = await TestHelpers.waitUntil({ vm.state == .idle }, timeout: TestConstants.settleTimeout)
    }

    @Test("VoiceRecordingViewModel clears capturedTarget when permission is denied or start fails")
    func voiceRecordingViewModelClearsCapturedTargetOnStartFailureAndDeferral() async {
        let alice = PeerID(str: "aaaabbbbcccc0003")
        let vm = VoiceRecordingViewModel()

        // 1. Permission denied clears capturedTarget.
        let deniedSession = ControllableVoiceCaptureSession(gatePermission: true)
        vm.sessionProvider = { deniedSession }
        vm.start(shouldShow: true, target: .privateChat(alice), owner: WalkieTalkieOwner.pad)
        _ = await TestHelpers.waitUntil({ deniedSession.permissionStarted }, timeout: TestConstants.settleTimeout)
        #expect(vm.capturedTarget == .privateChat(alice))

        deniedSession.resolvePermission(false)
        _ = await TestHelpers.waitUntil({ vm.state == .permissionDenied }, timeout: TestConstants.settleTimeout)
        #expect(vm.capturedTarget == nil)
        vm.showAlert = false

        // 2. Deferred start (.recordingInProgress) clears capturedTarget.
        let deferredSession = ControllableVoiceCaptureSession(
            isLive: false,
            startError: VoiceRecorder.RecorderError.recordingInProgress,
            gateStart: true
        )
        vm.sessionProvider = { deferredSession }
        vm.start(shouldShow: true, target: .privateChat(alice), owner: WalkieTalkieOwner.pad)
        _ = await TestHelpers.waitUntil({ deferredSession.startCalled }, timeout: TestConstants.settleTimeout)
        #expect(vm.capturedTarget == .privateChat(alice))

        deferredSession.resolveStart()
        _ = await TestHelpers.waitUntil({ vm.state == .idle }, timeout: TestConstants.settleTimeout)
        #expect(vm.capturedTarget == nil)
    }

    @Test("Owned Walkie-Talkie pad holds finish or cancel cleanly after an in-place DM routing-ID handoff")
    func ownedWalkiePadHoldFinishesAndCancelsAfterRoutingIDHandoff() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-ui-handoff-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let noteURL = tempDir.appendingPathComponent("handoff.m4a")
        try Data([0x0A, 0x0B, 0x0C]).write(to: noteURL)

        let shortRoutingID = PeerID(str: "1122334455667788")
        let stableRoutingID = PeerID(str: "99aabbccddeeff00")
        var currentTime = Date()
        let vm = VoiceRecordingViewModel()
        vm.now = { currentTime }

        // 1. Unlocked hold finishes on touch-up even when selectedPeerID hands off mid-press.
        let finishSession = ControllableVoiceCaptureSession(outputURL: noteURL)
        vm.sessionProvider = { finishSession }

        var tracker = WalkiePadGestureTracker()
        var activeGen: UInt64?
        var dragOffset: CGSize = .zero
        var slideCancel = false
        var approachingLock = false

        WalkieTalkieSheetView.handlePadDragChanged(
            translation: .zero,
            layoutDirection: .leftToRight,
            canTalk: true,
            currentTarget: .privateChat(shortRoutingID),
            voiceRecordingVM: vm,
            tracker: &tracker,
            activePadHoldGeneration: &activeGen,
            padDragOffset: &dragOffset,
            isSlideCanceling: &slideCancel,
            isApproachingLock: &approachingLock
        )
        _ = await TestHelpers.waitUntil({ Self.isRecording(vm.state) }, timeout: TestConstants.settleTimeout)
        #expect(activeGen == vm.holdGeneration)

        // Simulate ConversationStore in-place selection handoff from shortRoutingID to stableRoutingID.
        #expect(
            WalkieTalkieSheetView.isPadShowingActiveTransmission(
                for: vm,
                currentTarget: .privateChat(stableRoutingID),
                ownedPadHoldGeneration: activeGen
            )
        )
        #expect(
            WalkieTalkieSheetView.secondaryControl(
                for: vm,
                currentTarget: .privateChat(stableRoutingID),
                ownedPadHoldGeneration: activeGen
            ) == .activeGestureHint
        )

        currentTime = currentTime.addingTimeInterval(2)
        var delivered: [(URL, VoiceNoteTarget?)] = []
        WalkieTalkieSheetView.handlePadDragEnded(
            canTalk: true,
            currentTarget: .privateChat(stableRoutingID),
            voiceRecordingVM: vm,
            tracker: &tracker,
            activePadHoldGeneration: &activeGen,
            padDragOffset: &dragOffset,
            isSlideCanceling: &slideCancel,
            isApproachingLock: &approachingLock
        ) { url, target in
            delivered.append((url, target))
        }

        let deliveredAfterHandoff = await TestHelpers.waitUntil(
            { delivered.count == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(deliveredAfterHandoff)
        #expect(finishSession.finishCount == 1)
        #expect(vm.state == .idle)
        #expect(vm.holdOwner == nil)
        #expect(vm.capturedTarget == nil)
        #expect(activeGen == nil)

        // 2. Slide-left-to-cancel after an in-place routing-ID handoff cancels the owned recording.
        let cancelSession = ControllableVoiceCaptureSession()
        vm.sessionProvider = { cancelSession }
        WalkieTalkieSheetView.handlePadDragChanged(
            translation: .zero,
            layoutDirection: .leftToRight,
            canTalk: true,
            currentTarget: .privateChat(shortRoutingID),
            voiceRecordingVM: vm,
            tracker: &tracker,
            activePadHoldGeneration: &activeGen,
            padDragOffset: &dragOffset,
            isSlideCanceling: &slideCancel,
            isApproachingLock: &approachingLock
        )
        _ = await TestHelpers.waitUntil({ Self.isRecording(vm.state) }, timeout: TestConstants.settleTimeout)

        WalkieTalkieSheetView.handlePadDragChanged(
            translation: CGSize(width: -96, height: 0),
            layoutDirection: .leftToRight,
            canTalk: false,
            currentTarget: .privateChat(stableRoutingID),
            voiceRecordingVM: vm,
            tracker: &tracker,
            activePadHoldGeneration: &activeGen,
            padDragOffset: &dragOffset,
            isSlideCanceling: &slideCancel,
            isApproachingLock: &approachingLock
        )
        #expect(slideCancel)

        WalkieTalkieSheetView.handlePadDragEnded(
            canTalk: false,
            currentTarget: .privateChat(stableRoutingID),
            voiceRecordingVM: vm,
            tracker: &tracker,
            activePadHoldGeneration: &activeGen,
            padDragOffset: &dragOffset,
            isSlideCanceling: &slideCancel,
            isApproachingLock: &approachingLock,
            completion: { _, _ in Issue.record("Canceled hold must not deliver") }
        )
        _ = await TestHelpers.waitUntil({ cancelSession.cancelCount == 1 }, timeout: TestConstants.settleTimeout)
        #expect(vm.state == .idle)
        #expect(vm.holdOwner == nil)

        // 3. Same-sheet locked hold and VoiceOver toggle finish cleanly after routing-ID handoff.
        let lockSession = ControllableVoiceCaptureSession(outputURL: noteURL)
        vm.sessionProvider = { lockSession }
        WalkieTalkieSheetView.handlePadDragChanged(
            translation: .zero,
            layoutDirection: .leftToRight,
            canTalk: true,
            currentTarget: .privateChat(shortRoutingID),
            voiceRecordingVM: vm,
            tracker: &tracker,
            activePadHoldGeneration: &activeGen,
            padDragOffset: &dragOffset,
            isSlideCanceling: &slideCancel,
            isApproachingLock: &approachingLock
        )
        _ = await TestHelpers.waitUntil({ Self.isRecording(vm.state) }, timeout: TestConstants.settleTimeout)

        WalkieTalkieSheetView.handlePadDragChanged(
            translation: CGSize(width: 0, height: -80),
            layoutDirection: .leftToRight,
            canTalk: true,
            currentTarget: .privateChat(stableRoutingID),
            voiceRecordingVM: vm,
            tracker: &tracker,
            activePadHoldGeneration: &activeGen,
            padDragOffset: &dragOffset,
            isSlideCanceling: &slideCancel,
            isApproachingLock: &approachingLock
        )
        WalkieTalkieSheetView.handlePadDragEnded(
            canTalk: true,
            currentTarget: .privateChat(stableRoutingID),
            voiceRecordingVM: vm,
            tracker: &tracker,
            activePadHoldGeneration: &activeGen,
            padDragOffset: &dragOffset,
            isSlideCanceling: &slideCancel,
            isApproachingLock: &approachingLock,
            completion: { _, _ in }
        )
        #expect(vm.isLockedRecording)
        #expect(
            WalkieTalkieSheetView.isLockedPadHoldInTarget(
                for: vm,
                currentTarget: .privateChat(stableRoutingID),
                ownedPadHoldGeneration: activeGen
            )
        )

        currentTime = currentTime.addingTimeInterval(2)
        WalkieTalkieSheetView.handlePadAccessibilityAction(
            canTalk: true,
            currentTarget: .privateChat(stableRoutingID),
            voiceRecordingVM: vm,
            activePadHoldGeneration: &activeGen
        ) { url, target in
            delivered.append((url, target))
        }
        _ = await TestHelpers.waitUntil({ delivered.count == 2 }, timeout: TestConstants.settleTimeout)
        #expect(vm.state == .idle)
        #expect(!vm.isLockedRecording)
        #expect(activeGen == nil)
    }
}
