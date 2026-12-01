//
// BitchatPacket.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import struct Foundation.Data

/// The core packet structure for all BitChat protocol messages.
/// Encapsulates all data needed for routing through the mesh network,
/// including TTL for hop limiting and optional encryption.
/// - Note: Packets larger than BLE MTU (512 bytes) are automatically fragmented
public struct BitchatPacket: Codable, Sendable {
    public let version: UInt8
    public let type: UInt8
    public let senderID: Data
    public let recipientID: Data?
    public let timestamp: UInt64
    public let payload: Data
    public var signature: Data?
    public var ttl: UInt8
    public var route: [Data]?
    public var isRSR: Bool
    
    public init(type: UInt8, senderID: Data, recipientID: Data?, timestamp: UInt64, payload: Data, signature: Data?, ttl: UInt8, version: UInt8 = 1, route: [Data]? = nil, isRSR: Bool = false) {
        self.version = version
        self.type = type
        self.senderID = senderID
        self.recipientID = recipientID
        self.timestamp = timestamp
        self.payload = payload
        self.signature = signature
        self.ttl = ttl
        self.route = route
        self.isRSR = isRSR
    }

    public func toBinaryData(padding: Bool = true) -> Data? {
        BinaryProtocol.encode(self, padding: padding)
    }
    
    /// Create binary representation for signing (without signature and TTL fields)
    /// TTL is excluded because it changes during packet relay operations
    public func toBinaryDataForSigning() -> Data? {
        guard var preimage = unsignedEncoding() else { return nil }
        MessagePadding.padInPlace(&preimage, toSize: MessagePadding.signingBlockSize(for: preimage.count))
        return preimage
    }

    /// Preimages a verifier accepts. The second, padded like the wire, is what
    /// iOS 2.0.0 and 2.1.0 signed; it exists only for some frame sizes.
    public func signingPreimagesForVerification() -> [Data] {
        guard let unsigned = unsignedEncoding() else { return [] }
        var preimage = unsigned
        MessagePadding.padInPlace(&preimage, toSize: MessagePadding.signingBlockSize(for: unsigned.count))
        var wirePadded = unsigned
        MessagePadding.padInPlace(&wirePadded, toSize: MessagePadding.optimalBlockSize(for: unsigned.count))
        return wirePadded.count == preimage.count ? [preimage] : [preimage, wirePadded]
    }

    private func unsignedEncoding() -> Data? {
        // Create a copy without signature and with fixed TTL for signing
        // TTL must be excluded because it changes during relay
        let unsignedPacket = BitchatPacket(
            type: type,
            senderID: senderID,
            recipientID: recipientID,
            timestamp: timestamp,
            payload: payload,
            signature: nil, // Remove signature for signing
            ttl: 0, // Use fixed TTL=0 for signing to ensure relay compatibility
            version: version,
            route: route,
            isRSR: false // RSR flag is mutable and not part of the signature
        )
        return BinaryProtocol.encode(unsignedPacket, padding: false)
    }
    
    public static func from(_ data: Data) -> BitchatPacket? {
        BinaryProtocol.decode(data)
    }
}
