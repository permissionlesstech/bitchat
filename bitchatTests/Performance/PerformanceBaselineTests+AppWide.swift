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

    // MARK: - Phase 7: MessageTimelineDisplayCache steady-state & tail append

    func testMessageTimelineDisplayCacheSteadyState() {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let meID = PeerID(str: "aaaaaaaaaaaaaaaa")
        let aliceID = PeerID(str: "1111111111111111")
        let identity = MessageTimelineDisplayCache.SelfIdentity(meshPeerID: meID)
        let isSelf: (BitchatMessage) -> Bool = { $0.senderPeerID == meID }

        let messages: [BitchatMessage] = (0..<300).map { idx in
            let fromMe = (idx % 3 == 0)
            return BitchatMessage(
                id: "msg-\(idx)",
                sender: fromMe ? "me" : "alice",
                content: "Regular chat line #\(idx) with realistic length",
                timestamp: baseDate.addingTimeInterval(Double(idx * 5)),
                isRelay: false,
                senderPeerID: fromMe ? meID : aliceID
            )
        }

        let passes = 200
        let cache = MessageTimelineDisplayCache()
        _ = cache.items(
            contextKey: "mesh",
            messages: messages,
            renderedWindowCount: 300,
            consumedControlMessageIDs: [],
            selfIdentity: identity,
            isSelf: isSelf
        )

        var cachedSamples: [TimeInterval] = []
        measure {
            var count = 0
            let start = Date()
            for _ in 0..<passes {
                count += cache.items(
                    contextKey: "mesh",
                    messages: messages,
                    renderedWindowCount: 300,
                    consumedControlMessageIDs: [],
                    selfIdentity: identity,
                    isSelf: isSelf
                ).count
            }
            cachedSamples.append(Date().timeIntervalSince(start))
            XCTAssertEqual(count, passes * 300)
        }
        reportThroughput("ui.timelineDisplayCacheHit", samples: cachedSamples, operations: passes, unit: "renders")
    }
}
