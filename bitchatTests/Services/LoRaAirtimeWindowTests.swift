//
// LoRaAirtimeWindowTests.swift
// bitchatTests
//
// Regression coverage for Band 3 (`LoRaBridgeService`) rolling 60-second airtime
// telemetry consistency, autonomous window expiry, no-op control guards, and
// coalesced `@Published` updates (follow-up to #2410).
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Combine
import Foundation
import Testing
@testable import bitchat

@MainActor
private final class StubLoRaBackend: LoRaRadioBackend {
    var onDiscoveredDevice: (@MainActor (LoRaHardwareDevice) -> Void)?
    var onConnectionStateChanged: (@MainActor (LoRaConnectionState) -> Void)?
    var onReceivedAirPayload: (@MainActor (Data, LoRaRadioProtocol) -> Void)?

    private(set) var transmittedFrameCount = 0

    func startScanning() {
        onConnectionStateChanged?(.scanning)
    }

    func stopScanning() {
        onConnectionStateChanged?(.disconnected)
    }

    func connect(deviceID: String) {
        let device = LoRaHardwareDevice(
            id: deviceID,
            name: "Heltec-\(deviceID)",
            radioProtocol: .meshtastic,
            rssi: -60
        )
        onConnectionStateChanged?(.connected(device: device))
    }

    func disconnect() {
        onConnectionStateChanged?(.disconnected)
    }

    @discardableResult
    func transmitAirPayload(
        _ chunkBytes: Data,
        packetID _: UInt32,
        protocolUsed _: LoRaRadioProtocol
    ) -> Bool {
        guard !chunkBytes.isEmpty else { return false }
        transmittedFrameCount += 1
        return true
    }
}

private func makeAirtimeTestDefaults() -> (UserDefaults, String) {
    let suite = "chat.bitchat.lora.airtime.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    return (defaults, suite)
}

@Suite("Band 3 - LoRa Airtime Window & Publish Hygiene")
@MainActor
struct LoRaAirtimeWindowTests {
    @Test func airtimeBudgetSnapshotKeepsCountAndFractionConsistentAcrossExpiryAndDisconnectedPresetChange() {
        let (defaults, suite) = makeAirtimeTestDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        var currentNow = Date(timeIntervalSince1970: 1_800_800_000)
        let backend = StubLoRaBackend()
        let bridge = LoRaBridgeService(backend: backend, now: { currentNow }, userDefaults: defaults)
        bridge.scheduleAirtimeExpiry = { _, _ in } // hold expiry callback to simulate mid-redraw read

        bridge.setEnabled(true)
        bridge.setRegionPreset(.longFast) // 6 frames / 60s
        bridge.connectToRadio(deviceID: "radio-1")

        for index in 0..<3 {
            let packet = BitchatPacket(
                type: MessageType.message.rawValue,
                senderID: Data([1, 2, 3, 4, 5, 6, 7, 8]),
                recipientID: nil,
                timestamp: UInt64(1_800_800_000_000 + index),
                payload: Data("frame-\(index)".utf8),
                signature: nil,
                ttl: 5
            )
            #expect(bridge.enqueueForLoRaBridge(packet))
        }

        let activeSnapshot = bridge.airtimeBudgetSnapshot
        #expect(activeSnapshot.usedFrames == 3)
        #expect(activeSnapshot.maxFrames == 6)
        #expect(activeSnapshot.utilizationFraction == 0.5)
        #expect(bridge.airtimeUtilizationFraction == activeSnapshot.utilizationFraction)

        var emissions = 0
        let cancellable = bridge.objectWillChange.sink { _ in emissions += 1 }
        defer { cancellable.cancel() }

        // Advance past 60s BEFORE any expiry callback runs: pure snapshot reads must
        // report 0/6 AND 0.0 atomically without publishing objectWillChange.
        currentNow = currentNow.addingTimeInterval(65.0)
        let expiredSnapshot = bridge.airtimeBudgetSnapshot
        #expect(expiredSnapshot.usedFrames == 0)
        #expect(expiredSnapshot.maxFrames == 6)
        #expect(expiredSnapshot.utilizationFraction == 0.0)
        #expect(bridge.airtimeUtilizationFraction == 0.0)
        #expect(emissions == 0)

        // Disconnect and switch preset while disconnected: `recentFramesInLastMinute`
        // must also prune instead of staying stuck at 3 alongside a new 14-frame limit.
        bridge.disconnectRadio()
        bridge.setRegionPreset(.mediumFast)
        #expect(bridge.recentFramesInLastMinute == 0)
        #expect(bridge.airtimeBudgetSnapshot == LoRaAirtimeBudgetSnapshot(usedFrames: 0, maxFrames: 14))
    }

    @Test func activeAirtimeWindowAutoExpiresWhenOutboundQueueIsEmptyAndStopsWhenIdle() throws {
        let (defaults, suite) = makeAirtimeTestDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        var currentNow = Date(timeIntervalSince1970: 1_800_810_000)
        let backend = StubLoRaBackend()
        let bridge = LoRaBridgeService(backend: backend, now: { currentNow }, userDefaults: defaults)

        var scheduledTimer: (delay: TimeInterval, fire: @MainActor () -> Void)?
        var scheduleCallCount = 0
        bridge.scheduleAirtimeExpiry = { delay, action in
            scheduleCallCount += 1
            scheduledTimer = (delay, action)
        }

        bridge.setEnabled(true)
        bridge.connectToRadio(deviceID: "radio-expiry")
        #expect(scheduledTimer == nil)

        // Send frame 1 at t = 0s and frame 2 at t = 15s (both under LongFast's 6/min cap,
        // so `outboundQueue` stays empty and `scheduleNextDrain()` does not run).
        let first = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data([1, 2, 3, 4, 5, 6, 7, 8]),
            recipientID: nil,
            timestamp: 1_800_810_000_001,
            payload: Data("lora-1".utf8),
            signature: nil,
            ttl: 5
        )
        #expect(bridge.enqueueForLoRaBridge(first))
        #expect(bridge.pendingOutboundCount == 0)
        #expect(bridge.recentFramesInLastMinute == 1)
        #expect(scheduleCallCount == 1)
        let firstTimer = try #require(scheduledTimer)
        #expect(firstTimer.delay >= 60.0)

        currentNow = currentNow.addingTimeInterval(15.0)
        let second = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data([1, 2, 3, 4, 5, 6, 7, 8]),
            recipientID: nil,
            timestamp: 1_800_810_000_002,
            payload: Data("lora-2".utf8),
            signature: nil,
            ttl: 5
        )
        #expect(bridge.enqueueForLoRaBridge(second))
        #expect(bridge.recentFramesInLastMinute == 2)
        // Oldest frame is still t = 0s, so the existing expiry timer stays armed without churn.
        #expect(scheduleCallCount == 1)

        var emissions = 0
        let cancellable = bridge.objectWillChange.sink { _ in emissions += 1 }
        defer { cancellable.cancel() }

        // Fire first expiry at t = 60.1s -> frame 1 expires (2 -> 1), re-arms for frame 2 (~15s left).
        scheduledTimer = nil
        currentNow = currentNow.addingTimeInterval(45.1) // t = 60.1s
        firstTimer.fire()
        #expect(bridge.recentFramesInLastMinute == 1)
        #expect(bridge.airtimeBudgetSnapshot.usedFrames == 1)
        #expect(emissions == 1)
        #expect(scheduleCallCount == 2)
        let secondTimer = try #require(scheduledTimer)
        #expect(secondTimer.delay > 14.0 && secondTimer.delay < 16.0)

        // Fire second expiry at t = 75.2s -> frame 2 expires (1 -> 0) and NO new timer is scheduled.
        scheduledTimer = nil
        currentNow = currentNow.addingTimeInterval(15.1) // t = 75.2s
        secondTimer.fire()
        #expect(bridge.recentFramesInLastMinute == 0)
        #expect(bridge.airtimeBudgetSnapshot.usedFrames == 0)
        #expect(emissions == 2)
        #expect(scheduledTimer == nil)
        #expect(scheduleCallCount == 2)
    }

    @Test func stealthModeKeepsBridgeOffWhileUpdatingStoredPreference() {
        let (defaults, suite) = makeAirtimeTestDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        PrivacyModeSettings.setMode(.stealth, in: defaults)
        let bridge = LoRaBridgeService(backend: StubLoRaBackend(), userDefaults: defaults)

        bridge.setEnabled(true)
        #expect(TriBandRadioSettings.storedLoRaBridgeEnabled(in: defaults))
        #expect(!bridge.isEnabled)

        bridge.setEnabled(false)
        #expect(!TriBandRadioSettings.storedLoRaBridgeEnabled(in: defaults))
        PrivacyModeSettings.setMode(.everyday, in: defaults)
        bridge.refreshForPrivacyMode()
        #expect(!bridge.isEnabled)
    }

    @Test func noOpSetEnabledAndSetRegionPresetEmitZeroPublishesOrSettingsNotifications() {
        let (defaults, suite) = makeAirtimeTestDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let backend = StubLoRaBackend()
        let bridge = LoRaBridgeService(backend: backend, userDefaults: defaults)
        let coordinator = TriBandRadioCoordinator(
            uwbService: UWBRangingService(userDefaults: defaults),
            wifiBulkService: WiFiBulkTransferService(userDefaults: defaults),
            loraBridgeService: bridge
        )

        var bridgeEmissions = 0
        var coordinatorEmissions = 0
        let c1 = bridge.objectWillChange.sink { _ in bridgeEmissions += 1 }
        let c2 = coordinator.objectWillChange.sink { _ in coordinatorEmissions += 1 }
        defer {
            c1.cancel()
            c2.cancel()
        }

        // Already disabled + `.longFast` at init: repeating those inputs must be pure no-ops
        // (zero objectWillChange emissions and zero redundant UserDefaults writes).
        #expect(defaults.object(forKey: TriBandRadioSettings.loraBridgeEnabledKey) == nil)
        #expect(defaults.object(forKey: TriBandRadioSettings.loraRegionPresetKey) == nil)
        bridge.setEnabled(false)
        bridge.setRegionPreset(.longFast)
        #expect(bridgeEmissions == 0)
        #expect(coordinatorEmissions == 0)
        #expect(defaults.object(forKey: TriBandRadioSettings.loraBridgeEnabledKey) == nil)
        #expect(defaults.object(forKey: TriBandRadioSettings.loraRegionPresetKey) == nil)

        // Enable and connect, then reset counters and verify repeated identical calls while connected
        // (e.g. tapping the already-selected preset chip in TriBandRadioSheetView) emit nothing.
        bridge.setEnabled(true)
        bridge.connectToRadio(deviceID: "radio-noop")
        #expect(defaults.bool(forKey: TriBandRadioSettings.loraBridgeEnabledKey))
        bridgeEmissions = 0
        coordinatorEmissions = 0

        bridge.setEnabled(true)
        bridge.setRegionPreset(.longFast)
        #expect(bridgeEmissions == 0)
        #expect(coordinatorEmissions == 0)
        #expect(defaults.object(forKey: TriBandRadioSettings.loraRegionPresetKey) == nil)
    }

    @Test func multiChunkDrainCoalescesPublishedWritesAndPreservesDutyCycleAcrossToggle() {
        let (defaults, suite) = makeAirtimeTestDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        var currentNow = Date(timeIntervalSince1970: 1_800_820_000)
        let backend = StubLoRaBackend()
        let bridge = LoRaBridgeService(backend: backend, now: { currentNow }, userDefaults: defaults)
        var pendingExpiryCallback: (@MainActor () -> Void)?
        bridge.scheduleAirtimeExpiry = { _, action in
            pendingExpiryCallback = action
        }

        bridge.setEnabled(true)
        bridge.setRegionPreset(.shortFast) // 24 frames / 60s
        bridge.connectToRadio(deviceID: "radio-coalesce")

        // High-entropy 700-byte group message splits into >= 4 chunks.
        let payload = Data((0..<700).map { idx in UInt8((idx * 197 ^ (idx >> 2) ^ 0x3D) & 0xFF) })
        let multiChunk = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: Data([1, 2, 3, 4, 5, 6, 7, 8]),
            recipientID: nil,
            timestamp: 1_800_820_000_555,
            payload: payload,
            signature: nil,
            ttl: 5
        )

        var emissions = 0
        let cancellable = bridge.objectWillChange.sink { _ in emissions += 1 }
        defer { cancellable.cancel() }

        #expect(bridge.enqueueForLoRaBridge(multiChunk))
        let sentChunks = backend.transmittedFrameCount
        #expect(sentChunks >= 4)
        #expect(bridge.recentFramesInLastMinute == sentChunks)
        // `enqueueForLoRaBridge` sets `pendingOutboundCount = 1`, then `drainOutboundQueue`
        // updates `recentFramesInLastMinute`, `packetsBridgedOutbound`, and `pendingOutboundCount = 0`
        // once after the loop (4 total emissions, never `sentChunks + 3` per-chunk emissions).
        #expect(emissions == 4)

        // Toggling off cancels any scheduled expiry callback while preserving the 60s ISM
        // duty-cycle timestamps against quick toggle-reset bypasses.
        bridge.setEnabled(false)
        currentNow = currentNow.addingTimeInterval(10.0)
        pendingExpiryCallback?() // stale pre-disable callback must be ignored

        bridge.setEnabled(true)
        #expect(bridge.recentFramesInLastMinute == sentChunks)
        #expect(bridge.airtimeBudgetSnapshot.usedFrames == sentChunks)

        // Panic wipe clears all duty-cycle timestamps completely.
        bridge.resetForPanic()
        #expect(bridge.recentFramesInLastMinute == 0)
        #expect(bridge.airtimeBudgetSnapshot.usedFrames == 0)
    }

    @Test func backwardClockStepReArmsAirtimeExpiryAndClampsFutureTimestampsWithoutRecursion() throws {
        let (defaults, suite) = makeAirtimeTestDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        var currentNow = Date(timeIntervalSince1970: 1_800_830_000)
        let backend = StubLoRaBackend()
        let bridge = LoRaBridgeService(backend: backend, now: { currentNow }, userDefaults: defaults)

        var scheduledTimer: (delay: TimeInterval, fire: @MainActor () -> Void)?
        var scheduleCalls = 0
        bridge.scheduleAirtimeExpiry = { delay, action in
            scheduleCalls += 1
            scheduledTimer = (delay, action)
        }

        bridge.setEnabled(true)
        bridge.connectToRadio(deviceID: "radio-clock-step")

        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data([1, 2, 3, 4, 5, 6, 7, 8]),
            recipientID: nil,
            timestamp: 1_800_830_000_001,
            payload: Data("clock-step".utf8),
            signature: nil,
            ttl: 5
        )
        #expect(bridge.enqueueForLoRaBridge(packet))
        #expect(scheduleCalls == 1)

        // 1. Toggle off/on at t = +40s (so timer is scheduled at `current = +40s` for `oldest = 0s`),
        // then step wall clock BACKWARD to `t = +30s` (`oldest < now <= scheduledAt`) when timer fires.
        bridge.setEnabled(false)
        currentNow = currentNow.addingTimeInterval(40.0)
        scheduledTimer = nil
        bridge.setEnabled(true)
        let midWindowTimer = try #require(scheduledTimer)
        let callsBeforeBackwardWake = scheduleCalls

        scheduledTimer = nil
        currentNow = currentNow.addingTimeInterval(-10.0) // t = +30s (<= +40s scheduledAt)
        midWindowTimer.fire()
        #expect(bridge.recentFramesInLastMinute == 1)
        // Must re-arm for the remaining ~30s rather than wedging on `oldest == oldest`.
        #expect(scheduleCalls == callsBeforeBackwardWake + 1)
        let rearmedAfterSmallStep = try #require(scheduledTimer)
        #expect(rearmedAfterSmallStep.delay > 29.0 && rearmedAfterSmallStep.delay < 31.0)

        // 2. Large backward wall-clock rollback (e.g. -2 hours so `now < oldest`):
        // timestamps clamp to `now` so the duty window stays bounded to <= 60s instead of 2h.
        scheduledTimer = nil
        currentNow = currentNow.addingTimeInterval(-7_200.0)
        rearmedAfterSmallStep.fire()
        #expect(bridge.recentFramesInLastMinute == 1)
        let clampedTimer = try #require(scheduledTimer)
        #expect(clampedTimer.delay <= LoRaBridgeService.Limits.airtimeWindowSeconds + 0.1)

        // Advancing 61s past the clamped clock expires the window cleanly to 0.
        scheduledTimer = nil
        currentNow = currentNow.addingTimeInterval(61.0)
        clampedTimer.fire()
        #expect(bridge.recentFramesInLastMinute == 0)
        #expect(scheduledTimer == nil)

        // 3. Synchronous re-entrant `scheduleAirtimeExpiry` stub on a frozen clock must not recurse.
        var syncStubCalls = 0
        bridge.scheduleAirtimeExpiry = { _, action in
            syncStubCalls += 1
            action()
        }
        bridge.connectToRadio(deviceID: "radio-clock-step")
        let secondPacket = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data([1, 2, 3, 4, 5, 6, 7, 8]),
            recipientID: nil,
            timestamp: 1_800_830_000_002,
            payload: Data("sync-reentrant".utf8),
            signature: nil,
            ttl: 5
        )
        #expect(bridge.enqueueForLoRaBridge(secondPacket))
        #expect(syncStubCalls == 1)
    }
}
