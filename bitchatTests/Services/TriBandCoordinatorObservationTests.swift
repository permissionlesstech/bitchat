//
// TriBandCoordinatorObservationTests.swift
// bitchatTests
//
// Verifies that `TriBandRadioSheetView` subscribes to a single `ObservableObject`
// (`TriBandRadioCoordinator`) rather than duplicating `@ObservedObject`
// subscriptions on both the coordinator and its relayed child radio services.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Combine
import Foundation
import SwiftUI
import Testing
@testable import bitchat

@MainActor
private final class ObservationStubUWBBackend: UWBSessionBackend {
    var isHardwareSupported: Bool { true }
    var supportsDirectionMeasurement: Bool { true }

    func createSession(
        for _: PeerID,
        onUpdate _: @escaping @MainActor @Sendable (Float?, UWBDirectionVector?) -> Void,
        onInvalidated _: @escaping @MainActor @Sendable (String) -> Void
    ) -> Data? {
        Data([0x01, 0x02, 0x03, 0x04])
    }

    func runSession(for _: PeerID, remoteTokenData _: Data) -> Bool {
        true
    }

    func invalidateSession(for _: PeerID) {}
    func invalidateAll() {}
}

@MainActor
private final class ObservationStubLoRaBackend: LoRaRadioBackend {
    var onDiscoveredDevice: (@MainActor (LoRaHardwareDevice) -> Void)?
    var onConnectionStateChanged: (@MainActor (LoRaConnectionState) -> Void)?
    var onReceivedAirPayload: (@MainActor (Data, LoRaRadioProtocol) -> Void)?

    func startScanning() {
        onConnectionStateChanged?(.scanning)
    }

    func stopScanning() {
        onConnectionStateChanged?(.disconnected)
    }

    func connect(deviceID: String) {
        let device = LoRaHardwareDevice(
            id: deviceID,
            name: "LoRa-\(deviceID)",
            radioProtocol: .meshtastic,
            rssi: -58
        )
        onConnectionStateChanged?(.connected(device: device))
    }

    func disconnect() {
        onConnectionStateChanged?(.disconnected)
    }

    func transmitAirPayload(_: Data, packetID _: UInt32, protocolUsed _: LoRaRadioProtocol) -> Bool {
        true
    }
}

@Suite("TriBandRadioSheetView Single-Coordinator Observation")
@MainActor
struct TriBandCoordinatorObservationTests {
    @Test func sheetSubscribesOnlyToCoordinatorAndRelaysEachBandUpdateOnce() {
        let suite = "chat.bitchat.triband.observation.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        PrivacyModeSettings.setMode(.everyday, in: defaults)
        TriBandRadioSettings.setWiFiBulkEnabled(false, in: defaults)

        let uwb = UWBRangingService(backend: ObservationStubUWBBackend(), userDefaults: defaults)
        let wifi = WiFiBulkTransferService(userDefaults: defaults)
        let lora = LoRaBridgeService(backend: ObservationStubLoRaBackend(), userDefaults: defaults)
        let coordinator = TriBandRadioCoordinator(
            uwbService: uwb,
            wifiBulkService: wifi,
            loraBridgeService: lora
        )

        let sheet = TriBandRadioSheetView(coordinator: coordinator)
        let observedObjectChildren = Mirror(reflecting: sheet).children.filter { child in
            String(describing: type(of: child.value)).hasPrefix("ObservedObject<")
        }

        // `TriBandRadioCoordinator` already relays `objectWillChange` from all three
        // band services; observing child services separately in the view would fire
        // duplicate SwiftUI invalidations on every `@Published` transition.
        #expect(observedObjectChildren.count == 1)
        #expect(observedObjectChildren.first?.label == "_coordinator")

        var childEmissions = 0
        var coordinatorEmissions = 0
        let uwbSub = uwb.objectWillChange.sink { _ in childEmissions += 1 }
        let wifiSub = wifi.objectWillChange.sink { _ in childEmissions += 1 }
        let loraSub = lora.objectWillChange.sink { _ in childEmissions += 1 }
        let coordSub = coordinator.objectWillChange.sink { _ in coordinatorEmissions += 1 }
        defer {
            uwbSub.cancel()
            wifiSub.cancel()
            loraSub.cancel()
            coordSub.cancel()
        }

        uwb.setEnabled(true)
        #expect(childEmissions == 1)
        #expect(coordinatorEmissions == childEmissions)

        wifi.setEnabled(true)
        #expect(childEmissions == 2)
        #expect(coordinatorEmissions == childEmissions)

        lora.setEnabled(true)
        #expect(childEmissions == 3)
        #expect(coordinatorEmissions == childEmissions)

        lora.connectToRadio(deviceID: "obs-1")
        #expect(childEmissions >= 4)
        #expect(coordinatorEmissions == childEmissions)
        #expect(TriBandRadioSheetView.activeBandsSummary(for: coordinator).contains("UWB"))
        #expect(TriBandRadioSheetView.activeBandsSummary(for: coordinator).contains("LoRa"))
    }
}
