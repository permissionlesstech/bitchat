import BitFoundation
import Foundation

struct BLEInboundWriteChunk: Equatable {
    let offset: Int
    let data: Data
}

struct BLEInboundWriteAppendMetadata: Equatable {
    let accumulatedBytes: Int
    let appendedBytes: Int
    let offsets: [Int]
    let packetType: UInt8?
}

struct BLEInboundWriteBuffer {
    static let defaultMaxTrackedCentrals = 64

    enum AppendResult {
        case decoded(packet: BitchatPacket, metadata: BLEInboundWriteAppendMetadata)
        case waiting(metadata: BLEInboundWriteAppendMetadata)
        case oversized(metadata: BLEInboundWriteAppendMetadata)
    }

    private var buffersByCentralID: [String: Data] = [:]
    private var centralOrder: [String] = []
    private var centralHead: Int = 0
    /// Index of the live order entry for a central. Older entries are tombstones.
    private var liveOrderIndex: [String: Int] = [:]

    mutating func removeAll() {
        buffersByCentralID.removeAll()
        centralOrder.removeAll()
        centralHead = 0
        liveOrderIndex.removeAll()
    }

    mutating func remove(for centralID: String) {
        buffersByCentralID.removeValue(forKey: centralID)
        liveOrderIndex.removeValue(forKey: centralID)
        reclaimOrder()
    }

    mutating func append(
        chunks: [BLEInboundWriteChunk],
        for centralID: String,
        capBytes: Int,
        maxTrackedCentrals: Int = BLEInboundWriteBuffer.defaultMaxTrackedCentrals
    ) -> AppendResult {
        // Remove before mutating so `combined` stays uniquely referenced (no O(N²) COW copies).
        let existed = buffersByCentralID[centralID] != nil
        var combined = buffersByCentralID.removeValue(forKey: centralID) ?? Data()
        var appendedBytes = 0
        var offsets: [Int] = []
        offsets.reserveCapacity(chunks.count)

        for chunk in chunks where !chunk.data.isEmpty {
            offsets.append(chunk.offset)
            let (end, overflow) = chunk.offset.addingReportingOverflow(chunk.data.count)

            guard chunk.offset >= 0, !overflow, end <= capBytes else {
                let reportedAccumulated = (chunk.offset < 0 || overflow)
                    ? max(combined.count, capBytes + 1)
                    : max(combined.count, end)
                let metadata = BLEInboundWriteAppendMetadata(
                    accumulatedBytes: reportedAccumulated,
                    appendedBytes: appendedBytes + chunk.data.count,
                    offsets: offsets,
                    packetType: combined.count >= 2
                        ? combined[combined.startIndex + 1]
                        : (chunk.offset == 0 && chunk.data.count >= 2 ? chunk.data[chunk.data.startIndex + 1] : nil)
                )
                liveOrderIndex.removeValue(forKey: centralID)
                reclaimOrder()
                return .oversized(metadata: metadata)
            }

            if chunk.offset == combined.count {
                if combined.isEmpty {
                    combined = chunk.data.startIndex == 0 ? chunk.data : Data(chunk.data)
                } else {
                    combined.append(chunk.data)
                }
            } else {
                if combined.count < end {
                    combined.count = end
                }
                let base = combined.startIndex
                combined.replaceSubrange((base + chunk.offset)..<(base + end), with: chunk.data)
            }
            appendedBytes += chunk.data.count
        }

        let metadata = BLEInboundWriteAppendMetadata(
            accumulatedBytes: combined.count,
            appendedBytes: appendedBytes,
            offsets: offsets,
            packetType: combined.count >= 2 ? combined[combined.startIndex + 1] : nil
        )

        if Self.hasCompleteFrame(combined), let packet = BinaryProtocol.decode(combined) {
            liveOrderIndex.removeValue(forKey: centralID)
            reclaimOrder()
            return .decoded(packet: packet, metadata: metadata)
        }

        guard combined.count <= capBytes else {
            liveOrderIndex.removeValue(forKey: centralID)
            reclaimOrder()
            return .oversized(metadata: metadata)
        }

        if !existed {
            let cap = max(1, maxTrackedCentrals)
            while buffersByCentralID.count >= cap, centralHead < centralOrder.count {
                let oldest = centralOrder[centralHead]
                let index = centralHead
                centralHead += 1
                if liveOrderIndex[oldest] == index {
                    buffersByCentralID.removeValue(forKey: oldest)
                    liveOrderIndex.removeValue(forKey: oldest)
                }
            }
            reclaimOrder()
            liveOrderIndex[centralID] = centralOrder.count
            centralOrder.append(centralID)
        }
        buffersByCentralID[centralID] = combined
        return .waiting(metadata: metadata)
    }

    /// Finished and removed centrals leave order entries behind. Drop that
    /// prefix even when the buffer is under the central cap, or the ring
    /// grows for every completed write.
    private mutating func reclaimOrder() {
        while centralHead < centralOrder.count {
            let oldest = centralOrder[centralHead]
            if liveOrderIndex[oldest] == centralHead, buffersByCentralID[oldest] != nil {
                break
            }
            if liveOrderIndex[oldest] == centralHead {
                liveOrderIndex.removeValue(forKey: oldest)
            }
            centralHead += 1
        }
        guard centralHead > 0, centralHead &* 2 >= centralOrder.count else { return }
        let drop = centralHead
        centralOrder.removeFirst(drop)
        centralHead = 0
        for key in Array(liveOrderIndex.keys) {
            if let index = liveOrderIndex[key] {
                liveOrderIndex[key] = index &- drop
            }
        }
    }

    /// Cheap wire-header length pre-check so multi-chunk long writes avoid
    /// running `BinaryProtocol.decode` and PKCS#7 unpadding on incomplete frames.
    private static func hasCompleteFrame(_ data: Data) -> Bool {
        guard case .length(let required) = BinaryProtocol.expectedFrameLength(for: data) else {
            return false
        }
        return data.count >= required
    }
}
