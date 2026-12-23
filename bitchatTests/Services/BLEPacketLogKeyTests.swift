//
// BLEPacketLogKeyTests.swift
// bitchatTests
//
// The `pkt=` key in BLE receive and relay logs must tell packets apart
// and stay the same for one packet on every hop.
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

struct BLEPacketLogKeyTests {
    private let sender = PeerID(str: "1122334455667788")

    private func packet(timestamp: UInt64 = 1_764_470_038_123, payload: [UInt8] = [0x01, 0x02], ttl: UInt8 = 7) -> BitchatPacket {
        BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: Data(hexString: sender.id) ?? Data(),
            recipientID: Data(repeating: 0xFF, count: 8),
            timestamp: timestamp,
            payload: Data(payload),
            signature: nil,
            ttl: ttl
        )
    }

    private func key(_ packet: BitchatPacket) -> String {
        String(BLEMeshEngine.packetLogKey(BLEIngressLinkRegistry.messageID(for: packet)))
    }

    @Test func keyDropsTheSenderID() {
        let messageID = BLEIngressLinkRegistry.messageID(for: packet())

        let logKey = key(packet())

        #expect(!logKey.contains(sender.id))
        #expect(messageID == "\(sender.id)-\(logKey)")
        #expect(logKey.hasPrefix("1764470038123-\(MessageType.message.rawValue)-"))
    }

    @Test func packetsFromOneSenderGetDifferentKeys() {
        #expect(key(packet(timestamp: 1_000)) != key(packet(timestamp: 1_001)))
        #expect(key(packet(payload: [0x01])) != key(packet(payload: [0x02])))
    }

    @Test func onePacketKeepsItsKeyOnEveryHop() {
        #expect(key(packet(ttl: 7)) == key(packet(ttl: 6)))
    }

    @Test func idWithoutSenderSeparatorIsKeptWhole() {
        #expect(BLEMeshEngine.packetLogKey("plainid") == "plainid")
    }
}
