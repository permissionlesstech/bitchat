import Foundation
import Testing

/// Pins the BLE transport's sync-edge order so it stays structural instead
/// of decaying back into per-site discipline:
///
///     main / test threads ──sync──▶ engine ──sync──▶ bleQueue
///                                       └──sync──▶ noise / identity queues
///
/// and never the reverse. `onEngine` is the single place allowed to
/// sync-enter the engine — it carries the debug trap that catches a
/// bleQueue caller before it can pair with an engine wait for bleQueue (an
/// accepted send) into an ABBA deadlock (the class of the July 9 field
/// freeze). A raw `messageQueue.sync` bypasses that trap, and a
/// `DispatchQueue.main.sync` from transport code completes a cycle with the
/// main actor's sync reads.
///
/// Waive a line with `queue-contract-ok:` plus a reason.
struct BLEQueueContractTests {
    static let waiver = "queue-contract-ok:"

    private static let bleRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // Services
        .deletingLastPathComponent()  // bitchatTests
        .deletingLastPathComponent()  // repo root
        .appendingPathComponent("bitchat/Services/BLE")

    private struct Line {
        let file: String
        let number: Int
        let text: String
        let waived: Bool
    }

    private static func bleLines() throws -> [Line] {
        let enumerator = FileManager.default.enumerator(
            at: bleRoot,
            includingPropertiesForKeys: nil
        )
        var out: [Line] = []
        while let url = enumerator?.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            let name = url.lastPathComponent
            let texts = try String(contentsOf: url, encoding: .utf8)
                .components(separatedBy: .newlines)
            for (index, text) in texts.enumerated() {
                var waived = text.contains(waiver)
                var back = index - 1
                while !waived, back >= 0 {
                    let previous = texts[back].trimmingCharacters(in: .whitespaces)
                    guard previous.hasPrefix("//") else { break }
                    waived = previous.contains(waiver)
                    back -= 1
                }
                out.append(Line(file: name, number: index + 1, text: text, waived: waived))
            }
        }
        return out
    }

    private func offenders(matching pattern: String) throws -> [String] {
        try Self.bleLines()
            .filter { !$0.waived && $0.text.contains(pattern) }
            .map { "\($0.file):\($0.number): \($0.text.trimmingCharacters(in: .whitespaces))" }
    }

    @Test func onlyOnEngineSyncEntersTheEngine() throws {
        let hits = try offenders(matching: "messageQueue.sync")
        #expect(hits.isEmpty, "Raw messageQueue.sync bypasses onEngine's bleQueue trap; route through onEngine (or waive with a reason): \(hits)")
    }

    @Test func transportCodeNeverSyncDispatchesToMain() throws {
        let hits = try offenders(matching: "DispatchQueue.main.sync")
        #expect(hits.isEmpty, "A main.sync from transport code can complete an ABBA cycle with the main actor's sync reads: \(hits)")
    }

    @Test func theCollectionsQueueStaysDeleted() throws {
        let hits = try offenders(matching: "collectionsQueue")
        #expect(hits.isEmpty, "Engine state has exactly one serial domain; do not reintroduce a side queue: \(hits)")
    }

    @Test func deferredEngineWorkGoesThroughTheScheduler() throws {
        let hits = try offenders(matching: "messageQueue.asyncAfter")
        #expect(hits.isEmpty, "Engine delays must use BLEEngineScheduling so tests can drive protocol deadlines with a manual clock: \(hits)")
    }

    /// CoreBluetooth can block bleQueue for 10 seconds or more, and then each
    /// caller that waits for the queue is blocked too. Link state needs no
    /// wait: `readLinkState` reads a lock-backed copy.
    @Test func everyWaitForBleQueueStatesItsReason() throws {
        let hits = try offenders(matching: "bleQueue.sync(") + offenders(matching: "bleQueue.sync {")
        #expect(hits.isEmpty, "A blocked bleQueue blocks each caller that waits for it; read link state through readLinkState or use async (or waive with a reason): \(hits)")
    }

    /// Files that may name the physical types: the link layer, the radio
    /// controller that it owns, and the file that defines the notification
    /// buffer. Every other file is scanned, so a new or renamed engine file
    /// cannot leave the scan by accident.
    private static func isPhysicalLayerFile(_ name: String) -> Bool {
        name.hasPrefix("BLELinkLayer")
            || name == "BLERadioController.swift"
            || name == "BLEOutboundNotificationBuffer.swift"
    }

    @Test func coreBluetoothDelegatesAndPhysicalBuffersStayConfinedToBLELinkLayer() throws {
        let lines = try Self.bleLines().filter { !Self.isPhysicalLayerFile($0.file) && !$0.waived }
        // Swift cannot make these members private, because the central-role and
        // peripheral-role extensions live in their own files.
        let bleQueueOwnedMembers = [
            "linkStateStore",
            "centralManager",
            "peripheralManager",
            "characteristic",
            "pendingNotifications",
            "pendingWriteBuffers",
            "pendingPeripheralWrites",
            "subscriptionAnnounceLimiter",
            "radio"
        ]
        let forbiddenTokens = bleQueueOwnedMembers.map { "linkLayer.\($0)" } + [
            ".writeValue(",
            "onSubscribedCentrals:",
            "CBCentralManagerDelegate",
            "CBPeripheralDelegate",
            "CBPeripheralManagerDelegate",
            "BLERadioControllerDelegate",
            "BLELinkStateStore(",
            "BLEOutboundNotificationBuffer<",
            "BLEOutboundWriteBuffer(",
            "BLEInboundWriteBuffer(",
            "BLERadioController("
        ]
        var hits: [String] = []
        for line in lines {
            let trimmed = line.text.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("//") else { continue }
            for token in forbiddenTokens where line.text.contains(token) {
                hits.append("\(line.file):\(line.number): \(trimmed)")
            }
        }
        #expect(
            hits.isEmpty,
            "Physical CoreBluetooth delegates and bleQueue-owned stores must remain isolated inside BLELinkLayer: \(hits)"
        )
    }

    @Test func protocolEngineStateStaysConfinedToBLEMeshEngine() throws {
        let lines = try Self.bleLines().filter { $0.file.hasPrefix("BLEService") && !$0.waived }
        let forbiddenTokens = [
            "BLELinkAuthState(",
            "BLELinkBindings(",
            "BLECarrierRelayGate(",
            "BLEIngressLinkRegistry(",
            "BLENoiseSessionQueues(",
            "BLEScheduledRelayStore(",
            "BLEDirectedRelaySpool(",
            "BLEFragmentAssemblyBuffer(",
            "BLEOutboundFragmentTransferScheduler(",
            "BLEAnnounceHandler(",
            "BLEPublicMessageHandler(",
            "BLENoisePacketHandler(",
            "BLEFragmentHandler(",
            "BLEFileTransferHandler(",
            "DispatchQueue(label: \"mesh.message\")",
            "GossipSyncManager.Delegate",
            "BLELinkLayerDelegate"
        ]
        var hits: [String] = []
        for line in lines {
            let trimmed = line.text.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("//") else { continue }
            for token in forbiddenTokens where line.text.contains(token) {
                hits.append("\(line.file):\(line.number): \(trimmed)")
            }
        }
        #expect(
            hits.isEmpty,
            "Protocol engine state, handlers, and link/gossip delegates must remain isolated inside BLEMeshEngine: \(hits)"
        )
    }

    @Test func centralRoleCallbacksNeverCancelPeripheralsSynchronously() throws {
        let lines = try Self.bleLines().filter {
            $0.file == "BLELinkLayer+CentralRole.swift" && !$0.waived
        }
        let hits = lines
            .filter {
                let trimmed = $0.text.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//") else { return false }
                return $0.text.contains("cancelPeripheralConnectionIfPoweredOn(")
            }
            .map { "\($0.file):\($0.number): \($0.text.trimmingCharacters(in: .whitespaces))" }
        #expect(
            hits.isEmpty,
            "Central-role CoreBluetooth callbacks must defer cancelPeripheralConnection via scheduleCancelPeripheralConnectionIfPoweredOn / bleQueue.async so _handleMsg: unwinds before CBXpcConnection _sendBarrier: \(hits)"
        )
    }

    @Test func bleQueueSyncStaysConfinedToBLELinkLayerAndBounded() throws {
        let syncLines = try Self.bleLines()
            .filter {
                !$0.waived
                    && !$0.text.trimmingCharacters(in: .whitespaces).hasPrefix("//")
                    && $0.text.contains("bleQueue.sync")
            }

        let outsideLinkLayer = syncLines
            .filter { $0.file != "BLELinkLayer.swift" }
            .map { "\($0.file):\($0.number): \($0.text.trimmingCharacters(in: .whitespaces))" }
        #expect(
            outsideLinkLayer.isEmpty,
            "Do not call bleQueue.sync outside BLELinkLayer.swift; read BLELinkStateStore snapshots instead so main/engine never stall behind CoreBluetooth XPC barriers (#3085): \(outsideLinkLayer)"
        )

        // Pre-#3085 had 10 `bleQueue.sync` calls in `BLELinkLayer.swift`; 5 unwaived
        // (+ 1 waived) remain for accept/teardown boundaries. Cap so a new call
        // requires an explicit `queue-contract-ok:` waiver and review decision.
        let insideLinkLayer = syncLines
            .filter { $0.file == "BLELinkLayer.swift" }
            .map { "\($0.file):\($0.number): \($0.text.trimmingCharacters(in: .whitespaces))" }
        #expect(
            insideLinkLayer.count <= 5,
            "Unwaived bleQueue.sync calls in BLELinkLayer.swift grew beyond the post-#3085 ceiling of 5 (\(insideLinkLayer.count)); read BLELinkStateStore snapshots or waive with queue-contract-ok: \(insideLinkLayer)"
        )
    }
}
