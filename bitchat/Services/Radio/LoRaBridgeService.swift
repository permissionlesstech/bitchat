//
// LoRaBridgeService.swift
// bitchat
//
// Band 3 (City-Scale Off-Grid, 10–40 km): BLE-attached external LoRa radio
// bridge supporting both off-the-shelf Meshtastic radios (Heltec, RAK, T-Beam)
// and RNode / Reticulum KISS TNC radios over Nordic UART.
//
// Design invariants:
// - Dedicated CBCentralManager completely isolated from BLEService's mesh radio.
// - Priority admission: encrypted Group SOS / Crew pins > offline Noise-sealed
//   Courier envelopes > public chat & board notices. Never floods voice frames,
//   media files, gossip sync, announces, or session-bound Noise DMs over slow
//   sub-GHz links.
// - Rolling 60-second airtime budget (`LoRaRegionPreset.maxFramesPerMinute`)
//   prevents jamming ISM bands.
// - Strict packet-ID loop prevention ensures packets bridged BLE -> LoRa -> BLE
//   never echo back onto LoRa.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
@preconcurrency import CoreBluetooth
import Foundation
import Observation

// MARK: - Models & Policy

struct LoRaHardwareDevice: Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let radioProtocol: LoRaRadioProtocol
    let rssi: Int
}

enum LoRaConnectionState: Equatable, Sendable {
    case disconnected
    case scanning
    case connecting(deviceName: String)
    case connected(device: LoRaHardwareDevice)
    case unavailable(reason: String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var connectedDevice: LoRaHardwareDevice? {
        if case .connected(let device) = self { return device }
        return nil
    }
}

enum LoRaTrafficPriority: Int, Comparable, Equatable, Sendable {
    case critical = 0 // Encrypted group SOS / Crew Radar / Crew check-ins
    case high = 1     // Noise-sealed courier envelopes & compact private DMs
    case normal = 2   // Compact public mesh chat & bulletin board notices

    static func < (lhs: LoRaTrafficPriority, rhs: LoRaTrafficPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

enum LoRaRelayPolicy {
    static let maxGroupPayloadBytes = 1200
    static let maxCourierPayloadBytes = 1536
    static let maxCompactMessageBytes = 768
    static let maxBridgedInboundTTL: UInt8 = 3

    /// Determines whether `packet` is eligible to cross a slow sub-GHz LoRa
    /// link and assigns its queue priority. Checks TTL and packet type BEFORE
    /// encoding/compressing so ineligible types (fragments, file transfers,
    /// voice, announces, handshakes, pings, sync) never pay `BinaryProtocol.encode`.
    static func admissionPriority(for packet: BitchatPacket) -> LoRaTrafficPriority? {
        admittedPacket(for: packet)?.priority
    }

    /// Evaluates eligibility and returns both the assigned priority and the
    /// unpadded wire encoding so callers avoid re-encoding the packet.
    static func admittedPacket(for packet: BitchatPacket) -> (priority: LoRaTrafficPriority, rawBytes: Data)? {
        guard packet.ttl > 0 else { return nil }
        guard let type = MessageType(rawValue: packet.type) else { return nil }
        let priority: LoRaTrafficPriority
        let maxEncodedBytes: Int
        switch type {
        case .groupMessage:
            priority = .critical
            maxEncodedBytes = min(maxGroupPayloadBytes, LoRaChunkFrame.maxEncodedPacketBytes)
        case .courierEnvelope:
            priority = .high
            maxEncodedBytes = min(maxCourierPayloadBytes, LoRaChunkFrame.maxEncodedPacketBytes)
        case .message, .boardPost:
            priority = .normal
            maxEncodedBytes = min(maxCompactMessageBytes, LoRaChunkFrame.maxEncodedPacketBytes)
        case .announce, .announceV2, .leave, .requestSync, .noiseHandshake,
             .noiseEncrypted, .fragment, .fileTransfer, .prekeyBundle, .ping,
             .pong, .nostrCarrier, .voiceFrame:
            // `.noiseEncrypted` requires an interactive `.noiseHandshake`, which
            // is not bridged over LoRa; cross-island 1:1 DMs travel as
            // self-authenticating Noise-X / prekey `CourierEnvelope` packets.
            return nil
        }

        guard let rawBytes = packet.toBinaryData(padding: false),
              !rawBytes.isEmpty,
              rawBytes.count <= maxEncodedBytes else {
            return nil
        }
        return (priority, rawBytes)
    }
}

// MARK: - Backend Protocol

@MainActor
protocol LoRaRadioBackend: AnyObject {
    var onDiscoveredDevice: (@MainActor (LoRaHardwareDevice) -> Void)? { get set }
    var onConnectionStateChanged: (@MainActor (LoRaConnectionState) -> Void)? { get set }
    var onReceivedAirPayload: (@MainActor (_ chunkBytes: Data, _ protocolUsed: LoRaRadioProtocol) -> Void)? { get set }

    func startScanning()
    func stopScanning()
    func connect(deviceID: String)
    func disconnect()
    @discardableResult
    func transmitAirPayload(_ chunkBytes: Data, packetID: UInt32, protocolUsed: LoRaRadioProtocol) -> Bool
}

// MARK: - Meshtastic BLE Configuration Handshake

/// Pure state machine driving the Meshtastic PhoneAPI connection handshake:
/// 1. Send `ToRadio.want_config_id(nonce)` so the radio exits `STATE_SEND_NOTHING`.
/// 2. Drain `FromRadio` config/NodeDB frames until `FromRadio.config_complete_id == nonce`.
/// 3. Declare the bridge connected (`STATE_SEND_PACKETS`) and deliver `PRIVATE_APP` chunks.
struct MeshtasticSessionHandshake: Sendable {
    struct Action: Equatable, Sendable {
        let shouldContinueDraining: Bool
        let completedDevice: LoRaHardwareDevice?
        let privateAppPayload: Data?
    }

    private var pendingConfig: (device: LoRaHardwareDevice, configID: UInt32)?

    var isAwaitingConfig: Bool {
        pendingConfig != nil
    }

    mutating func begin(for device: LoRaHardwareDevice, nonce: UInt32) -> Data {
        let nonZeroNonce = nonce == 0 ? 1 : nonce
        pendingConfig = (device: device, configID: nonZeroNonce)
        return MeshtasticBLEFrameCodec.encodeWantConfig(nonce: nonZeroNonce)
    }

    mutating func processFromRadio(_ bytes: Data) -> Action {
        guard !bytes.isEmpty else {
            return Action(shouldContinueDraining: false, completedDevice: nil, privateAppPayload: nil)
        }

        guard let message = MeshtasticBLEFrameCodec.decodeFromRadioMessage(bytes) else {
            // Malformed frame; continue draining queued responses.
            return Action(shouldContinueDraining: true, completedDevice: nil, privateAppPayload: nil)
        }

        switch message {
        case .configComplete(let receivedID):
            if let pending = pendingConfig, receivedID == pending.configID {
                pendingConfig = nil
                return Action(shouldContinueDraining: true, completedDevice: pending.device, privateAppPayload: nil)
            }
            return Action(shouldContinueDraining: true, completedDevice: nil, privateAppPayload: nil)

        case .privateAppPayload(let payload):
            return Action(shouldContinueDraining: true, completedDevice: nil, privateAppPayload: payload)

        case .other:
            return Action(shouldContinueDraining: true, completedDevice: nil, privateAppPayload: nil)
        }
    }

    mutating func reset() {
        pendingConfig = nil
    }
}

/// Pure ownership tracker for CoreBluetooth pending and active LoRa peripheral
/// connections so `disconnect()` cancels in-flight `manager.connect` requests
/// and rejects late `didConnect` callbacks from cancelled attempts.
struct LoRaBLEConnectionGate: Sendable {
    private(set) var pendingID: UUID?
    private(set) var activeID: UUID?

    mutating func beginConnect(_ id: UUID) -> [UUID] {
        var toCancel: [UUID] = []
        if let prev = pendingID, prev != id { toCancel.append(prev) }
        if let active = activeID, active != id, !toCancel.contains(active) { toCancel.append(active) }
        pendingID = id
        activeID = nil
        return toCancel
    }

    /// Accepts `didConnect` only when `id` matches the currently pending request.
    mutating func acceptDidConnect(_ id: UUID) -> Bool {
        guard pendingID == id else { return false }
        pendingID = nil
        activeID = id
        return true
    }

    mutating func cancelAll() -> [UUID] {
        var toCancel: [UUID] = []
        if let active = activeID { toCancel.append(active) }
        if let pending = pendingID, !toCancel.contains(pending) { toCancel.append(pending) }
        pendingID = nil
        activeID = nil
        return toCancel
    }

    func owns(_ id: UUID) -> Bool {
        activeID == id || pendingID == id
    }
}

// MARK: - Live CoreBluetooth LoRa Backend (Meshtastic GATT + RNode KISS UART)

@MainActor
final class LiveCoreBluetoothLoRaBackend: NSObject, LoRaRadioBackend {
    var onDiscoveredDevice: (@MainActor (LoRaHardwareDevice) -> Void)?
    var onConnectionStateChanged: (@MainActor (LoRaConnectionState) -> Void)?
    var onReceivedAirPayload: (@MainActor (_ chunkBytes: Data, _ protocolUsed: LoRaRadioProtocol) -> Void)?

    private nonisolated static let meshtasticServiceUUID = CBUUID(string: LoRaHardwareUUIDs.meshtasticService)
    private nonisolated static let meshtasticToRadioUUID = CBUUID(string: LoRaHardwareUUIDs.meshtasticToRadio)
    private nonisolated static let meshtasticFromRadioUUID = CBUUID(string: LoRaHardwareUUIDs.meshtasticFromRadio)
    private nonisolated static let meshtasticFromNumUUID = CBUUID(string: LoRaHardwareUUIDs.meshtasticFromNum)

    private nonisolated static let nusServiceUUID = CBUUID(string: LoRaHardwareUUIDs.nordicUARTService)
    private nonisolated static let nusRXUUID = CBUUID(string: LoRaHardwareUUIDs.nordicUARTRX)
    private nonisolated static let nusTXUUID = CBUUID(string: LoRaHardwareUUIDs.nordicUARTTX)

    private let bleQueue = DispatchQueue(label: "chat.bitchat.lora.ble", qos: .utility)
    private var centralManager: CBCentralManager?
    private var peripheralsByID: [String: CBPeripheral] = [:]
    private var peripheralsByUUID: [UUID: CBPeripheral] = [:]
    private var protocolByID: [String: LoRaRadioProtocol] = [:]
    private var connectionGate = LoRaBLEConnectionGate()
    private var connectedPeripheral: CBPeripheral?
    private var connectedDevice: LoRaHardwareDevice?
    private var pendingMeshtasticDevice: LoRaHardwareDevice?
    private var writeCharacteristic: CBCharacteristic?
    private var meshtasticFromRadioCharacteristic: CBCharacteristic?
    private var meshtasticHandshake = MeshtasticSessionHandshake()
    private var meshtasticHandshakeTask: Task<Void, Never>?
    private var kissDecoder = KISSFrameCodec.StreamDecoder()
    private var pendingScanAfterPowerOn = false

    private func ensureCentralManager() -> CBCentralManager {
        if let centralManager { return centralManager }
        let manager = CBCentralManager(delegate: self, queue: bleQueue)
        centralManager = manager
        return manager
    }

    func startScanning() {
        let manager = ensureCentralManager()
        if manager.state == .poweredOn {
            pendingScanAfterPowerOn = false
            onConnectionStateChanged?(.scanning)
            bleQueue.async {
                manager.scanForPeripherals(
                    withServices: [Self.meshtasticServiceUUID, Self.nusServiceUUID],
                    options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
                )
            }
        } else if manager.state == .unauthorized || manager.state == .unsupported {
            onConnectionStateChanged?(.unavailable(reason: String(
                localized: "tri_band.lora.error.bluetooth_unavailable",
                defaultValue: "Bluetooth unavailable for LoRa radio.",
                comment: "Error status when Bluetooth is unavailable for the LoRa bridge"
            )))
        } else {
            pendingScanAfterPowerOn = true
            onConnectionStateChanged?(.scanning)
        }
    }

    func stopScanning() {
        pendingScanAfterPowerOn = false
        guard let manager = centralManager else { return }
        bleQueue.async {
            manager.stopScan()
        }
        if connectedDevice == nil {
            onConnectionStateChanged?(.disconnected)
        }
    }

    func connect(deviceID: String) {
        guard let peripheral = peripheralsByID[deviceID],
              let manager = centralManager else {
            return
        }
        meshtasticHandshakeTask?.cancel()
        meshtasticHandshakeTask = nil
        meshtasticHandshake.reset()
        connectedPeripheral = nil
        connectedDevice = nil
        pendingMeshtasticDevice = nil
        writeCharacteristic = nil
        meshtasticFromRadioCharacteristic = nil
        kissDecoder.reset()

        let previousToCancel = connectionGate.beginConnect(peripheral.identifier)
            .compactMap { peripheralsByUUID[$0] }
        let name = peripheral.name ?? "LoRa Radio"
        onConnectionStateChanged?(.connecting(deviceName: name))
        bleQueue.async {
            manager.stopScan()
            for previous in previousToCancel {
                manager.cancelPeripheralConnection(previous)
            }
            manager.connect(peripheral, options: nil)
        }
    }

    func disconnect() {
        pendingScanAfterPowerOn = false
        meshtasticHandshakeTask?.cancel()
        meshtasticHandshakeTask = nil
        meshtasticHandshake.reset()
        var peripheralsToCancel = connectionGate.cancelAll().compactMap { peripheralsByUUID[$0] }
        if let active = connectedPeripheral,
           !peripheralsToCancel.contains(where: { $0.identifier == active.identifier }) {
            peripheralsToCancel.append(active)
        }
        connectedPeripheral = nil
        connectedDevice = nil
        pendingMeshtasticDevice = nil
        writeCharacteristic = nil
        meshtasticFromRadioCharacteristic = nil
        kissDecoder.reset()
        let toCancel = peripheralsToCancel
        if let manager = centralManager {
            bleQueue.async {
                manager.stopScan()
                for peripheral in toCancel {
                    manager.cancelPeripheralConnection(peripheral)
                }
            }
        }
        onConnectionStateChanged?(.disconnected)
    }

    @discardableResult
    func transmitAirPayload(
        _ chunkBytes: Data,
        packetID: UInt32,
        protocolUsed: LoRaRadioProtocol
    ) -> Bool {
        guard connectedDevice != nil,
              let peripheral = connectedPeripheral,
              let characteristic = writeCharacteristic else {
            return false
        }

        let wireBytes: Data
        switch protocolUsed {
        case .meshtastic:
            guard let encoded = MeshtasticBLEFrameCodec.encodeToRadio(
                payload: chunkBytes,
                packetID: packetID
            ) else {
                return false
            }
            wireBytes = encoded
        case .rnodeKISS:
            wireBytes = KISSFrameCodec.encode(chunkBytes)
        }

        let writeType: CBCharacteristicWriteType = characteristic.properties.contains(.write)
            ? .withResponse
            : .withoutResponse
        bleQueue.async {
            peripheral.writeValue(wireBytes, for: characteristic, type: writeType)
        }
        return true
    }

    fileprivate func startMeshtasticConfigHandshake(
        peripheral: CBPeripheral,
        device: LoRaHardwareDevice,
        toRadio: CBCharacteristic,
        fromRadio: CBCharacteristic
    ) {
        let nonce = UInt32.random(in: 1...UInt32.max)
        let wantConfigBytes = meshtasticHandshake.begin(for: device, nonce: nonce)
        pendingMeshtasticDevice = device

        let writeType: CBCharacteristicWriteType = toRadio.properties.contains(.write)
            ? .withResponse
            : .withoutResponse
        bleQueue.async {
            peripheral.writeValue(wantConfigBytes, for: toRadio, type: writeType)
            peripheral.readValue(for: fromRadio)
        }

        // Retry one FromRadio read shortly after the write in case the initial
        // read raced ahead of firmware processing, and fail closed if the radio
        // never finishes config sync.
        meshtasticHandshakeTask?.cancel()
        meshtasticHandshakeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled, let self, self.meshtasticHandshake.isAwaitingConfig else { return }
            if let currentPeripheral = self.connectedPeripheral,
               let currentFromRadio = self.meshtasticFromRadioCharacteristic {
                self.bleQueue.async {
                    currentPeripheral.readValue(for: currentFromRadio)
                }
            }

            try? await Task.sleep(nanoseconds: 14_500_000_000)
            guard !Task.isCancelled, self.meshtasticHandshake.isAwaitingConfig else { return }
            SecureLogger.warning("LoRa: Meshtastic config handshake timed out for \(device.name)", category: .ble)
            self.disconnect()
        }
    }

    fileprivate func handlePeripheralBytes(_ bytes: Data, from characteristicUUID: CBUUID) {
        guard let activeProtocol = connectedDevice?.radioProtocol ?? pendingMeshtasticDevice?.radioProtocol else {
            return
        }
        switch activeProtocol {
        case .meshtastic:
            if characteristicUUID == Self.meshtasticFromNumUUID {
                // `FromNum` notifies that a new FromRadio packet is ready to read.
                if let peripheral = connectedPeripheral,
                   let fromRadio = meshtasticFromRadioCharacteristic {
                    bleQueue.async {
                        peripheral.readValue(for: fromRadio)
                    }
                }
            } else if characteristicUUID == Self.meshtasticFromRadioUUID {
                let action = meshtasticHandshake.processFromRadio(bytes)
                if let completed = action.completedDevice {
                    meshtasticHandshakeTask?.cancel()
                    meshtasticHandshakeTask = nil
                    pendingMeshtasticDevice = nil
                    connectedDevice = completed
                    onConnectionStateChanged?(.connected(device: completed))
                }
                if let payload = action.privateAppPayload {
                    onReceivedAirPayload?(payload, .meshtastic)
                }
                // Meshtastic queues multiple config/data packets; drain until an empty read returns.
                if action.shouldContinueDraining,
                   let peripheral = connectedPeripheral,
                   let fromRadio = meshtasticFromRadioCharacteristic {
                    bleQueue.async {
                        peripheral.readValue(for: fromRadio)
                    }
                }
            }
        case .rnodeKISS:
            if characteristicUUID == Self.nusTXUUID {
                let frames = kissDecoder.append(bytes)
                for frame in frames {
                    onReceivedAirPayload?(frame, .rnodeKISS)
                }
            }
        }
    }
}

extension LiveCoreBluetoothLoRaBackend: CBCentralManagerDelegate, CBPeripheralDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let state = central.state
        Task { @MainActor [weak self] in
            guard let self else { return }
            switch state {
            case .poweredOn:
                if self.pendingScanAfterPowerOn {
                    self.startScanning()
                }
            case .poweredOff:
                self.disconnect()
                self.onConnectionStateChanged?(.unavailable(reason: String(
                    localized: "tri_band.lora.error.bluetooth_off",
                    defaultValue: "Bluetooth is powered off.",
                    comment: "Error status when Bluetooth is powered off while scanning for LoRa radios"
                )))
            case .unauthorized:
                self.onConnectionStateChanged?(.unavailable(reason: String(
                    localized: "tri_band.lora.error.bluetooth_denied",
                    defaultValue: "Bluetooth permission denied.",
                    comment: "Error status when Bluetooth permission is denied for LoRa radio scanning"
                )))
            case .unsupported:
                self.onConnectionStateChanged?(.unavailable(reason: String(
                    localized: "tri_band.lora.error.bluetooth_unsupported",
                    defaultValue: "Bluetooth LE unsupported.",
                    comment: "Error status when Bluetooth LE is unsupported on the device"
                )))
            default:
                break
            }
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let serviceUUIDs = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let detectedProtocol: LoRaRadioProtocol = serviceUUIDs.contains(Self.meshtasticServiceUUID)
            ? .meshtastic
            : .rnodeKISS
        let id = peripheral.identifier.uuidString
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? peripheral.name
            ?? (detectedProtocol == .meshtastic ? "Meshtastic Radio" : "RNode KISS Radio")
        let rssiValue = RSSI.intValue

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.peripheralsByID[id] = peripheral
            self.peripheralsByUUID[peripheral.identifier] = peripheral
            self.protocolByID[id] = detectedProtocol
            let device = LoRaHardwareDevice(
                id: id,
                name: name,
                radioProtocol: detectedProtocol,
                rssi: rssiValue
            )
            self.onDiscoveredDevice?(device)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let id = peripheral.identifier.uuidString
        let uuid = peripheral.identifier
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Reject late `didConnect` callbacks for connection attempts that
            // were already cancelled by `disconnect()` / panic teardown.
            guard self.connectionGate.acceptDidConnect(uuid) else {
                self.bleQueue.async {
                    central.cancelPeripheralConnection(peripheral)
                }
                return
            }
            peripheral.delegate = self
            self.connectedPeripheral = peripheral
            let proto = self.protocolByID[id] ?? .meshtastic
            let targetService = proto == .meshtastic ? Self.meshtasticServiceUUID : Self.nusServiceUUID
            self.bleQueue.async {
                peripheral.discoverServices([targetService])
            }
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        let uuid = peripheral.identifier
        Task { @MainActor [weak self] in
            guard let self, self.connectionGate.owns(uuid) else { return }
            self.disconnect()
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        let uuid = peripheral.identifier
        Task { @MainActor [weak self] in
            guard let self, self.connectionGate.owns(uuid) else { return }
            self.disconnect()
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let services = peripheral.services else { return }
        for service in services {
            if service.uuid == Self.meshtasticServiceUUID {
                peripheral.discoverCharacteristics(
                    [Self.meshtasticToRadioUUID, Self.meshtasticFromRadioUUID, Self.meshtasticFromNumUUID],
                    for: service
                )
            } else if service.uuid == Self.nusServiceUUID {
                peripheral.discoverCharacteristics(
                    [Self.nusRXUUID, Self.nusTXUUID],
                    for: service
                )
            }
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        guard error == nil, let characteristics = service.characteristics else { return }
        let id = peripheral.identifier.uuidString
        let name = peripheral.name ?? "LoRa Radio"

        Task { @MainActor [weak self] in
            guard let self, self.connectedPeripheral?.identifier == peripheral.identifier else { return }
            let proto = self.protocolByID[id] ?? .meshtastic
            for char in characteristics {
                switch char.uuid {
                case Self.meshtasticToRadioUUID, Self.nusRXUUID:
                    self.writeCharacteristic = char
                case Self.meshtasticFromRadioUUID:
                    self.meshtasticFromRadioCharacteristic = char
                case Self.meshtasticFromNumUUID, Self.nusTXUUID:
                    self.bleQueue.async {
                        peripheral.setNotifyValue(true, for: char)
                    }
                default:
                    break
                }
            }
            if let writeChar = self.writeCharacteristic {
                let device = LoRaHardwareDevice(
                    id: id,
                    name: name,
                    radioProtocol: proto,
                    rssi: 0
                )
                switch proto {
                case .rnodeKISS:
                    self.connectedDevice = device
                    self.onConnectionStateChanged?(.connected(device: device))
                case .meshtastic:
                    // Meshtastic stays in STATE_SEND_NOTHING until we send
                    // `ToRadio.want_config_id` and drain through `config_complete_id`.
                    if let fromRadio = self.meshtasticFromRadioCharacteristic,
                       !self.meshtasticHandshake.isAwaitingConfig,
                       self.connectedDevice == nil {
                        self.startMeshtasticConfigHandshake(
                            peripheral: peripheral,
                            device: device,
                            toRadio: writeChar,
                            fromRadio: fromRadio
                        )
                    }
                }
            }
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard error == nil, characteristic.uuid == Self.meshtasticToRadioUUID else { return }
        Task { @MainActor [weak self] in
            guard let self,
                  self.connectedPeripheral?.identifier == peripheral.identifier,
                  self.meshtasticHandshake.isAwaitingConfig,
                  let fromRadio = self.meshtasticFromRadioCharacteristic else {
                return
            }
            self.bleQueue.async {
                peripheral.readValue(for: fromRadio)
            }
        }
    }

    nonisolated func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard error == nil, let value = characteristic.value else { return }
        let uuid = characteristic.uuid
        Task { @MainActor [weak self] in
            guard let self, self.connectedPeripheral?.identifier == peripheral.identifier else { return }
            self.handlePeripheralBytes(value, from: uuid)
        }
    }
}

// MARK: - LoRaBridgeService

@Observable
@MainActor
final class LoRaBridgeService {
    static let shared = LoRaBridgeService()

    enum Limits {
        static let maxPendingOutboundPackets = 24
        static let maxTrackedPacketIDs = 512
        static let maxDiscoveredDevices = 16
        static let airtimeWindowSeconds: TimeInterval = 60.0
    }

    private struct OutboundQueueEntry {
        let dedupPacketID: UInt32
        let wirePacketID: UInt32
        let priority: LoRaTrafficPriority
        let enqueuedAt: Date
        let totalChunks: Int
        var remainingChunks: [LoRaChunkFrame]
        /// Asked before every chunk, because an entry can wait here for minutes.
        let isWithdrawn: (@MainActor @Sendable () -> Bool)?
        let onCompletion: (@MainActor @Sendable (Bool) -> Void)?

        var hasTransmittedChunks: Bool {
            remainingChunks.count < totalChunks
        }
    }

    private(set) var isEnabled: Bool
    private(set) var regionPreset: LoRaRegionPreset
    private(set) var connectionState: LoRaConnectionState = .disconnected
    private(set) var discoveredDevices: [LoRaHardwareDevice] = []
    private(set) var packetsBridgedOutbound: Int = 0
    private(set) var packetsBridgedInbound: Int = 0
    private(set) var pendingOutboundCount: Int = 0
    private(set) var recentFramesInLastMinute: Int = 0

    @ObservationIgnored private let backend: any LoRaRadioBackend
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private var reassembler = LoRaReassemblyBuffer()
    @ObservationIgnored private var seenPacketIDs: [UInt32] = []
    @ObservationIgnored private var seenPacketIDSet: Set<UInt32> = []
    @ObservationIgnored private var seenWireFrameIDs: [UInt32] = []
    @ObservationIgnored private var seenWireFrameIDSet: Set<UInt32> = []
    @ObservationIgnored private var outboundQueue: [OutboundQueueEntry] = []
    @ObservationIgnored private var sentFrameTimestamps: [Date] = []
    @ObservationIgnored private var drainTask: Task<Void, Never>?
    @ObservationIgnored private var nextOuterFrameID: UInt32 = UInt32.random(in: 1...UInt32.max)
    @ObservationIgnored private var isNotifyingCapacityAvailable = false

    // MARK: - Wiring (closure-injected)

    /// Injects a validated, reassembled `BitchatPacket` received over LoRa back
    /// into the local BLE mesh engine for decryption, display, and local relay.
    @ObservationIgnored var onInboundMeshPacket: (@MainActor (_ packet: BitchatPacket) -> Void)?
    /// Fired when the `.loraBridge` capability bit should be advertised/withdrawn.
    @ObservationIgnored var onAvailabilityChanged: (@MainActor (_ advertised: Bool) -> Void)?
    /// Fired when a queued outbound entry drains and frees queue capacity so
    /// deferred carried courier envelopes can enter the radio queue.
    @ObservationIgnored var onOutboundCapacityAvailable: (@MainActor () -> Void)?
    /// Injectable drain scheduler for deterministic tests.
    @ObservationIgnored var scheduleDrain: (@MainActor (_ delay: TimeInterval, _ action: @escaping @MainActor @Sendable () -> Void) -> Void)?

    /// Advertise `.loraBridge` on BLE mesh only when enabled, Stealth Mode is
    /// off, AND an external LoRa radio is actively connected.
    var shouldAdvertiseCapability: Bool {
        isEnabled
            && connectionState.isConnected
            && PrivacyModeSettings.currentMode(in: userDefaults) != .stealth
    }

    /// Pure read-only airtime utilization fraction in `[0, 1]`. Safe to read
    /// during SwiftUI view updates without mutating observed state.
    var airtimeUtilizationFraction: Double {
        _ = recentFramesInLastMinute
        let cutoff = now().addingTimeInterval(-Limits.airtimeWindowSeconds)
        let activeCount = sentFrameTimestamps.reduce(into: 0) { count, timestamp in
            if timestamp >= cutoff { count += 1 }
        }
        let cap = max(1, regionPreset.maxFramesPerMinute)
        return min(1.0, Double(activeCount) / Double(cap))
    }

    init(
        backend: (any LoRaRadioBackend)? = nil,
        now: @escaping () -> Date = Date.init,
        userDefaults: UserDefaults = .standard
    ) {
        self.backend = backend ?? LiveCoreBluetoothLoRaBackend()
        self.now = now
        self.userDefaults = userDefaults
        self.isEnabled = TriBandRadioSettings.isLoRaBridgeEnabled(in: userDefaults)
        self.regionPreset = TriBandRadioSettings.loraRegionPreset(in: userDefaults)
        bindBackendCallbacks()
    }

    deinit {
        drainTask?.cancel()
    }

    private func bindBackendCallbacks() {
        backend.onDiscoveredDevice = { [weak self] device in
            self?.recordDiscoveredDevice(device)
        }
        backend.onConnectionStateChanged = { [weak self] state in
            self?.handleConnectionStateChanged(state)
        }
        backend.onReceivedAirPayload = { [weak self] chunkBytes, _ in
            self?.handleInboundAirPayload(chunkBytes)
        }
    }

    // MARK: - Controls

    func setEnabled(_ enabled: Bool) {
        let effective = enabled && PrivacyModeSettings.currentMode(in: userDefaults) != .stealth
        TriBandRadioSettings.setLoRaBridgeEnabled(enabled, in: userDefaults)
        if isEnabled != effective {
            isEnabled = effective
        }
        if !effective {
            disconnectRadio()
            clearQueues()
        } else {
            pruneAirtimeWindow()
        }
        onAvailabilityChanged?(shouldAdvertiseCapability)
    }

    func refreshForPrivacyMode() {
        let effective = TriBandRadioSettings.isLoRaBridgeEnabled(in: userDefaults)
        if !effective {
            if isEnabled {
                isEnabled = false
            }
            disconnectRadio()
            clearQueues()
        } else if !isEnabled {
            isEnabled = true
            pruneAirtimeWindow()
        }
        onAvailabilityChanged?(shouldAdvertiseCapability)
    }

    func setRegionPreset(_ preset: LoRaRegionPreset) {
        TriBandRadioSettings.setLoRaRegionPreset(preset, in: userDefaults)
        if regionPreset != preset {
            regionPreset = preset
        }
        drainOutboundQueue()
    }

    /// Prunes expired timestamps from the rolling 60-second airtime budget.
    /// Call only from lifecycle/action hooks (e.g. `.onAppear`), never from `body`.
    func refreshAirtimeWindow() {
        pruneAirtimeWindow()
    }

    func startScanningForRadios() {
        guard isEnabled else { return }
        discoveredDevices.removeAll()
        backend.startScanning()
    }

    func stopScanningForRadios() {
        backend.stopScanning()
    }

    func connectToRadio(deviceID: String) {
        guard isEnabled else { return }
        backend.connect(deviceID: deviceID)
    }

    func disconnectRadio() {
        backend.disconnect()
    }

    // MARK: - Outbound Bridge (Local BLE Mesh -> LoRa)

    /// Evaluates a local or relayed `BitchatPacket` and enqueues it for LoRa
    /// long-range transmission if the bridge is active, the packet passes
    /// `LoRaRelayPolicy`, and it hasn't already crossed the LoRa bridge.
    @discardableResult
    func enqueueForLoRaBridge(
        _ packet: BitchatPacket,
        onCompletion: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) -> Bool {
        enqueuePacketForLoRaBridge(
            packet,
            allowEviction: true,
            onCompletion: onCompletion
        ).isEnqueued
    }

    /// Evaluates `packet` for LoRa transmission and returns a structured
    /// admission outcome. Setting `allowEviction: false` restricts admission to
    /// free queue slots so carried-store refills never displace already-queued
    /// or partially transmitted packets. A packet whose `isWithdrawn` returns
    /// `true` is dropped before its next chunk; without its last chunk the
    /// receiver cannot rebuild it.
    @discardableResult
    func enqueuePacketForLoRaBridge(
        _ packet: BitchatPacket,
        allowEviction: Bool = true,
        isWithdrawn: (@MainActor @Sendable () -> Bool)? = nil,
        onCompletion: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) -> LoRaBridgeEnqueueResult {
        guard isEnabled, connectionState.isConnected else {
            return .queueFullOrUnavailable
        }
        let currentNow = now()
        guard let bridgePacket = Self.normalizePacketForLoRaBridge(
            packet,
            now: currentNow,
            stampCurrentTimestamp: false
        ),
              let admitted = LoRaRelayPolicy.admittedPacket(for: bridgePacket) else {
            return .alreadyHandledOrIneligible
        }

        let dedupPacketID = LoRaFrameCodec.stablePacketID(for: bridgePacket)
        // Loop prevention: never re-transmit a packet/envelope we already bridged in or out.
        if seenPacketIDSet.contains(dedupPacketID) {
            if outboundQueue.contains(where: { $0.dedupPacketID == dedupPacketID }) {
                return .alreadyQueued
            }
            return .alreadyHandledOrIneligible
        }

        guard let frames = LoRaFrameCodec.encodeRawPayload(
            admitted.rawBytes,
            maxAirFrameBytes: regionPreset.maxAirFrameBytes
        ),
              let firstFrame = frames.first else {
            return .alreadyHandledOrIneligible
        }

        let priority = admitted.priority
        let wirePacketID = firstFrame.packetID

        let entry = OutboundQueueEntry(
            dedupPacketID: dedupPacketID,
            wirePacketID: wirePacketID,
            priority: priority,
            enqueuedAt: currentNow,
            totalChunks: frames.count,
            remainingChunks: frames,
            isWithdrawn: isWithdrawn,
            onCompletion: onCompletion
        )

        if outboundQueue.count >= Limits.maxPendingOutboundPackets {
            guard allowEviction else {
                return .queueFullOrUnavailable
            }
            // Evict the lowest-priority (highest rawValue) entry, preferring
            // untransmitted packets over partially transmitted ones so equal-priority
            // bursts never waste already-spent airtime frames.
            if let victimIndex = outboundQueue.indices.max(by: { lhs, rhs in
                let a = outboundQueue[lhs]
                let b = outboundQueue[rhs]
                if a.priority != b.priority { return a.priority < b.priority }
                if a.hasTransmittedChunks != b.hasTransmittedChunks {
                    return a.hasTransmittedChunks
                }
                return a.enqueuedAt > b.enqueuedAt
            }),
               outboundQueue[victimIndex].priority >= priority,
               !(outboundQueue[victimIndex].priority == priority && outboundQueue[victimIndex].hasTransmittedChunks) {
                let evicted = outboundQueue.remove(at: victimIndex)
                forgetSeenPacketID(evicted.dedupPacketID)
                forgetSeenWireFrameID(evicted.wirePacketID)
                evicted.onCompletion?(false)
            } else {
                return .queueFullOrUnavailable
            }
        }

        recordSeenPacketID(dedupPacketID)
        recordSeenWireFrameID(wirePacketID)
        outboundQueue.append(entry)
        outboundQueue.sort { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            if lhs.hasTransmittedChunks != rhs.hasTransmittedChunks {
                return lhs.hasTransmittedChunks
            }
            return lhs.enqueuedAt < rhs.enqueuedAt
        }
        pendingOutboundCount = outboundQueue.count
        drainOutboundQueue()
        return .enqueued
    }

    /// Transmits queued LoRa chunks up to the rolling 60-second airtime cap.
    func drainOutboundQueue() {
        guard isEnabled,
              let device = connectionState.connectedDevice else {
            return
        }

        pruneAirtimeWindow()
        let limit = regionPreset.maxFramesPerMinute
        var freedQueueSlot = false

        while !outboundQueue.isEmpty && sentFrameTimestamps.count < limit {
            var head = outboundQueue[0]
            guard head.isWithdrawn?() != true,
                  let chunk = head.remainingChunks.first,
                  let encodedChunk = chunk.encode() else {
                let dropped = outboundQueue.removeFirst()
                freedQueueSlot = true
                forgetSeenPacketID(dropped.dedupPacketID)
                forgetSeenWireFrameID(dropped.wirePacketID)
                dropped.onCompletion?(false)
                continue
            }

            // Allocate a distinct outer transport ID per chunk so Meshtastic's
            // PacketHistory duplicate filter never discards chunks 2..N while
            // the inner LoRaChunkFrame preserves the stable reassembly packetID.
            let outerFrameID = allocateOuterFrameID()
            let sent = backend.transmitAirPayload(
                encodedChunk,
                packetID: outerFrameID,
                protocolUsed: device.radioProtocol
            )
            guard sent else { break }

            sentFrameTimestamps.append(now())
            recentFramesInLastMinute = sentFrameTimestamps.count
            head.remainingChunks.removeFirst()

            if head.remainingChunks.isEmpty {
                outboundQueue.removeFirst()
                freedQueueSlot = true
                packetsBridgedOutbound += 1
                head.onCompletion?(true)
            } else {
                outboundQueue[0] = head
            }
        }

        pendingOutboundCount = outboundQueue.count

        if !outboundQueue.isEmpty {
            scheduleNextDrain()
        }

        if freedQueueSlot,
           outboundQueue.count < Limits.maxPendingOutboundPackets,
           !isNotifyingCapacityAvailable {
            isNotifyingCapacityAvailable = true
            defer { isNotifyingCapacityAvailable = false }
            onOutboundCapacityAvailable?()
        }
    }

    // MARK: - Inbound Bridge (LoRa -> Local BLE Mesh)

    func handleInboundAirPayload(_ chunkBytes: Data) {
        guard isEnabled else { return }
        guard let chunk = LoRaChunkFrame.decode(chunkBytes) else {
            SecureLogger.debug("LoRa: dropped invalid or CRC-failed air frame", category: .ble)
            return
        }
        guard !seenWireFrameIDSet.contains(chunk.packetID) else {
            return
        }
        let currentNow = now()
        guard let rawPacketBytes = reassembler.insert(chunk, now: currentNow) else {
            return
        }
        recordSeenWireFrameID(chunk.packetID)
        guard let decodedPacket = BitchatPacket.from(rawPacketBytes) else {
            SecureLogger.warning("LoRa: reassembled frame failed BitchatPacket decode", category: .ble)
            return
        }
        guard var packet = Self.normalizePacketForLoRaBridge(
            decodedPacket,
            now: currentNow,
            stampCurrentTimestamp: true
        ),
              LoRaRelayPolicy.admissionPriority(for: packet) != nil else {
            return
        }

        let canonicalPacketID = LoRaFrameCodec.stablePacketID(for: packet)
        guard !seenPacketIDSet.contains(canonicalPacketID) else {
            return
        }
        recordSeenPacketID(canonicalPacketID)
        // Clamp inbound LoRa packet TTL so it propagates locally across the
        // receiving BLE island without causing an unbounded storm.
        packet.ttl = max(1, min(packet.ttl, LoRaRelayPolicy.maxBridgedInboundTTL))
        packetsBridgedInbound += 1
        onInboundMeshPacket?(packet)
    }

    // MARK: - Identity Replacement & Panic Wipe

    /// Clears queued frames, reassembly buffers, and packet-ID history from a
    /// replaced local identity without altering the user's radio preference.
    func resetForIdentityChange() {
        clearQueues()
        seenPacketIDs.removeAll(keepingCapacity: false)
        seenPacketIDSet.removeAll(keepingCapacity: false)
        seenWireFrameIDs.removeAll(keepingCapacity: false)
        seenWireFrameIDSet.removeAll(keepingCapacity: false)
        packetsBridgedOutbound = 0
        packetsBridgedInbound = 0
    }

    func resetForPanic() {
        drainTask?.cancel()
        drainTask = nil
        backend.disconnect()
        clearQueues()
        discoveredDevices.removeAll()
        seenPacketIDs.removeAll(keepingCapacity: false)
        seenPacketIDSet.removeAll(keepingCapacity: false)
        seenWireFrameIDs.removeAll(keepingCapacity: false)
        seenWireFrameIDSet.removeAll(keepingCapacity: false)
        sentFrameTimestamps.removeAll(keepingCapacity: false)
        packetsBridgedOutbound = 0
        packetsBridgedInbound = 0
        recentFramesInLastMinute = 0
        isEnabled = false
        regionPreset = .longFast
        connectionState = .disconnected
        onAvailabilityChanged?(false)
    }

    // MARK: - Internals

    /// Canonicalizes every outer `BitchatPacket` field of a `.courierEnvelope`
    /// crossing the LoRa bridge so zero untrusted RF wrapper metadata survives:
    /// - deterministic envelope-derived `senderID` (defeats `senderIsSelf` and
    ///   downstream `selfLoopback` relay suppression),
    /// - `recipientID = nil`, `signature = nil`, `route = nil`, `isRSR = false`,
    ///   `version = 1`, `ttl = LoRaRelayPolicy.maxBridgedInboundTTL`,
    /// - canonical `copies = 1` payload and fresh arrival `timestamp`.
    private static func normalizePacketForLoRaBridge(
        _ packet: BitchatPacket,
        now currentNow: Date,
        stampCurrentTimestamp: Bool
    ) -> BitchatPacket? {
        guard packet.type == MessageType.courierEnvelope.rawValue else {
            return packet
        }
        guard let envelope = CourierEnvelope.decode(packet.payload),
              !envelope.isExpired(at: currentNow),
              let canonicalPayload = envelope.withCopies(1).encode() else {
            return nil
        }
        let nowMs = UInt64(max(0, currentNow.timeIntervalSince1970 * 1000))
        let skewMs = packet.timestamp > nowMs ? (packet.timestamp - nowMs) : (nowMs - packet.timestamp)
        let effectiveTimestamp = (stampCurrentTimestamp || skewMs > TransportConfig.bleMaxTimestampSkewMs / 2)
            ? nowMs
            : packet.timestamp
        return BitchatPacket(
            type: MessageType.courierEnvelope.rawValue,
            senderID: LoRaFrameCodec.syntheticCourierSenderID(forCanonicalPayload: canonicalPayload),
            recipientID: nil,
            timestamp: effectiveTimestamp,
            payload: canonicalPayload,
            signature: nil,
            ttl: LoRaRelayPolicy.maxBridgedInboundTTL,
            version: 1,
            route: nil,
            isRSR: false
        )
    }

    private func recordDiscoveredDevice(_ device: LoRaHardwareDevice) {
        if let idx = discoveredDevices.firstIndex(where: { $0.id == device.id }) {
            discoveredDevices[idx] = device
        } else {
            if discoveredDevices.count >= Limits.maxDiscoveredDevices {
                discoveredDevices.removeLast()
            }
            discoveredDevices.append(device)
        }
        discoveredDevices.sort { $0.rssi > $1.rssi }
    }

    private func handleConnectionStateChanged(_ newState: LoRaConnectionState) {
        let wasAdvertised = shouldAdvertiseCapability
        // Refuse late `.connected` / `.connecting` callbacks after disable or panic wipe.
        if !isEnabled, newState != .disconnected {
            if newState.isConnected {
                backend.disconnect()
            }
            if connectionState != .disconnected {
                connectionState = .disconnected
            }
            if wasAdvertised != shouldAdvertiseCapability {
                onAvailabilityChanged?(shouldAdvertiseCapability)
            }
            return
        }
        if connectionState != newState {
            connectionState = newState
        }
        if newState.isConnected {
            drainOutboundQueue()
        }
        if wasAdvertised != shouldAdvertiseCapability {
            onAvailabilityChanged?(shouldAdvertiseCapability)
        }
    }

    private func allocateOuterFrameID() -> UInt32 {
        nextOuterFrameID &+= 1
        if nextOuterFrameID == 0 {
            nextOuterFrameID = 1
        }
        return nextOuterFrameID
    }

    private func recordSeenPacketID(_ id: UInt32) {
        if seenPacketIDSet.insert(id).inserted {
            seenPacketIDs.append(id)
            if seenPacketIDs.count > Limits.maxTrackedPacketIDs {
                let evicted = seenPacketIDs.removeFirst()
                seenPacketIDSet.remove(evicted)
            }
        }
    }

    private func forgetSeenPacketID(_ id: UInt32) {
        if seenPacketIDSet.remove(id) != nil {
            seenPacketIDs.removeAll { $0 == id }
        }
    }

    private func recordSeenWireFrameID(_ id: UInt32) {
        if seenWireFrameIDSet.insert(id).inserted {
            seenWireFrameIDs.append(id)
            if seenWireFrameIDs.count > Limits.maxTrackedPacketIDs {
                let evicted = seenWireFrameIDs.removeFirst()
                seenWireFrameIDSet.remove(evicted)
            }
        }
    }

    private func forgetSeenWireFrameID(_ id: UInt32) {
        if seenWireFrameIDSet.remove(id) != nil {
            seenWireFrameIDs.removeAll { $0 == id }
        }
    }

    private func pruneAirtimeWindow() {
        let cutoff = now().addingTimeInterval(-Limits.airtimeWindowSeconds)
        sentFrameTimestamps.removeAll { $0 < cutoff }
        let count = sentFrameTimestamps.count
        if recentFramesInLastMinute != count {
            recentFramesInLastMinute = count
        }
    }

    private func scheduleNextDrain() {
        let delay: TimeInterval
        if let oldest = sentFrameTimestamps.first {
            delay = max(1.0, Limits.airtimeWindowSeconds - now().timeIntervalSince(oldest) + 0.1)
        } else {
            delay = 5.0
        }

        if let scheduleDrain {
            scheduleDrain(delay) { [weak self] in
                self?.drainOutboundQueue()
            }
            return
        }

        drainTask?.cancel()
        drainTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.drainOutboundQueue()
        }
    }

    private func clearQueues() {
        drainTask?.cancel()
        drainTask = nil
        let cancelled = outboundQueue
        outboundQueue.removeAll()
        pendingOutboundCount = 0
        reassembler.reset()
        for entry in cancelled {
            forgetSeenPacketID(entry.dedupPacketID)
            forgetSeenWireFrameID(entry.wirePacketID)
            entry.onCompletion?(false)
        }
    }
}
