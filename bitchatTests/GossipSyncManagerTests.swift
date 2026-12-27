import CryptoKit
import Foundation
import Testing
import BitFoundation
@testable import bitchat

struct GossipSyncManagerTests {

    private let myPeerID = PeerID(str: "0102030405060708")
    
    @Test func concurrentPacketIntakeAndSyncRequest() async throws {
        let requestSyncManager = RequestSyncManager()
        let manager = GossipSyncManager(myPeerID: myPeerID, requestSyncManager: requestSyncManager)
        let delegate = RecordingDelegate()
        manager.delegate = delegate

        try await confirmation("sync request sent") { sent in
            delegate.onSend = {
                delegate.onSend = nil
                sent()
            }

            let iterations = 200
            let senderID = try #require(Data(hexString: "1122334455667788"))
            
            for i in 0..<iterations {
                let packet = BitchatPacket(
                    type: MessageType.message.rawValue,
                    senderID: senderID,
                    recipientID: nil,
                    timestamp: 1_000_000 + UInt64(i),
                    payload: Data([UInt8(truncatingIfNeeded: i)]),
                    signature: nil,
                    ttl: 1
                )
                manager.onPublicPacketSeen(packet)
                try await sleep(0.001)
            }

            manager.scheduleInitialSyncToPeer(PeerID(str: "FFFFFFFFFFFFFFFF"), delaySeconds: 0.0)
            try await TestHelpers.waitFor({ delegate.lastPacket != nil }, timeout: TestConstants.settleTimeout)
        }

        let lastPacket = try #require(delegate.lastPacket, "Expected sync packet to be sent")
        #expect(lastPacket.type == MessageType.requestSync.rawValue)
        #expect(RequestSyncPacket.decode(from: lastPacket.payload) != nil)
    }

    @Test func staleAnnouncementsArePurgedWithMessages() throws {
        var config = GossipSyncManager.Config()
        config.stalePeerCleanupIntervalSeconds = 0
        config.stalePeerTimeoutSeconds = 5

        let requestSyncManager = RequestSyncManager()
        let manager = GossipSyncManager(myPeerID: myPeerID, config: config, requestSyncManager: requestSyncManager)
        let peerHex = "0011223344556677"
        let senderData = try #require(Data(hexString: peerHex))
        let initialTimestampMs = UInt64(Date().timeIntervalSince1970 * 1000)

        let announcePacket = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: senderData,
            recipientID: nil,
            timestamp: initialTimestampMs,
            payload: Data(),
            signature: nil,
            ttl: 1
        )

        let messagePacket = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: senderData,
            recipientID: nil,
            timestamp: initialTimestampMs,
            payload: Data([0x01]),
            signature: nil,
            ttl: 1
        )

        manager.onPublicPacketSeen(announcePacket)
        manager.onPublicPacketSeen(messagePacket)

        // Flush queue without triggering stale cleanup yet
        manager._performMaintenanceSynchronously(now: Date())
        #expect(manager._hasAnnouncement(for: PeerID(str: peerHex)))
        #expect(manager._messageCount(for: PeerID(str: peerHex)) == 1)
        
        // Run cleanup past the stale peer timeout: presence expires, but
        // carried public messages survive until maxMessageAgeSeconds (6h).
        let future = Date().addingTimeInterval(config.stalePeerTimeoutSeconds + 1)
        manager._performMaintenanceSynchronously(now: future)
        #expect(manager._hasAnnouncement(for: PeerID(str: peerHex)) == false)
        #expect(manager._messageCount(for: PeerID(str: peerHex)) == 1)

        // Explicit LEAVE removal still drops carried messages for the peer.
        manager.removeAnnouncementForPeer(PeerID(str: peerHex))
        manager._performMaintenanceSynchronously(now: future)
        #expect(manager._messageCount(for: PeerID(str: peerHex)) == 0)
    }

    @Test func removePublicMessagesPurgesOnlyThatSender() throws {
        // Block-time archive hygiene: purging a blocked sender's carried
        // public messages must not touch other senders' messages or the
        // blocked sender's announcement.
        let requestSyncManager = RequestSyncManager()
        let manager = GossipSyncManager(myPeerID: myPeerID, requestSyncManager: requestSyncManager)
        let blockedHex = "00112233445566aa"
        let otherHex = "00112233445566bb"
        let blockedData = try #require(Data(hexString: blockedHex))
        let otherData = try #require(Data(hexString: otherHex))
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)

        manager.onPublicPacketSeen(BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: blockedData,
            recipientID: nil,
            timestamp: nowMs,
            payload: Data(),
            signature: nil,
            ttl: 1
        ))
        for (index, sender) in [blockedData, blockedData, otherData].enumerated() {
            manager.onPublicPacketSeen(BitchatPacket(
                type: MessageType.message.rawValue,
                senderID: sender,
                recipientID: nil,
                timestamp: nowMs + UInt64(index),
                payload: Data([UInt8(index)]),
                signature: nil,
                ttl: 1
            ))
        }
        #expect(manager._messageCount(for: PeerID(str: blockedHex)) == 2)

        manager.removePublicMessages(from: PeerID(str: blockedHex))

        #expect(manager._messageCount(for: PeerID(str: blockedHex)) == 0)
        #expect(manager._messageCount(for: PeerID(str: otherHex)) == 1)
        #expect(manager._hasAnnouncement(for: PeerID(str: blockedHex)))
    }

    @Test func ignoresAnnounceOlderThanStaleTimeout() throws {
        var config = GossipSyncManager.Config()
        config.stalePeerTimeoutSeconds = 5
        config.maxMessageAgeSeconds = 100

        let requestSyncManager = RequestSyncManager()
        let manager = GossipSyncManager(myPeerID: myPeerID, config: config, requestSyncManager: requestSyncManager)
        let peerHex = "8899aabbccddeeff"
        let senderData = try #require(Data(hexString: peerHex))
        let staleTimestampMs = UInt64(Date().addingTimeInterval(-(config.stalePeerTimeoutSeconds + 1)).timeIntervalSince1970 * 1000)

        let freshMessage = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: senderData,
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: Data([0xAA]),
            signature: nil,
            ttl: 1
        )
        manager.onPublicPacketSeen(freshMessage)

        let announcePacket = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: senderData,
            recipientID: nil,
            timestamp: staleTimestampMs,
            payload: Data(),
            signature: nil,
            ttl: 1
        )

        manager.onPublicPacketSeen(announcePacket)

        manager._performMaintenanceSynchronously()

        #expect(manager._hasAnnouncement(for: PeerID(str: peerHex)) == false)
        // A stale announce must not wipe fresh public messages within maxMessageAgeSeconds.
        #expect(manager._messageCount(for: PeerID(str: peerHex)) == 1)
    }

    @Test func maintenanceEmitsTypedSyncRequests() throws {
        var config = GossipSyncManager.Config()
        config.seenCapacity = 10
        config.fragmentCapacity = 5
        config.fileTransferCapacity = 4
        config.messageSyncIntervalSeconds = 1
        config.fragmentSyncIntervalSeconds = 1
        config.fileTransferSyncIntervalSeconds = 1
        config.prekeyBundleSyncIntervalSeconds = 1
        config.maintenanceIntervalSeconds = 0

        let requestSyncManager = RequestSyncManager()
        let manager = GossipSyncManager(myPeerID: myPeerID, config: config, requestSyncManager: requestSyncManager)
        let delegate = RecordingDelegate()
        manager.delegate = delegate

        let sender = try #require(Data(hexString: "1122334455667788"))
        let now = UInt64(Date().timeIntervalSince1970 * 1000)

        let announcePacket = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: sender,
            recipientID: nil,
            timestamp: now,
            payload: Data(),
            signature: nil,
            ttl: 1
        )
        let messagePacket = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: sender,
            recipientID: nil,
            timestamp: now,
            payload: Data([0x01]),
            signature: nil,
            ttl: 1
        )
        let fragmentPacket = makeFragmentPacket(
            sender: sender,
            fragmentID: Data(repeating: 0xAA, count: 8),
            index: 0,
            timestamp: now
        )
        let filePacket = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: sender,
            recipientID: nil,
            timestamp: now,
            payload: Data([0xBB]),
            signature: nil,
            ttl: 1,
            version: 2
        )

        manager.onPublicPacketSeen(announcePacket)
        manager.onPublicPacketSeen(messagePacket)
        manager.onPublicPacketSeen(fragmentPacket)
        manager.onPublicPacketSeen(filePacket)

        manager._performMaintenanceSynchronously(now: Date())

        // One request per due schedule so each type group gets the full
        // filter capacity: publicMessages, fragment, fileTransfer, and
        // prekeyBundle.
        let sentPackets = delegate.packets
        #expect(sentPackets.count == 4)
        let decoded = sentPackets.compactMap { RequestSyncPacket.decode(from: $0.payload) }
        #expect(decoded.count == 4)
        let allTypes = decoded.compactMap(\.types).reduce(SyncTypeFlags(rawValue: 0)) { $0.union($1) }
        #expect(allTypes.contains(.announce))
        #expect(allTypes.contains(.message))
        #expect(allTypes.contains(.fragment))
        #expect(allTypes.contains(.fileTransfer))
        #expect(allTypes.contains(.prekeyBundle))
        #expect(allTypes.contains(.groupMessage))
        // The message schedule also asks for group messages (bit 10);
        // responders that don't know the bit just ignore it.
        #expect(decoded.contains { $0.types == SyncTypeFlags.publicMessages.union(.groupMessage) })
        #expect(decoded.contains { $0.types == .fragment })
        #expect(decoded.contains { $0.types == .fileTransfer })
        #expect(decoded.contains { $0.types == .prekeyBundle })
    }

    @Test func truncatedFilterCarriesSinceCursor() throws {
        var config = GossipSyncManager.Config()
        config.seenCapacity = 100
        config.gcsMaxBytes = 32 // caps the filter at 28 IDs (256 bits / 9 bits per element)
        config.messageSyncIntervalSeconds = 1
        config.fragmentSyncIntervalSeconds = 0
        config.fileTransferSyncIntervalSeconds = 0
        config.maintenanceIntervalSeconds = 0

        let requestSyncManager = RequestSyncManager()
        let manager = GossipSyncManager(myPeerID: myPeerID, config: config, requestSyncManager: requestSyncManager)
        let delegate = RecordingDelegate()
        manager.delegate = delegate

        let sender = try #require(Data(hexString: "1122334455667788"))
        let baseTimestamp = UInt64(Date().timeIntervalSince1970 * 1000)
        let totalMessages = 40
        for i in 0..<totalMessages {
            let packet = BitchatPacket(
                type: MessageType.message.rawValue,
                senderID: sender,
                recipientID: nil,
                timestamp: baseTimestamp + UInt64(i),
                payload: Data([UInt8(truncatingIfNeeded: i)]),
                signature: nil,
                ttl: 1
            )
            manager.onPublicPacketSeen(packet)
        }

        manager._performMaintenanceSynchronously(now: Date())

        let packet = try #require(delegate.packets.first)
        let request = try #require(RequestSyncPacket.decode(from: packet.payload))
        // The store (40) exceeds what the tiny filter can cover, so a cursor
        // must be present. It points at the oldest timestamp the filter
        // actually encodes: the filter covers the newest ~28, and byte-budget
        // trimming can only shrink that further, so the cursor sits at or
        // above baseTimestamp + 12 (= 40 - 28) and below the newest message.
        let since = try #require(request.sinceTimestamp)
        #expect(since >= baseTimestamp + 12)
        #expect(since < baseTimestamp + UInt64(totalMessages))
    }

    @Test func fullCoverageFilterOmitsSinceCursor() throws {
        var config = GossipSyncManager.Config()
        config.seenCapacity = 100
        config.messageSyncIntervalSeconds = 1
        config.fragmentSyncIntervalSeconds = 0
        config.fileTransferSyncIntervalSeconds = 0
        config.maintenanceIntervalSeconds = 0

        let requestSyncManager = RequestSyncManager()
        let manager = GossipSyncManager(myPeerID: myPeerID, config: config, requestSyncManager: requestSyncManager)
        let delegate = RecordingDelegate()
        manager.delegate = delegate

        let sender = try #require(Data(hexString: "1122334455667788"))
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: sender,
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: Data([0x01]),
            signature: nil,
            ttl: 1
        )
        manager.onPublicPacketSeen(packet)

        manager._performMaintenanceSynchronously(now: Date())

        let sent = try #require(delegate.packets.first)
        let request = try #require(RequestSyncPacket.decode(from: sent.payload))
        #expect(request.sinceTimestamp == nil)
    }

    @Test func handleRequestSyncHonorsSinceCursorButAlwaysSendsAnnounces() async throws {
        var config = GossipSyncManager.Config()
        config.seenCapacity = 5
        config.messageSyncIntervalSeconds = 0
        config.fragmentSyncIntervalSeconds = 0
        config.fileTransferSyncIntervalSeconds = 0
        config.prekeyBundleSyncIntervalSeconds = 0

        let requestSyncManager = RequestSyncManager()
        let manager = GossipSyncManager(myPeerID: myPeerID, config: config, requestSyncManager: requestSyncManager)
        let delegate = RecordingDelegate()
        manager.delegate = delegate

        let sender = try #require(Data(hexString: "aabbccddeeff0011"))
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)

        // Announce older than the cursor: must still be sent (identity is
        // needed to verify everything else).
        let announcePacket = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: sender,
            recipientID: nil,
            timestamp: nowMs - 50_000,
            payload: Data(),
            signature: nil,
            ttl: 1
        )
        let oldMessage = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: sender,
            recipientID: nil,
            timestamp: nowMs - 60_000,
            payload: Data([0x01]),
            signature: nil,
            ttl: 1
        )
        let newMessage = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: sender,
            recipientID: nil,
            timestamp: nowMs,
            payload: Data([0x02]),
            signature: nil,
            ttl: 1
        )

        manager.onPublicPacketSeen(announcePacket)
        manager.onPublicPacketSeen(oldMessage)
        manager.onPublicPacketSeen(newMessage)

        let peer = PeerID(str: "FFFFFFFFFFFFFFFF")
        let request = RequestSyncPacket(
            p: 7,
            m: 1,
            data: Data(),
            types: .publicMessages,
            sinceTimestamp: nowMs - 30_000
        )
        manager.handleRequestSync(from: peer, request: request)

        try await TestHelpers.waitFor({ delegate.packets.count == 2 }, timeout: TestConstants.settleTimeout)
        // Barrier: flush the sync queue so a late third packet would be visible.
        manager._performMaintenanceSynchronously(now: Date())
        let sentPackets = delegate.packets
        #expect(sentPackets.count == 2)
        #expect(sentPackets.contains { $0.type == MessageType.announce.rawValue })
        let sentMessages = sentPackets.filter { $0.type == MessageType.message.rawValue }
        #expect(sentMessages.count == 1)
        #expect(sentMessages.first?.payload == Data([0x02]))
        #expect(sentPackets.allSatisfy { $0.isRSR })
    }

    @Test func handleRequestSyncSkipsAnnounceAlreadyInFilter() async throws {
        var config = GossipSyncManager.Config()
        config.messageSyncIntervalSeconds = 0
        config.fragmentSyncIntervalSeconds = 0
        config.fileTransferSyncIntervalSeconds = 0
        config.prekeyBundleSyncIntervalSeconds = 0

        let requestSyncManager = RequestSyncManager()
        let manager = GossipSyncManager(myPeerID: myPeerID, config: config, requestSyncManager: requestSyncManager)
        let delegate = RecordingDelegate()
        manager.delegate = delegate

        let sender = try #require(Data(hexString: "aabbccddeeff0011"))
        let announcePacket = BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: sender,
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: Data(),
            signature: nil,
            ttl: 1
        )
        manager.onPublicPacketSeen(announcePacket)

        // A filter that already contains the announce's canonical ID must
        // suppress the response — this only holds if the responder recomputes
        // the ID the same way the filter was built (the dual-path bug would
        // diff a stored hex string instead).
        let announceID = PacketIdUtil.computeId(announcePacket)
        let params = GCSFilter.buildFilter(ids: [announceID], maxBytes: 256, targetFpr: 0.01)
        let request = RequestSyncPacket(p: params.p, m: params.m, data: params.data, types: .announce)

        let peer = PeerID(str: "FFFFFFFFFFFFFFFF")
        manager.handleRequestSync(from: peer, request: request)
        // Barrier: the async handler is enqueued, so this sync flush runs after it.
        manager._performMaintenanceSynchronously(now: Date())
        #expect(delegate.packets.isEmpty)
    }

    @Test func handleRequestSyncIsRateLimitedPerPeer() async throws {
        var config = GossipSyncManager.Config()
        config.seenCapacity = 5
        config.messageSyncIntervalSeconds = 0
        config.fragmentSyncIntervalSeconds = 0
        config.fileTransferSyncIntervalSeconds = 0
        config.prekeyBundleSyncIntervalSeconds = 0
        config.responseRateLimitMaxResponses = 1
        config.responseRateLimitWindowSeconds = 60

        let requestSyncManager = RequestSyncManager()
        let manager = GossipSyncManager(myPeerID: myPeerID, config: config, requestSyncManager: requestSyncManager)
        let delegate = RecordingDelegate()
        manager.delegate = delegate

        let sender = try #require(Data(hexString: "aabbccddeeff0011"))
        let messagePacket = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: sender,
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: Data([0x10]),
            signature: nil,
            ttl: 1
        )
        manager.onPublicPacketSeen(messagePacket)

        let peer = PeerID(str: "FFFFFFFFFFFFFFFF")
        let request = RequestSyncPacket(p: 7, m: 1, data: Data(), types: .message)
        manager.handleRequestSync(from: peer, request: request)
        manager.handleRequestSync(from: peer, request: request)

        try await TestHelpers.waitFor({ delegate.packets.count >= 1 }, timeout: TestConstants.settleTimeout)
        // Barrier: both requests have been processed once this returns.
        manager._performMaintenanceSynchronously(now: Date())
        #expect(delegate.packets.count == 1)
    }

    @Test func initialSyncCoalescesEnabledTypes() async throws {
        var config = GossipSyncManager.Config()
        config.seenCapacity = 10
        config.fragmentCapacity = 5
        config.fileTransferCapacity = 4
        config.fragmentSyncIntervalSeconds = 1
        config.fileTransferSyncIntervalSeconds = 1

        let requestSyncManager = RequestSyncManager()
        let manager = GossipSyncManager(myPeerID: myPeerID, config: config, requestSyncManager: requestSyncManager)
        let delegate = RecordingDelegate()
        manager.delegate = delegate

        manager.scheduleInitialSyncToPeer(PeerID(str: "FFFFFFFFFFFFFFFF"), delaySeconds: 0.0)

        try await TestHelpers.waitFor({ delegate.packets.count == 1 }, timeout: TestConstants.settleTimeout)
        let packet = try #require(delegate.packets.first)
        let request = try #require(RequestSyncPacket.decode(from: packet.payload))
        let types = try #require(request.types)
        #expect(types.contains(.announce))
        #expect(types.contains(.message))
        #expect(types.contains(.fragment))
        #expect(types.contains(.fileTransfer))
        #expect(types.contains(.prekeyBundle))
    }

    @Test func initialSyncSplitsMediaWhenFragmentsWouldOverflowGCSFilter() async throws {
        var config = GossipSyncManager.Config()
        config.seenCapacity = 10
        config.gcsMaxBytes = 32
        config.fragmentCapacity = 50
        config.fileTransferCapacity = 4
        config.fragmentSyncIntervalSeconds = 1
        config.fileTransferSyncIntervalSeconds = 1

        let requestSyncManager = RequestSyncManager()
        let manager = GossipSyncManager(myPeerID: myPeerID, config: config, requestSyncManager: requestSyncManager)
        let delegate = RecordingDelegate()
        manager.delegate = delegate

        let sender = try #require(Data(hexString: "aabbccddeeff0011"))
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        // Disable periodic sync during seeding so maintenance only acts as a
        // queue barrier before we inspect the initial sync packets.
        delegate.syncTargetsAvailable = false
        for index in 0..<25 {
            let frag = makeFragmentPacket(
                sender: sender,
                fragmentID: Data([0, 0, 0, 0, 0, 0, 0, UInt8(index)]),
                index: 0,
                timestamp: now + UInt64(index)
            )
            manager.onPublicPacketSeen(frag)
        }
        manager._performMaintenanceSynchronously(now: Date())
        #expect(delegate.packets.isEmpty)

        manager.scheduleInitialSyncToPeer(PeerID(str: "FFFFFFFFFFFFFFFF"), delaySeconds: 0.0)

        try await TestHelpers.waitFor({ delegate.packets.count == 2 }, timeout: TestConstants.settleTimeout)
        let requests = try delegate.packets.map { try #require(RequestSyncPacket.decode(from: $0.payload)) }
        let coreTypes = try #require(requests[0].types)
        let mediaTypes = try #require(requests[1].types)

        #expect(coreTypes.contains(.announce))
        #expect(coreTypes.contains(.message))
        #expect(!coreTypes.contains(.fragment))
        #expect(!coreTypes.contains(.fileTransfer))
        #expect(mediaTypes.contains(.fragment))
        #expect(mediaTypes.contains(.fileTransfer))
        #expect(!mediaTypes.contains(.message))
    }

    @Test func handleRequestSyncHonorsTypeFilter() async throws {
        var config = GossipSyncManager.Config()
        config.seenCapacity = 5
        config.fragmentCapacity = 5
        config.fileTransferCapacity = 0
        config.messageSyncIntervalSeconds = 0
        config.fragmentSyncIntervalSeconds = 0
        config.fileTransferSyncIntervalSeconds = 0

        let requestSyncManager = RequestSyncManager()
        let manager = GossipSyncManager(myPeerID: myPeerID, config: config, requestSyncManager: requestSyncManager)
        let delegate = RecordingDelegate()
        manager.delegate = delegate

        let sender = try #require(Data(hexString: "aabbccddeeff0011"))
        let now = UInt64(Date().timeIntervalSince1970 * 1000)

        let messagePacket = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: sender,
            recipientID: nil,
            timestamp: now,
            payload: Data([0x10]),
            signature: nil,
            ttl: 1
        )

        let fragmentPacket = makeFragmentPacket(
            sender: sender,
            fragmentID: Data(repeating: 0x20, count: 8),
            index: 0,
            timestamp: now
        )

        manager.onPublicPacketSeen(messagePacket)
        manager.onPublicPacketSeen(fragmentPacket)

        let peer = PeerID(str: "FFFFFFFFFFFFFFFF")
        let request = RequestSyncPacket(p: 4, m: 1, data: Data(), types: .fragment)
        manager.handleRequestSync(from: peer, request: request)

        try await TestHelpers.waitFor({ delegate.packets.count == 1 }, timeout: TestConstants.settleTimeout)
        let sentPackets = delegate.packets
        #expect(sentPackets.count == 1)
        #expect(sentPackets[0].type == MessageType.fragment.rawValue)
    }

    // MARK: - Fragment-ID filter (targeted resync)

    private func makeFragmentPacket(
        sender: Data,
        fragmentID: Data,
        index: UInt16,
        timestamp: UInt64,
        originalType: UInt8 = MessageType.fileTransfer.rawValue,
        ttl: UInt8 = 1
    ) -> BitchatPacket {
        // Fragment payload: 8-byte stream ID + index + total + original type.
        var payload = fragmentID
        payload.append(contentsOf: withUnsafeBytes(of: index.bigEndian) { Data($0) })
        payload.append(contentsOf: withUnsafeBytes(of: UInt16(4).bigEndian) { Data($0) })
        payload.append(originalType)
        payload.append(Data([0xEE]))
        return BitchatPacket(
            type: MessageType.fragment.rawValue,
            senderID: sender,
            recipientID: nil,
            timestamp: timestamp,
            payload: payload,
            signature: nil,
            ttl: ttl
        )
    }

    @Test func handleRequestSyncHonorsFragmentIdFilter() async throws {
        var config = GossipSyncManager.Config()
        config.fragmentCapacity = 10
        config.messageSyncIntervalSeconds = 0
        config.fragmentSyncIntervalSeconds = 0
        config.fileTransferSyncIntervalSeconds = 0
        config.prekeyBundleSyncIntervalSeconds = 0

        let requestSyncManager = RequestSyncManager()
        let manager = GossipSyncManager(myPeerID: myPeerID, config: config, requestSyncManager: requestSyncManager)
        let delegate = RecordingDelegate()
        manager.delegate = delegate

        let sender = try #require(Data(hexString: "aabbccddeeff0011"))
        let wantedID = try #require(Data(hexString: "0102030405060708"))
        let otherID = try #require(Data(hexString: "1112131415161718"))
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)

        let wanted = makeFragmentPacket(sender: sender, fragmentID: wantedID, index: 1, timestamp: nowMs - 60_000)
        let other = makeFragmentPacket(sender: sender, fragmentID: otherID, index: 2, timestamp: nowMs)
        manager.onPublicPacketSeen(wanted)
        manager.onPublicPacketSeen(other)

        // The since-cursor sits after both fragments; without the filter the
        // responder would send nothing for `wanted`. The filter both bypasses
        // the cursor and restricts the diff to exactly the named stream.
        let request = RequestSyncPacket(
            p: 7,
            m: 1,
            data: Data(),
            types: .fragment,
            sinceTimestamp: nowMs + 1,
            fragmentIdFilter: RequestSyncPacket.encodeFragmentIdFilter([wantedID])
        )
        manager.handleRequestSync(from: PeerID(str: "FFFFFFFFFFFFFFFF"), request: request)

        try await TestHelpers.waitFor({ delegate.packets.count == 1 }, timeout: TestConstants.settleTimeout)
        // Barrier: flush the sync queue so a late second packet would be visible.
        manager._performMaintenanceSynchronously(now: Date())
        let sentPackets = delegate.packets
        #expect(sentPackets.count == 1)
        let sent = try #require(sentPackets.first)
        #expect(sent.type == MessageType.fragment.rawValue)
        #expect(sent.payload.prefix(8) == wantedID)
        #expect(sent.ttl == 0)
        #expect(sent.isRSR)
    }

    @Test func requestMissingFragmentsSendsFilteredRequestToConnectedPeers() async throws {
        var config = GossipSyncManager.Config()
        config.messageSyncIntervalSeconds = 0
        config.fragmentSyncIntervalSeconds = 0
        config.fileTransferSyncIntervalSeconds = 0
        let requestSyncManager = RequestSyncManager()
        let manager = GossipSyncManager(myPeerID: myPeerID, config: config, requestSyncManager: requestSyncManager)
        let delegate = RecordingDelegate()
        delegate.connectedPeers = [PeerID(str: "FFFFFFFFFFFFFFFF")]
        manager.delegate = delegate

        let stalledID = try #require(Data(hexString: "0102030405060708"))
        manager.requestMissingFragments(fragmentIDs: [stalledID])

        try await TestHelpers.waitFor({ delegate.packets.count == 1 }, timeout: TestConstants.settleTimeout)
        let sent = try #require(delegate.packets.first)
        #expect(sent.type == MessageType.requestSync.rawValue)
        #expect(sent.ttl == 0)
        let request = try #require(RequestSyncPacket.decode(from: sent.payload))
        #expect(request.types == .fragment)
        let ids = try #require(RequestSyncPacket.decodeFragmentIdFilter(request.fragmentIdFilter))
        #expect(ids == Set([stalledID]))
    }

    @Test func prekeyBundlesServeSyncAndSurviveStalePeerCleanup() async throws {
        var config = GossipSyncManager.Config()
        config.messageSyncIntervalSeconds = 0
        config.fragmentSyncIntervalSeconds = 0
        config.fileTransferSyncIntervalSeconds = 0
        config.prekeyBundleSyncIntervalSeconds = 0
        config.stalePeerCleanupIntervalSeconds = 0
        config.stalePeerTimeoutSeconds = 5

        let manager = GossipSyncManager(myPeerID: myPeerID, config: config, requestSyncManager: RequestSyncManager())
        let delegate = RecordingDelegate()
        manager.delegate = delegate

        // Bundles are keyed by their authenticated identity (the noise static
        // key), not the packet senderID, so the payload must be a real bundle.
        let noiseKey = Data(repeating: 0xAB, count: 32)
        let senderPeer = PeerID(publicKey: noiseKey)
        let sender = try #require(Data(hexString: senderPeer.id))
        let bundle = PrekeyBundle(
            noiseStaticPublicKey: noiseKey,
            prekeys: [PrekeyBundle.Prekey(id: 0, publicKey: Data(repeating: 0x11, count: 32))],
            generatedAt: UInt64(Date().timeIntervalSince1970 * 1000),
            signature: Data(count: PrekeyBundle.signatureLength)
        )
        let bundlePacket = BitchatPacket(
            type: MessageType.prekeyBundle.rawValue,
            senderID: sender,
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: try #require(bundle.encode()),
            signature: nil,
            ttl: 1
        )
        manager.onPublicPacketSeen(bundlePacket)
        manager._performMaintenanceSynchronously(now: Date())
        #expect(manager._hasPrekeyBundle(for: senderPeer))

        // Bundles outlive the owner's announce: a leave plus stale cleanup
        // must not drop them (they exist to reach offline owners).
        manager.removeAnnouncementForPeer(senderPeer)
        manager._performMaintenanceSynchronously(now: Date().addingTimeInterval(config.stalePeerTimeoutSeconds + 1))
        #expect(manager._hasPrekeyBundle(for: senderPeer))

        // And a .prekeyBundle sync request is answered with the stored packet.
        let request = RequestSyncPacket(p: 7, m: 1, data: Data(), types: .prekeyBundle)
        manager.handleRequestSync(from: PeerID(str: "FFFFFFFFFFFFFFFF"), request: request)
        try await TestHelpers.waitFor({ delegate.packets.count == 1 }, timeout: TestConstants.settleTimeout)
        let served = try #require(delegate.packets.first)
        #expect(served.type == MessageType.prekeyBundle.rawValue)
        #expect(served.isRSR)
    }

    @Test func prekeyBundleGossipIsKeyedByOwnerNotSenderID() {
        // One valid bundle re-broadcast under many fabricated sender IDs must
        // collapse to a single entry keyed by the bundle's own identity — the
        // spray-to-exhaust-the-cap DoS produces one entry, not N.
        let manager = GossipSyncManager(myPeerID: myPeerID, requestSyncManager: RequestSyncManager())
        let noiseKey = Data(repeating: 0xCD, count: 32)
        let ownerPeer = PeerID(publicKey: noiseKey)
        let bundle = PrekeyBundle(
            noiseStaticPublicKey: noiseKey,
            prekeys: [PrekeyBundle.Prekey(id: 0, publicKey: Data(repeating: 0x22, count: 32))],
            generatedAt: UInt64(Date().timeIntervalSince1970 * 1000),
            signature: Data(count: PrekeyBundle.signatureLength)
        )
        guard let payload = bundle.encode() else { return }

        for i in 0..<5 {
            let fakeSender = Data((0..<8).map { j in UInt8(truncatingIfNeeded: i * 31 + j) })
            let packet = BitchatPacket(
                type: MessageType.prekeyBundle.rawValue,
                senderID: fakeSender,
                recipientID: nil,
                timestamp: UInt64(Date().timeIntervalSince1970 * 1000) + UInt64(i),
                payload: payload,
                signature: nil,
                ttl: 1
            )
            manager.onPublicPacketSeen(packet)
            manager._performMaintenanceSynchronously(now: Date())
            // No fabricated sender ID ever creates its own entry.
            #expect(!manager._hasPrekeyBundle(for: PeerID(hexData: fakeSender)))
        }
        // Exactly the owner-keyed entry exists.
        #expect(manager._hasPrekeyBundle(for: ownerPeer))
    }

    // MARK: - Future-dated packets

    /// Age windows used to bound only the past, so a sync reply dated 2099
    /// never expired and was re-served to every requester.
    @Test func futureDatedPacketsAreNeitherStoredNorServed() async throws {
        var config = GossipSyncManager.Config()
        config.messageSyncIntervalSeconds = 0
        config.fragmentSyncIntervalSeconds = 0
        config.fileTransferSyncIntervalSeconds = 0
        config.prekeyBundleSyncIntervalSeconds = 0

        let manager = GossipSyncManager(myPeerID: myPeerID, config: config, requestSyncManager: RequestSyncManager())
        let delegate = RecordingDelegate()
        manager.delegate = delegate

        let futureSender = try #require(Data(hexString: "f0f1f2f3f4f5f6f7"))
        let honestSender = try #require(Data(hexString: "a0a1a2a3a4a5a6a7"))
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let beyondSkewMs = nowMs + config.maxFutureSkewMs + 60_000
        let futureTypes: [MessageType] = [.announce, .message, .fragment, .fileTransfer, .groupMessage]
        for (index, type) in futureTypes.enumerated() {
            for timestamp in [beyondSkewMs, UInt64.max] {
                manager.onPublicPacketSeen(BitchatPacket(
                    type: type.rawValue,
                    senderID: futureSender,
                    recipientID: nil,
                    timestamp: timestamp,
                    payload: Data([UInt8(index), 0xEE]),
                    signature: nil,
                    ttl: 1
                ))
            }
        }
        let honest = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: honestSender,
            recipientID: nil,
            timestamp: nowMs,
            payload: Data([0x01]),
            signature: nil,
            ttl: 1
        )
        manager.onPublicPacketSeen(honest)

        #expect(manager._hasAnnouncement(for: PeerID(hexData: futureSender)) == false)
        #expect(manager._messageCount(for: PeerID(hexData: futureSender)) == 0)

        // An empty filter asks for everything the stores hold.
        let request = RequestSyncPacket(
            p: 7,
            m: 1,
            data: Data(),
            types: SyncTypeFlags.publicMessages.union([.fragment, .fileTransfer, .groupMessage])
        )
        manager.handleRequestSync(from: PeerID(str: "FFFFFFFFFFFFFFFF"), request: request)
        try await TestHelpers.waitFor({ !delegate.packets.isEmpty }, timeout: TestConstants.settleTimeout)
        // Barrier: flush the sync queue so any late future-dated reply is visible.
        manager._performMaintenanceSynchronously(now: Date())

        #expect(delegate.packets.map(\.senderID) == [honestSender])
    }

    /// The sync cursor is the oldest timestamp the filter covers. Enough
    /// future-dated junk used to fill the filter's newest slots and push the
    /// cursor past every real message, so responders skipped all backfill.
    @Test func futureDatedJunkCannotDragTheSinceCursor() throws {
        var config = GossipSyncManager.Config()
        config.seenCapacity = 100
        config.gcsMaxBytes = 32 // caps the filter at 28 IDs (256 bits / 9 bits per element)
        config.messageSyncIntervalSeconds = 1
        config.fragmentSyncIntervalSeconds = 0
        config.fileTransferSyncIntervalSeconds = 0
        config.prekeyBundleSyncIntervalSeconds = 0
        config.maintenanceIntervalSeconds = 0

        let manager = GossipSyncManager(myPeerID: myPeerID, config: config, requestSyncManager: RequestSyncManager())
        let delegate = RecordingDelegate()
        manager.delegate = delegate

        let junkSender = try #require(Data(hexString: "f0f1f2f3f4f5f6f7"))
        let honestSender = try #require(Data(hexString: "a0a1a2a3a4a5a6a7"))
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        // Unsigned group ciphertext needs no key to mint.
        for i in 0..<40 {
            manager.onPublicPacketSeen(BitchatPacket(
                type: MessageType.groupMessage.rawValue,
                senderID: junkSender,
                recipientID: nil,
                timestamp: nowMs + 3_600_000 + UInt64(i),
                payload: Data([UInt8(i)]),
                signature: nil,
                ttl: 1
            ))
        }
        for i in 0..<5 {
            manager.onPublicPacketSeen(BitchatPacket(
                type: MessageType.message.rawValue,
                senderID: honestSender,
                recipientID: nil,
                timestamp: nowMs - 60_000 + UInt64(i),
                payload: Data([UInt8(i)]),
                signature: nil,
                ttl: 1
            ))
        }

        manager._performMaintenanceSynchronously(now: Date())

        let requests = delegate.packets.compactMap { RequestSyncPacket.decode(from: $0.payload) }
        let messageRequest = try #require(requests.first { $0.types?.contains(.message) == true })
        // Only the five honest messages are candidates, so the filter covers
        // them all and no cursor is needed.
        #expect(messageRequest.sinceTimestamp == nil)
    }

    // MARK: - Archive persistence

    @Test func publicMessagesRestoreFromArchiveAcrossRestart() async throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("gossip-archive-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let senderID = try #require(Data(hexString: "1122334455667788"))
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: senderID,
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: Data([0x01, 0x02]),
            signature: nil,
            ttl: 1
        )

        let first = GossipSyncManager(
            myPeerID: myPeerID,
            requestSyncManager: RequestSyncManager(),
            archive: GossipMessageArchive(fileURL: fileURL)
        )
        first.onPublicPacketSeen(packet)
        // Maintenance persists the dirty store to disk.
        first._performMaintenanceSynchronously(now: Date())
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        // "App restart": a fresh manager over the same archive re-serves it.
        let second = GossipSyncManager(
            myPeerID: myPeerID,
            requestSyncManager: RequestSyncManager(),
            archive: GossipMessageArchive(fileURL: fileURL)
        )
        let restored = await TestHelpers.waitUntil(
            { second._messageCount(for: PeerID(hexData: senderID)) == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(restored)
    }

    @Test func archiveDropsMessagesOlderThanPublicWindow() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("gossip-archive-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        var config = GossipSyncManager.Config()
        config.publicMessageMaxAgeSeconds = 60

        let senderID = try #require(Data(hexString: "1122334455667788"))
        let stale = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: senderID,
            recipientID: nil,
            timestamp: UInt64((Date().timeIntervalSince1970 - 120) * 1000),
            payload: Data([0x01]),
            signature: nil,
            ttl: 1
        )
        let archive = GossipMessageArchive(fileURL: fileURL)
        archive.save([stale.toBinaryData(padding: false)!])

        let manager = GossipSyncManager(
            myPeerID: myPeerID,
            config: config,
            requestSyncManager: RequestSyncManager(),
            archive: archive
        )
        manager._performMaintenanceSynchronously(now: Date())
        #expect(manager._messageCount(for: PeerID(hexData: senderID)) == 0)
    }

    /// An older build could archive a future-dated sync reply; restoring it
    /// seeded a launch-time echo that crashed the app on every launch. The
    /// restore must drop it and rewrite the file without it.
    @Test func archiveRestoreDropsAndPurgesFutureDatedMessages() async throws {
        let mixedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("gossip-archive-\(UUID().uuidString).json")
        let poisonOnlyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("gossip-archive-\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: mixedURL)
            try? FileManager.default.removeItem(at: poisonOnlyURL)
        }

        let poisonSender = try #require(Data(hexString: "f0f1f2f3f4f5f6f7"))
        let honestSender = try #require(Data(hexString: "a0a1a2a3a4a5a6a7"))
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        func archived(from sender: Data, at timestamp: UInt64) throws -> Data {
            try #require(BitchatPacket(
                type: MessageType.message.rawValue,
                senderID: sender,
                recipientID: nil,
                timestamp: timestamp,
                payload: Data([0x01]),
                signature: nil,
                ttl: 1
            ).toBinaryData(padding: false))
        }
        let poison = [try archived(from: poisonSender, at: .max), try archived(from: poisonSender, at: nowMs + 3_600_000)]

        // Mixed archive: only the honest entry is restored, offered as an
        // echo, and written back.
        let mixedArchive = GossipMessageArchive(fileURL: mixedURL)
        mixedArchive.save(poison + [try archived(from: honestSender, at: nowMs)])
        let manager = GossipSyncManager(myPeerID: myPeerID, requestSyncManager: RequestSyncManager(), archive: mixedArchive)
        // The restore is queued at init; this synchronous pass runs after it
        // and persists the dirty store.
        manager._performMaintenanceSynchronously(now: Date())
        #expect(manager._messageCount(for: PeerID(hexData: honestSender)) == 1)
        #expect(manager._messageCount(for: PeerID(hexData: poisonSender)) == 0)
        let echoes = await withCheckedContinuation { continuation in
            manager.collectPublicMessagePackets { continuation.resume(returning: $0) }
        }
        #expect(echoes.map(\.senderID) == [honestSender])
        #expect(mixedArchive.load().compactMap { BitchatPacket.from($0)?.senderID } == [honestSender])

        // Poison-only archive: nothing restores, and the file is purged.
        let poisonOnlyArchive = GossipMessageArchive(fileURL: poisonOnlyURL)
        poisonOnlyArchive.save(poison)
        let purging = GossipSyncManager(myPeerID: myPeerID, requestSyncManager: RequestSyncManager(), archive: poisonOnlyArchive)
        purging._performMaintenanceSynchronously(now: Date())
        #expect(purging._messageCount(for: PeerID(hexData: poisonSender)) == 0)
        #expect(!FileManager.default.fileExists(atPath: poisonOnlyURL.path))
    }

    // MARK: - Byte budgets

    /// Three 100-byte packets from distinct senders, oldest first.
    private func makeBudgetPackets(type: MessageType) throws -> [BitchatPacket] {
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        return try ["00000000000000a1", "00000000000000a2", "00000000000000a3"].enumerated().map { index, hex in
            var payload = Data(repeating: UInt8(index), count: 100)
            if type == .fragment {
                payload[12] = MessageType.fileTransfer.rawValue
            }
            return BitchatPacket(
                type: type.rawValue,
                senderID: try #require(Data(hexString: hex)),
                recipientID: nil,
                timestamp: nowMs + UInt64(index),
                payload: payload,
                signature: nil,
                ttl: 1
            )
        }
    }

    @Test func messageStoreEvictsOldestPastItsByteBudget() throws {
        var config = GossipSyncManager.Config()
        config.messageByteBudget = 250
        let manager = GossipSyncManager(myPeerID: myPeerID, config: config, requestSyncManager: RequestSyncManager())

        let packets = try makeBudgetPackets(type: .message)
        packets.forEach(manager.onPublicPacketSeen)

        // 300 bytes against a 250-byte budget: only the oldest goes, even
        // though the 1000-packet count cap is nowhere near.
        #expect(manager._messageCount(for: PeerID(hexData: packets[0].senderID)) == 0)
        #expect(manager._messageCount(for: PeerID(hexData: packets[1].senderID)) == 1)
        #expect(manager._messageCount(for: PeerID(hexData: packets[2].senderID)) == 1)
    }

    @Test func fragmentFileAndGroupStoresEvictOldestPastTheirByteBudgets() async throws {
        var config = GossipSyncManager.Config()
        config.fragmentByteBudget = 250
        config.fileTransferByteBudget = 250
        config.groupMessageByteBudget = 250
        config.messageSyncIntervalSeconds = 0
        config.fragmentSyncIntervalSeconds = 0
        config.fileTransferSyncIntervalSeconds = 0
        config.prekeyBundleSyncIntervalSeconds = 0
        let manager = GossipSyncManager(myPeerID: myPeerID, config: config, requestSyncManager: RequestSyncManager())
        let delegate = RecordingDelegate()
        manager.delegate = delegate

        var expectedIDs: Set<Data> = []
        for type in [MessageType.fragment, .fileTransfer, .groupMessage] {
            let packets = try makeBudgetPackets(type: type)
            packets.forEach(manager.onPublicPacketSeen)
            expectedIDs.formUnion(packets.dropFirst().map { PacketIdUtil.computeId($0) })
        }

        let request = RequestSyncPacket(p: 4, m: 1, data: Data(), types: [.fragment, .fileTransfer, .groupMessage])
        manager.handleRequestSync(from: PeerID(str: "FFFFFFFFFFFFFFFF"), request: request)

        try await TestHelpers.waitFor({ delegate.packets.count >= expectedIDs.count }, timeout: TestConstants.settleTimeout)
        // Barrier: flush the sync queue so an evicted packet served late would be visible.
        manager._performMaintenanceSynchronously(now: Date())
        #expect(Set(delegate.packets.map { PacketIdUtil.computeId($0) }) == expectedIDs)
        #expect(delegate.packets.count == expectedIDs.count)
    }

    @Test func archiveRestoreStopsAtTheByteBudgetKeepingTheNewest() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("gossip-archive-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let packets = try makeBudgetPackets(type: .message)
        let archive = GossipMessageArchive(fileURL: fileURL)
        archive.save(try packets.map { try #require($0.toBinaryData(padding: false)) })

        var config = GossipSyncManager.Config()
        config.messageByteBudget = 250
        let manager = GossipSyncManager(myPeerID: myPeerID, config: config, requestSyncManager: RequestSyncManager(), archive: archive)
        // Barrier: the restore is queued on the sync queue at init.
        manager._performMaintenanceSynchronously(now: Date())

        #expect(manager._messageCount(for: PeerID(hexData: packets[0].senderID)) == 0)
        #expect(manager._messageCount(for: PeerID(hexData: packets[1].senderID)) == 1)
        #expect(manager._messageCount(for: PeerID(hexData: packets[2].senderID)) == 1)
    }

    /// Clearing the mesh timeline must leave nothing behind on disk: a
    /// relaunch that restored the archive would undo the clear.
    @Test func removeAllPublicMessagesErasesTheArchiveOnDisk() async throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("gossip-archive-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let senderID = try #require(Data(hexString: "1122334455667788"))
        let packet = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: senderID,
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: Data([0x01, 0x02]),
            signature: nil,
            ttl: 1
        )

        let manager = GossipSyncManager(
            myPeerID: myPeerID,
            requestSyncManager: RequestSyncManager(),
            archive: GossipMessageArchive(fileURL: fileURL)
        )
        manager.onPublicPacketSeen(packet)
        manager._performMaintenanceSynchronously(now: Date())
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        manager.removeAllPublicMessages()

        let erased = await TestHelpers.waitUntil(
            {
                !FileManager.default.fileExists(atPath: fileURL.path)
                    && manager._messageCount(for: PeerID(hexData: senderID)) == 0
            },
            timeout: TestConstants.settleTimeout
        )
        #expect(erased)
    }

    @Test func periodicSyncSkipsWorkWhenNoSyncTargetsExist() throws {
        let requestSyncManager = RequestSyncManager()
        let manager = GossipSyncManager(myPeerID: myPeerID, requestSyncManager: requestSyncManager)
        let delegate = RecordingDelegate()
        delegate.syncTargetsAvailable = false
        manager.delegate = delegate

        let senderID = try #require(Data(hexString: "1122334455667788"))
        manager.onPublicPacketSeen(BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: senderID,
            recipientID: nil,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: Data([0x01, 0x02]),
            signature: nil,
            ttl: 1
        ))

        manager._performMaintenanceSynchronously(now: Date())
        #expect(delegate.packets.isEmpty)

        // Once a sync target appears, periodic sync resumes sending.
        delegate.syncTargetsAvailable = true
        manager._performMaintenanceSynchronously(now: Date())
        #expect(!delegate.packets.isEmpty)
    }

    private func makeArchiveTestPackets(nowMs: UInt64) throws -> (publicPacket: BitchatPacket, groupPacket: BitchatPacket) {
        let senderID = try #require(Data(hexString: "1122334455667788"))
        let publicPacket = BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: senderID,
            recipientID: nil,
            timestamp: nowMs,
            payload: Data("public hello".utf8),
            signature: nil,
            ttl: 1
        )
        let groupPacket = BitchatPacket(
            type: MessageType.groupMessage.rawValue,
            senderID: senderID,
            recipientID: nil,
            timestamp: nowMs + 1,
            payload: Data(repeating: 0x5A, count: 64),
            signature: nil,
            ttl: 1
        )
        return (publicPacket, groupPacket)
    }

    private func silentSyncConfig() -> GossipSyncManager.Config {
        var config = GossipSyncManager.Config()
        config.messageSyncIntervalSeconds = 0
        config.fragmentSyncIntervalSeconds = 0
        config.fileTransferSyncIntervalSeconds = 0
        config.prekeyBundleSyncIntervalSeconds = 0
        config.boardSyncIntervalSeconds = 0
        return config
    }

    /// Sends one group-only sync request and reports whether the manager
    /// answered with `groupPacket`. Responses run on the serial sync queue,
    /// so the synchronous maintenance pass after the request flushes them.
    private func servesGroupPacket(_ manager: GossipSyncManager, _ groupPacket: BitchatPacket, requester: String) -> Bool {
        let delegate = RecordingDelegate()
        manager.delegate = delegate
        let request = RequestSyncPacket(p: 4, m: 1, data: Data(), types: [.groupMessage])
        manager.handleRequestSync(from: PeerID(str: requester), request: request)
        manager._performMaintenanceSynchronously(now: Date())
        return delegate.packets.contains { PacketIdUtil.computeId($0) == PacketIdUtil.computeId(groupPacket) }
    }

    /// Group packets can carry Crew Radar coordinates, which the privacy
    /// policy keeps in RAM: they are served from memory but never archived.
    @Test func groupMessagePacketsAreServedFromMemoryButNeverArchived() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("gossip-group-archive-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let (publicPacket, groupPacket) = try makeArchiveTestPackets(nowMs: UInt64(Date().timeIntervalSince1970 * 1000))

        let writer = GossipSyncManager(
            myPeerID: myPeerID,
            config: silentSyncConfig(),
            requestSyncManager: RequestSyncManager(),
            archive: GossipMessageArchive(fileURL: fileURL)
        )
        writer.onPublicPacketSeen(publicPacket)
        writer.onPublicPacketSeen(groupPacket)
        writer._performMaintenanceSynchronously(now: Date())

        let onDisk = GossipMessageArchive(fileURL: fileURL).load().compactMap { BitchatPacket.from($0) }
        #expect(onDisk.map(\.type) == [MessageType.message.rawValue])
        #expect(servesGroupPacket(writer, groupPacket, requester: "AAAAAAAAAAAAAAAA"))

        // Clearing public history wipes the file and keeps the carried group packet in memory.
        writer.removeAllPublicMessages()
        writer._performMaintenanceSynchronously(now: Date())
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        #expect(servesGroupPacket(writer, groupPacket, requester: "BBBBBBBBBBBBBBBB"))

        // A group packet alone never creates the file.
        writer.onPublicPacketSeen(groupPacket)
        writer._performMaintenanceSynchronously(now: Date())
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    /// An archive written by an older build can hold group packets. Restore
    /// keeps the public messages, drops the group packets, and rewrites the
    /// file without them.
    @Test func archiveRestoreDropsAndPurgesGroupPacketsFromOlderBuilds() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("gossip-group-archive-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let (publicPacket, groupPacket) = try makeArchiveTestPackets(nowMs: UInt64(Date().timeIntervalSince1970 * 1000))
        let legacyArchive = GossipMessageArchive(fileURL: fileURL)
        legacyArchive.save([
            try #require(publicPacket.toBinaryData(padding: false)),
            try #require(groupPacket.toBinaryData(padding: false))
        ])

        let restored = GossipSyncManager(
            myPeerID: myPeerID,
            config: silentSyncConfig(),
            requestSyncManager: RequestSyncManager(),
            archive: GossipMessageArchive(fileURL: fileURL)
        )
        restored._performMaintenanceSynchronously(now: Date())

        let onDisk = legacyArchive.load().compactMap { BitchatPacket.from($0) }
        #expect(onDisk.map(\.type) == [MessageType.message.rawValue])
        #expect(!servesGroupPacket(restored, groupPacket, requester: "CCCCCCCCCCCCCCCC"))
    }

    @Test func onPublicPacketSeenIgnoresRequestSyncFragmentsAndTargetsRoutingDataForLongPeerID() async throws {
        var config = GossipSyncManager.Config()
        config.messageSyncIntervalSeconds = 0
        config.fragmentSyncIntervalSeconds = 0
        config.fileTransferSyncIntervalSeconds = 0
        config.prekeyBundleSyncIntervalSeconds = 0
        config.boardSyncIntervalSeconds = 0

        let requestSyncManager = RequestSyncManager()
        let manager = GossipSyncManager(myPeerID: myPeerID, config: config, requestSyncManager: requestSyncManager)
        let delegate = RecordingDelegate()
        manager.delegate = delegate

        let senderData = try #require(myPeerID.routingData)
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let requestSyncFragment = makeFragmentPacket(
            sender: senderData,
            fragmentID: Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08]),
            index: 0,
            timestamp: nowMs,
            originalType: MessageType.requestSync.rawValue,
            ttl: 0
        )
        manager.onPublicPacketSeen(requestSyncFragment)

        let nestedFragment = makeFragmentPacket(
            sender: senderData,
            fragmentID: Data([0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0x10]),
            index: 0,
            timestamp: nowMs,
            originalType: MessageType.fragment.rawValue,
            ttl: 0
        )
        manager.onPublicPacketSeen(nestedFragment)
        manager._performMaintenanceSynchronously(now: Date())

        let request = RequestSyncPacket(p: 4, m: 1, data: Data(), types: [.fragment])
        manager.handleRequestSync(from: PeerID(str: "1122334455667788"), request: request)
        manager._performMaintenanceSynchronously(now: Date())
        #expect(delegate.packets.isEmpty)

        let noiseKey = Data(repeating: 0xAB, count: 32)
        let longPeerID = PeerID(str: noiseKey.hexEncodedString())
        let expectedRoutingData = try #require(longPeerID.routingData)
        manager.scheduleInitialSyncToPeer(longPeerID, delaySeconds: 0.0)
        try await TestHelpers.waitFor({ delegate.packets.count == 1 }, timeout: TestConstants.settleTimeout)
        #expect(delegate.lastPacket?.recipientID == expectedRoutingData)
        // The send target and the RSR registration use the same 8-byte ID
        // that ingress reports for the responder.
        let routingPeerID = PeerID(hexData: expectedRoutingData)
        #expect(delegate.lastTarget == routingPeerID)
        #expect(requestSyncManager.isValidResponse(from: routingPeerID, isRSR: true))
    }

    @Test func packetStoreAndArchiveChargeRetainedCompressedBytesAndPreserveForeignSignatures() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bitchat-wire-archive-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let archiveURL = dir.appendingPathComponent("archive.bin")

        let signingKey = Curve25519.Signing.PrivateKey()
        let senderData = Data([0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80])
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)

        func makeForeignSignedCompressedMessage(text: String, timestamp: UInt64) throws -> (BitchatPacket, Data) {
            let payload = Data(text.utf8)
            var stored = Data([0x01])
            let len = UInt16(payload.count)
            let nlen = ~len
            stored.append(contentsOf: [UInt8(len & 0xFF), UInt8(len >> 8), UInt8(nlen & 0xFF), UInt8(nlen >> 8)])
            stored.append(payload)

            func buildFrame(ttl: UInt8, signature: Data?) -> Data {
                var frame = Data([1, MessageType.message.rawValue, ttl])
                var tsBE = timestamp.bigEndian
                withUnsafeBytes(of: &tsBE) { frame.append($0.bindMemory(to: UInt8.self)) }
                var flags = BinaryProtocol.Flags.isCompressed
                if signature != nil { flags |= BinaryProtocol.Flags.hasSignature }
                frame.append(flags)
                var lenBE = UInt16(2 + stored.count).bigEndian
                withUnsafeBytes(of: &lenBE) { frame.append($0.bindMemory(to: UInt8.self)) }
                frame.append(senderData)
                var origBE = UInt16(payload.count).bigEndian
                withUnsafeBytes(of: &origBE) { frame.append($0.bindMemory(to: UInt8.self)) }
                frame.append(stored)
                if let signature { frame.append(signature) }
                return frame
            }

            let unsigned = buildFrame(ttl: 0, signature: nil)
            // Pad using the 1.x signing rule to match a foreign client.
            let targetBlock = [256, 512, 1024, 2048].first { unsigned.count + 16 <= $0 } ?? unsigned.count
            var preimage = unsigned
            let padLen = targetBlock - unsigned.count
            if padLen > 0 && padLen <= 255 {
                preimage.append(contentsOf: repeatElement(UInt8(padLen), count: padLen))
            }
            let signature = try signingKey.signature(for: preimage)
            let wire = buildFrame(ttl: 5, signature: signature)
            let packet = try #require(BinaryProtocol.decode(wire))
            return (packet, signature)
        }

        let text1 = String(repeating: "alpha mesh message from android encoder ", count: 5) // 200B payload, 205B stored -> 405B retained
        let text2 = String(repeating: "bravo mesh message from android encoder ", count: 5) // 200B payload, 205B stored -> 405B retained
        let (pkt1, sig1) = try makeForeignSignedCompressedMessage(text: text1, timestamp: nowMs - 2_000)
        let (pkt2, sig2) = try makeForeignSignedCompressedMessage(text: text2, timestamp: nowMs - 1_000)
        #expect(pkt1.payload.count == 200)
        #expect(pkt1.retainedPayloadBytes == 405)

        // Budget of 500 bytes holds both decoded payloads (400B) if wire bytes
        // were ignored, but only one packet when retained compressed bytes (405B) are charged.
        var config = GossipSyncManager.Config()
        config.seenCapacity = 10
        config.messageByteBudget = 500
        config.messageSyncIntervalSeconds = 0
        config.fragmentSyncIntervalSeconds = 0
        config.fileTransferSyncIntervalSeconds = 0
        config.prekeyBundleSyncIntervalSeconds = 0
        config.boardSyncIntervalSeconds = 0

        let manager = GossipSyncManager(
            myPeerID: myPeerID,
            config: config,
            requestSyncManager: RequestSyncManager(),
            archive: GossipMessageArchive(fileURL: archiveURL)
        )
        manager.onPublicPacketSeen(pkt1)
        manager.onPublicPacketSeen(pkt2)
        manager._performMaintenanceSynchronously(now: Date())

        let livePackets = await withCheckedContinuation { continuation in
            manager.collectPublicMessagePackets { continuation.resume(returning: $0) }
        }
        #expect(livePackets.count == 1)
        #expect(livePackets[0].payload == pkt2.payload)

        // Reload from disk archive: wire bytes must survive persistence so the
        // foreign signature still verifies after restart, and restore enforces
        // the same retained-byte budget when both frames are present on disk.
        let archive = GossipMessageArchive(fileURL: archiveURL)
        archive.save([
            try #require(pkt1.toBinaryData(padding: false)),
            try #require(pkt2.toBinaryData(padding: false))
        ])

        let restored = GossipSyncManager(
            myPeerID: myPeerID,
            config: config,
            requestSyncManager: RequestSyncManager(),
            archive: GossipMessageArchive(fileURL: archiveURL)
        )
        let restoredPackets = await withCheckedContinuation { continuation in
            restored.collectPublicMessagePackets { continuation.resume(returning: $0) }
        }
        #expect(restoredPackets.count == 1)
        #expect(restoredPackets[0].payload == pkt2.payload)
        #expect(restoredPackets[0].retainedPayloadBytes == 405)
        #expect(restoredPackets[0].signingPreimagesForVerification().contains {
            signingKey.publicKey.isValidSignature(sig2, for: $0)
        })
        #expect(!restoredPackets[0].signingPreimagesForVerification().contains {
            signingKey.publicKey.isValidSignature(sig1, for: $0)
        })
    }

    @Test func onPublicPacketSeenStoresOnlyGossipServedBroadcastFragments() throws {
        var config = GossipSyncManager.Config()
        config.fragmentCapacity = 64
        config.messageSyncIntervalSeconds = 0
        config.fragmentSyncIntervalSeconds = 0
        config.fileTransferSyncIntervalSeconds = 0
        config.prekeyBundleSyncIntervalSeconds = 0
        config.boardSyncIntervalSeconds = 0

        let manager = GossipSyncManager(
            myPeerID: myPeerID,
            config: config,
            requestSyncManager: RequestSyncManager()
        )
        let delegate = RecordingDelegate()
        manager.delegate = delegate

        let senderData = try #require(myPeerID.routingData)
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)

        func makeBroadcastFragment(streamByte: UInt8, originalType: UInt8) -> BitchatPacket {
            var payload = Data(repeating: streamByte, count: 8)
            payload.append(contentsOf: [0x00, 0x00, 0x00, 0x02, originalType, 0xCA, 0xFE])
            return BitchatPacket(
                type: MessageType.fragment.rawValue,
                senderID: senderData,
                recipientID: nil,
                timestamp: nowMs,
                payload: payload,
                signature: nil,
                ttl: 3
            )
        }

        let nonGossipTypes: [UInt8] = [
            MessageType.leave.rawValue,
            MessageType.noiseHandshake.rawValue,
            MessageType.noiseEncrypted.rawValue,
            MessageType.fragment.rawValue,
            MessageType.requestSync.rawValue,
            MessageType.courierEnvelope.rawValue,
            MessageType.ping.rawValue,
            MessageType.pong.rawValue,
            MessageType.nostrCarrier.rawValue,
            MessageType.voiceFrame.rawValue,
            MessageType.announceV2.rawValue,
            0xEE
        ]
        for (offset, rawType) in nonGossipTypes.enumerated() {
            manager.onPublicPacketSeen(makeBroadcastFragment(streamByte: UInt8(0x10 + offset), originalType: rawType))
        }
        // Truncated fragment header (< 13 bytes) has no valid `originalType` and must also be ignored.
        manager.onPublicPacketSeen(BitchatPacket(
            type: MessageType.fragment.rawValue,
            senderID: senderData,
            recipientID: nil,
            timestamp: nowMs,
            payload: Data(repeating: 0x99, count: 12),
            signature: nil,
            ttl: 3
        ))
        manager._performMaintenanceSynchronously(now: Date())

        let responder = PeerID(str: "1122334455667788")
        let request = RequestSyncPacket(p: 4, m: 1, data: Data(), types: [.fragment])
        manager.handleRequestSync(from: responder, request: request)
        manager._performMaintenanceSynchronously(now: Date())
        #expect(delegate.packets.isEmpty)

        let gossipServedTypes: [MessageType] = [
            .announce, .message, .fileTransfer, .boardPost, .prekeyBundle, .groupMessage
        ]
        for (offset, type) in gossipServedTypes.enumerated() {
            manager.onPublicPacketSeen(makeBroadcastFragment(streamByte: UInt8(0x80 + offset), originalType: type.rawValue))
        }
        manager._performMaintenanceSynchronously(now: Date())
        manager.handleRequestSync(from: PeerID(str: "8877665544332211"), request: request)
        manager._performMaintenanceSynchronously(now: Date())

        #expect(delegate.packets.count == gossipServedTypes.count)
        let servedOriginalTypes = Set(delegate.packets.compactMap { BLEFragmentHeader.originalType(in: $0.payload) })
        #expect(servedOriginalTypes == Set(gossipServedTypes.map(\.rawValue)))
        #expect(delegate.packets.allSatisfy { $0.isRSR && BLEIngressPacketGuard.isPermittedRSRPacket($0) })
    }

    private func makeArchiveDir() throws -> (dir: URL, fileURL: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gossip-archive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, dir.appendingPathComponent("public-messages.json"))
    }

    private func cleanupArchiveDir(_ dir: URL, _ fileURL: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        try? FileManager.default.removeItem(at: dir)
    }

    private func makePublicMessagePacket(
        sender: Data,
        timestamp: UInt64,
        byte: UInt8,
        recipientID: Data? = nil
    ) -> BitchatPacket {
        BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: sender,
            recipientID: recipientID,
            timestamp: timestamp,
            payload: Data([byte]),
            signature: nil,
            ttl: 1
        )
    }

    @Test func deferredArchivePreservesLockedHistoryAcrossLiveIntakeAndUnlock() async throws {
        let (dir, fileURL) = try makeArchiveDir()
        defer { cleanupArchiveDir(dir, fileURL) }

        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let oldestSender = try #require(Data(hexString: "0101010101010101"))
        let archivedSender = try #require(Data(hexString: "0202020202020202"))
        let liveSender = try #require(Data(hexString: "0303030303030303"))
        let archive = GossipMessageArchive(fileURL: fileURL)
        archive.save([
            try #require(makePublicMessagePacket(sender: oldestSender, timestamp: nowMs - 3_000, byte: 0x01).toBinaryData(padding: false)),
            try #require(makePublicMessagePacket(sender: archivedSender, timestamp: nowMs - 2_000, byte: 0x02).toBinaryData(padding: false))
        ])
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fileURL.path)

        var config = GossipSyncManager.Config()
        config.seenCapacity = 2
        let notificationCenter = NotificationCenter()
        let manager = GossipSyncManager(
            myPeerID: myPeerID,
            config: config,
            requestSyncManager: RequestSyncManager(),
            archive: archive,
            notificationCenter: notificationCenter
        )
        manager.onPublicPacketSeen(makePublicMessagePacket(sender: liveSender, timestamp: nowMs - 1_000, byte: 0x03))
        manager._performMaintenanceSynchronously(now: Date())

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        notificationCenter.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)

        let merged = await TestHelpers.waitUntil(
            {
                manager._messageCount(for: PeerID(hexData: archivedSender)) == 1
                    && manager._messageCount(for: PeerID(hexData: liveSender)) == 1
            },
            timeout: TestConstants.settleTimeout
        )
        #expect(merged)
        #expect(manager._messageCount(for: PeerID(hexData: oldestSender)) == 0)
        #expect(archive.load().compactMap { BitchatPacket.from($0)?.senderID } == [archivedSender, liveSender])
    }

    @Test func deferredArchiveRespectsBlockedPeerPurgeWithoutEvictingHonestHistory() async throws {
        let (dir, fileURL) = try makeArchiveDir()
        defer { cleanupArchiveDir(dir, fileURL) }

        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let blockedNoiseKey = Data(repeating: 0xAB, count: 32)
        let blockedShortPeer = PeerID(publicKey: blockedNoiseKey)
        let blockedSender = try #require(blockedShortPeer.routingData)
        let honestSender = try #require(Data(hexString: "2222222222222222"))

        // Archive holds older honest packet + newer blocked packet under seenCapacity == 1.
        let archive = GossipMessageArchive(fileURL: fileURL)
        archive.save([
            try #require(makePublicMessagePacket(sender: honestSender, timestamp: nowMs - 2_000, byte: 0x22).toBinaryData(padding: false)),
            try #require(makePublicMessagePacket(sender: blockedSender, timestamp: nowMs - 1_000, byte: 0x11).toBinaryData(padding: false))
        ])
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fileURL.path)

        var config = GossipSyncManager.Config()
        config.seenCapacity = 1
        let manager = GossipSyncManager(
            myPeerID: myPeerID,
            config: config,
            requestSyncManager: RequestSyncManager(),
            archive: archive,
            notificationCenter: NotificationCenter()
        )
        manager._performMaintenanceSynchronously(now: Date())

        // File becomes readable right before blocking the 64-hex offline contact.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        manager.removePublicMessages(from: PeerID(hexData: blockedNoiseKey))

        let restored = await TestHelpers.waitUntil(
            { manager._messageCount(for: PeerID(hexData: honestSender)) == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(restored)
        #expect(manager._messageCount(for: blockedShortPeer) == 0)
        #expect(archive.load().compactMap { BitchatPacket.from($0)?.senderID } == [honestSender])
    }

    @Test func deferredArchiveRespectsClearTimelineWhileLocked() async throws {
        let (dir, fileURL) = try makeArchiveDir()
        defer { cleanupArchiveDir(dir, fileURL) }

        let sender = try #require(Data(hexString: "3333333333333333"))
        let archive = GossipMessageArchive(fileURL: fileURL)
        archive.save([
            try #require(makePublicMessagePacket(sender: sender, timestamp: UInt64(Date().timeIntervalSince1970 * 1000), byte: 0x33).toBinaryData(padding: false))
        ])
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fileURL.path)

        let notificationCenter = NotificationCenter()
        let manager = GossipSyncManager(
            myPeerID: myPeerID,
            requestSyncManager: RequestSyncManager(),
            archive: archive,
            notificationCenter: notificationCenter
        )
        manager._performMaintenanceSynchronously(now: Date())
        manager.removeAllPublicMessages()

        let erased = await TestHelpers.waitUntil(
            { !FileManager.default.fileExists(atPath: fileURL.path) },
            timeout: TestConstants.settleTimeout
        )
        #expect(erased)

        notificationCenter.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)
        manager._performMaintenanceSynchronously(now: Date())
        #expect(manager._messageCount(for: PeerID(hexData: sender)) == 0)
    }

    @Test func failedArchiveSaveRetriesOnMaintenanceAndProtectedDataUnlock() async throws {
        let (dir, fileURL) = try makeArchiveDir()
        defer { cleanupArchiveDir(dir, fileURL) }

        let notificationCenter = NotificationCenter()
        let archive = GossipMessageArchive(fileURL: fileURL)
        let manager = GossipSyncManager(
            myPeerID: myPeerID,
            requestSyncManager: RequestSyncManager(),
            archive: archive,
            notificationCenter: notificationCenter
        )
        manager._performMaintenanceSynchronously(now: Date())

        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let firstSender = try #require(Data(hexString: "4444444444444444"))
        let secondSender = try #require(Data(hexString: "5555555555555555"))

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        manager.onPublicPacketSeen(makePublicMessagePacket(sender: firstSender, timestamp: nowMs - 1_000, byte: 0x44))
        manager._performMaintenanceSynchronously(now: Date())
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        // Unlocking flushes pending dirty state even when diskLoadDeferred is false.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        notificationCenter.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)
        let flushedOnUnlock = await TestHelpers.waitUntil(
            { GossipMessageArchive(fileURL: fileURL).load().compactMap { BitchatPacket.from($0)?.senderID } == [firstSender] },
            timeout: TestConstants.settleTimeout
        )
        #expect(flushedOnUnlock)

        // Subsequent write failure also retries cleanly on the next maintenance pass.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        manager.onPublicPacketSeen(makePublicMessagePacket(sender: secondSender, timestamp: nowMs, byte: 0x55))
        manager._performMaintenanceSynchronously(now: Date())
        #expect(archive.load().compactMap { BitchatPacket.from($0)?.senderID } == [firstSender])

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        manager._performMaintenanceSynchronously(now: Date())
        #expect(archive.load().compactMap { BitchatPacket.from($0)?.senderID } == [firstSender, secondSender])

        // If a peer leaves first (removing RAM state and arming archiveDirty) and is
        // then blocked before maintenance runs, block-time purge still flushes disk.
        manager.removeAnnouncementForPeer(PeerID(hexData: secondSender))
        manager.removePublicMessages(from: PeerID(hexData: secondSender))
        let flushedAfterLeave = await TestHelpers.waitUntil(
            { GossipMessageArchive(fileURL: fileURL).load().compactMap { BitchatPacket.from($0)?.senderID } == [firstSender] },
            timeout: TestConstants.settleTimeout
        )
        #expect(flushedAfterLeave)
    }

    @Test func archiveRestoreUpgradesLegacyJSONDropsNonBroadcastAndRemovesCorruptFiles() throws {
        let (dir, legacyURL) = try makeArchiveDir()
        let corruptURL = dir.appendingPathComponent("corrupt.json")
        defer { cleanupArchiveDir(dir, legacyURL) }

        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let honestSender = try #require(Data(hexString: "6666666666666666"))
        let directedSender = try #require(Data(hexString: "7777777777777777"))
        let legacyJSON = try JSONEncoder().encode([
            try #require(makePublicMessagePacket(sender: honestSender, timestamp: nowMs - 1_000, byte: 0x66).toBinaryData(padding: false)),
            try #require(makePublicMessagePacket(sender: directedSender, timestamp: nowMs, byte: 0x77, recipientID: honestSender).toBinaryData(padding: false))
        ])
        try legacyJSON.write(to: legacyURL, options: .atomic)

        let upgraded = GossipSyncManager(
            myPeerID: myPeerID,
            requestSyncManager: RequestSyncManager(),
            archive: GossipMessageArchive(fileURL: legacyURL)
        )
        upgraded._performMaintenanceSynchronously(now: Date())
        #expect(upgraded._messageCount(for: PeerID(hexData: honestSender)) == 1)
        #expect(upgraded._messageCount(for: PeerID(hexData: directedSender)) == 0)
        #expect(Array(try Data(contentsOf: legacyURL).prefix(4)) == Array("BGMA".utf8))
        #expect(GossipMessageArchive(fileURL: legacyURL).load().compactMap { BitchatPacket.from($0)?.senderID } == [honestSender])

        try Data([0xFF, 0x00, 0xAA]).write(to: corruptURL, options: .atomic)
        let cleaned = GossipSyncManager(
            myPeerID: myPeerID,
            requestSyncManager: RequestSyncManager(),
            archive: GossipMessageArchive(fileURL: corruptURL)
        )
        cleaned._performMaintenanceSynchronously(now: Date())
        #expect(!FileManager.default.fileExists(atPath: corruptURL.path))
    }

    @Test func deferredArchiveOverflowedLeavePurgesNeverResurrectDepartedSender() async throws {
        let (dir, fileURL) = try makeArchiveDir()
        defer { cleanupArchiveDir(dir, fileURL) }

        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let lateLeaver = try #require(Data(hexString: "8888888888888888"))
        let liveSender = try #require(Data(hexString: "9999999999999999"))
        let archive = GossipMessageArchive(fileURL: fileURL)
        archive.save([
            try #require(makePublicMessagePacket(sender: lateLeaver, timestamp: nowMs - 2_000, byte: 0x88).toBinaryData(padding: false))
        ])
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fileURL.path)

        var config = GossipSyncManager.Config()
        config.seenCapacity = 4
        let notificationCenter = NotificationCenter()
        let manager = GossipSyncManager(
            myPeerID: myPeerID,
            config: config,
            requestSyncManager: RequestSyncManager(),
            archive: archive,
            notificationCenter: notificationCenter
        )
        manager.onPublicPacketSeen(makePublicMessagePacket(sender: liveSender, timestamp: nowMs - 1_000, byte: 0x99))
        manager._performMaintenanceSynchronously(now: Date())

        // Saturate the deferred leave-purge cap with unrelated senders, then leave as lateLeaver.
        for index in 0..<64 {
            let peerHex = String(format: "%016x", index + 1)
            manager.removeAnnouncementForPeer(PeerID(str: peerHex))
        }
        manager.removeAnnouncementForPeer(PeerID(hexData: lateLeaver))
        manager._performMaintenanceSynchronously(now: Date())

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        notificationCenter.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)
        let settled = await TestHelpers.waitUntil(
            { GossipMessageArchive(fileURL: fileURL).load().compactMap { BitchatPacket.from($0)?.senderID } == [liveSender] },
            timeout: TestConstants.settleTimeout
        )
        #expect(settled)
        #expect(manager._messageCount(for: PeerID(hexData: lateLeaver)) == 0)
        #expect(manager._messageCount(for: PeerID(hexData: liveSender)) == 1)

        // Also verify persistNow() flushes a deferred overflow purge when no live
        // messages arrived (archiveDirty == false) without waiting for maintenance.
        let (dir2, fileURL2) = try makeArchiveDir()
        defer { cleanupArchiveDir(dir2, fileURL2) }
        let archive2 = GossipMessageArchive(fileURL: fileURL2)
        archive2.save([
            try #require(makePublicMessagePacket(sender: lateLeaver, timestamp: nowMs - 2_000, byte: 0x88).toBinaryData(padding: false))
        ])
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fileURL2.path)
        let quietManager = GossipSyncManager(
            myPeerID: myPeerID,
            config: config,
            requestSyncManager: RequestSyncManager(),
            archive: archive2,
            notificationCenter: NotificationCenter()
        )
        quietManager._performMaintenanceSynchronously(now: Date())
        for index in 0..<64 {
            quietManager.removeAnnouncementForPeer(PeerID(str: String(format: "%016x", index + 1)))
        }
        quietManager.removeAnnouncementForPeer(PeerID(hexData: lateLeaver))
        quietManager._performMaintenanceSynchronously(now: Date())
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL2.path)
        quietManager.persistNow()
        let wipedByPersistNow = await TestHelpers.waitUntil(
            { !FileManager.default.fileExists(atPath: fileURL2.path) },
            timeout: TestConstants.settleTimeout
        )
        #expect(wipedByPersistNow)
        #expect(quietManager._messageCount(for: PeerID(hexData: lateLeaver)) == 0)
    }

    @Test func collectPublicMessagePacketsWaitsForDeferredUnlockAndResolvesEmptyOnStopOrClear() async throws {
        final class CollectorBox: @unchecked Sendable {
            private let lock = NSLock()
            private var captured: [BitchatPacket]?
            var packets: [BitchatPacket]? { lock.withLock { captured } }
            func set(_ value: [BitchatPacket]) { lock.withLock { captured = value } }
        }

        let (dir, fileURL) = try makeArchiveDir()
        defer { cleanupArchiveDir(dir, fileURL) }

        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let archivedSender = try #require(Data(hexString: "5656565656565656"))
        let liveSender = try #require(Data(hexString: "7878787878787878"))
        let archive = GossipMessageArchive(fileURL: fileURL)
        archive.save([
            try #require(makePublicMessagePacket(sender: archivedSender, timestamp: nowMs - 2_000, byte: 0x56).toBinaryData(padding: false))
        ])
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fileURL.path)

        let notificationCenter = NotificationCenter()
        let manager = GossipSyncManager(
            myPeerID: myPeerID,
            requestSyncManager: RequestSyncManager(),
            archive: archive,
            notificationCenter: notificationCenter
        )
        manager.onPublicPacketSeen(makePublicMessagePacket(sender: liveSender, timestamp: nowMs - 1_000, byte: 0x78))

        let unlockBox = CollectorBox()
        manager.collectPublicMessagePackets { unlockBox.set($0) }
        // Draining the serial sync queue proves completion was deferred while locked.
        _ = manager._messageCount(for: PeerID(hexData: liveSender))
        #expect(unlockBox.packets == nil)

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        notificationCenter.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)
        let deliveredOnUnlock = await TestHelpers.waitUntil(
            { unlockBox.packets != nil },
            timeout: TestConstants.settleTimeout
        )
        #expect(deliveredOnUnlock)
        #expect(unlockBox.packets?.map(\.senderID) == [archivedSender, liveSender])

        // If stopped while still locked, the waiting collector resolves empty instead of hanging.
        let (dir2, fileURL2) = try makeArchiveDir()
        defer { cleanupArchiveDir(dir2, fileURL2) }
        let archive2 = GossipMessageArchive(fileURL: fileURL2)
        archive2.save([
            try #require(makePublicMessagePacket(sender: archivedSender, timestamp: nowMs - 2_000, byte: 0x56).toBinaryData(padding: false))
        ])
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fileURL2.path)
        let stopLocked = GossipSyncManager(
            myPeerID: myPeerID,
            requestSyncManager: RequestSyncManager(),
            archive: archive2,
            notificationCenter: NotificationCenter()
        )
        let stopLockedBox = CollectorBox()
        stopLocked.collectPublicMessagePackets { stopLockedBox.set($0) }
        _ = stopLocked._messageCount(for: PeerID(hexData: archivedSender))
        #expect(stopLockedBox.packets == nil)
        stopLocked.stop()
        let resolvedOnStop = await TestHelpers.waitUntil(
            { stopLockedBox.packets != nil },
            timeout: TestConstants.settleTimeout
        )
        #expect(resolvedOnStop)
        #expect(stopLockedBox.packets?.isEmpty == true)

        // Clearing public history while locked also resolves waiting collectors empty.
        let (dir3, fileURL3) = try makeArchiveDir()
        defer { cleanupArchiveDir(dir3, fileURL3) }
        let archive3 = GossipMessageArchive(fileURL: fileURL3)
        archive3.save([
            try #require(makePublicMessagePacket(sender: archivedSender, timestamp: nowMs - 2_000, byte: 0x56).toBinaryData(padding: false))
        ])
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fileURL3.path)
        let clearLocked = GossipSyncManager(
            myPeerID: myPeerID,
            requestSyncManager: RequestSyncManager(),
            archive: archive3,
            notificationCenter: NotificationCenter()
        )
        let clearLockedBox = CollectorBox()
        clearLocked.collectPublicMessagePackets { clearLockedBox.set($0) }
        _ = clearLocked._messageCount(for: PeerID(hexData: archivedSender))
        #expect(clearLockedBox.packets == nil)
        clearLocked.removeAllPublicMessages()
        let resolvedOnClear = await TestHelpers.waitUntil(
            { clearLockedBox.packets != nil },
            timeout: TestConstants.settleTimeout
        )
        #expect(resolvedOnClear)
        #expect(clearLockedBox.packets?.isEmpty == true)

        // Releasing a locked manager off the sync queue delivers [] once on
        // the sync queue instead of inline on the releasing thread.
        let (dir4, fileURL4) = try makeArchiveDir()
        defer { cleanupArchiveDir(dir4, fileURL4) }
        let archive4 = GossipMessageArchive(fileURL: fileURL4)
        archive4.save([
            try #require(makePublicMessagePacket(sender: archivedSender, timestamp: nowMs - 2_000, byte: 0x56).toBinaryData(padding: false))
        ])
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fileURL4.path)
        let releaseQueue = DispatchQueue(label: "test.gossip.deinit-release")
        let releaseKey = DispatchSpecificKey<Bool>()
        releaseQueue.setSpecific(key: releaseKey, value: true)
        final class DeinitCollectorBox: @unchecked Sendable {
            private let lock = NSLock()
            private var state: (calls: Int, packets: [BitchatPacket]?, onReleaseQueue: Bool, queueLabel: String?) = (0, nil, false, nil)
            var snapshot: (calls: Int, packets: [BitchatPacket]?, onReleaseQueue: Bool, queueLabel: String?) {
                lock.withLock { state }
            }
            func record(_ packets: [BitchatPacket], onReleaseQueue: Bool, queueLabel: String) {
                lock.withLock {
                    state.calls += 1
                    state.packets = packets
                    state.onReleaseQueue = onReleaseQueue
                    state.queueLabel = queueLabel
                }
            }
        }
        let deinitBox = DeinitCollectorBox()
        let peerID = myPeerID
        let pendingBeforeRelease = await withCheckedContinuation { continuation in
            releaseQueue.async {
                var expiring: GossipSyncManager? = GossipSyncManager(
                    myPeerID: peerID,
                    requestSyncManager: RequestSyncManager(),
                    archive: GossipMessageArchive(fileURL: fileURL4),
                    notificationCenter: NotificationCenter()
                )
                expiring?.collectPublicMessagePackets { packets in
                    let label = String(cString: __dispatch_queue_get_label(nil))
                    deinitBox.record(
                        packets,
                        onReleaseQueue: DispatchQueue.getSpecific(key: releaseKey) == true,
                        queueLabel: label
                    )
                }
                _ = expiring?._messageCount(for: PeerID(hexData: archivedSender))
                let stillPending = deinitBox.snapshot.calls == 0
                expiring = nil
                continuation.resume(returning: stillPending)
            }
        }
        #expect(pendingBeforeRelease)
        let resolvedOnDeinit = await TestHelpers.waitUntil(
            { deinitBox.snapshot.calls == 1 },
            timeout: TestConstants.settleTimeout
        )
        #expect(resolvedOnDeinit)
        let deinitSnapshot = deinitBox.snapshot
        #expect(deinitSnapshot.calls == 1)
        #expect(deinitSnapshot.packets?.isEmpty == true)
        #expect(!deinitSnapshot.onReleaseQueue)
        #expect(deinitSnapshot.queueLabel == "mesh.sync")
    }

    @Test func handleRequestSyncSkipsRequestersOwnAnnounceAndPackets() async throws {
        var config = GossipSyncManager.Config()
        config.seenCapacity = 10
        config.messageSyncIntervalSeconds = 0
        config.fragmentSyncIntervalSeconds = 0
        config.fileTransferSyncIntervalSeconds = 0
        config.prekeyBundleSyncIntervalSeconds = 0

        let requestSyncManager = RequestSyncManager()
        let manager = GossipSyncManager(myPeerID: myPeerID, config: config, requestSyncManager: requestSyncManager)
        let delegate = RecordingDelegate()
        manager.delegate = delegate

        let requesterID = PeerID(str: "aabbccddeeff0011")
        let requesterBytes = try #require(Data(hexString: requesterID.id))
        let otherPeerBytes = try #require(Data(hexString: "1122334455667788"))
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)

        manager.onPublicPacketSeen(BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: requesterBytes,
            recipientID: nil,
            timestamp: nowMs - 10_000,
            payload: Data([0x01]),
            signature: nil,
            ttl: 1
        ))
        manager.onPublicPacketSeen(BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: requesterBytes,
            recipientID: nil,
            timestamp: nowMs - 5_000,
            payload: Data([0x02]),
            signature: nil,
            ttl: 1
        ))
        manager.onPublicPacketSeen(BitchatPacket(
            type: MessageType.announce.rawValue,
            senderID: otherPeerBytes,
            recipientID: nil,
            timestamp: nowMs - 8_000,
            payload: Data([0x03]),
            signature: nil,
            ttl: 1
        ))
        manager.onPublicPacketSeen(BitchatPacket(
            type: MessageType.message.rawValue,
            senderID: otherPeerBytes,
            recipientID: nil,
            timestamp: nowMs - 4_000,
            payload: Data([0x04]),
            signature: nil,
            ttl: 1
        ))

        let emptyFilterRequest = RequestSyncPacket(p: 7, m: 1, data: Data(), types: .publicMessages)
        manager.handleRequestSync(from: requesterID, request: emptyFilterRequest)
        manager._performMaintenanceSynchronously(now: Date())

        let sent = delegate.packets
        #expect(sent.count == 2)
        #expect(sent.allSatisfy { $0.senderID == otherPeerBytes })
        #expect(!sent.contains { $0.senderID == requesterBytes })
    }

}

private final class RecordingDelegate: GossipSyncManager.Delegate {
    var onSend: (() -> Void)?
    var connectedPeers: [PeerID] = []
    var syncTargetsAvailable = true
    // The sync queue records while a test polls, so reads take the lock too.
    var lastPacket: BitchatPacket? { packets.last }
    var lastTarget: PeerID? { lock.withLock { recordedTarget } }
    var packets: [BitchatPacket] { lock.withLock { recordedPackets } }
    private var recordedTarget: PeerID?
    private var recordedPackets: [BitchatPacket] = []
    private let lock = NSLock()

    func sendPacket(_ packet: BitchatPacket) {
        // Run the hook before recording: a waiter that sees `lastPacket`
        // then knows the hook already ran. Recording first let
        // concurrentPacketIntakeAndSyncRequest's waitFor win the race and
        // close its confirmation before the hook confirmed it.
        onSend?()
        lock.withLock { recordedPackets.append(packet) }
    }

    func sendPacket(to peerID: PeerID, packet: BitchatPacket) {
        lock.withLock { recordedTarget = peerID }
        sendPacket(packet)
    }

    func signPacketForBroadcast(_ packet: BitchatPacket) -> BitchatPacket {
        packet
    }
    
    func getConnectedPeers() -> [PeerID] {
        return connectedPeers
    }

    func hasSyncTargets() -> Bool {
        syncTargetsAvailable
    }
}
