//
// AnnounceV2Packet.swift
// BitFoundation
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation

/// Identity-free presence announcement for rotating peer IDs.
///
/// The v1 `AnnouncementPacket` broadcasts, in cleartext, every 4–30 seconds: the
/// nickname, the 32-byte Noise static public key, the 32-byte Ed25519 signing
/// key, and up to ten neighbour IDs. That is a permanent device fingerprint plus
/// the local social graph, free to anyone in radio range. This carries none of
/// it — only an epoch, a fixed-size block of pairwise recognition tags, and
/// capability bits.
///
/// Deliberately absent, with reasons:
/// - **Public keys**: they are the linkage. Peers learn them inside the Noise XX
///   handshake, where they are already encrypted on the wire.
/// - **Nickname**: a self-chosen, frequently reused human label. It moves into
///   the session (`AuthenticatedPeerStatePacket`).
/// - **Neighbour list**: it seeds source routing, whose documented fallback is
///   flooding. Publishing a crowd's adjacency graph is not a reasonable price
///   for routing efficiency.
///
/// Unsigned hints never establish identity or liveness. The direct-link
/// profile checks a signed Noise binding and a directional tag before
/// recording an observation. See docs/PEER-ID-ROTATION.md.
public struct AnnounceV2Packet: Equatable, Sendable {
    /// Rotation epoch this announce was built for. Carried explicitly so a
    /// receiver matches against a stated epoch instead of guessing.
    public let epoch: UInt32
    /// Exactly `PeerIDRotation.tagSlots * PeerIDRotation.idLength` bytes.
    public let tagBlock: Data
    public let capabilities: PeerCapabilities?
    /// Coarse rendezvous cell, when bridging. Same semantics as v1.
    public let bridgeGeohash: String?

    public init(
        epoch: UInt32,
        tagBlock: Data,
        capabilities: PeerCapabilities? = nil,
        bridgeGeohash: String? = nil
    ) {
        self.epoch = epoch
        self.tagBlock = tagBlock
        self.capabilities = capabilities
        self.bridgeGeohash = bridgeGeohash
    }

    private enum TLVType: UInt8 {
        case epoch = 0x01
        case tagBlock = 0x02
        case capabilities = 0x03
        case bridgeGeohash = 0x04
    }

    /// Expected tag-block width. A fixed size is load-bearing: it hides how many
    /// mutual favourites a device has.
    public static var tagBlockLength: Int {
        PeerIDRotation.tagSlots * PeerIDRotation.idLength
    }

    public func encode() -> Data? {
        guard tagBlock.count == Self.tagBlockLength else { return nil }

        var writer = TLVWriter(lengthWidth: .oneByte)
        writer.append(TLVType.epoch.rawValue, bigEndian: epoch)
        writer.append(TLVType.tagBlock.rawValue, tagBlock)

        if let capabilities {
            let bytes = capabilities.encoded()
            guard bytes.count <= 255 else { return nil }
            writer.append(TLVType.capabilities.rawValue, bytes)
        }

        if let bridgeGeohash, !bridgeGeohash.isEmpty {
            let bytes = Data(bridgeGeohash.utf8)
            guard bytes.count <= 12 else { return nil }
            writer.append(TLVType.bridgeGeohash.rawValue, bytes)
        }

        return writer.data
    }

    public static func decode(from data: Data) -> AnnounceV2Packet? {
        var reader = TLVReader(data, lengthWidth: .oneByte)
        var epoch: UInt32?
        var tagBlock: Data?
        var capabilities: PeerCapabilities?
        var bridgeGeohash: String?

        loop: while true {
            switch reader.next() {
            case .end:
                break loop
            case .malformed:
                return nil
            case .entry(let rawType, let value):
                switch TLVType(rawValue: rawType) {
                case .epoch:
                    guard epoch == nil, value.count == 4, let parsed: UInt32 = value.readBigEndian() else { return nil }
                    epoch = parsed
                case .tagBlock:
                    guard tagBlock == nil, value.count == tagBlockLength else { return nil }
                    tagBlock = Data(value)
                case .capabilities:
                    guard capabilities == nil, (1...8).contains(value.count) else { return nil }
                    let bytes = Data(value)
                    let decoded = PeerCapabilities(encoded: bytes)
                    // Canonicality check, matching AuthenticatedPeerStatePacket: a
                    // non-minimal encoding would let the same capability set travel
                    // as different bytes.
                    guard decoded.encoded() == bytes else { return nil }
                    capabilities = decoded
                case .bridgeGeohash:
                    guard bridgeGeohash == nil, (1...12).contains(value.count),
                          let text = String(data: value, encoding: .utf8) else { return nil }
                    bridgeGeohash = text
                case nil:
                    // Unknown TLV: skip, for forward compatibility.
                    break
                }
            }
        }

        guard let epoch, let tagBlock else { return nil }
        return AnnounceV2Packet(
            epoch: epoch,
            tagBlock: tagBlock,
            capabilities: capabilities,
            bridgeGeohash: bridgeGeohash
        )
    }
}
