//
// BLEService+LinkLayerPeripheralRole.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import CoreBluetooth
import Foundation

// The bleQueue half of the link layer: CoreBluetooth delegate callbacks do
// physical bookkeeping (link-state store, buffers, radio policy) and report
// everything else to the engine through the link-event port
// (BLELinkEvent / emitLinkEvent). See docs/BLE-ARCHITECTURE-V3.md.

// MARK: - CBPeripheralManagerDelegate

extension BLEService: CBPeripheralManagerDelegate {
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        SecureLogger.debug("📡 Peripheral manager state: \(peripheral.state.rawValue)", category: .ble)

        switch peripheral.state {
        case .poweredOn:
            guard !isPanicSuspended else {
                peripheral.stopAdvertising()
                peripheral.removeAllServices()
                characteristic = nil
                return
            }

            switch BLEService.peripheralPoweredOnAction(
                hasPublishedCharacteristic: characteristic != nil,
                isAdvertising: peripheral.isAdvertising && !peripheralRestoredNeedsAdvertisingRestart,
                subscribedCentralCount: linkStateStore.subscribedCentralCount
            ) {
            case let .reusePublishedService(shouldStartAdvertising, shouldAnnounceToSubscribedCentrals):
                // CoreBluetooth already restored (or previously published) our
                // matching BitChat GATT service. Reusing it avoids tearing down
                // the GATT database and firing redundant Service Changed
                // indications to already-connected peers.
                if shouldStartAdvertising {
                    restartPeripheralAdvertising(on: peripheral)
                }
                SecureLogger.debug(
                    "♻️ Reusing published BLE service (startedAdvertising=\(shouldStartAdvertising), subscribedCentrals=\(linkStateStore.subscribedCentralCount), ID: \(myPeerID.id.prefix(8))…)",
                    category: .ble
                )
                if shouldAnnounceToSubscribedCentrals {
                    wakeMaintenanceCadenceIfNeeded()
                    engineScheduler.schedule(after: TransportConfig.blePostSubscribeAnnounceDelaySeconds) { [weak self] in
                        self?.sendAnnounce(forceSend: true)
                        self?.flushDirectedSpool()
                    }
                }

            case .rebuildAndAddService:
                peripheralRestoredNeedsAdvertisingRestart = false
                // Remove any stale services first to ensure a clean GATT database
                peripheral.removeAllServices()

                // Create characteristic
                let newCharacteristic = CBMutableCharacteristic(
                    type: BLEService.characteristicUUID,
                    properties: BLEService.peripheralCharacteristicProperties,
                    value: nil,
                    permissions: BLEService.peripheralCharacteristicPermissions
                )
                characteristic = newCharacteristic

                // Create service
                let service = CBMutableService(type: BLEService.serviceUUID, primary: true)
                service.characteristics = [newCharacteristic]

                // Add service (advertising will start in didAdd delegate)
                SecureLogger.debug("🔧 Adding BLE service...", category: .ble)
                peripheral.add(service)
            }

        case .poweredOff:
            // Bluetooth was turned off - clean up peripheral state
            SecureLogger.info("📴 Bluetooth powered off - cleaning up peripheral state", category: .ble)
            // Clear subscribed centrals (they are now invalid)
            let centralIDs = linkStateStore.subscribedCentrals.map { $0.identifier.uuidString }
            pendingNotifications.removeAll()
            pendingWriteBuffers.removeAll()
            linkStateStore.clearCentrals()
            subscriptionAnnounceLimiter.removeAll()
            characteristic = nil
            emitLinkEvent(.allCentralLinksEnded(centralUUIDs: centralIDs, retireProofsAndNotify: true))

        case .unauthorized:
            // User denied Bluetooth permission
            SecureLogger.warning("🚫 Bluetooth unauthorized for peripheral role", category: .ble)
            linkStateStore.clearCentrals()
            subscriptionAnnounceLimiter.removeAll()
            characteristic = nil
            emitLinkEvent(.allCentralLinksEnded(centralUUIDs: [], retireProofsAndNotify: false))

        case .unsupported:
            // Device doesn't support BLE peripheral role
            SecureLogger.error("❌ Bluetooth LE peripheral role not supported", category: .ble)

        case .resetting:
            // CoreBluetooth drops all published GATT services on stack reset;
            // clear local state so the subsequent poweredOn rebuilds cleanly.
            SecureLogger.info("🔄 Bluetooth peripheral stack resetting...", category: .ble)
            let centralIDs = linkStateStore.subscribedCentrals.map { $0.identifier.uuidString }
            pendingNotifications.removeAll()
            pendingWriteBuffers.removeAll()
            linkStateStore.clearCentrals()
            subscriptionAnnounceLimiter.removeAll()
            characteristic = nil
            emitLinkEvent(.allCentralLinksEnded(centralUUIDs: centralIDs, retireProofsAndNotify: true))

        case .unknown:
            SecureLogger.debug("❓ Peripheral Bluetooth state unknown (initializing)", category: .ble)

        @unknown default:
            SecureLogger.warning("⚠️ Unknown peripheral Bluetooth state: \(peripheral.state.rawValue)", category: .ble)
        }
    }
    
    #if os(iOS)
    func peripheralManager(_ peripheral: CBPeripheralManager, willRestoreState dict: [String: Any]) {
        guard !isPanicSuspended else {
            if peripheral.state == .poweredOn {
                if peripheral.isAdvertising {
                    peripheral.stopAdvertising()
                }
                peripheral.removeAllServices()
            }
            characteristic = nil
            return
        }
        let restoredServices = (dict[CBPeripheralManagerRestoredStateServicesKey] as? [CBMutableService]) ?? []
        let restoredAdvertisement = (dict[CBPeripheralManagerRestoredStateAdvertisementDataKey] as? [String: Any]) ?? [:]
        extendBackgroundWakeIfNeeded(reason: "peripheral-restore")

        peripheralRestoredNeedsAdvertisingRestart = !BLEService.restoredAdvertisementMatchesBitChat(restoredAdvertisement)

        SecureLogger.info(
            "♻️ Peripheral restore: services=\(restoredServices.count) advertisingDataKeys=\(Array(restoredAdvertisement.keys)) needsAdRestart=\(peripheralRestoredNeedsAdvertisingRestart)",
            category: .ble
        )

        // Recover our published characteristic when the restored GATT database
        // already matches what poweredOn would publish, along with any centrals
        // still subscribed to it. Otherwise leave `characteristic` nil so
        // poweredOn rebuilds the service cleanly.
        if let restoredCharacteristic = BLEService.restoredBitChatCharacteristic(from: restoredServices) {
            characteristic = restoredCharacteristic
            for central in restoredCharacteristic.subscribedCentrals ?? [] {
                linkStateStore.addSubscribedCentral(central)
            }
        } else {
            characteristic = nil
        }

        // Via the sampler for a fresh background budget (see central-restore).
        logBluetoothStatus("peripheral-restore")

        if characteristic != nil && peripheral.state == .poweredOn && (!peripheral.isAdvertising || peripheralRestoredNeedsAdvertisingRestart) {
            restartPeripheralAdvertising(on: peripheral)
        }
    }
    #endif
    
    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        guard !isPanicSuspended else {
            if peripheral.state == .poweredOn && peripheral.isAdvertising {
                peripheral.stopAdvertising()
            }
            return
        }
        if let error = error {
            characteristic = nil
            SecureLogger.error("❌ Failed to add service: \(error.localizedDescription)", category: .ble)
            return
        }
        
        SecureLogger.debug("✅ Service added successfully, starting advertising", category: .ble)
        
        // Start advertising after service is confirmed added
        let adData = BLERadioController.advertisementData()
        restartPeripheralAdvertising(on: peripheral)
        
        SecureLogger.debug("📡 Started advertising (LocalName: \((adData[CBAdvertisementDataLocalNameKey] as? String) != nil ? "on" : "off"), ID: \(myPeerID.id.prefix(8))…)", category: .ble)
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        guard !isPanicSuspended else {
            if peripheral.state == .poweredOn && peripheral.isAdvertising {
                peripheral.stopAdvertising()
            }
            return
        }
        if let error {
            peripheralAdvertisingRetryCount += 1
            let attempt = peripheralAdvertisingRetryCount
            SecureLogger.warning("⚠️ Failed to start advertising (attempt \(attempt)): \(error.localizedDescription)", category: .ble)
            guard attempt <= Self.maxPeripheralAdvertisingRetries else {
                return
            }
            let delay = 0.5 * pow(2.0, Double(attempt - 1))
            bleQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self,
                      !self.isPanicSuspended,
                      let pm = self.peripheralManager,
                      pm.state == .poweredOn,
                      !pm.isAdvertising else { return }
                pm.startAdvertising(BLERadioController.advertisementData())
            }
        } else {
            peripheralAdvertisingRetryCount = 0
            peripheralRestoredNeedsAdvertisingRestart = false
        }
    }
    
    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        guard !isPanicSuspended else { return }
        extendBackgroundWakeIfNeeded(reason: "central-subscribe")
        let centralUUID = central.identifier.uuidString
        SecureLogger.info("📥 Central subscribed link=c:\(centralUUID.prefix(8))…", category: .ble)
        linkStateStore.addSubscribedCentral(central)
        wakeMaintenanceCadenceIfNeeded()
        drainPendingNotificationsIfPossible()

        #if os(iOS)
        let announceDelay = isAppActive
            ? TransportConfig.blePostAnnounceDelaySeconds
            : TransportConfig.bleBackgroundPostSubscribePeripheralAnnounceDelaySeconds
        #else
        let announceDelay = TransportConfig.blePostAnnounceDelaySeconds
        #endif

        // BCH-01-004: Rate-limit subscription-triggered announces to prevent enumeration attacks
        let now = ContinuousClock.now
        switch subscriptionAnnounceLimiter.decision(for: centralUUID, now: now) {
        case .allowed:
            break
        case let .rateLimited(backoffSeconds, attemptCount, suppressAnnounce):
            SecureLogger.warning("🛡️ BCH-01-004: Rate-limited announce for central \(centralUUID.prefix(8))... (backoff: \(Int(backoffSeconds))s, attempts: \(attemptCount))", category: .security)
            if suppressAnnounce {
                SecureLogger.warning("🚨 BCH-01-004: Possible enumeration attack from central \(centralUUID.prefix(8))... - suppressing announce", category: .security)
                return
            }

            // Still flush directed packets for legitimate mesh operation
            engineScheduler.schedule(after: announceDelay) { [weak self] in
                self?.flushDirectedSpool()
            }
            return
        }

        // Send announce to the newly subscribed central promptly (especially
        // when backgrounded so the full handshake finishes within the brief
        // CoreBluetooth wake window).
        engineScheduler.schedule(after: announceDelay) { [weak self] in
            self?.sendAnnounce(forceSend: true)
            // Flush any spooled directed packets now that we have a central subscribed
            self?.flushDirectedSpool()
        }
    }
    
    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        extendBackgroundWakeIfNeeded(reason: "central-unsubscribe")
        let centralID = central.identifier.uuidString
        SecureLogger.info("📤 Central unsubscribed link=c:\(centralID.prefix(8))…", category: .ble)
        // bleQueue: physical retirement now.
        pendingNotifications.removeTarget { $0.identifier.uuidString == centralID }
        pendingWriteBuffers.remove(for: centralID)
        linkStateStore.removeSubscribedCentral(central)

        // Ensure we're still advertising for other devices to find us
        ensurePeripheralAdvertisingIfPoweredOn()

        // Identity retirement and peer-disconnect bookkeeping ride the
        // link-event port.
        emitLinkEvent(.centralLinkEnded(centralUUID: centralID))
    }
    
    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        guard !isPanicSuspended else { return }
        drainPendingNotifications(logPrefix: "✅ Sent")
    }

    func logBackpressureSampled(_ message: @autoclosure () -> String) {
        notificationBackpressureLogCount += 1
        if notificationBackpressureLogCount == 1 ||
            notificationBackpressureLogCount.isMultiple(of: TransportConfig.bleBackpressureLogInterval) {
            SecureLogger.debug("\(message()) [backpressure event #\(notificationBackpressureLogCount)]", category: .ble)
        }
    }

    func drainPendingNotifications(logPrefix: String) {
        let work: @Sendable () -> Void = { [weak self] in
            guard let self = self,
                  let characteristic = self.characteristic,
                  !self.pendingNotifications.isEmpty else { return }

            var totalSent = 0
            while true {
                _ = self.pendingNotifications.promoteOverflow(
                    capCount: TransportConfig.blePendingNotificationsCapCount
                )
                let sentCount = self.pendingNotifications.drain { notification in
                    self.peripheralManager?.updateValue(
                        notification.data,
                        for: characteristic,
                        onSubscribedCentrals: notification.targets
                    ) ?? false
                }
                totalSent += sentCount
                if sentCount == 0 || self.pendingNotifications.overflowCount == 0 {
                    break
                }
            }
            _ = self.pendingNotifications.promoteOverflow(
                capCount: TransportConfig.blePendingNotificationsCapCount
            )

            if !self.pendingNotifications.isEmpty {
                self.logBackpressureSampled("⚠️ Notification queue still full after \(totalSent) sent, \(self.pendingNotifications.count) pending, \(self.pendingNotifications.overflowCount) overflow")
            } else if totalSent > 0 {
                self.logBackpressureSampled("\(logPrefix) \(totalSent) pending notifications from retry queue (0 still pending)")
            }
        }
        if isOnBLEQueue {
            work()
        } else {
            bleQueue.async(execute: work)
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        // Suppress logs for single write requests to reduce noise
        if requests.count > 1 {
            SecureLogger.debug("📥 Received \(requests.count) write requests from central", category: .ble)
        }
        
        // IMPORTANT: Respond immediately to prevent timeouts!
        // We must respond within a few milliseconds or the central will timeout
        for request in requests {
            peripheral.respond(to: request, withResult: .success)
        }
        guard !isPanicSuspended, !requests.isEmpty else { return }
        extendBackgroundWakeIfNeeded(reason: "rx-write")

        // Fast path for the ~99% single-request case (avoids Dictionary(grouping:) + sort allocations)
        if requests.count == 1 {
            let request = requests[0]
            let centralUUID = request.central.identifier.uuidString
            let chunks: [BLEInboundWriteChunk] = if let data = request.value, !data.isEmpty {
                [BLEInboundWriteChunk(offset: request.offset, data: data)]
            } else {
                []
            }
            let result = pendingWriteBuffers.append(
                chunks: chunks,
                for: centralUUID,
                capBytes: TransportConfig.blePendingWriteBufferCapBytes
            )
            let hasMultiple = request.offset > 0
            switch result {
            case let .decoded(packet, metadata):
                logAccumulatedCentralWrite(metadata, centralUUID: centralUUID)
                processDecodedCentralWrite(packet, centralUUID: centralUUID, central: request.central)
            case let .waiting(metadata):
                logAccumulatedCentralWrite(metadata, centralUUID: centralUUID)
                logFailedSingleWriteIfNeeded(hasMultiple: hasMultiple, sortedRequests: requests)
            case let .oversized(metadata):
                logAccumulatedCentralWrite(metadata, centralUUID: centralUUID)
                SecureLogger.warning("⚠️ Dropping oversized pending write buffer (\(metadata.accumulatedBytes) bytes) for central \(centralUUID.prefix(8))…", category: .session)
                logFailedSingleWriteIfNeeded(hasMultiple: hasMultiple, sortedRequests: requests)
            }
            return
        }
        
        // Process writes. For long writes, CoreBluetooth may deliver multiple CBATTRequest values with offsets.
        // Combine per-central request values by offset before decoding.
        // Process directly on our message queue to match transport context
        let grouped = Dictionary(grouping: requests, by: { $0.central.identifier.uuidString })
        for (centralUUID, group) in grouped {
            // Sort by offset ascending
            let sorted = group.sorted { $0.offset < $1.offset }
            let hasMultiple = sorted.count > 1 || (sorted.first?.offset ?? 0) > 0
            let chunks = sorted.compactMap { request -> BLEInboundWriteChunk? in
                guard let data = request.value, !data.isEmpty else { return nil }
                return BLEInboundWriteChunk(offset: request.offset, data: data)
            }

            let result = pendingWriteBuffers.append(
                chunks: chunks,
                for: centralUUID,
                capBytes: TransportConfig.blePendingWriteBufferCapBytes
            )

            switch result {
            case let .decoded(packet, metadata):
                logAccumulatedCentralWrite(metadata, centralUUID: centralUUID)
                processDecodedCentralWrite(packet, centralUUID: centralUUID, central: sorted[0].central)

            case let .waiting(metadata):
                logAccumulatedCentralWrite(metadata, centralUUID: centralUUID)
                logFailedSingleWriteIfNeeded(hasMultiple: hasMultiple, sortedRequests: sorted)

            case let .oversized(metadata):
                logAccumulatedCentralWrite(metadata, centralUUID: centralUUID)
                SecureLogger.warning("⚠️ Dropping oversized pending write buffer (\(metadata.accumulatedBytes) bytes) for central \(centralUUID.prefix(8))…", category: .ble)
                logFailedSingleWriteIfNeeded(hasMultiple: hasMultiple, sortedRequests: sorted)
            }
        }
    }

    private func logAccumulatedCentralWrite(_ metadata: BLEInboundWriteAppendMetadata, centralUUID: String) {
        guard let packetType = metadata.packetType,
              packetType != MessageType.announce.rawValue else { return }

        SecureLogger.debug(
            "📥 Accumulated write from central \(centralUUID.prefix(8))…: size=\(metadata.accumulatedBytes) (+\(metadata.appendedBytes)) bytes (type=\(packetType)), offsets=\(metadata.offsets)",
            category: .ble
        )
    }

    private func logFailedSingleWriteIfNeeded(hasMultiple: Bool, sortedRequests: [CBATTRequest]) {
        guard !hasMultiple, let raw = sortedRequests.first?.value else { return }

        let prefix = raw.prefix(16).map { String(format: "%02x", $0) }.joined(separator: " ")
        SecureLogger.error("❌ Failed to decode packet from central (len=\(raw.count), prefix=\(prefix))", category: .ble)
    }

    private func processDecodedCentralWrite(_ packet: BitchatPacket, centralUUID: String, central: CBCentral) {
        // bleQueue: physical bookkeeping only. A writer is a live central
        // whether or not it subscribed; track it so directed replies and
        // the fanout planner can reach it.
        linkStateStore.addSubscribedCentral(central)
        wakeMaintenanceCadenceIfNeeded()
        // Attribution is engine work (the engine owns the bindings).
        emitLinkEvent(.frameDecoded(
            packet,
            link: .central(centralUUID),
            linkDescription: "Central \(centralUUID.prefix(8))…"
        ))
    }
}

enum BLEPeripheralPoweredOnAction: Equatable {
    case reusePublishedService(
        shouldStartAdvertising: Bool,
        shouldAnnounceToSubscribedCentrals: Bool
    )
    case rebuildAndAddService
}

extension BLEService {
    static let peripheralCharacteristicProperties: CBCharacteristicProperties = [
        .notify, .write, .writeWithoutResponse, .read
    ]
    static let peripheralCharacteristicPermissions: CBAttributePermissions = [
        .readable, .writeable
    ]

    /// Returns the restored BitChat characteristic only when the restored GATT
    /// database already matches what `peripheralManagerDidUpdateState(.poweredOn)`
    /// would publish. Returning `nil` falls back to `removeAllServices()` + `add(service)`.
    static func restoredBitChatCharacteristic(
        from restoredServices: [CBMutableService]
    ) -> CBMutableCharacteristic? {
        guard restoredServices.count == 1,
              let service = restoredServices.first,
              service.uuid == BLEService.serviceUUID,
              service.isPrimary,
              let characteristics = service.characteristics,
              characteristics.count == 1,
              let restored = characteristics.first as? CBMutableCharacteristic,
              restored.uuid == BLEService.characteristicUUID,
              restored.properties.contains(peripheralCharacteristicProperties),
              restored.permissions.contains(peripheralCharacteristicPermissions) else {
            return nil
        }
        return restored
    }

    /// Returns whether CoreBluetooth's restored peripheral advertisement data
    /// already matches BitChat's privacy-preserving service-only advert.
    /// Handles `CBUUID`, `String`, `UUID`, and `Data` representations that iOS
    /// may surface inside `CBPeripheralManagerRestoredStateAdvertisementDataKey`.
    static func restoredAdvertisementMatchesBitChat(
        _ restoredAdvertisement: [String: Any]
    ) -> Bool {
        guard restoredAdvertisement[CBAdvertisementDataLocalNameKey] == nil,
              let rawUUIDs = restoredAdvertisement[CBAdvertisementDataServiceUUIDsKey] as? [Any],
              !rawUUIDs.isEmpty else {
            return false
        }
        let parsed: [CBUUID] = rawUUIDs.compactMap { element in
            if let uuid = element as? CBUUID {
                return uuid
            }
            if let uuid = element as? UUID {
                return CBUUID(nsuuid: uuid)
            }
            if let str = element as? String {
                if let uuid = UUID(uuidString: str) {
                    return CBUUID(nsuuid: uuid)
                }
                let cleaned = str.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                if cleaned == BLEService.serviceUUID.uuidString.uppercased() {
                    return BLEService.serviceUUID
                }
                return nil
            }
            if let data = element as? Data,
               data.count == 2 || data.count == 4 || data.count == 16 {
                return CBUUID(data: data)
            }
            return nil
        }
        guard parsed.count == rawUUIDs.count else {
            return false
        }
        return parsed.count == 1 && parsed[0] == BLEService.serviceUUID
    }

    static func peripheralPoweredOnAction(
        hasPublishedCharacteristic: Bool,
        isAdvertising: Bool,
        subscribedCentralCount: Int
    ) -> BLEPeripheralPoweredOnAction {
        guard hasPublishedCharacteristic else {
            return .rebuildAndAddService
        }
        return .reusePublishedService(
            shouldStartAdvertising: !isAdvertising,
            shouldAnnounceToSubscribedCentrals: subscribedCentralCount > 0
        )
    }

    static func shouldPreserveSubscribedCentralsOnIdentityReload(
        hasPublishedCharacteristic: Bool,
        isPanicSuspended: Bool
    ) -> Bool {
        hasPublishedCharacteristic && !isPanicSuspended
    }
}
