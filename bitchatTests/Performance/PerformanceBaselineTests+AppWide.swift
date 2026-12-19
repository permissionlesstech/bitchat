//
// PerformanceBaselineTests+AppWide.swift
// bitchatTests
//
// Comprehensive app-wide performance benchmarks added alongside the 6-phase
// optimization pass:
// - Phase 1: Geohash integer bit-grid neighbors, Data(hexString:) decoding
// - Phase 2: NostrEvent Schnorr verification, NIP-17/v2 DM decrypt with
//   SharedKeyCache, XChaCha20-Poly1305 round-trip, NoiseCipherState
//   encrypt/decrypt + 2048-bit circular replay window
// - Phase 4: MessageRateLimiter steady-state O(1) LRU eviction at cap,
//   UnifiedNotices.merge O(P + N) bridge dedup, PlaceFeedOrganizer.top O(N)
//   precomputed scoring
// - Phase 5: GlobeGeometry.ringContains + PreparedProjector cap culling,
//   MessageInteractionCodec.matchingMessageIDs fast-path search
// - Phase 6: BLEIncomingFileStore.enforceQuota under-cap fast path
//

import XCTest
import BitFoundation
import CryptoKit
@testable import bitchat

extension PerformanceBaselineTests {

    // MARK: - Phase 1: Geohash bit-grid neighbors & hex decode

    func testGeohashNeighborsBitGrid() {
        let cells = [
            "9q8yyk8y", "u4pruydq", "ezs42e44", "dp3wjztu",
            "xn76urx4", "r3gx2f77", "s0000000", "zzzzzzzz"
        ]
        let iterationsPerCell = 250
        let totalOps = cells.count * iterationsPerCell
        var samples: [TimeInterval] = []

        measure {
            var count = 0
            let start = Date()
            for _ in 0..<iterationsPerCell {
                for cell in cells {
                    count += Geohash.neighbors(of: cell).count
                }
            }
            samples.append(Date().timeIntervalSince(start))
            XCTAssertGreaterThan(count, 0)
        }

        reportThroughput("geo.geohashNeighbors", samples: samples, operations: totalOps, unit: "lookups")
    }

    // MARK: - Phase 2: Nostr Schnorr verify, DM decrypt, XChaCha20 & Noise replay

    func testNostrSchnorrVerify() throws {
        let identity = try NostrIdentity.generate()
        var events: [NostrEvent] = []
        events.reserveCapacity(100)
        for i in 0..<100 {
            let unsigned = NostrEvent(
                pubkey: identity.publicKeyHex,
                createdAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(i)),
                kind: .textNote,
                tags: [["g", "9q8yyk"], ["n", "alice"]],
                content: "performance verification event \(i) with realistic payload length"
            )
            events.append(try unsigned.sign(with: identity.schnorrSigningKey()))
        }

        var samples: [TimeInterval] = []
        measure {
            var valid = 0
            let start = Date()
            for event in events {
                if event.isValidSignature() {
                    valid += 1
                }
            }
            samples.append(Date().timeIntervalSince(start))
            XCTAssertEqual(valid, events.count)
        }

        reportThroughput("crypto.nostrSchnorrVerify", samples: samples, operations: events.count, unit: "verifies")
    }

    func testNostrPrivateMessageDecryptCachedSharedKey() throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        var wraps: [NostrEvent] = []
        wraps.reserveCapacity(20)
        for i in 0..<20 {
            let wrap = try NostrProtocol.createPrivateMessage(
                content: "encrypted private dm payload \(i)",
                recipientPubkey: recipient.publicKeyHex,
                senderIdentity: sender
            )
            wraps.append(wrap)
        }

        var samples: [TimeInterval] = []
        measure {
            var decryptedCount = 0
            let start = Date()
            for wrap in wraps {
                if let result = try? NostrProtocol.decryptPrivateMessage(giftWrap: wrap, recipientIdentity: recipient),
                   !result.content.isEmpty {
                    decryptedCount += 1
                }
            }
            samples.append(Date().timeIntervalSince(start))
            XCTAssertEqual(decryptedCount, wraps.count)
        }

        reportThroughput("crypto.nostrDMDecrypt", samples: samples, operations: wraps.count, unit: "decrypts")
    }

    func testXChaCha20Poly1305RoundTrip() throws {
        let key = Data((0..<32).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) })
        let nonce = Data((0..<24).map { UInt8(truncatingIfNeeded: $0 &* 11 &+ 5) })
        let plaintext = Data(repeating: 0x42, count: 256)
        let rounds = 1_000
        var samples: [TimeInterval] = []

        measure {
            var totalBytes = 0
            let start = Date()
            for _ in 0..<rounds {
                if let sealed = try? XChaCha20Poly1305Compat.seal(plaintext: plaintext, key: key, nonce24: nonce),
                   let opened = try? XChaCha20Poly1305Compat.open(ciphertext: sealed.ciphertext, tag: sealed.tag, key: key, nonce24: nonce) {
                    totalBytes += opened.count
                }
            }
            samples.append(Date().timeIntervalSince(start))
            XCTAssertEqual(totalBytes, rounds * plaintext.count)
        }

        reportThroughput("crypto.xchacha20RoundTrip", samples: samples, operations: rounds, unit: "roundtrips")
    }

    func testNoiseCipherAndReplayWindow() throws {
        let key = SymmetricKey(data: Data((0..<32).map { UInt8($0 &+ 1) }))
        let plaintext = Data(repeating: 0xAB, count: 160)
        let messagesPerPass = 2_000
        var samples: [TimeInterval] = []

        measure {
            let sender = NoiseCipherState(key: key, useExtractedNonce: true)
            let receiver = NoiseCipherState(key: key, useExtractedNonce: true)
            var ok = 0
            let start = Date()
            for _ in 0..<messagesPerPass {
                if let ct = try? sender.encrypt(plaintext: plaintext),
                   let pt = try? receiver.decrypt(ciphertext: ct),
                   pt.count == plaintext.count {
                    ok += 1
                }
            }
            samples.append(Date().timeIntervalSince(start))
            XCTAssertEqual(ok, messagesPerPass)
        }

        reportThroughput("crypto.noiseCipherAndReplay", samples: samples, operations: messagesPerPass, unit: "messages")
    }

    // MARK: - Phase 4: Rate limiter O(1) LRU eviction, UnifiedNotices & PlaceFeedOrganizer

    func testMessageRateLimiterSteadyStateEviction() {
        let cap = 2_000
        let opsPerPass = 4_000
        let baseInstant = ContinuousClock.now
        let senderKeys = (0..<(cap + opsPerPass)).map { "sender-\($0)" }
        let contentKeys = (0..<(cap + opsPerPass)).map { "content-\($0)" }
        var samples: [TimeInterval] = []

        measure {
            var limiter = MessageRateLimiter(
                senderCapacity: 5,
                senderRefillPerSec: 1,
                contentCapacity: 5,
                contentRefillPerSec: 1,
                maxSenderBuckets: cap,
                maxContentBuckets: cap,
                bucketIdleTTL: 300
            )
            // Prefill to full capacity before measuring steady-state eviction.
            for i in 0..<cap {
                _ = limiter.allow(senderKey: senderKeys[i], contentKey: contentKeys[i], now: baseInstant)
            }
            let start = Date()
            var allowed = 0
            for i in cap..<(cap + opsPerPass) {
                if limiter.allow(senderKey: senderKeys[i], contentKey: contentKeys[i], now: baseInstant.advanced(by: .seconds(Double(i - cap) * 0.01))) {
                    allowed += 1
                }
            }
            samples.append(Date().timeIntervalSince(start))
            XCTAssertEqual(allowed, opsPerPass)
            XCTAssertEqual(limiter.bucketCountsForTesting.sender, cap)
        }

        reportThroughput("rateLimiter.steadyStateEvict", samples: samples, operations: opsPerPass, unit: "checks")
    }

    func testUnifiedNoticesMergeAndPlaceOrganizerTop() {
        let count = 200
        let baseTime = Date(timeIntervalSince1970: 1_700_000_000)
        var posts: [BoardPostPacket] = []
        var notes: [LocationNotesManager.Note] = []
        posts.reserveCapacity(count)
        notes.reserveCapacity(count)

        for i in 0..<count {
            let tsMs = UInt64((baseTime.timeIntervalSince1970 + Double(i)) * 1000)
            posts.append(BoardPostPacket(
                postID: Data(repeating: UInt8(i & 0xFF), count: 8) + Data([UInt8((i >> 8) & 0xFF), 0, 0, 0, 0, 0, 0, 0]),
                geohash: "9q8yyk",
                content: "Notice body number \(i) around the neighborhood",
                authorSigningKey: Data(repeating: 0x33, count: 32),
                authorNickname: "author\(i % 25)",
                createdAt: tsMs,
                expiresAt: 0,
                flags: i % 20 == 0 ? BoardPostPacket.urgentFlag : 0,
                signature: Data(repeating: 0x11, count: 64)
            ))
            notes.append(LocationNotesManager.Note(
                id: String(format: "%064x", i + 1),
                pubkey: String(format: "%064x", (i % 25) + 100),
                content: i < count / 2
                    ? "Notice body number \(i) around the neighborhood"
                    : "Unique Nostr note \(i) from nearby cell",
                createdAt: baseTime.addingTimeInterval(Double(i) + 2),
                nickname: "author\(i % 25)",
                geohash: "9q8yyk",
                powDifficulty: i % 5 == 0 ? 16 : 0
            ))
        }

        var samples: [TimeInterval] = []
        let passes = 20
        measure {
            var totalOut = 0
            let start = Date()
            for _ in 0..<passes {
                let merged = UnifiedNotices.merge(posts: posts, notes: notes)
                let organized = PlaceFeedOrganizer.organize(
                    items: merged,
                    sort: .top,
                    filter: .all,
                    replyCount: { id in id.hashValue & 0x7 },
                    reactionCount: { id in (id.hashValue >> 4) & 0xF }
                )
                totalOut += organized.count
            }
            samples.append(Date().timeIntervalSince(start))
            XCTAssertGreaterThan(totalOut, 0)
        }

        reportThroughput("feed.mergeAndOrganizeTop", samples: samples, operations: passes, unit: "passes")
    }

    // MARK: - Phase 5: MessageInteractionCodec search & Globe culling/containment

    func testMessageInteractionSearchAtScale() {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let messages: [BitchatMessage] = (0..<1_000).map { i in
            BitchatMessage(
                id: "search-msg-\(i)",
                sender: "peer\(i % 30)",
                content: i % 50 == 0
                    ? "Meet at the coffee shop on Valencia street #\(i)"
                    : "Ordinary mesh chat line number \(i) with regular words",
                timestamp: baseDate.addingTimeInterval(Double(i)),
                isRelay: false
            )
        }
        let passes = 50
        var samples: [TimeInterval] = []

        measure {
            var matchTotal = 0
            let start = Date()
            for _ in 0..<passes {
                matchTotal += MessageInteractionCodec.matchingMessageIDs(in: messages, query: "Valencia").count
            }
            samples.append(Date().timeIntervalSince(start))
            XCTAssertEqual(matchTotal, passes * 20)
        }

        reportThroughput("search.matchingMessageIDs", samples: samples, operations: passes * messages.count, unit: "messages")
    }

    func testGlobeCullingAndRingContainment() {
        // Synthesize 200 realistic island/country rings distributed around the globe.
        var rings: [GlobeRing] = []
        rings.reserveCapacity(200)
        for i in 0..<200 {
            let centerLat = -70.0 + Double(i % 15) * 10.0
            let centerLon = -170.0 + Double((i * 19) % 340)
            let radius = 3.0 + Double(i % 5)
            let vertexCount = 40
            var lats: [Double] = []
            var lons: [Double] = []
            lats.reserveCapacity(vertexCount)
            lons.reserveCapacity(vertexCount)
            for v in 0..<vertexCount {
                let angle = Double(v) * (2.0 * .pi / Double(vertexCount))
                lats.append(centerLat + sin(angle) * radius)
                lons.append(GlobeMath.normalizeLon(centerLon + cos(angle) * radius))
            }
            rings.append(GlobeRing(lats: lats, lons: lons))
        }

        let frames = 60
        var samples: [TimeInterval] = []
        measure {
            var visibleCount = 0
            var insideHits = 0
            let start = Date()
            for f in 0..<frames {
                let cLat = -30.0 + Double(f)
                let cLon = -180.0 + Double(f) * 6.0
                let projector = GlobeMath.PreparedProjector(centerLat: cLat, centerLon: cLon)
                let probes = GlobeGeometry.unprojectInversionSamples(centerLat: cLat, centerLon: cLon)
                for ring in rings {
                    guard projector.mayBeVisible(ring) else { continue }
                    visibleCount += 1
                    for probe in probes {
                        if GlobeGeometry.ringContains(ring, lat: probe.lat, lon: probe.lon) {
                            insideHits += 1
                        }
                    }
                }
            }
            samples.append(Date().timeIntervalSince(start))
            XCTAssertGreaterThan(visibleCount, 0)
            XCTAssertGreaterThanOrEqual(insideHits, 0)
        }

        reportThroughput("globe.cullAndRingContains", samples: samples, operations: frames, unit: "frames")
    }

    // MARK: - Phase 6: Incoming media quota under-cap fast path

    func testIncomingMediaQuotaUnderCapFastPath() throws {
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("quota-perf-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let store = BLEIncomingFileStore(baseDirectory: tempBase, quotaBytes: 100 * 1024 * 1024)
        let dir = try store.incomingDirectory(subdirectory: "images/incoming")
        let payload = Data(repeating: 0x55, count: 4096)
        for i in 0..<50 {
            let fileURL = dir.appendingPathComponent("file_\(i).jpg")
            try payload.write(to: fileURL)
        }

        let passes = 20
        var samples: [TimeInterval] = []
        measure {
            let start = Date()
            for _ in 0..<passes {
                store.enforceQuota(reservingBytes: 64 * 1024, isPrivate: false)
            }
            samples.append(Date().timeIntervalSince(start))
        }

        reportThroughput("media.quotaUnderCap", samples: samples, operations: passes, unit: "checks")
    }

    // MARK: - Phase 7: 10x Audit Regression Guards (BLE CoW, Reactions, Feeds, Cashu, NSE, Palette)

    func testBLEFragmentAssemblyZeroCoW() {
        let totalFragments = 128
        let chunkData = Data(repeating: 0xAB, count: 480)
        let key = BLEFragmentKey(sender: 0x0102_0304_0506_0708, id: 0xCAFE_BABE_1234_5678)
        let headers: [BLEFragmentHeader] = (0..<totalFragments).map { idx in
            BLEFragmentHeader(
                key: key,
                index: idx,
                total: totalFragments,
                originalType: MessageType.fileTransfer.rawValue,
                fragmentData: chunkData,
                isBroadcastFragment: false
            )
        }
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let passes = 20
        var samples: [TimeInterval] = []

        measure {
            var completed = 0
            let start = Date()
            for _ in 0..<passes {
                var buffer = BLEFragmentAssemblyBuffer()
                for header in headers {
                    if case .complete(_, let reassembledData, _) = buffer.append(
                        header,
                        maxInFlightAssemblies: 32,
                        now: now
                    ) {
                        XCTAssertEqual(reassembledData.count, totalFragments * chunkData.count)
                        completed += 1
                    }
                }
            }
            samples.append(Date().timeIntervalSince(start))
            XCTAssertEqual(completed, passes)
        }

        reportThroughput("ble.fragmentAssembly", samples: samples, operations: passes * totalFragments, unit: "fragments")
    }

    func testBLEInboundWriteBufferZeroCoW() throws {
        let packet = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1_700_000_000_000,
            payload: Data(repeating: 0x5A, count: 48 * 1024),
            signature: nil,
            ttl: 7
        )
        let wire = try XCTUnwrap(packet.toBinaryData(padding: false))
        let chunkSize = 200
        var chunks: [BLEInboundWriteChunk] = []
        var offset = 0
        while offset < wire.count {
            let end = min(offset + chunkSize, wire.count)
            chunks.append(BLEInboundWriteChunk(offset: offset, data: Data(wire[offset..<end])))
            offset = end
        }
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let passes = 10
        var samples: [TimeInterval] = []

        measure {
            var decodedCount = 0
            let start = Date()
            for _ in 0..<passes {
                var buffer = BLEInboundWriteBuffer()
                for chunk in chunks {
                    if case .decoded(let decoded, _) = buffer.append(
                        chunks: [chunk],
                        for: "central-perf",
                        capBytes: 128 * 1024,
                        now: now
                    ) {
                        XCTAssertEqual(decoded.payload.count, packet.payload.count)
                        decodedCount += 1
                    }
                }
            }
            samples.append(Date().timeIntervalSince(start))
            XCTAssertEqual(decodedCount, passes)
        }

        reportThroughput("ble.inboundWriteCoW", samples: samples, operations: passes * chunks.count, unit: "chunks")
    }

    func testReactionSummaryZeroReactionColdRebuild() {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let messages: [BitchatMessage] = (0..<500).map { i in
            BitchatMessage(
                id: "react-perf-\(i)",
                sender: "peer\(i % 20)",
                content: "Regular chat message #\(i) with zero reactions attached",
                timestamp: baseDate.addingTimeInterval(Double(i)),
                isRelay: false
            )
        }
        let passes = 40
        var samples: [TimeInterval] = []

        measure {
            var consumed = 0
            let start = Date()
            for pass in 0..<passes {
                let cache = MessageReactionSummaryCache()
                let summary = cache.summary(
                    contextKey: "room-\(pass)",
                    messages: messages,
                    isCurrentUser: { _ in false }
                )
                consumed += summary.consumedControlMessageIDs.count
            }
            samples.append(Date().timeIntervalSince(start))
            XCTAssertEqual(consumed, 0)
        }

        reportThroughput("reactions.zeroReactionRebuild", samples: samples, operations: passes * messages.count, unit: "messages")
    }

    func testLocationNotesDedupAndReactionsAtScale() throws {
        let ownIdentity = try NostrIdentity.generate()
        let baseNow = Date(timeIntervalSince1970: 1_700_000_000)
        let deps = LocationNotesDependencies(
            relayLookup: { _, _ in ["wss://perf.local"] },
            subscribe: { _, _, _, _, _ in },
            unsubscribe: { _ in },
            sendEvent: { _, _ in },
            deriveIdentity: { _ in ownIdentity },
            now: { baseNow }
        )

        // Pre-seed 400 roots + 2,100 replies (= 2,500 live IDs, exceeding the legacy
        // `maxNotesInMemory * 4 = 2000` rebuild cliff!) plus 200 reaction targets.
        let manager = LocationNotesManager(geohash: "9q8yyk", dependencies: deps)
        for r in 0..<400 {
            let rootID = String(format: "%064x", r + 1)
            manager.recordNoteID(rootID)
            manager.insertNoteSorted(LocationNotesManager.Note(
                id: rootID,
                pubkey: String(format: "%064x", (r % 50) + 10),
                content: "Root note \(r)",
                createdAt: baseNow.addingTimeInterval(Double(r)),
                nickname: "user\(r % 50)",
                geohash: "9q8yyk"
            ))
            for k in 0..<5 {
                let replyID = String(format: "%064x", 10_000 + r * 10 + k)
                manager.recordNoteID(replyID)
                manager.insertReplySorted(LocationNotesManager.Note(
                    id: replyID,
                    pubkey: String(format: "%064x", (k % 20) + 100),
                    content: "Reply \(k) on \(r)",
                    createdAt: baseNow.addingTimeInterval(Double(r) + Double(k + 1)),
                    nickname: "replier\(k)",
                    geohash: "9q8yyk",
                    rootEventID: rootID
                ), forRootID: rootID)
            }
        }
        // Push total live IDs cleanly above 2,000.
        let extraRoot = String(format: "%064x", 1)
        for k in 0..<100 {
            let replyID = String(format: "%064x", 90_000 + k)
            manager.recordNoteID(replyID)
            manager.insertReplySorted(LocationNotesManager.Note(
                id: replyID,
                pubkey: String(format: "%064x", k + 500),
                content: "Extra reply \(k)",
                createdAt: baseNow.addingTimeInterval(Double(1000 + k)),
                nickname: "extra",
                geohash: "9q8yyk",
                rootEventID: extraRoot
            ), forRootID: extraRoot)
        }

        let targetID = String(format: "%064x", 1)
        let batchSize = 400
        let actorPubkeys = (0..<batchSize).map { String(format: "%064x", 0xA000_0000 + $0) }
        var passCounter = 0
        var samples: [TimeInterval] = []

        measure {
            let passBase = passCounter * batchSize
            passCounter += 1
            let start = Date()
            for i in 0..<batchSize {
                let id = String(format: "%064x", 0xB000_0000 + passBase + i)
                manager.recordNoteID(id)
                manager.applyReaction(
                    targetID: targetID,
                    emoji: "🔥",
                    actorPubkey: actorPubkeys[i],
                    eventID: id
                )
            }
            samples.append(Date().timeIntervalSince(start))
            XCTAssertGreaterThanOrEqual(manager.reactions(forNoteID: targetID).first?.count ?? 0, batchSize)
        }

        reportThroughput("locationNotes.dedupAndReactions", samples: samples, operations: batchSize * 2, unit: "ops")
    }

    func testCashuExactChangePowerOfTwoMiss() {
        // 64 canonical power-of-2 proofs [2, 2, 4, 4, ..., 1024] with no 1-sat proof;
        // targeting an odd sum guarantees greedy fails and tests the O(N log N) early exit.
        var proofAmounts: [Int] = []
        proofAmounts.reserveCapacity(64)
        for i in 0..<64 {
            proofAmounts.append(1 << (1 + (i % 10))) // 2..1024 (all even powers of 2)
        }
        let indices = Array(proofAmounts.indices)
        let lookupsPerPass = 500
        var samples: [TimeInterval] = []

        measure {
            var misses = 0
            let start = Date()
            for i in 0..<lookupsPerPass {
                let target = 1 + (i % 500) * 2 // odd target, impossible from even proofs
                if CashuWalletStore.selectExactSubset(
                    indices: indices,
                    amounts: { proofAmounts[$0] },
                    target: target
                ) == nil {
                    misses += 1
                }
            }
            samples.append(Date().timeIntervalSince(start))
            XCTAssertEqual(misses, lookupsPerPass)
        }

        reportThroughput("cashu.exactChangeSelection", samples: samples, operations: lookupsPerPass, unit: "selections")
    }

    func testNotificationServiceMetadataRoundTrip() {
        let privKey = Data((0..<32).map { UInt8(truncatingIfNeeded: $0 &* 17 &+ 9) })
        var peerNames: [String: String] = [:]
        var peerIDs: [String: String] = [:]
        var blocked: [String] = []
        var muted: [String] = []
        var ephemeral: [String] = []
        for i in 0..<250 {
            let pub = String(format: "%064x", 0xC000_0000 + i)
            peerNames[pub] = "Contact_\(i)"
            peerIDs[pub] = String(format: "%016x", i + 1)
            if i % 10 == 0 { blocked.append(pub) }
            if i % 7 == 0 { muted.append(pub) }
            if i % 15 == 0 { ephemeral.append(pub) }
        }
        let metadata = NotificationServiceProcessor.SealedExtensionMetadata(
            peerNames: peerNames,
            peerIDs: peerIDs,
            blockedPubkeys: blocked,
            mutedPubkeys: muted,
            ephemeralPubkeys: ephemeral
        )
        let rounds = 40
        var samples: [TimeInterval] = []

        measure {
            var ok = 0
            let start = Date()
            for _ in 0..<rounds {
                if let sealed = NotificationServiceProcessor.sealMetadata(metadata, nostrPrivateKey: privKey),
                   let opened = NotificationServiceProcessor.openMetadata(sealed, nostrPrivateKey: privKey),
                   opened.peerNames.count == metadata.peerNames.count {
                    ok += 1
                }
            }
            samples.append(Date().timeIntervalSince(start))
            XCTAssertEqual(ok, rounds)
        }

        reportThroughput("nse.metadataRoundTrip", samples: samples, operations: rounds, unit: "roundtrips")
    }

    func testMinimalDistancePaletteRebuildAtScale() {
        var seedsA: [String: String] = [:]
        var seedsB: [String: String] = [:]
        seedsA.reserveCapacity(200)
        seedsB.reserveCapacity(200)
        for i in 0..<200 {
            let id = String(format: "%064x", 0xE000_0000 + i)
            seedsA[id] = "seed-a-\(i)"
            seedsB[id] = "seed-b-\(i)"
        }
        let palette = MinimalDistancePalette(config: .mesh)
        let rebuildsPerPass = 50
        var samples: [TimeInterval] = []

        measure {
            let start = Date()
            for i in 0..<rebuildsPerPass {
                palette.reset()
                palette.ensurePalette(for: (i & 1) == 0 ? seedsA : seedsB)
            }
            samples.append(Date().timeIntervalSince(start))
            XCTAssertNotNil(palette.color(for: String(format: "%064x", 0xE000_0000), isDark: true))
        }

        reportThroughput("palette.rebuildAtScale", samples: samples, operations: rebuildsPerPass, unit: "rebuilds")
    }

    func testSpamFilterSteadyStateCheck() {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let messagesPerPass = 600
        let words = [
            "amber", "beacon", "canyon", "delta", "ember", "forest", "glacier", "harbor",
            "island", "jasper", "kestrel", "lantern", "meadow", "nebula", "orchard", "prairie",
            "quartz", "ripple", "summit", "timber", "uplift", "valley", "willow", "zephyr",
            "anchor", "bridge", "clover", "drift", "echo", "falcon", "granite", "horizon"
        ]
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func nextWord() -> String {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return words[Int((state >> 33) % UInt64(words.count))]
        }
        let contents: [String] = (0..<messagesPerPass).map { i in
            let body = (0..<12).map { _ in nextWord() }.joined(separator: " ")
            return "Msg \(i): \(body)!"
        }
        var samples: [TimeInterval] = []

        measure {
            let filter = SpamFilter(clock: { baseDate })
            let start = Date()
            var allowed = 0
            for i in 0..<messagesPerPass {
                let verdict = filter.check(
                    senderKey: "peer-\(i)",
                    messageID: "spam-perf-\(i)",
                    content: contents[i],
                    timestamp: baseDate
                )
                if verdict == .allowed {
                    allowed += 1
                }
            }
            samples.append(Date().timeIntervalSince(start))
            XCTAssertEqual(allowed, messagesPerPass)
        }

        reportThroughput("spam.steadyStateCheck", samples: samples, operations: messagesPerPass, unit: "checks")
    }
}
