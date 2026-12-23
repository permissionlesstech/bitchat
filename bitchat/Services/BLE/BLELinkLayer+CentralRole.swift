//
// BLELinkLayer+CentralRole.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
@preconcurrency import CoreBluetooth
import Foundation

// The bleQueue central-role half of BLELinkLayer: CoreBluetooth delegate
// callbacks do physical bookkeeping (link-state store, buffers, radio policy)
// and report everything else to the engine through the link-event port
// (BLELinkEvent / emitLinkEvent). See docs/BLE-ARCHITECTURE-V3.md.

// MARK: - CBCentralManagerDelegate

extension BLELinkLayer: CBCentralManagerDelegate {
    #if os(iOS)
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let restoredPeripherals = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral]) ?? []
        guard !isPanicSuspended else {
            if central.state == .poweredOn {
                if central.isScanning {
                    central.stopScan()
                }
                restoredPeripherals.forEach {
                    _ = radio.cancelPeripheralConnection($0, using: central, expected: true)
                }
            }
            return
        }
        let restoredServices = (dict[CBCentralManagerRestoredStateScanServicesKey] as? [CBUUID]) ?? []
        let restoredOptions = (dict[CBCentralManagerRestoredStateScanOptionsKey] as? [String: Any]) ?? [:]
        let allowDuplicates = restoredOptions[CBCentralManagerScanOptionAllowDuplicatesKey] as? Bool

        extendBackgroundWakeIfNeeded(reason: "central-restore")
        centralRestoredFromState = true

        SecureLogger.info(
            "♻️ Central restore: peripherals=\(restoredPeripherals.count) services=\(restoredServices.count) allowDuplicates=\(String(describing: allowDuplicates))",
            category: .ble
        )

        for peripheral in restoredPeripherals {
            let identifier = peripheral.identifier.uuidString
            let existing = linkStateStore.state(forPeripheralID: identifier)
            let assembler = existing?.assembler ?? NotificationStreamAssembler()
            let characteristic = existing?.characteristic

            switch peripheral.state {
            case .connected:
                peripheral.delegate = self
                let restoredState = BLEPeripheralLinkState(
                    peripheral: peripheral,
                    characteristic: characteristic,
                    isConnecting: false,
                    isConnected: true,
                    lastConnectionAttempt: existing?.lastConnectionAttempt,
                    isBackgroundPendingConnect: false,
                    pendingArmedAt: nil,
                    assembler: assembler
                )
                linkStateStore.setPeripheralState(restoredState, for: identifier)
                radio.markVerifiedBitChatPeripheral(peripheral)
            case .connecting:
                peripheral.delegate = self
                let restoredState = BLEPeripheralLinkState(
                    peripheral: peripheral,
                    characteristic: characteristic,
                    isConnecting: true,
                    isConnected: false,
                    lastConnectionAttempt: existing?.lastConnectionAttempt,
                    isBackgroundPendingConnect: true,
                    pendingArmedAt: nil,
                    assembler: assembler
                )
                linkStateStore.setPeripheralState(restoredState, for: identifier)
            case .disconnected, .disconnecting:
                // Skip dead handles restored from an earlier session so they
                // neither occupy slots nor pollute recentPeripheralCache.
                continue
            @unknown default:
                continue
            }
        }

        // Via the sampler (not a direct capture): it refreshes the cached
        // background budget on main first, so the restore log shows the real
        // wake window instead of the init sentinel.
        delegate?.linkLayerDidRequestBluetoothStatusLog(context: "central-restore")

        if central.state == .poweredOn {
            radio.reconcileRestoredPendingConnects()
            adoptOSConnectedPeripherals(using: central)
            centralRestoredFromState = false
            radio.restartScanning()
        }
    }
    #endif

    /// Adopts or connects to peripherals already connected to iOS/macOS exposing
    /// the BitChat service UUID. Must run on `bleQueue` when `.poweredOn`.
    func adoptOSConnectedPeripherals(using central: CBCentralManager) {
        guard !isPanicSuspended, central.state == .poweredOn else { return }
        let connected = central.retrieveConnectedPeripherals(withServices: [BLEService.serviceUUID])
        for peripheral in connected {
            let identifier = peripheral.identifier.uuidString
            if linkStateStore.state(forPeripheralID: identifier)?.isConnected == true {
                continue
            }
            if peripheral.state == .connected {
                radioAdoptConnectedPeripheral(peripheral)
            } else {
                radio.connectToSystemConnectedPeripheral(peripheral)
            }
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        delegate?.linkLayerDidUpdateBluetoothState(central.state)

        switch central.state {
        case .poweredOn:
            guard !isPanicSuspended else {
                central.stopScan()
                return
            }
            #if os(iOS)
            // Wake on OS-level BLE connection events for peers exposing the
            // BitChat service UUID even while backgrounded/suspended.
            central.registerForConnectionEvents(options: [.serviceUUIDs: [BLEService.serviceUUID]])
            #endif

            radio.reconcileRestoredPendingConnects()
            radio.pruneExpiredPendingConnects()
            #if os(iOS)
            if isAppActive {
                // `appDidBecomeActive` may have arrived before `.poweredOn`;
                // clear any restored background pending connects now that
                // CoreBluetooth accepts cancel commands.
                radio.cancelStalePendingConnectsSynchronously()
            }
            #endif

            // Links restored as connected have no characteristic in the new
            // process; without rediscovery they sit connected-but-unusable
            // until the peer disconnects. Runs here (not willRestoreState)
            // because commands issued before poweredOn are dropped.
            for state in linkStateStore.peripheralStates where state.isConnected
                && state.characteristic == nil
                && state.peripheral.state == .connected {
                SecureLogger.info("♻️ Rediscovering services on restored link: \(state.peripheral.identifier.uuidString.prefix(8))…", category: .ble)
                state.peripheral.discoverServices([BLEService.serviceUUID])
            }

            adoptOSConnectedPeripherals(using: central)

            // Start (or restart after state restoration) scanning. Restarting
            // after restore flushes any stale CoreBluetooth duplicate filter.
            if centralRestoredFromState {
                centralRestoredFromState = false
                radio.restartScanning()
            } else {
                radio.startScanning()
            }

        case .poweredOff:
            // CoreBluetooth has already transitioned out of poweredOn. Do
            // not issue stop/cancel commands now; they are rejected as API
            // misuse. Retire our link state locally instead.
            SecureLogger.info("📴 Bluetooth powered off - cleaning up central state", category: .ble)
            radio.cancelFragmentScanPauses()
            let peripheralIDs = linkStateStore.peripheralStates.map { $0.peripheral.identifier.uuidString }
            for peripheralID in peripheralIDs {
                pendingPeripheralWrites.discardAll(for: peripheralID)
            }
            serviceDiscoveryRetryCounts.removeAll()
            linkStateStore.clearPeripherals()
            emitLinkEvent(.allPeripheralLinksEnded(peripheralIDs: peripheralIDs, retireProofsAndNotify: true))

        case .unauthorized:
            SecureLogger.warning("🚫 Bluetooth unauthorized - user denied permission", category: .ble)
            radio.cancelFragmentScanPauses()
            serviceDiscoveryRetryCounts.removeAll()
            linkStateStore.clearPeripherals()
            emitLinkEvent(.allPeripheralLinksEnded(peripheralIDs: [], retireProofsAndNotify: false))

        case .unsupported:
            SecureLogger.error("❌ Bluetooth LE not supported on this device", category: .ble)

        case .resetting:
            // Bluetooth stack is resetting - CoreBluetooth invalidates all
            // existing peripheral handles and drops active connections without
            // necessarily delivering didDisconnectPeripheral. Retire link state
            // locally just like `.poweredOff` so reconnects rebuild cleanly.
            SecureLogger.info("🔄 Bluetooth stack resetting - cleaning up central state", category: .ble)
            radio.cancelFragmentScanPauses()
            let peripheralIDs = linkStateStore.peripheralStates.map { $0.peripheral.identifier.uuidString }
            for peripheralID in peripheralIDs {
                pendingPeripheralWrites.discardAll(for: peripheralID)
            }
            serviceDiscoveryRetryCounts.removeAll()
            linkStateStore.clearPeripherals()
            emitLinkEvent(.allPeripheralLinksEnded(peripheralIDs: peripheralIDs, retireProofsAndNotify: true))

        case .unknown:
            SecureLogger.debug("❓ Bluetooth state unknown (initializing)", category: .ble)

        @unknown default:
            SecureLogger.warning("⚠️ Unknown Bluetooth state: \(central.state.rawValue)", category: .ble)
        }
    }

    #if os(iOS)
    func centralManager(
        _ central: CBCentralManager,
        connectionEventDidOccur event: CBConnectionEvent,
        for peripheral: CBPeripheral
    ) {
        guard !isPanicSuspended, event == .peerConnected else { return }
        extendBackgroundWakeIfNeeded(reason: "connection-event")
        let peripheralID = peripheral.identifier.uuidString
        SecureLogger.info("🔔 Connection event (.peerConnected) for \(peripheralID.prefix(8))…", category: .ble)
        if peripheral.state == .connected {
            radioAdoptConnectedPeripheral(peripheral)
        } else {
            radio.connectToSystemConnectedPeripheral(peripheral)
        }
    }
    #endif

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        if radio.handleDiscovery(peripheral, advertisementData: advertisementData, rssi: RSSI) {
            extendBackgroundWakeIfNeeded(reason: "discover")
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard !isPanicSuspended else {
            _ = radio.cancelPeripheralConnection(peripheral, using: central, expected: true)
            return
        }
        extendBackgroundWakeIfNeeded(reason: "connect")
        let peripheralID = peripheral.identifier.uuidString
        radio.notePeripheralConnectionEnded(peripheralID: peripheralID)

        #if os(iOS)
        if !isAppActive {
            SecureLogger.info("🌙 Background wake: connected to \(peripheral.name ?? peripheralID) while backgrounded", category: .ble)
        }
        #endif

        linkStateStore.markConnected(peripheral)
        radio.updateScanOptionsIfNeeded()
        wakeMaintenanceCadenceIfNeeded()

        serviceDiscoveryRetryCounts.removeValue(forKey: peripheralID)
        radio.recordConnectionSuccess(peripheralID: peripheralID)

        SecureLogger.info("✅ Connected link=p:\(peripheralID.prefix(8))… name=\(peripheral.name ?? "Unknown")", category: .ble)

        peripheral.discoverServices([BLEService.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let peripheralID = peripheral.identifier.uuidString
        radio.notePeripheralConnectionEnded(peripheralID: peripheralID)
        extendBackgroundWakeIfNeeded(reason: "disconnect")
        postSubscribeAnnouncePendingPeripherals.remove(peripheralID)

        SecureLogger.info("📱 Disconnected link=p:\(peripheralID.prefix(8))…\(error != nil ? " err=\(error!.localizedDescription)" : "")", category: .ble)

        if error != nil {
            radio.recordDisconnectError(peripheralID: peripheralID, at: Date())
        }

        // Only retain confirmed BitChat peers for wake-on-proximity pending
        // connects; non-BitChat overflow collisions must never re-enter cache.
        if radio.isVerifiedBitChatPeripheral(peripheralID) {
            radio.recordRecentPeripheral(peripheral, peripheralID: peripheralID, at: Date())
        }

        // Physical teardown now; identity retirement and peer-disconnect
        // bookkeeping ride the link-event port. The scan restart and
        // connect-slot refill below stay synchronous on bleQueue so iOS cannot
        // suspend the app during an asyncAfter gap with scanning stopped.
        serviceDiscoveryRetryCounts.removeValue(forKey: peripheralID)
        discardPeripheralLinkPhysical(peripheralID)
        emitLinkEvent(.peripheralLinkEnded(peripheralID: peripheralID, runPeerBookkeeping: true))

        // Immediately relax RSSI threshold when link count drops so rediscovery
        // doesn't wait for a suspended 5s maintenance timer.
        let remainingDirectLinks = linkStateStore.connectedPeripheralCount + linkStateStore.subscribedCentralCount
        let connectedPeers = delegate?.linkLayerPeerSummary().connected ?? 0
        radio.updateRSSIThreshold(connectedCount: min(connectedPeers, remainingDirectLinks))

        // Synchronously restart scanning (no stopScan -> asyncAfter gap) so the
        // duplicate-suppression filter resets without risking suspension while
        // isScanning == false.
        if centralManager?.state == .poweredOn {
            radio.restartScanning()
        }

        #if os(iOS)
        // Link lost while backgrounded (peer walked away): synchronously re-arm
        // a single preemptible pending connect before iOS suspends this wake
        // window, preserving the live-discovery slot reserve.
        if !isAppActive {
            radio.armPendingBackgroundConnectImmediately(for: peripheral)
        }
        #endif

        radio.tryConnectFromQueue()
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let peripheralID = peripheral.identifier.uuidString
        radio.notePeripheralConnectionEnded(peripheralID: peripheralID)
        postSubscribeAnnouncePendingPeripherals.remove(peripheralID)

        serviceDiscoveryRetryCounts.removeValue(forKey: peripheralID)
        discardPeripheralLinkPhysical(peripheralID)
        emitLinkEvent(.peripheralLinkEnded(peripheralID: peripheralID, runPeerBookkeeping: false))

        if radio.consumeExpectedCancelledConnect(peripheralID: peripheralID) {
            SecureLogger.debug("🌅 Cleared cancelled pending connect: \(peripheral.name ?? "Unknown") [\(peripheralID)]", category: .ble)
            bleQueue.async { [weak self] in self?.radio.tryConnectFromQueue() }
            return
        }

        SecureLogger.error("❌ Failed to connect to peripheral: \(peripheral.name ?? "Unknown") [\(peripheralID)] - Error: \(error?.localizedDescription ?? "Unknown")", category: .ble)
        radio.recordConnectionFailure(peripheralID: peripheralID)
        bleQueue.async { [weak self] in self?.radio.tryConnectFromQueue() }
    }
}

// MARK: - CBPeripheralDelegate

extension BLELinkLayer: CBPeripheralDelegate {
    /// Returns the backoff delay for the next GATT service-discovery retry,
    /// or `nil` once `BLELinkLayer.maxServiceDiscoveryRetries` attempts have been exhausted.
    func nextServiceDiscoveryRetryDelay(forPeripheralID peripheralID: String) -> TimeInterval? {
        let attempt = serviceDiscoveryRetryCounts[peripheralID, default: 0] + 1
        guard attempt <= Self.maxServiceDiscoveryRetries else {
            serviceDiscoveryRetryCounts.removeValue(forKey: peripheralID)
            return nil
        }
        serviceDiscoveryRetryCounts[peripheralID] = attempt
        return 0.5 * pow(2.0, Double(attempt - 1))
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard !isPanicSuspended else { return }
        extendBackgroundWakeIfNeeded(reason: "services")
        let peripheralID = peripheral.identifier.uuidString
        if let error = error {
            SecureLogger.error("❌ Error discovering services for \(peripheral.name ?? "Unknown"): \(error.localizedDescription)", category: .ble)
            if let delay = nextServiceDiscoveryRetryDelay(forPeripheralID: peripheralID) {
                bleQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, !self.isPanicSuspended, peripheral.state == .connected else { return }
                    peripheral.discoverServices([BLEService.serviceUUID])
                }
            } else {
                SecureLogger.warning("⚠️ Exhausted GATT service discovery retries for \(peripheral.name ?? "Unknown") - disconnecting", category: .ble)
                radio.recordDisconnectError(peripheralID: peripheralID, at: Date())
                cancelPeripheralConnectionIfPoweredOn(peripheral)
            }
            return
        }
        serviceDiscoveryRetryCounts.removeValue(forKey: peripheralID)

        guard let services = peripheral.services else {
            SecureLogger.warning("⚠️ No services discovered for \(peripheral.name ?? "Unknown") - disconnecting", category: .ble)
            radio.markNonBitChatPeripheral(peripheralID: peripheralID)
            cancelPeripheralConnectionIfPoweredOn(peripheral)
            return
        }

        guard let service = services.first(where: { $0.uuid == BLEService.serviceUUID }) else {
            // Not a BitChat peer (e.g. Apple overflow-area bitmask hash
            // collision) — suppress briefly and never arm pending connects.
            radio.markNonBitChatPeripheral(peripheralID: peripheralID)
            cancelPeripheralConnectionIfPoweredOn(peripheral)
            return
        }

        // Confirmed BitChat peer — eligible for wake-on-proximity cache.
        radio.markVerifiedBitChatPeripheral(peripheral)
        peripheral.discoverCharacteristics([BLEService.characteristicUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard !isPanicSuspended else { return }
        extendBackgroundWakeIfNeeded(reason: "characteristics")
        if let error = error {
            SecureLogger.error("❌ Error discovering characteristics for \(peripheral.name ?? "Unknown"): \(error.localizedDescription) - disconnecting", category: .ble)
            cancelPeripheralConnectionIfPoweredOn(peripheral)
            return
        }

        guard let characteristic = service.characteristics?.first(where: { $0.uuid == BLEService.characteristicUUID }) else {
            SecureLogger.warning("⚠️ No matching characteristic found for \(peripheral.name ?? "Unknown") - disconnecting", category: .ble)
            cancelPeripheralConnectionIfPoweredOn(peripheral)
            return
        }

        if !characteristic.properties.contains(.write) {
            SecureLogger.warning("⚠️ Characteristic doesn't support reliable writes (withResponse)!", category: .ble)
        }

        let peripheralID = peripheral.identifier.uuidString
        linkStateStore.updateCharacteristic(characteristic, forPeripheralID: peripheralID)

        if characteristic.properties.contains(.notify) {
            postSubscribeAnnouncePendingPeripherals.insert(peripheralID)
            peripheral.setNotifyValue(true, for: characteristic)
            SecureLogger.debug("🔔 Subscribed to notifications from \(peripheral.name ?? "Unknown")", category: .ble)

            // Wait for `didUpdateNotificationStateFor` to confirm CCCD
            // notifications are active before sending our forced announce so
            // `BLEAnnounceThrottle` doesn't swallow the post-CCCD announce.
            // Fall back after a short delay if the callback is slow or skipped.
            bleQueue.asyncAfter(deadline: .now() + TransportConfig.blePostSubscribeFallbackAnnounceDelaySeconds) { [weak self] in
                guard let self,
                      !self.isPanicSuspended,
                      self.postSubscribeAnnouncePendingPeripherals.remove(peripheralID) != nil,
                      self.linkStateStore.state(forPeripheralID: peripheralID)?.isConnected == true else {
                    return
                }
                self.delegate?.linkLayerDidBecomeReadyForPostSubscribeAnnounce(
                    sendAnnounce: true,
                    afterDelay: nil
                )
            }
        } else {
            SecureLogger.warning("⚠️ Characteristic does not support notifications", category: .ble)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard !isPanicSuspended else { return }
        extendBackgroundWakeIfNeeded(reason: "rx-notify")
        if let error = error {
            SecureLogger.error("❌ Error receiving notification: \(error.localizedDescription)", category: .ble)
            return
        }

        guard let data = characteristic.value, !data.isEmpty else {
            SecureLogger.warning("⚠️ No data in notification", category: .ble)
            return
        }

        bufferNotificationChunk(data, from: peripheral)
    }

    private func bufferNotificationChunk(_ chunk: Data, from peripheral: CBPeripheral) {
        let peripheralUUID = peripheral.identifier.uuidString

        let result = linkStateStore.modifyPeripheral(
            peripheralUUID,
            default: {
                BLEPeripheralLinkState(
                    peripheral: peripheral,
                    characteristic: nil,
                    isConnecting: false,
                    isConnected: peripheral.state == .connected,
                    lastConnectionAttempt: nil,
                    assembler: NotificationStreamAssembler()
                )
            },
            { state in
                state.assembler.append(chunk)
            }
        )

        for byte in result.droppedPrefixes {
            SecureLogger.warning("⚠️ Dropping byte from BLE stream (unexpected prefix \(String(format: "%02x", byte)))", category: .ble)
        }

        if result.reset {
            SecureLogger.error("❌ Invalid BLE frame length; reset notification stream", category: .ble)
        }

        // Attribution — spoof rejection, announce binding, ingress
        // recording — is engine work (the engine owns the bindings). Frames
        // must hop up in decode order: the engine's serial slot ordering is
        // the same-batch spoof protection, because an announce that binds this
        // link is attributed before every frame that rode behind it.
        for frame in result.frames {
            guard let packet = BinaryProtocol.decode(frame) else {
                let prefix = frame.prefix(16).map { String(format: "%02x", $0) }.joined(separator: " ")
                SecureLogger.error("❌ Failed to decode assembled notification frame (len=\(frame.count), prefix=\(prefix))", category: .ble)
                continue
            }
            emitLinkEvent(.frameDecoded(
                packet,
                link: .peripheral(peripheralUUID),
                linkDescription: "Peripheral \(peripheralUUID.prefix(8))…"
            ))
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            SecureLogger.error("❌ Write failed to \(peripheral.name ?? peripheral.identifier.uuidString): \(error.localizedDescription)", category: .ble)
        } else {
            SecureLogger.debug("✅ Write confirmed to \(peripheral.name ?? peripheral.identifier.uuidString)", category: .ble)
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard !isPanicSuspended else { return }
        if logRateLimiter.shouldLog(key: "peripheral-ready:\(peripheral.identifier.uuidString)") {
            SecureLogger.debug("📤 Peripheral \(peripheral.name ?? peripheral.identifier.uuidString.prefix(8).description) ready for more writes", category: .ble)
        }
        drainPendingWrites(for: peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard !isPanicSuspended else { return }
        SecureLogger.warning("⚠️ Services modified for \(peripheral.name ?? peripheral.identifier.uuidString)", category: .ble)

        let shouldRediscover = Self.shouldRediscoverBitChatService(
            invalidatedServiceUUIDs: invalidatedServices.map(\.uuid),
            cachedServiceUUIDs: peripheral.services?.map(\.uuid)
        )

        guard shouldRediscover else { return }

        let peripheralID = peripheral.identifier.uuidString
        linkStateStore.updatePeripheral(peripheralID) {
            $0.characteristic = nil
            $0.assembler = NotificationStreamAssembler()
        }

        SecureLogger.debug("🔄 BitChat service changed for \(peripheral.name ?? peripheral.identifier.uuidString), rediscovering", category: .ble)
        peripheral.discoverServices([BLEService.serviceUUID])
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard !isPanicSuspended else { return }
        extendBackgroundWakeIfNeeded(reason: "notify-state")
        if let error = error {
            SecureLogger.error("❌ Error updating notification state: \(error.localizedDescription)", category: .ble)
        } else {
            SecureLogger.debug("🔔 Notification state updated for \(peripheral.name ?? peripheral.identifier.uuidString): \(characteristic.isNotifying ? "ON" : "OFF")", category: .ble)

            if characteristic.isNotifying {
                postSubscribeAnnouncePendingPeripherals.remove(peripheral.identifier.uuidString)
                delegate?.linkLayerDidBecomeReadyForPostSubscribeAnnounce(
                    sendAnnounce: true,
                    afterDelay: nil
                )
            }
        }
    }
}

extension BLELinkLayer {
    static func shouldRediscoverBitChatService(
        invalidatedServiceUUIDs: [CBUUID],
        cachedServiceUUIDs: [CBUUID]?
    ) -> Bool {
        invalidatedServiceUUIDs.contains(BLEService.serviceUUID)
            || cachedServiceUUIDs?.contains(BLEService.serviceUUID) != true
    }
}
