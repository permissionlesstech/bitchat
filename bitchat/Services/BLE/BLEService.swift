//
// BLEService.swift
// bitchat
//
// Thin `Transport` and platform-lifecycle facade composing the two
// compile-time-isolated BLE transport domains:
// - `BLELinkLayer` (`bleQueue`-confined CoreBluetooth & radio scheduler)
// - `BLEMeshEngine` (`messageQueue`-confined mesh protocol engine)
// See docs/BLE-ARCHITECTURE-V3.md.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
@preconcurrency import CoreBluetooth
import Foundation
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// BLEService — Bluetooth Mesh Transport Facade.
/// Composes `BLELinkLayer` (`bleQueue`) and `BLEMeshEngine` (`messageQueue`),
/// owns iOS/macOS app-lifecycle notification wiring, and exposes `Transport`
/// plus optional `Mesh*` capability protocols.
final class BLEService: NSObject, @unchecked Sendable {

    // MARK: - Protocol Constants

    #if DEBUG
    static let serviceUUID = CBUUID(string: "F47B5E2D-4A9E-4C5A-9B3F-8E1D2C3A4B5A") // testnet
    #else
    static let serviceUUID = CBUUID(string: "F47B5E2D-4A9E-4C5A-9B3F-8E1D2C3A4B5C") // mainnet
    #endif
    static let characteristicUUID = CBUUID(string: "A1B2C3D4-E5F6-4A5B-8C9D-0E1F2A3B4C5D")
    #if os(iOS)
    static let centralRestorationID = "chat.bitchat.ble.central"
    static let peripheralRestorationID = "chat.bitchat.ble.peripheral"
    #endif

    // MARK: - Isolated Transport Domains

    /// Physical link layer (`bleQueue`-confined).
    let linkLayer: BLELinkLayer
    /// Mesh protocol engine (`messageQueue`-confined).
    let engine: BLEMeshEngine

    // MARK: - Initialization

    init(
        keychain: KeychainManagerProtocol,
        idBridge: NostrIdentityBridge,
        identityManager: SecureIdentityStateManagerProtocol,
        initializeBluetoothManagers: Bool = true,
        incomingFileStore: BLEIncomingFileStore = .shared,
        startSuspendedForPanicRecovery: Bool = false,
        noiseHandshakeTimeout: TimeInterval =
            NoiseSecurityConstants.ordinaryHandshakeTimeout,
        noiseResponderHandshakeTimeout: TimeInterval =
            NoiseSecurityConstants.ordinaryResponderHandshakeTimeout,
        engineScheduler: BLEEngineScheduling = BLEEngineDispatchScheduler()
    ) {
        let recentTrafficTracker = BLERecentTrafficMonitor()
        let logRateLimiter = BLELogRateLimiter(defaultMinimumInterval: 5)
        let linkLayer = BLELinkLayer(
            shouldInitializeBluetoothManagers: initializeBluetoothManagers,
            recentTrafficTracker: recentTrafficTracker,
            logRateLimiter: logRateLimiter
        )
        let engine = BLEMeshEngine(
            linkLayer: linkLayer,
            recentTrafficTracker: recentTrafficTracker,
            logRateLimiter: logRateLimiter,
            keychain: keychain,
            idBridge: idBridge,
            identityManager: identityManager,
            meshBackgroundEnabled: initializeBluetoothManagers,
            incomingFileStore: incomingFileStore,
            startSuspendedForPanicRecovery: startSuspendedForPanicRecovery,
            noiseHandshakeTimeout: noiseHandshakeTimeout,
            noiseResponderHandshakeTimeout: noiseResponderHandshakeTimeout,
            engineScheduler: engineScheduler
        )
        self.linkLayer = linkLayer
        self.engine = engine
        super.init()

        linkLayer.delegate = engine
        #if os(iOS)
        engine.onRequestBluetoothStatusLog = { [weak self] context in
            self?.logBluetoothStatus(context)
        }
        // Check initial state on main thread. The background-budget cache is
        // seeded here too: a background-restore launch captures Bluetooth
        // status before any lifecycle notification fires, and the init-time
        // sentinel would log a meaningless bgRemaining=∞ for exactly the
        // wake window that matters.
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                engine.isAppActive = UIApplication.shared.applicationState == .active
                #if DEBUG
                refreshCachedBackgroundTimeRemaining()
                #endif
            }
        } else {
            // queue-contract-ok: init-time only — no engine or bleQueue work
            // exists yet that main could be sync-waiting on, so this cannot
            // pair into a cycle. Everything after init caches main-actor
            // state instead (see scheduleBluetoothStatusSample).
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    engine.isAppActive = UIApplication.shared.applicationState == .active
                    #if DEBUG
                    refreshCachedBackgroundTimeRemaining()
                    #endif
                }
            }
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        #elseif os(macOS)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidBecomeActive),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
        #endif

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleProtectedDataDidBecomeAvailable),
            name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(powerStateDidChange),
            name: .NSProcessInfoPowerStateDidChange,
            object: nil
        )

        if !startSuspendedForPanicRecovery {
            linkLayer.initializeBluetoothManagersIfNeeded()
            linkLayer.startMaintenanceTimer()
        }

        engine.requestPeerDataPublish()

        if !startSuspendedForPanicRecovery {
            engine.restartGossipManager()
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Platform App-Lifecycle Observers

    #if os(iOS)
    @objc func appDidBecomeActive() {
        engine.isAppActive = true
        #if DEBUG
        refreshCachedBackgroundTimeRemaining()
        #endif
        linkLayer.handleAppDidBecomeActive()
        logBluetoothStatus("became-active")
        scheduleBluetoothStatusSample(after: 5.0, context: "active-5s")
        engine.retryPendingIdentityReloadIfNeeded()
    }

    @objc func appDidEnterBackground() {
        engine.isAppActive = false
        #if DEBUG
        refreshCachedBackgroundTimeRemaining()
        #endif
        linkLayer.handleAppDidEnterBackground()
        // Backgrounding may precede a kill; flush the public-history archive
        // outside its 30s maintenance cadence.
        engine.persistGossipArchiveNow()
        logBluetoothStatus("entered-background")
        scheduleBluetoothStatusSample(after: 15.0, context: "background-15s")
    }

    private func logBluetoothStatus(_ context: String) {
        scheduleBluetoothStatusSample(after: 0, context: context)
    }

    private func scheduleBluetoothStatusSample(after delay: TimeInterval, context: String) {
        #if DEBUG
        // Sample the main-actor background budget first (async hop, never a
        // sync wait), then log from bleQueue off the cache — bleQueue must
        // never block on main.
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshCachedBackgroundTimeRemaining()
                self.linkLayer.bleQueue.async { self.linkLayer.captureBluetoothStatus(context: context) }
            }
        }
        #else
        _ = delay
        _ = context
        #endif
    }

    #if DEBUG
    private func refreshCachedBackgroundTimeRemaining() {
        dispatchPrecondition(condition: .onQueue(.main))
        let seconds = MainActor.assumeIsolated {
            UIApplication.shared.backgroundTimeRemaining
        }
        engine.cachedBackgroundTimeRemaining = seconds
    }
    #endif
    #elseif os(macOS)
    @objc func appDidBecomeActive() {
        engine.retryPendingIdentityReloadIfNeeded()
    }
    #endif

    @objc private func handleProtectedDataDidBecomeAvailable() {
        engine.retryPendingIdentityReloadIfNeeded()
    }

    @objc private func powerStateDidChange() {
        linkLayer.handlePowerStateChange()
    }

    // MARK: - Identity Reload Helpers (PrivateConversationModels)

    var prekeyBundleStore: PrekeyBundleStore {
        get { engine.prekeyBundleStore }
        set { engine.prekeyBundleStore = newValue }
    }

    var keychain: KeychainManagerProtocol {
        engine.keychain
    }

    var hasEphemeralStaticIdentityKey: Bool {
        engine.hasEphemeralStaticIdentityKey
    }

    var hasEphemeralSigningKey: Bool {
        engine.hasEphemeralSigningKey
    }

    func reloadIdentityFromKeychain() {
        engine.reloadIdentityFromKeychain()
    }
}
