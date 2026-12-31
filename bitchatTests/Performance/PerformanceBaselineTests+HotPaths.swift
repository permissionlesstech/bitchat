//
// PerformanceBaselineTests+HotPaths.swift
// bitchatTests
//
// Performance baselines added for 2.0.1 hot paths:
// - PeerListModel inbox rebuild at scale (50 favorites x 50 direct chats):
//   previously O(F * C) scanning every conversation per favorite + hashing
//   SHA-256 fingerprints + hitting UserDefaults on every refresh.
// - InboundFrameRouter off-main dedup & multi-relay fan-in:
//   drops duplicate fan-in completely off MainActor with O(|subKeys|) cleanup.
//

import XCTest
import BitFoundation
@testable import bitchat

extension PerformanceBaselineTests {

    // MARK: - PeerListModel inbox rebuild at scale

    func testPeerListInboxRefreshAtScale() {
        let favoriteCount = 50
        let directChatCount = 50
        let keychain = MockKeychain()
        let suiteName = "PerformanceBaselineTests.inbox.\(UUID().uuidString)"
        let storage = UserDefaults(suiteName: suiteName) ?? .standard
        storage.removePersistentDomain(forName: suiteName)
        defer { storage.removePersistentDomain(forName: suiteName) }

        let conversations = ConversationStore()
        let locationManager = LocationChannelManager(storage: storage)
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            transport: MockTransport(),
            conversations: conversations,
            locationManager: locationManager
        )

        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        var favorites: [Data: FavoritesPersistenceService.FavoriteRelationship] = [:]
        favorites.reserveCapacity(favoriteCount)

        for index in 0..<favoriteCount {
            var keyBytes = [UInt8](repeating: 0, count: 32)
            keyBytes[0] = UInt8((index >> 8) & 0xFF)
            keyBytes[1] = UInt8(index & 0xFF)
            keyBytes[31] = 0xAA
            let noiseKey = Data(keyBytes)
            favorites[noiseKey] = FavoritesPersistenceService.FavoriteRelationship(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: nil,
                peerNickname: "friend-\(index)",
                isFavorite: true,
                theyFavoritedUs: true,
                favoritedAt: baseDate,
                lastUpdated: baseDate.addingTimeInterval(Double(index))
            )

            if index < directChatCount {
                let peerID = PeerID(hexData: noiseKey)
                for msgIndex in 0..<5 {
                    conversations.append(
                        BitchatMessage(
                            id: "inbox-perf-\(index)-\(msgIndex)",
                            sender: "friend-\(index)",
                            content: "hello from conversation \(index) message \(msgIndex)",
                            timestamp: baseDate.addingTimeInterval(Double(index * 10 + msgIndex)),
                            isRelay: false,
                            isPrivate: true,
                            senderPeerID: peerID
                        ),
                        to: .directPeer(peerID)
                    )
                }
            }
        }

        let model = PeerListModel(
            chatViewModel: viewModel,
            conversations: conversations,
            locationChannelsModel: LocationChannelsModel(manager: locationManager),
            favoritesProvider: { favorites }
        )
        XCTAssertEqual(model.inboxRows.count, favoriteCount)

        let refreshesPerPass = 20
        var samples: [TimeInterval] = []

        measure {
            let start = Date()
            for _ in 0..<refreshesPerPass {
                model.refreshNow()
            }
            samples.append(Date().timeIntervalSince(start))
        }

        XCTAssertEqual(model.inboxRows.count, favoriteCount)
        reportThroughput("peerList.inboxRefresh", samples: samples, operations: refreshesPerPass, unit: "refreshes")
    }

    // MARK: - Nostr off-main multi-relay inbound dedup fan-in

    func testNostrOffMainInboundDedupFanIn() {
        let router = InboundFrameRouter()
        let relayURLs = (0..<5).map { "wss://relay-\($0).example" }
        let eventIDs = (0..<500).map { String(format: "%064x", 0xD000_0000 + $0) }
        let totalFrames = relayURLs.count * eventIDs.count
        var samples: [TimeInterval] = []

        measure {
            router.resetInboundTracking(clearReceivedCounts: true)
            let start = Date()
            var recorded = 0
            var dropped = 0

            for eventID in eventIDs {
                for relayURL in relayURLs {
                    switch router.precheckInboundEvent(
                        subscriptionID: "geo-perf",
                        eventID: eventID,
                        relayUrl: relayURL
                    ) {
                    case .proceed(let resetEpoch, let generation):
                        switch router.recordVerifiedInboundEvent(
                            subscriptionID: "geo-perf",
                            eventID: eventID,
                            expectedResetEpoch: resetEpoch,
                            expectedGeneration: generation
                        ) {
                        case .recorded:
                            recorded += 1
                        case .duplicate:
                            dropped += 1
                        case .staleSubscription:
                            break
                        }
                    case .duplicate, .rejectedScopeMismatch:
                        dropped += 1
                    }
                }
            }
            router.removeRecentInboundEvents(forSubscriptionID: "geo-perf")
            samples.append(Date().timeIntervalSince(start))
            XCTAssertEqual(recorded, eventIDs.count)
            XCTAssertEqual(dropped, totalFrames - eventIDs.count)
        }

        reportThroughput("nostrRelay.offMainDedup", samples: samples, operations: totalFrames, unit: "frames")
    }

    // MARK: - SpamFilter steady-state public message intake

    func testSpamFilterSteadyStateIntake() {
        let messageCount = 500
        let baseNow = Date(timeIntervalSince1970: 1_700_000_000)
        let vocabulary = [
            "amber", "beacon", "canyon", "drift", "ember", "forest", "glacier", "harbor",
            "island", "juniper", "kayak", "lantern", "meadow", "nebula", "orchard", "prairie",
            "quartz", "ridge", "summit", "timber", "uplink", "valley", "willow", "zephyr",
            "anchor", "breeze", "cedar", "delta", "echo", "fjord", "granite", "horizon"
        ]
        var state: UInt64 = 0x5A17_C0DE_1234_5678
        func nextWord() -> String {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let index = Int((state >> 32) % UInt64(vocabulary.count))
            return vocabulary[index]
        }

        let messages: [(senderKey: String, message: BitchatMessage)] = (0..<messageCount).map { i in
            let senderIndex = i % 100
            let peerID = PeerID(str: String(format: "%016x", senderIndex + 1))
            let wordCount = 10 + (i % 6)
            var words: [String] = []
            words.reserveCapacity(wordCount)
            for _ in 0..<wordCount {
                words.append(nextWord())
            }
            let content = words.joined(separator: " ") + " #\(i)"
            let msg = BitchatMessage(
                id: "spam-perf-\(i)",
                sender: "peer-\(senderIndex)",
                content: content,
                timestamp: baseNow.addingTimeInterval(Double(i)),
                isRelay: false,
                senderPeerID: peerID
            )
            return ("mesh:\(senderIndex)", msg)
        }
        var samples: [TimeInterval] = []

        measure {
            let filter = SpamFilter(clock: { baseNow.addingTimeInterval(Double(messageCount + 10)) })
            var allowed = 0
            let start = Date()
            for item in messages {
                if !filter.shouldHide(item.message, senderKey: item.senderKey) {
                    allowed += 1
                }
            }
            samples.append(Date().timeIntervalSince(start))
            XCTAssertEqual(allowed, messageCount)
        }

        reportThroughput("spamFilter.steadyStateIntake", samples: samples, operations: messageCount, unit: "messages")
    }
}
