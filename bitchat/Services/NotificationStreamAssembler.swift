//
// NotificationStreamAssembler.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitLogger
import BitFoundation
import Foundation

struct NotificationStreamAssembler {
    private var buffer = Data()
    private var readOffset: Int = 0
    private var pendingFrameStartedAt: DispatchTime?
    private var pendingFrameExpectedLength: Int = 0

    private var availableCount: Int {
        buffer.count &- readOffset
    }

    private mutating func resetState() {
        buffer.removeAll(keepingCapacity: false)
        readOffset = 0
        pendingFrameStartedAt = nil
        pendingFrameExpectedLength = 0
    }

    private mutating func compactIfNeeded() {
        guard readOffset > 0 else { return }
        if readOffset >= buffer.count {
            buffer.removeAll(keepingCapacity: true)
            readOffset = 0
        } else if readOffset >= 1024 && readOffset &* 2 >= buffer.count {
            buffer.removeFirst(readOffset)
            readOffset = 0
        }
    }

    private mutating func discardLeadingPaddingIfPresent() -> Bool {
        let avail = availableCount
        guard avail > 0 else { return false }
        let start = buffer.startIndex &+ readOffset
        let first = buffer[start]
        guard first != 1 && first != 2 else { return false }
        let paddingLength = Int(first)
        guard paddingLength > 0, paddingLength <= avail else { return false }
        for i in 1..<paddingLength {
            if buffer[start &+ i] != first { return false }
        }

        readOffset &+= paddingLength
        pendingFrameStartedAt = nil
        pendingFrameExpectedLength = 0
        return true
    }

    mutating func append(_ chunk: Data) -> (frames: [Data], droppedPrefixes: [UInt8], reset: Bool) {
        guard !chunk.isEmpty else { return ([], [], false) }

        if readOffset > 0 && readOffset >= buffer.count {
            buffer.removeAll(keepingCapacity: true)
            readOffset = 0
        }
        buffer.append(chunk)

        var frames: [Data] = []
        var dropped: [UInt8] = []
        var didReset = false
        let now = DispatchTime.now()
        let maxFrameLength = TransportConfig.bleNotificationAssemblerHardCapBytes
        let minimumFramePrefix = BinaryProtocol.v1HeaderSize + BinaryProtocol.senderIDSize

        if availableCount > maxFrameLength {
            SecureLogger.error("❌ Notification assembler overflow (\(availableCount) bytes); dropping partial frame", category: .ble)
            resetState()
            return ([], [], true)
        }

        loop: while availableCount >= minimumFramePrefix {
            let start = buffer.startIndex &+ readOffset
            let version = buffer[start]
            guard version == 1 || version == 2 else {
                if discardLeadingPaddingIfPresent() {
                    continue
                }
                dropped.append(version)
                readOffset &+= 1
                pendingFrameStartedAt = nil
                pendingFrameExpectedLength = 0
                continue
            }

            let activeSlice = buffer[start..<buffer.endIndex]
            let frameLength: Int
            var isUndecodable = false
            switch BinaryProtocol.expectedFrameLength(for: activeSlice) {
            case .incomplete:
                break loop
            case .invalid:
                SecureLogger.error("❌ Invalid notification frame header; resetting stream", category: .ble)
                resetState()
                didReset = true
                break loop
            case .length(let expected):
                frameLength = expected
            case .undecodable(let expected):
                // The header is whole, so this frame's end is known: skip just
                // this frame instead of resetting and losing the frames behind it.
                frameLength = expected
                isUndecodable = true
            }

            guard frameLength > 0, frameLength <= maxFrameLength else {
                SecureLogger.error("❌ Notification frame length \(frameLength) invalid (cap=\(maxFrameLength)); resetting stream", category: .ble)
                resetState()
                didReset = true
                break
            }

            if availableCount < frameLength {
                let remaining = frameLength - availableCount
                if pendingFrameStartedAt == nil || frameLength != pendingFrameExpectedLength {
                    pendingFrameStartedAt = now
                    pendingFrameExpectedLength = frameLength
                } else if let started = pendingFrameStartedAt {
                    let elapsed = now.uptimeNanoseconds - started.uptimeNanoseconds
                    let threshold = UInt64(TransportConfig.bleAssemblerStallResetMs) * 1_000_000
                    if elapsed >= threshold {
                        SecureLogger.debug("📉 Resetting notification assembler after waiting \(remaining)B for \(TransportConfig.bleAssemblerStallResetMs)ms", category: .ble)
                        resetState()
                        didReset = true
                    } else {
                        SecureLogger.debug("⌛ Waiting for remaining \(remaining)B to complete BLE frame", category: .ble)
                    }
                }
                break
            }

            pendingFrameStartedAt = nil
            pendingFrameExpectedLength = 0

            if isUndecodable {
                SecureLogger.warning("⚠️ Skipping undecodable notification frame (\(frameLength)B)", category: .ble)
                readOffset &+= frameLength
                _ = discardLeadingPaddingIfPresent()
                continue
            }

            if readOffset == 0 && frameLength == buffer.count {
                frames.append(buffer)
                buffer.removeAll(keepingCapacity: true)
            } else {
                let frame = Data(buffer[start..<(start &+ frameLength)])
                frames.append(frame)
                readOffset &+= frameLength
                _ = discardLeadingPaddingIfPresent()
            }
        }

        if discardLeadingPaddingIfPresent() {
            compactIfNeeded()
            return (frames, dropped, didReset)
        }

        let avail = availableCount
        if avail > 0 {
            let start = buffer.startIndex &+ readOffset
            var allZero = true
            for i in 0..<avail {
                if buffer[start &+ i] != 0 {
                    allZero = false
                    break
                }
            }
            if allZero {
                resetState()
                return (frames, dropped, didReset)
            }
        }

        compactIfNeeded()
        return (frames, dropped, didReset)
    }
}
