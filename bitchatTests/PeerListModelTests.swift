//
// PeerListModelTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Combine
import Foundation
import Observation
import os
import Testing
@testable import bitchat

@MainActor
struct PeerListModelTests {

    /// A refresh trigger that leaves the rows as they were must not trigger
    /// SwiftUI `@Observable` invalidations on any tracked property.
    @Test func refreshThatChangesNothingDoesNotRepublish() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let viewModel = makeViewModel()
            let model = PeerListModel(
                chatViewModel: viewModel,
                conversations: viewModel.conversations,
                locationChannelsModel: LocationChannelsModel(manager: makeLocationManager())
            )
            await drainMainQueue()

            let changes = ObservationCounter()
            withObservationTracking {
                _ = model.meshRows
                _ = model.geohashPeople
                _ = model.groupRows
                _ = model.recentChatRows
                _ = model.inboxRows
                _ = model.reachableMeshPeerCount
                _ = model.connectedMeshPeerCount
                _ = model.visibleGeohashPeerCount
            } onChange: {
                changes.increment()
            }
            let roster = viewModel.allPeers
            for _ in 0..<5 {
                NotificationCenter.default.post(name: .peerStatusUpdated, object: nil)
                // Every mesh snapshot republishes the roster, usually unchanged.
                viewModel.allPeers = roster
            }
            await drainMainQueue()

            #expect(changes.value == 0)
        }
    }

    /// Under `@Observable`, updating direct-message inbox rows must NOT
    /// invalidate views that only observe mesh peer counts or mesh rows.
    @Test func inboxUpdateDoesNotInvalidateMeshObservation() async {
        await SharedStateTestGate.shared.withExclusiveAccess {
            let viewModel = makeViewModel()
            let model = PeerListModel(
                chatViewModel: viewModel,
                conversations: viewModel.conversations,
                locationChannelsModel: LocationChannelsModel(manager: makeLocationManager())
            )
            await drainMainQueue()

            let meshInvalidations = ObservationCounter()
            let inboxInvalidations = ObservationCounter()
            withObservationTracking {
                _ = model.meshRows
                _ = model.connectedMeshPeerCount
                _ = model.reachableMeshPeerCount
            } onChange: {
                meshInvalidations.increment()
            }
            withObservationTracking {
                _ = model.inboxRows
            } onChange: {
                inboxInvalidations.increment()
            }

            let peerID = PeerID(str: "00000000000000f4")
            viewModel.conversations.append(
                BitchatMessage(
                    id: "obs-dm-1",
                    sender: "alice",
                    content: "hello",
                    timestamp: Date(timeIntervalSince1970: 1_700_000_000),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: peerID
                ),
                to: .directPeer(peerID)
            )
            await drainMainQueue()

            #expect(inboxInvalidations.value == 1)
            #expect(meshInvalidations.value == 0)
        }
    }

    /// `BitchatPeer.==` compares only peer IDs, so a roster in which someone
    /// changed name, connection or favorite compares equal to the previous
    /// one. Their row must still be rebuilt from it.
    @Test func rosterChangeWithTheSameIDsUpdatesTheRow() async throws {
        let transport = MockTransport()
        let viewModel = makeViewModel(transport: transport)
        let model = PeerListModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            locationChannelsModel: LocationChannelsModel(manager: makeLocationManager())
        )
        let peerID = PeerID(str: "00000000000000c7")
        let noiseKey = Data(repeating: 0xC7, count: 32)
        func snapshots(nickname: String) -> [TransportPeerSnapshot] {
            [TransportPeerSnapshot(
                peerID: peerID,
                nickname: nickname,
                isConnected: true,
                noisePublicKey: noiseKey,
                lastSeen: Date()
            )]
        }

        // Through the transport rather than assigning `viewModel.allPeers`:
        // anything else that rebuilds the roster (a favorites change from a
        // parallel test) then yields these same peers.
        transport.updatePeerSnapshots(snapshots(nickname: "alice"))
        let listed = await TestHelpers.waitUntil({
            model.meshRows.contains { $0.peerID == peerID && $0.displayName == "alice" }
        }, timeout: TestConstants.settleTimeout)
        try #require(listed)

        // Same peer, same place in the roster, new name.
        transport.updatePeerSnapshots(snapshots(nickname: "alicia"))
        let renamed = await TestHelpers.waitUntil({
            model.meshRows.contains { $0.peerID == peerID && $0.displayName == "alicia" }
        }, timeout: TestConstants.settleTimeout)
        #expect(renamed)
    }

    /// A mesh row's Nostr route also comes from verified group bindings, so a
    /// group change must rebuild the mesh rows too.
    @Test func groupBindingRefreshesOfflineMeshRow() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let transport = MockTransport()
            let keychain = MockKeychain()
            let (storage, locationManager) = makeIsolatedStorageAndLocationManager()
            let viewModel = ChatViewModel(
                keychain: keychain,
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                identityManager: SecureIdentityStateManager(keychain),
                transport: transport,
                locationManager: locationManager,
                userDefaults: storage,
                panicMediaWipe: {}
            )
            let noiseKey = TestHelpers.generateRandomData(length: 32)
            let signingKey = TestHelpers.generateRandomData(length: 32)
            let fingerprint = noiseKey.sha256Fingerprint()
            let peerID = PeerID(str: String(fingerprint.prefix(16)))
            viewModel.identityManager.upsertCryptographicIdentity(
                fingerprint: fingerprint,
                noisePublicKey: noiseKey,
                signingPublicKey: signingKey,
                claimedNickname: "bob"
            )
            let member = GroupMember(fingerprint: fingerprint, signingKey: signingKey, nickname: "bob")
            let group = try #require(viewModel.groupStore.createGroup(named: "crew", creator: member))
            let model = PeerListModel(
                chatViewModel: viewModel,
                conversations: viewModel.conversations,
                locationChannelsModel: LocationChannelsModel(manager: locationManager),
                favoritesProvider: { [:] }
            )
            transport.updatePeerSnapshots([TransportPeerSnapshot(
                peerID: peerID,
                nickname: "bob",
                isConnected: true,
                noisePublicKey: noiseKey,
                lastSeen: Date()
            )])
            let listed = await TestHelpers.waitUntil({
                model.meshRows.contains { $0.peerID == peerID }
            }, timeout: TestConstants.settleTimeout)
            try #require(listed)
            let before = try #require(model.meshRows.first { $0.peerID == peerID })
            #expect(!before.isNostrAvailable)

            let nostr = try NostrIdentity.generate()
            #expect(viewModel.groupStore.recordVerifiedMemberNostrPubkey(
                groupID: group.groupID,
                memberFingerprint: fingerprint,
                signingKey: signingKey,
                nostrPubkeyHex: nostr.publicKeyHex
            ))
            await drainMainQueue()

            let after = try #require(model.meshRows.first { $0.peerID == peerID })
            #expect(after.isNostrAvailable)
        }
    }

    /// Places rows show counts for geohashes other than the active one, so a
    /// join there must invalidate `participantCount(for:)` too.
    @Test func sampledGeohashJoinInvalidatesParticipantCount() async {
        let viewModel = makeViewModel()
        let model = PeerListModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            locationChannelsModel: LocationChannelsModel(manager: makeLocationManager())
        )
        await drainMainQueue()

        let invalidations = ObservationCounter()
        withObservationTracking {
            _ = model.participantCount(for: "u4pru")
        } onChange: {
            invalidations.increment()
        }

        let joined = viewModel.participantTracker.recordParticipant(
            pubkeyHex: String(repeating: "ab", count: 32),
            geohash: "u4pru"
        )
        await viewModel.participantTracker.pendingRefreshTask?.value
        await TestHelpers.waitForMainQueueTurn()

        #expect(joined)
        #expect(model.participantCount(for: "u4pru") == 1)
        #expect(invalidations.value == 1)
    }

    /// Someone in the location roster gets no extra chat row for their
    /// location thread there, but their account thread is a different
    /// conversation and keeps its row.
    @Test func rosterPersonHidesOnlyTheirLocationThreadRow() async {
        // Gate access to shared singletons configured by `makeViewModel()` and
        // touched when switching location channels (`NostrRelayManager.shared`,
        // `LocalWebOfTrustService.shared`, `NostrFollowsStore.shared`) so parallel
        // exclusive-access tests cannot race or starve main-queue delivery.
        await SharedStateTestGate.shared.withExclusiveAccess {
            let viewModel = makeViewModel()
            let locationModel = LocationChannelsModel(manager: viewModel.locationManager)
            let model = PeerListModel(
                chatViewModel: viewModel,
                conversations: viewModel.conversations,
                locationChannelsModel: locationModel
            )
            let pubkey = String(repeating: "ab", count: 32)
            let accountThread = PeerID(nostr_: pubkey)
            let locationThread = PeerID(nostr_: pubkey, geohash: "u4pruy")
            let channel = ChannelID.location(GeohashChannel(level: .city, geohash: "u4pruy"))
            viewModel.locationManager.select(channel)
            #expect(await TestHelpers.waitUntil { locationModel.selectedChannel == channel })
            await drainMainQueue()
            for thread in [accountThread, locationThread] {
                viewModel.registerNostrKeyMapping(pubkey, for: thread)
                viewModel.conversations.append(
                    BitchatMessage(
                        id: "dm-\(thread.id)", sender: "alice", content: "hello", timestamp: Date(),
                        isRelay: false, isPrivate: true, senderPeerID: thread
                    ),
                    to: .directPeer(thread)
                )
            }

            await drainMainQueue()
            viewModel.participantTracker.setActiveGeohash("u4pruy")
            _ = viewModel.participantTracker.recordParticipant(pubkeyHex: pubkey)
            model.refreshNow()

            // The roster also lists my own location identity.
            #expect(model.geohashPeople.map(\.id).contains(pubkey))
            let rowPeerIDs = model.recentChatRows.map(\.peerID)
            #expect(rowPeerIDs.contains(accountThread))
            #expect(!rowPeerIDs.contains(locationThread))
        }
    }

    @Test func inboxPreviewsFormatMediaAndReactionsCleanly() async throws {
        let viewModel = makeViewModel()
        let model = PeerListModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            locationChannelsModel: LocationChannelsModel(manager: makeLocationManager())
        )

        let peerID = PeerID(str: "00000000000000a1")
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        // DM with a voice note should display "Voice message", never the raw filename.
        viewModel.conversations.append(
            BitchatMessage(
                id: "dm-voice-1",
                sender: "Lulose",
                content: "[voice] 0D84B302-F93A-45D5-986A-CE9196C.m4a",
                timestamp: baseDate,
                isRelay: false,
                isPrivate: true,
                senderPeerID: peerID
            ),
            to: .directPeer(peerID)
        )
        let hasVoiceRow = await TestHelpers.waitUntil({
            model.inboxRows.first(where: { $0.peerID == peerID })?.subtitle == "Voice message"
        }, timeout: TestConstants.settleTimeout)
        #expect(hasVoiceRow)

        // Searching by raw UUID must not match; searching by "voice" must match cleanly.
        #expect(model.filteredInboxRows(matching: "0D84B302").isEmpty)
        let voiceSearch = model.filteredInboxRows(matching: "voice")
        #expect(voiceSearch.first(where: { $0.peerID == peerID })?.subtitle == "Voice message")

        // DM ending with a reaction shows "Reacted ❤️"; toggling it off falls back to "Voice message".
        viewModel.conversations.append(
            BitchatMessage(
                id: "dm-react-1",
                sender: "Lulose",
                content: "[react:dm-voice:❤️]",
                timestamp: baseDate.addingTimeInterval(5),
                isRelay: false,
                isPrivate: true,
                senderPeerID: peerID
            ),
            to: .directPeer(peerID)
        )
        let hasReactRow = await TestHelpers.waitUntil({
            model.inboxRows.first(where: { $0.peerID == peerID })?.subtitle == "Reacted ❤️"
        }, timeout: TestConstants.settleTimeout)
        #expect(hasReactRow)
        #expect(model.filteredInboxRows(matching: "react:").isEmpty)

        viewModel.conversations.append(
            BitchatMessage(
                id: "dm-react-2",
                sender: "Lulose",
                content: "[react:dm-voice:❤️]",
                timestamp: baseDate.addingTimeInterval(6),
                isRelay: false,
                isPrivate: true,
                senderPeerID: peerID
            ),
            to: .directPeer(peerID)
        )
        let fellBackToVoice = await TestHelpers.waitUntil({
            model.inboxRows.first(where: { $0.peerID == peerID })?.subtitle == "Voice message"
        }, timeout: TestConstants.settleTimeout)
        #expect(fellBackToVoice)
    }

    @Test func inboxSearchFindsReceivedFileByName() async throws {
        let viewModel = makeViewModel()
        let model = PeerListModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            locationChannelsModel: LocationChannelsModel(manager: makeLocationManager())
        )

        let peerID = PeerID(str: "00000000000000a2")
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        for (index, content) in [
            "[file] 6F9619FF-8B86-4011-B42D-00C04FC964FF_porch.pdf",
            "sent you the plans"
        ].enumerated() {
            viewModel.conversations.append(
                BitchatMessage(
                    id: "dm-file-\(index)",
                    sender: "Lulose",
                    content: content,
                    timestamp: baseDate.addingTimeInterval(Double(index)),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: peerID
                ),
                to: .directPeer(peerID)
            )
        }
        let hasTextRow = await TestHelpers.waitUntil({
            model.inboxRows.first(where: { $0.peerID == peerID })?.subtitle == "sent you the plans"
        }, timeout: TestConstants.settleTimeout)
        try #require(hasTextRow)

        // The row shows the matching message as "File", found by the file name.
        let fileSearch = model.filteredInboxRows(matching: "porch")
        #expect(fileSearch.first(where: { $0.peerID == peerID })?.subtitle == "File")
        #expect(model.filteredInboxRows(matching: "6F9619FF").isEmpty)
    }

    @Test func groupInboxPreviewFormatsSenderReactionAndMedia() async throws {
        let viewModel = makeViewModel()
        let model = PeerListModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            locationChannelsModel: LocationChannelsModel(manager: makeLocationManager())
        )

        let creator = GroupMember(
            fingerprint: String(repeating: "a", count: 64),
            signingKey: Data(repeating: 0x22, count: 32),
            nickname: "jack"
        )
        let group = try #require(viewModel.groupStore.createGroup(named: "kooks", creator: creator))
        let groupPeerID = group.peerID
        let senderPeerID = PeerID(str: "00000000000000b2")
        let baseDate = Date(timeIntervalSince1970: 1_700_000_100)

        viewModel.conversations.append(
            BitchatMessage(
                id: "7831339C-group-msg",
                sender: "jack",
                content: "[image] ABCDEF12-3456.jpg",
                timestamp: baseDate,
                isRelay: false,
                isPrivate: true,
                senderPeerID: senderPeerID
            ),
            to: .directPeer(groupPeerID)
        )
        let hasPhotoPreview = await TestHelpers.waitUntil({
            model.inboxRows.first(where: { $0.peerID == groupPeerID })?.subtitle == "jack: Photo"
        }, timeout: TestConstants.settleTimeout)
        #expect(hasPhotoPreview)

        viewModel.conversations.append(
            BitchatMessage(
                id: "group-react-1",
                sender: "jack",
                content: "[react:7831339C:❤️]",
                timestamp: baseDate.addingTimeInterval(5),
                isRelay: false,
                isPrivate: true,
                senderPeerID: senderPeerID
            ),
            to: .directPeer(groupPeerID)
        )
        let hasReactionPreview = await TestHelpers.waitUntil({
            model.inboxRows.first(where: { $0.peerID == groupPeerID })?.subtitle == "jack reacted ❤️"
        }, timeout: TestConstants.settleTimeout)
        #expect(hasReactionPreview)
    }

    @Test func groupInviteCandidatesInboxRowsSearchMutePinAndDelete() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let transport = MockTransport()
            let keychain = MockKeychain()
            let (storage, locationManager) = makeIsolatedStorageAndLocationManager()
            let viewModel = ChatViewModel(
                keychain: keychain,
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                identityManager: SecureIdentityStateManager(keychain),
                transport: transport,
                locationManager: locationManager,
                userDefaults: storage,
                panicMediaWipe: {}
            )
            let now = Date()

            // Peer 1: mutual favorite with pinned signing key + valid Nostr key.
            let favNoiseKey = TestHelpers.generateRandomData(length: 32)
            let favSigningKey = TestHelpers.generateRandomData(length: 32)
            let favNostr = try NostrIdentity.generate()
            let favFP = favNoiseKey.sha256Fingerprint()
            let favPeerID = PeerID(hexData: favNoiseKey)
            viewModel.identityManager.upsertCryptographicIdentity(
                fingerprint: favFP,
                noisePublicKey: favNoiseKey,
                signingPublicKey: favSigningKey,
                claimedNickname: "FavAlice"
            )
            let favRel = FavoritesPersistenceService.FavoriteRelationship(
                peerNoisePublicKey: favNoiseKey,
                peerNostrPublicKey: favNostr.npub,
                peerNickname: "FavAlice",
                isFavorite: true,
                theyFavoritedUs: true,
                favoritedAt: now,
                lastUpdated: now
            )

            // Peer 2: learned Nostr route contact with pinned signing key.
            let routeNoiseKey = TestHelpers.generateRandomData(length: 32)
            let routeSigningKey = TestHelpers.generateRandomData(length: 32)
            let routeNostr = try NostrIdentity.generate()
            let routeFP = routeNoiseKey.sha256Fingerprint()
            let routePeerID = PeerID(hexData: routeNoiseKey)
            viewModel.identityManager.upsertCryptographicIdentity(
                fingerprint: routeFP,
                noisePublicKey: routeNoiseKey,
                signingPublicKey: routeSigningKey,
                claimedNickname: "RouteBob"
            )
            viewModel.nostrPeerRouteStore.upsert(
                noisePublicKey: routeNoiseKey,
                nostrPubkey: routeNostr.publicKeyHex,
                nickname: "RouteBob"
            )

            // Append a direct message so filteredInboxRows exercises full message-content search.
            _ = viewModel.conversations.append(
                BitchatMessage(
                    id: "inbox-search-1",
                    sender: "FavAlice",
                    content: "Meet at lighthouse pier",
                    timestamp: now,
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: favPeerID
                ),
                to: .directPeer(favPeerID)
            )

            let model = PeerListModel(
                chatViewModel: viewModel,
                conversations: viewModel.conversations,
                favoritesProvider: { [favNoiseKey: favRel] }
            )
            await drainMainQueue()

            // 1. groupInviteCandidates returns both contacts and respects excludingFingerprints.
            let candidates = model.groupInviteCandidates()
            #expect(candidates.contains(where: { $0.fingerprint == favFP && $0.isNostrReachable }))
            #expect(candidates.contains(where: { $0.fingerprint == routeFP && $0.isNostrReachable }))
            let excluded = model.groupInviteCandidates(excludingFingerprints: [favFP])
            #expect(!excluded.contains(where: { $0.fingerprint == favFP }))
            #expect(excluded.contains(where: { $0.fingerprint == routeFP }))

            // 2. Inbox rows contain both mutual favorite and learned Nostr route with expected reachability.
            let favRow = try #require(model.inboxRows.first(where: { $0.pinKey == favFP }))
            #expect(favRow.isFavorite)
            #expect(favRow.reachability == .nostr)
            let routeRow = try #require(model.inboxRows.first(where: { $0.pinKey == routeFP }))
            #expect(!routeRow.isFavorite)
            #expect(routeRow.reachability == .nostr)

            // 3. filteredInboxRows matches by message body snippet (triggers ensureDirectIndexes).
            let searchHits = model.filteredInboxRows(matching: "lighthouse")
            #expect(searchHits.contains(where: { $0.pinKey == favFP }))
            #expect(!searchHits.contains(where: { $0.pinKey == routeFP }))

            // 4. togglePin, toggleMute (mute + unmute), toggleUnread, and deleteInboxChat work cleanly.
            model.togglePin(for: favRow)
            defer { InboxPinnedChats.unpin(favRow.pinKey) }
            #expect(InboxPinnedChats.isPinned(favRow.pinKey))
            model.togglePin(for: favRow)
            #expect(!InboxPinnedChats.isPinned(favRow.pinKey))

            model.toggleMute(for: favRow)
            defer { InboxMutedChats.unmute(favRow.pinKey) }
            #expect(InboxMutedChats.isMuted(favRow.pinKey))
            let mutedRow = try #require(model.inboxRows.first(where: { $0.pinKey == favFP }))
            model.toggleMute(for: mutedRow)
            #expect(!InboxMutedChats.isMuted(favRow.pinKey))

            model.toggleUnread(for: routeRow)
            model.deleteInboxChat(routeRow)
            #expect(viewModel.conversations.conversationsByID[.directPeer(routePeerID)] == nil)
            #expect(viewModel.nostrPeerRouteStore.route(forFingerprint: routeFP) == nil)
            #expect(!model.inboxRows.contains(where: { $0.pinKey == routeFP }))
            #expect(!model.groupInviteCandidates().contains(where: { $0.fingerprint == routeFP }))
        }
    }

    /// The contact sheet mutes through `ChatViewModel`, not through this
    /// model, so the inbox row has to follow `InboxMutedChats` by itself.
    @Test func contactSheetMuteUpdatesInboxRow() async {
        await SharedStateTestGate.shared.withSharedAccess {
            let transport = MockTransport()
            let viewModel = makeViewModel(transport: transport)
            let peerID = PeerID(str: "00000000000000b1")
            let fingerprint = TestHelpers.generateRandomData(length: 32).sha256Fingerprint()
            transport.peerFingerprints[peerID] = fingerprint
            defer { InboxMutedChats.unmute(fingerprint) }
            _ = viewModel.conversations.append(
                BitchatMessage(
                    id: "mute-sheet-1",
                    sender: "Carol",
                    content: "hi",
                    timestamp: Date(),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: peerID
                ),
                to: .directPeer(peerID)
            )
            let model = PeerListModel(
                chatViewModel: viewModel,
                conversations: viewModel.conversations,
                locationChannelsModel: LocationChannelsModel(manager: makeLocationManager())
            )
            let hasRow = await TestHelpers.waitUntil({
                model.inboxRows.first(where: { $0.peerID == peerID })?.pinKey == fingerprint
            }, timeout: TestConstants.settleTimeout)
            #expect(hasRow)
            // Let refreshes queued by the setup run first, so only the mute
            // itself can update the row below.
            await drainMainQueue()

            viewModel.toggleConversationMute(for: peerID)
            await drainMainQueue()

            #expect(model.inboxRows.first(where: { $0.peerID == peerID })?.isMuted == true)
        }
    }

    /// A chat from an absent sender is keyed by the 64-hex Noise key, and
    /// `getFingerprint` returns nil for it. The row and the contact sheet
    /// must still agree on mute, and a mute set on the row must still hold
    /// when the contact is back on the mesh under its short ID.
    @Test func noiseKeyChatMuteAgreesAcrossInboxAndContactSheet() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let transport = MockTransport()
            let viewModel = makeViewModel(transport: transport)
            let noiseKey = TestHelpers.generateRandomData(length: 32)
            let peerID = PeerID(hexData: noiseKey)
            let fingerprint = noiseKey.sha256Fingerprint()
            defer {
                InboxMutedChats.unmute(peerID.id)
                InboxMutedChats.unmute(fingerprint)
            }
            _ = viewModel.conversations.append(
                BitchatMessage(
                    id: "mute-noise-key-1",
                    sender: "Dave",
                    content: "courier hello",
                    timestamp: Date(),
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: peerID
                ),
                to: .directPeer(peerID)
            )
            let model = PeerListModel(
                chatViewModel: viewModel,
                conversations: viewModel.conversations,
                locationChannelsModel: LocationChannelsModel(manager: makeLocationManager())
            )
            let hasRow = await TestHelpers.waitUntil({
                model.inboxRows.contains(where: { $0.peerID == peerID })
            }, timeout: TestConstants.settleTimeout)
            #expect(hasRow)
            #expect(viewModel.getFingerprint(for: peerID) == nil)

            // Muted from the contact sheet: the row shows it.
            viewModel.toggleConversationMute(for: peerID)
            model.refreshNow()
            let sheetMutedRow = try #require(model.inboxRows.first(where: { $0.peerID == peerID }))
            #expect(sheetMutedRow.isMuted)
            model.toggleMute(for: sheetMutedRow)
            #expect(!viewModel.isConversationMuted(for: peerID))

            // Muted from the row: it holds under the short mesh ID, and an
            // unmute there leaves no key that mutes the 64-hex chat again.
            model.refreshNow()
            let unmutedRow = try #require(model.inboxRows.first(where: { $0.peerID == peerID }))
            #expect(!unmutedRow.isMuted)
            model.toggleMute(for: unmutedRow)
            #expect(!InboxMutedChats.isMuted(peerID.id))
            let shortID = peerID.toShort()
            transport.peerFingerprints[shortID] = fingerprint
            #expect(viewModel.isConversationMuted(for: shortID))
            viewModel.toggleConversationMute(for: shortID)
            #expect(!viewModel.isConversationMuted(for: shortID))
            #expect(!viewModel.isConversationMuted(for: peerID))
        }
    }

    /// Unread BLE DM badges survive when the peer disconnects (and UnifiedPeerService
    /// switches their row to the 64-hex Noise key), and unread Nostr DMs keyed by
    /// `PeerID(nostr_: pubkeyHex)` match a favorited peer's Bech32 `npub1...`.
    @Test func unreadBadgePersistsAcrossBLEDisconnectAndMatchesBech32FavoriteNpub() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let transport = MockTransport()
            let viewModel = makeViewModel(transport: transport)
            let noiseKey = TestHelpers.generateRandomData(length: 32)
            let shortID = PeerID(publicKey: noiseKey)
            let stableID = PeerID(hexData: noiseKey)
            let bobNostr = try NostrIdentity.generate()

            FavoritesPersistenceService.shared.establishMutualFavorite(
                peerNoisePublicKey: noiseKey,
                peerNostrPublicKey: bobNostr.npub,
                peerNickname: "bob"
            )
            defer {
                FavoritesPersistenceService.shared.updatePeerFavoritedUs(
                    peerNoisePublicKey: noiseKey,
                    favorited: false
                )
                FavoritesPersistenceService.shared.removeFavorite(peerNoisePublicKey: noiseKey)
            }

            let model = PeerListModel(
                chatViewModel: viewModel,
                conversations: viewModel.conversations,
                locationChannelsModel: LocationChannelsModel(manager: makeLocationManager())
            )

            // 1. Peer connects on BLE and sends a DM while we're not viewing their chat.
            transport.connectedPeers.insert(shortID)
            transport.reachablePeers.insert(shortID)
            transport.peerNicknames[shortID] = "bob"
            transport.updatePeerSnapshots([TransportPeerSnapshot(
                peerID: shortID,
                nickname: "bob",
                isConnected: true,
                noisePublicKey: noiseKey,
                lastSeen: Date()
            )])

            let connectedReady = await TestHelpers.waitUntil({
                model.meshRows.contains { $0.peerID == shortID }
                    && model.inboxRows.contains { $0.peerID == shortID }
            }, timeout: TestConstants.settleTimeout)
            try #require(connectedReady)

            viewModel.handlePrivateMessage(
                BitchatMessage(
                    id: "ble-unread-before-disconnect",
                    sender: "bob",
                    content: "catch me before I walk away",
                    timestamp: Date(),
                    isRelay: false,
                    isPrivate: true,
                    recipientNickname: viewModel.nickname,
                    senderPeerID: shortID
                )
            )

            let connectedUnread = await TestHelpers.waitUntil({
                model.meshRows.first(where: { $0.peerID == shortID })?.hasUnread == true
                    && model.inboxRows.first(where: { $0.peerID == shortID })?.hasUnread == true
            }, timeout: TestConstants.settleTimeout)
            try #require(connectedUnread)

            // 2. Peer leaves Bluetooth range; UnifiedPeerService now represents them as 64-hex.
            transport.connectedPeers.remove(shortID)
            transport.reachablePeers.remove(shortID)
            transport.updatePeerSnapshots([])

            let offlineRowReady = await TestHelpers.waitUntil({
                viewModel.unifiedPeerService.getPeer(by: stableID) != nil
                    && model.meshRows.contains { $0.peerID == stableID }
                    && model.inboxRows.contains { $0.peerID == stableID }
            }, timeout: TestConstants.settleTimeout)
            try #require(offlineRowReady)

            #expect(viewModel.hasUnreadMessages(for: stableID))
            #expect(model.meshRows.first(where: { $0.peerID == stableID })?.hasUnread == true)
            #expect(model.inboxRows.first(where: { $0.peerID == stableID })?.hasUnread == true)

            // 3. Clear the BLE unread flag and mark a Nostr DM keyed by `PeerID(nostr_: hex)` unread.
            //    The favorited peer's Bech32 `npub1...` must decode to match it.
            let nostrDMKey = PeerID(nostr_: bobNostr.publicKeyHex)
            viewModel.markPrivateChatRead(shortID)
            _ = viewModel.conversations.append(
                BitchatMessage(
                    id: "nostr-unread-npub",
                    sender: "bob",
                    content: "over nostr",
                    timestamp: Date(),
                    isRelay: false,
                    isPrivate: true,
                    recipientNickname: viewModel.nickname,
                    senderPeerID: nostrDMKey
                ),
                to: .directPeer(nostrDMKey)
            )
            viewModel.markPrivateChatUnread(nostrDMKey)
            model.refreshNow()

            #expect(viewModel.hasUnreadMessages(for: stableID))
            #expect(model.meshRows.first(where: { $0.peerID == stableID })?.hasUnread == true)
            #expect(model.inboxRows.first(where: { $0.peerID == stableID })?.hasUnread == true)

            // 4. Account-DM nostr_<16hex> (no geohash) resolves bound contact unread on short/stable IDs,
            //    while a location-scoped GeoDM stays isolated.
            let geoIdentity = try NostrIdentity.generate()
            let geoDMKey = PeerID(nostr_: geoIdentity.publicKeyHex)
            viewModel.registerNostrKeyMapping(geoIdentity.publicKeyHex, for: geoDMKey)
            viewModel.registerGeoDMGeohash("u4pruy", for: geoDMKey)
            viewModel.markPrivateChatRead(nostrDMKey)
            viewModel.markPrivateChatUnread(shortID)

            viewModel.registerNostrKeyMapping(bobNostr.publicKeyHex, for: nostrDMKey)
            NostrPeerInteropStore.shared.recordMode(.standardNIP17Plaintext, forPubkeyHex: bobNostr.publicKeyHex)
            #expect(viewModel.hasUnreadMessages(for: nostrDMKey))
            #expect(!viewModel.hasUnreadMessages(for: geoDMKey))

            // 5. NostrPeerRouteStore-only contact (no favorite) queried by offline shortID matches 64-hex/nostr_.
            let routeKey = TestHelpers.generateRandomData(length: 32)
            let routeShortID = PeerID(publicKey: routeKey)
            let routeStableID = PeerID(hexData: routeKey)
            let routeNostr = try NostrIdentity.generate()
            let routeNostrDM = PeerID(nostr_: routeNostr.publicKeyHex)
            viewModel.nostrPeerRouteStore.upsert(
                noisePublicKey: routeKey,
                nostrPubkey: routeNostr.publicKeyHex,
                nickname: "route-only"
            )
            viewModel.markPrivateChatUnread(routeStableID)
            #expect(viewModel.hasUnreadMessages(for: routeShortID))
            viewModel.markPrivateChatRead(routeStableID)
            viewModel.markPrivateChatUnread(routeNostrDM)
            #expect(viewModel.hasUnreadMessages(for: routeShortID))
            #expect(viewModel.hasUnreadMessages(for: routeStableID))
            #expect(!viewModel.hasUnreadMessages(for: PeerID(str: "nostr_\(routeStableID.id)")))
            #expect(!viewModel.hasUnreadMessages(for: PeerID(str: "0x" + String(routeStableID.id.dropFirst(2)))))

            // 6. Tapping the badged Noise-key contact consolidates the authenticated
            //    account-DM nostr_<16hex> history into the contact row and clears the badge,
            //    while keeping location GeoDMs strictly isolated.
            let inviteKey = TestHelpers.generateRandomData(length: 32)
            let inviteStableID = PeerID(hexData: inviteKey)
            let inviteNostr = try NostrIdentity.generate()
            let inviteNostrDM = PeerID(nostr_: inviteNostr.publicKeyHex)
            defer {
                FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: inviteKey)
            }

            viewModel.registerNostrKeyMapping(inviteNostr.publicKeyHex, for: inviteNostrDM)
            _ = viewModel.conversations.append(
                BitchatMessage(
                    id: "pre-invite-nostr-dm",
                    sender: "carol",
                    content: "hello from nostr",
                    timestamp: Date().addingTimeInterval(-300),
                    isRelay: false,
                    isPrivate: true,
                    recipientNickname: viewModel.nickname,
                    senderPeerID: inviteNostrDM
                ),
                to: .directPeer(inviteNostrDM)
            )
            viewModel.markPrivateChatUnread(inviteNostrDM)
            viewModel.markPrivateChatUnread(geoDMKey)

            FavoritesPersistenceService.shared.establishMutualFavorite(
                peerNoisePublicKey: inviteKey,
                peerNostrPublicKey: inviteNostr.npub,
                peerNickname: "carol"
            )
            viewModel.nostrPeerRouteStore.upsert(
                noisePublicKey: inviteKey,
                nostrPubkey: inviteNostr.npub,
                nickname: "carol"
            )
            viewModel.unifiedPeerService.refreshPeers()
            model.refreshNow()

            #expect(viewModel.hasUnreadMessages(for: inviteStableID))
            #expect(model.inboxRows.first(where: { $0.peerID == inviteStableID })?.hasUnread == true)

            viewModel.startPrivateChat(with: inviteStableID)
            model.refreshNow()

            #expect(viewModel.privateMessages(for: inviteStableID).map(\.id) == ["pre-invite-nostr-dm"])
            #expect(viewModel.privateMessages(for: inviteStableID).first?.senderPeerID == inviteStableID)
            #expect(viewModel.privateMessages(for: inviteNostrDM).isEmpty)
            #expect(!viewModel.unreadPrivateMessages.contains(inviteNostrDM))
            #expect(!viewModel.hasUnreadMessages(for: inviteStableID))
            #expect(model.inboxRows.first(where: { $0.peerID == inviteStableID })?.hasUnread == false)
            #expect(viewModel.unreadPrivateMessages.contains(geoDMKey))
        }
    }

    @Test func ephemeralChatsRedactInboxPreviewsAndSearchSnippets() async throws {
        let transport = MockTransport()
        let viewModel = makeViewModel(transport: transport)
        let now = Date()

        // 1. Ephemeral 1:1 favorite whose timer lives on its 64-hex Noise key while
        //    its connected mesh peer uses its 16-hex short ID.
        let ephNoiseKey = TestHelpers.generateRandomData(length: 32)
        let ephSigningKey = TestHelpers.generateRandomData(length: 32)
        let ephNostr = try NostrIdentity.generate()
        let ephFP = ephNoiseKey.sha256Fingerprint()
        let ephStableID = PeerID(hexData: ephNoiseKey)
        let ephShortID = ephStableID.toShort()
        viewModel.identityManager.upsertCryptographicIdentity(
            fingerprint: ephFP,
            noisePublicKey: ephNoiseKey,
            signingPublicKey: ephSigningKey,
            claimedNickname: "SecretAlice"
        )
        let ephRel = FavoritesPersistenceService.FavoriteRelationship(
            peerNoisePublicKey: ephNoiseKey,
            peerNostrPublicKey: ephNostr.npub,
            peerNickname: "SecretAlice",
            isFavorite: true,
            theyFavoritedUs: true,
            favoritedAt: now,
            lastUpdated: now
        )
        viewModel.setDisappearingTimer(.ephemeral, for: ephStableID)
        transport.updatePeerSnapshots([
            TransportPeerSnapshot(
                peerID: ephShortID,
                nickname: "SecretAlice",
                isConnected: true,
                noisePublicKey: ephNoiseKey,
                lastSeen: now
            )
        ])
        _ = viewModel.conversations.append(
            BitchatMessage(
                id: "eph-dm-1",
                sender: "SecretAlice",
                content: "nuclear launch code alpha",
                timestamp: now,
                isRelay: false,
                isPrivate: true,
                senderPeerID: ephShortID
            ),
            to: .directPeer(ephShortID)
        )

        // 2. Ephemeral private group.
        let creator = GroupMember(
            fingerprint: viewModel.myNoiseFingerprint(),
            signingKey: Data(repeating: 0x22, count: 32),
            nickname: viewModel.nickname
        )
        let group = try #require(viewModel.groupStore.createGroup(named: "OpsCrew", creator: creator))
        viewModel.setDisappearingTimer(.ephemeral, for: group.peerID)
        _ = viewModel.conversations.append(
            BitchatMessage(
                id: "eph-grp-1",
                sender: "jack",
                content: "rendezvous at safehouse",
                timestamp: now.addingTimeInterval(1),
                isRelay: false,
                isPrivate: true,
                senderPeerID: PeerID(str: "2222222222222222")
            ),
            to: .directPeer(group.peerID)
        )

        // 3. Ephemeral Geo-DM.
        let geoPeerID = PeerID(nostr_: String(repeating: "a", count: 64))
        viewModel.setDisappearingTimer(.ephemeral, for: geoPeerID)
        _ = viewModel.conversations.append(
            BitchatMessage(
                id: "eph-geo-1",
                sender: "GeoAnon",
                content: "underground tunnel map",
                timestamp: now.addingTimeInterval(2),
                isRelay: false,
                isPrivate: true,
                senderPeerID: geoPeerID
            ),
            to: .directPeer(geoPeerID)
        )

        // 4. Normal persisted DM (control: preview + search snippet stay visible).
        let normalPeerID = PeerID(str: "9999999999999999")
        _ = viewModel.conversations.append(
            BitchatMessage(
                id: "normal-dm-1",
                sender: "Bob",
                content: "bring coffee tomorrow",
                timestamp: now.addingTimeInterval(3),
                isRelay: false,
                isPrivate: true,
                senderPeerID: normalPeerID
            ),
            to: .directPeer(normalPeerID)
        )

        let model = PeerListModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            favoritesProvider: { [ephNoiseKey: ephRel] }
        )
        let settled = await TestHelpers.waitUntil({
            model.inboxRows.contains(where: { $0.pinKey == ephFP && $0.peerID == ephShortID })
                && model.inboxRows.contains(where: { $0.peerID == group.peerID })
                && model.inboxRows.contains(where: { $0.peerID == geoPeerID })
                && model.inboxRows.contains(where: { $0.peerID == normalPeerID })
        }, timeout: TestConstants.settleTimeout)
        #expect(settled)

        let expectedPlaceholder = DisappearingTimer.ephemeral.shortLabel
        let ephDMRow = try #require(model.inboxRows.first(where: { $0.pinKey == ephFP }))
        #expect(ephDMRow.peerID == ephShortID)
        #expect(ephDMRow.disappearingTimer == .ephemeral)
        #expect(ephDMRow.subtitle == expectedPlaceholder)

        let ephGroupRow = try #require(model.inboxRows.first(where: { $0.peerID == group.peerID }))
        #expect(ephGroupRow.disappearingTimer == .ephemeral)
        #expect(ephGroupRow.subtitle == expectedPlaceholder)

        let ephGeoRow = try #require(model.inboxRows.first(where: { $0.peerID == geoPeerID }))
        #expect(ephGeoRow.disappearingTimer == .ephemeral)
        #expect(ephGeoRow.subtitle == expectedPlaceholder)

        let normalRow = try #require(model.inboxRows.first(where: { $0.peerID == normalPeerID }))
        #expect(normalRow.disappearingTimer == .off)
        #expect(normalRow.subtitle == "bring coffee tomorrow")

        // Search must never reveal RAM-only message text, while still matching names and persisted messages.
        #expect(model.filteredInboxRows(matching: "nuclear").isEmpty)
        #expect(model.filteredInboxRows(matching: "safehouse").isEmpty)
        #expect(model.filteredInboxRows(matching: "tunnel").isEmpty)
        #expect(model.filteredInboxRows(matching: "SecretAlice").contains(where: { $0.pinKey == ephFP }))
        #expect(model.filteredInboxRows(matching: "OpsCrew").contains(where: { $0.peerID == group.peerID }))
        #expect(model.filteredInboxRows(matching: "coffee").contains(where: { $0.peerID == normalPeerID }))
    }

    @Test func inboxPreviewsAndSearchFailClosedWhileTimersLoadAndRefreshOnSettle() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("peerlist-pending-timers-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keychain = MockKeychain()
        let fileURL = tempDir.appendingPathComponent("private-chats.sealed")
        let ephemeralPeer = PeerID(str: "1111111111111111")
        let normalPeer = PeerID(str: "2222222222222222")

        let writer = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true }
        )
        writer.setTimer(.ephemeral, for: ephemeralPeer)
        writer.save(from: ConversationStore(), nostrKeyMapping: [:], synchronous: true)

        // 1. Live messages arriving while cold-launch timer load is in flight must hide
        //    previews and search snippets until restoration settles.
        let readGate = DispatchSemaphore(value: 0)
        defer { readGate.signal() }
        let pauseFirst = OSAllocatedUnfairLock(initialState: true)
        let reader = EncryptedHistoryStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            persistenceEnabledProvider: { true },
            readData: { url in
                let shouldPause = pauseFirst.withLock { flag -> Bool in
                    guard flag else { return false }
                    flag = false
                    return true
                }
                if shouldPause {
                    readGate.wait()
                }
                return try Data(contentsOf: url)
            }
        )
        let (storage, locationManager) = makeIsolatedStorageAndLocationManager()
        let viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            transport: MockTransport(),
            locationManager: locationManager,
            userDefaults: storage,
            encryptedHistoryStore: reader,
            panicMediaWipe: {}
        )
        let now = Date()
        _ = viewModel.conversations.append(
            BitchatMessage(
                id: "pending-eph-1",
                sender: "SecretAlice",
                content: "secret launch phrase",
                timestamp: now,
                isRelay: false,
                isPrivate: true,
                senderPeerID: ephemeralPeer
            ),
            to: .directPeer(ephemeralPeer)
        )
        _ = viewModel.conversations.append(
            BitchatMessage(
                id: "pending-norm-1",
                sender: "Bob",
                content: "bring coffee tomorrow",
                timestamp: now.addingTimeInterval(1),
                isRelay: false,
                isPrivate: true,
                senderPeerID: normalPeer
            ),
            to: .directPeer(normalPeer)
        )

        let model = PeerListModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            locationChannelsModel: LocationChannelsModel(manager: locationManager),
            favoritesProvider: { [:] }
        )
        let populated = await TestHelpers.waitUntil({
            model.inboxRows.contains(where: { $0.peerID == ephemeralPeer })
                && model.inboxRows.contains(where: { $0.peerID == normalPeer })
        }, timeout: TestConstants.settleTimeout)
        #expect(populated)
        #expect(reader.hasPendingTimerLoad)

        let pendingEphRow = try #require(model.inboxRows.first(where: { $0.peerID == ephemeralPeer }))
        let pendingNormalRow = try #require(model.inboxRows.first(where: { $0.peerID == normalPeer }))
        #expect(!pendingEphRow.subtitle.contains("secret launch phrase"))
        #expect(!pendingNormalRow.subtitle.contains("bring coffee tomorrow"))
        #expect(pendingNormalRow.disappearingTimer == .off)
        #expect(model.filteredInboxRows(matching: "secret").isEmpty)
        #expect(model.filteredInboxRows(matching: "coffee").isEmpty)

        // Releasing the load restores the `.ephemeral` redaction and reveals the normal preview.
        readGate.signal()
        let settled = await TestHelpers.waitUntil({
            !reader.hasPendingTimerLoad
                && model.inboxRows.first(where: { $0.peerID == ephemeralPeer })?.disappearingTimer == .ephemeral
                && model.inboxRows.first(where: { $0.peerID == normalPeer })?.subtitle == "bring coffee tomorrow"
        }, timeout: TestConstants.settleTimeout)
        #expect(settled)

        let settledEphRow = try #require(model.inboxRows.first(where: { $0.peerID == ephemeralPeer }))
        #expect(settledEphRow.subtitle == DisappearingTimer.ephemeral.shortLabel)
        #expect(model.filteredInboxRows(matching: "secret").isEmpty)
        #expect(model.filteredInboxRows(matching: "coffee").contains(where: { $0.peerID == normalPeer }))

        // 2. Even when cold launch resolves `.empty` (no timers published), `$hasPendingTimerLoad`
        //    must still refresh the inbox so normal previews un-redact automatically.
        let emptyFileURL = tempDir.appendingPathComponent("empty.sealed")
        try Data().write(to: emptyFileURL)
        let emptyGate = DispatchSemaphore(value: 0)
        defer { emptyGate.signal() }
        let emptyReader = EncryptedHistoryStore(
            keychain: MockKeychain(),
            persistsToDisk: true,
            fileURL: emptyFileURL,
            persistenceEnabledProvider: { true },
            readData: { _ in
                emptyGate.wait()
                throw CocoaError(.fileReadNoSuchFile)
            }
        )
        let (emptyStorage, emptyLocationManager) = makeIsolatedStorageAndLocationManager()
        let emptyVM = ChatViewModel(
            keychain: MockKeychain(),
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(MockKeychain()),
            transport: MockTransport(),
            locationManager: emptyLocationManager,
            userDefaults: emptyStorage,
            encryptedHistoryStore: emptyReader,
            panicMediaWipe: {}
        )
        _ = emptyVM.conversations.append(
            BitchatMessage(
                id: "empty-norm-1",
                sender: "Carol",
                content: "plain visible message",
                timestamp: now,
                isRelay: false,
                isPrivate: true,
                senderPeerID: normalPeer
            ),
            to: .directPeer(normalPeer)
        )
        let emptyModel = PeerListModel(
            chatViewModel: emptyVM,
            conversations: emptyVM.conversations,
            locationChannelsModel: LocationChannelsModel(manager: emptyLocationManager),
            favoritesProvider: { [:] }
        )
        let emptyPopulated = await TestHelpers.waitUntil({
            emptyModel.inboxRows.contains(where: { $0.peerID == normalPeer })
        }, timeout: TestConstants.settleTimeout)
        #expect(emptyPopulated)
        #expect(emptyReader.hasPendingTimerLoad)
        #expect(emptyModel.inboxRows.first(where: { $0.peerID == normalPeer })?.subtitle != "plain visible message")

        emptyGate.signal()
        let emptySettled = await TestHelpers.waitUntil({
            !emptyReader.hasPendingTimerLoad
                && emptyModel.inboxRows.first(where: { $0.peerID == normalPeer })?.subtitle == "plain visible message"
        }, timeout: TestConstants.settleTimeout)
        #expect(emptySettled)
    }

    @Test func groupInviteCandidatesAndInboxFilterNostrAndFingerprintBlockedContacts() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let transport = MockTransport()
            let keychain = MockKeychain()
            let (storage, locationManager) = makeIsolatedStorageAndLocationManager()
            let identityManager = SecureIdentityStateManager(keychain)
            let viewModel = ChatViewModel(
                keychain: keychain,
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                identityManager: identityManager,
                transport: transport,
                locationManager: locationManager,
                userDefaults: storage,
                panicMediaWipe: {}
            )
            let now = Date()

            // 1. Connected live mesh peer whose Nostr key is blocked (via route) must stay
            // out of groupInviteCandidates and show isNostrAvailable == false in meshRows.
            let meshNoiseKey = TestHelpers.generateRandomData(length: 32)
            let meshSigningKey = TestHelpers.generateRandomData(length: 32)
            let meshFP = meshNoiseKey.sha256Fingerprint()
            let meshPeerID = PeerID(publicKey: meshNoiseKey)
            let meshNostr = try NostrIdentity.generate()
            identityManager.upsertCryptographicIdentity(
                fingerprint: meshFP,
                noisePublicKey: meshNoiseKey,
                signingPublicKey: meshSigningKey,
                claimedNickname: "MeshBlockedNostr"
            )
            _ = viewModel.nostrPeerRouteStore.upsert(
                noisePublicKey: meshNoiseKey,
                nostrPubkey: meshNostr.publicKeyHex,
                nickname: "MeshBlockedNostr"
            )
            transport.connectedPeers.insert(meshPeerID)
            transport.reachablePeers.insert(meshPeerID)
            transport.peerNicknames[meshPeerID] = "MeshBlockedNostr"
            transport.updatePeerSnapshots([
                TransportPeerSnapshot(
                    peerID: meshPeerID,
                    nickname: "MeshBlockedNostr",
                    isConnected: true,
                    noisePublicKey: meshNoiseKey,
                    lastSeen: now
                )
            ])

            // 2. Mutual favorite whose npub is Nostr-blocked (with an existing DM under 64-hex).
            let favNoiseKey = TestHelpers.generateRandomData(length: 32)
            let favSigningKey = TestHelpers.generateRandomData(length: 32)
            let favFP = favNoiseKey.sha256Fingerprint()
            let favPeerID = PeerID(hexData: favNoiseKey)
            let favNostr = try NostrIdentity.generate()
            identityManager.upsertCryptographicIdentity(
                fingerprint: favFP,
                noisePublicKey: favNoiseKey,
                signingPublicKey: favSigningKey,
                claimedNickname: "FavNostrBlocked"
            )
            let blockedFavRel = FavoritesPersistenceService.FavoriteRelationship(
                peerNoisePublicKey: favNoiseKey,
                peerNostrPublicKey: favNostr.npub,
                peerNickname: "FavNostrBlocked",
                isFavorite: true,
                theyFavoritedUs: true,
                favoritedAt: now,
                lastUpdated: now
            )
            _ = viewModel.conversations.append(
                BitchatMessage(
                    id: "nostr-blocked-fav-dm",
                    sender: "FavNostrBlocked",
                    content: "should stay hidden",
                    timestamp: now,
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: favPeerID
                ),
                to: .directPeer(favPeerID)
            )

            // 3. Learned Nostr route whose pubkey is Nostr-blocked (with a DM under 16-hex short ID).
            let routeNoiseKey = TestHelpers.generateRandomData(length: 32)
            let routeSigningKey = TestHelpers.generateRandomData(length: 32)
            let routeFP = routeNoiseKey.sha256Fingerprint()
            let routeShortID = PeerID(publicKey: routeNoiseKey)
            let routeNostr = try NostrIdentity.generate()
            identityManager.upsertCryptographicIdentity(
                fingerprint: routeFP,
                noisePublicKey: routeNoiseKey,
                signingPublicKey: routeSigningKey,
                claimedNickname: "RouteNostrBlocked"
            )
            _ = viewModel.nostrPeerRouteStore.upsert(
                noisePublicKey: routeNoiseKey,
                nostrPubkey: routeNostr.publicKeyHex,
                nickname: "RouteNostrBlocked"
            )
            _ = viewModel.conversations.append(
                BitchatMessage(
                    id: "nostr-blocked-route-dm",
                    sender: "RouteNostrBlocked",
                    content: "route dm hidden too",
                    timestamp: now,
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: routeShortID
                ),
                to: .directPeer(routeShortID)
            )

            // 4. Fingerprint-blocked favorite (not in UnifiedPeerService.peerIndex) stays filtered.
            let fpNoiseKey = TestHelpers.generateRandomData(length: 32)
            let fpSigningKey = TestHelpers.generateRandomData(length: 32)
            let fpBlocked = fpNoiseKey.sha256Fingerprint()
            let fpNostr = try NostrIdentity.generate()
            identityManager.upsertCryptographicIdentity(
                fingerprint: fpBlocked,
                noisePublicKey: fpNoiseKey,
                signingPublicKey: fpSigningKey,
                claimedNickname: "FingerprintBlocked"
            )
            let fpBlockedRel = FavoritesPersistenceService.FavoriteRelationship(
                peerNoisePublicKey: fpNoiseKey,
                peerNostrPublicKey: fpNostr.npub,
                peerNickname: "FingerprintBlocked",
                isFavorite: true,
                theyFavoritedUs: true,
                favoritedAt: now,
                lastUpdated: now
            )

            // 5. Unblocked control favorite stays visible.
            let okNoiseKey = TestHelpers.generateRandomData(length: 32)
            let okSigningKey = TestHelpers.generateRandomData(length: 32)
            let okFP = okNoiseKey.sha256Fingerprint()
            let okNostr = try NostrIdentity.generate()
            identityManager.upsertCryptographicIdentity(
                fingerprint: okFP,
                noisePublicKey: okNoiseKey,
                signingPublicKey: okSigningKey,
                claimedNickname: "AllowedFriend"
            )
            let okRel = FavoritesPersistenceService.FavoriteRelationship(
                peerNoisePublicKey: okNoiseKey,
                peerNostrPublicKey: okNostr.npub,
                peerNickname: "AllowedFriend",
                isFavorite: true,
                theyFavoritedUs: true,
                favoritedAt: now,
                lastUpdated: now
            )

            let model = PeerListModel(
                chatViewModel: viewModel,
                conversations: viewModel.conversations,
                locationChannelsModel: LocationChannelsModel(manager: locationManager),
                favoritesProvider: {
                    [
                        favNoiseKey: blockedFavRel,
                        fpNoiseKey: fpBlockedRel,
                        okNoiseKey: okRel
                    ]
                }
            )

            let ready = await TestHelpers.waitUntil({
                model.meshRows.contains { $0.peerID == meshPeerID }
                    && model.inboxRows.contains { $0.pinKey == okFP }
            }, timeout: TestConstants.settleTimeout)
            try #require(ready)

            // Initially unblocked Nostr contacts appear before blocking.
            #expect(model.groupInviteCandidates().contains(where: { $0.fingerprint == meshFP }))
            #expect(model.groupInviteCandidates().contains(where: { $0.fingerprint == favFP }))
            #expect(model.groupInviteCandidates().contains(where: { $0.fingerprint == routeFP }))
            #expect(model.inboxRows.contains(where: { $0.pinKey == favFP }))
            #expect(model.inboxRows.contains(where: { $0.pinKey == routeFP }))

            // Block mesh peer, favorite, and route by Nostr pubkey, and fourth peer by fingerprint.
            identityManager.setNostrBlocked(meshNostr.publicKeyHex, isBlocked: true)
            identityManager.setNostrBlocked(favNostr.publicKeyHex, isBlocked: true)
            identityManager.setNostrBlocked(routeNostr.publicKeyHex, isBlocked: true)
            identityManager.setBlocked(fpBlocked, isBlocked: true)

            let filtered = await TestHelpers.waitUntil({
                !model.inboxRows.contains { $0.pinKey == favFP || $0.pinKey == routeFP || $0.pinKey == fpBlocked }
                    && model.meshRows.first(where: { $0.peerID == meshPeerID })?.isNostrAvailable == false
            }, timeout: TestConstants.settleTimeout)
            #expect(filtered)

            let candidatesAfterBlock = model.groupInviteCandidates()
            #expect(!candidatesAfterBlock.contains(where: { $0.fingerprint == meshFP }))
            #expect(!candidatesAfterBlock.contains(where: { $0.fingerprint == favFP }))
            #expect(!candidatesAfterBlock.contains(where: { $0.fingerprint == routeFP }))
            #expect(!candidatesAfterBlock.contains(where: { $0.fingerprint == fpBlocked }))
            #expect(candidatesAfterBlock.contains(where: { $0.fingerprint == okFP }))

            #expect(!model.inboxRows.contains(where: { $0.pinKey == favFP || $0.peerID == favPeerID }))
            #expect(!model.inboxRows.contains(where: { $0.pinKey == routeFP || $0.peerID == routeShortID }))
            #expect(!model.inboxRows.contains(where: { $0.pinKey == fpBlocked }))
            #expect(model.inboxRows.contains(where: { $0.pinKey == okFP }))
            #expect(!model.recentChatRows.contains(where: { $0.peerID == favPeerID || $0.peerID == routeShortID }))

            // Connected mesh peer stays listed in meshRows while Nostr-blocked, with Nostr disabled.
            #expect(model.meshRows.first(where: { $0.peerID == meshPeerID })?.isNostrAvailable == false)

            // Unblocking restores the Nostr contact via notification without manual refresh.
            identityManager.setNostrBlocked(favNostr.publicKeyHex, isBlocked: false)
            let restored = await TestHelpers.waitUntil({
                model.inboxRows.contains { $0.pinKey == favFP }
                    && model.groupInviteCandidates().contains { $0.fingerprint == favFP }
            }, timeout: TestConstants.settleTimeout)
            #expect(restored)
        }
    }

    @Test func lateRouteOrFavoriteAssociationToBlockedNostrKeyHidesRecentChatRow() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let transport = MockTransport()
            let keychain = MockKeychain()
            let (storage, locationManager) = makeIsolatedStorageAndLocationManager()
            let identityManager = SecureIdentityStateManager(keychain)
            let viewModel = ChatViewModel(
                keychain: keychain,
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                identityManager: identityManager,
                transport: transport,
                locationManager: locationManager,
                userDefaults: storage,
                panicMediaWipe: {}
            )
            let now = Date()

            let routeNoiseKey = TestHelpers.generateRandomData(length: 32)
            let routePeerID = PeerID(hexData: routeNoiseKey)
            let routeBlockedNostr = try NostrIdentity.generate()

            let favNoiseKey = TestHelpers.generateRandomData(length: 32)
            let favPeerID = PeerID(hexData: favNoiseKey)
            let favBlockedNostr = try NostrIdentity.generate()

            // Block both Nostr pubkeys BEFORE either offline Noise conversation acquires an association.
            identityManager.setNostrBlocked(routeBlockedNostr.publicKeyHex, isBlocked: true)
            identityManager.setNostrBlocked(favBlockedNostr.publicKeyHex, isBlocked: true)

            _ = viewModel.conversations.append(
                BitchatMessage(
                    id: "late-route-dm",
                    sender: "LateRoutePeer",
                    content: "offline dm before route",
                    timestamp: now,
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: routePeerID
                ),
                to: .directPeer(routePeerID)
            )
            _ = viewModel.conversations.append(
                BitchatMessage(
                    id: "late-fav-dm",
                    sender: "LateFavPeer",
                    content: "offline dm before favorite",
                    timestamp: now,
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: favPeerID
                ),
                to: .directPeer(favPeerID)
            )

            var favorites: [Data: FavoritesPersistenceService.FavoriteRelationship] = [:]
            let model = PeerListModel(
                chatViewModel: viewModel,
                conversations: viewModel.conversations,
                locationChannelsModel: LocationChannelsModel(manager: locationManager),
                favoritesProvider: { favorites }
            )
            model.refreshNow()

            #expect(model.recentChatRows.contains(where: { $0.peerID == routePeerID }))
            #expect(model.recentChatRows.contains(where: { $0.peerID == favPeerID }))

            // 1. Late route association to an already-blocked Nostr key invalidates `.recent`.
            _ = viewModel.nostrPeerRouteStore.upsert(
                noisePublicKey: routeNoiseKey,
                nostrPubkey: routeBlockedNostr.publicKeyHex,
                nickname: "LateRoutePeer"
            )
            let routeHidden = await TestHelpers.waitUntil({
                !model.recentChatRows.contains { $0.peerID == routePeerID }
            }, timeout: TestConstants.settleTimeout)
            #expect(routeHidden)

            // 2. Late favorite association to an already-blocked Nostr key invalidates `.recent`.
            favorites[favNoiseKey] = FavoritesPersistenceService.FavoriteRelationship(
                peerNoisePublicKey: favNoiseKey,
                peerNostrPublicKey: favBlockedNostr.npub,
                peerNickname: "LateFavPeer",
                isFavorite: true,
                theyFavoritedUs: true,
                favoritedAt: now,
                lastUpdated: now
            )
            NotificationCenter.default.post(name: .favoriteStatusChanged, object: nil)
            let favHidden = await TestHelpers.waitUntil({
                !model.recentChatRows.contains { $0.peerID == favPeerID }
            }, timeout: TestConstants.settleTimeout)
            #expect(favHidden)
        }
    }

    @Test func verifiedGroupNostrBindingAndAccountDMAliasEnforceBlockFiltersWithoutTrustingUnverifiedHints() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let transport = MockTransport()
            let keychain = MockKeychain()
            let (storage, locationManager) = makeIsolatedStorageAndLocationManager()
            let identityManager = SecureIdentityStateManager(keychain)
            let viewModel = ChatViewModel(
                keychain: keychain,
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                identityManager: identityManager,
                transport: transport,
                locationManager: locationManager,
                userDefaults: storage,
                panicMediaWipe: {}
            )
            let now = Date()
            let myFP = viewModel.myNoiseFingerprint()

            // 1. Alice: Nostr pubkey bound ONLY through a shared group's verified SignedNostrBinding
            // (no favorite record, no nostrPeerRouteStore entry). Connected on BLE.
            let aliceNoiseKey = TestHelpers.generateRandomData(length: 32)
            let aliceSigningKey = TestHelpers.generateRandomData(length: 32)
            let aliceFP = aliceNoiseKey.sha256Fingerprint()
            let aliceShort = PeerID(publicKey: aliceNoiseKey)
            let aliceFull = PeerID(hexData: aliceNoiseKey)
            let aliceNostr = try NostrIdentity.generate()
            identityManager.upsertCryptographicIdentity(
                fingerprint: aliceFP,
                noisePublicKey: aliceNoiseKey,
                signingPublicKey: aliceSigningKey,
                claimedNickname: "AliceGroupBound"
            )

            // 2. HonestBob: unverified third-party `member.nostrPubkeyHex` claiming a Nostr-blocked key
            // (without SignedNostrBinding verification in GroupStore) must NOT frame Bob as blocked.
            let bobNoiseKey = TestHelpers.generateRandomData(length: 32)
            let bobSigningKey = TestHelpers.generateRandomData(length: 32)
            let bobFP = bobNoiseKey.sha256Fingerprint()
            let bobShort = PeerID(publicKey: bobNoiseKey)
            let framedBlockedNostr = try NostrIdentity.generate()
            identityManager.upsertCryptographicIdentity(
                fingerprint: bobFP,
                noisePublicKey: bobNoiseKey,
                signingPublicKey: bobSigningKey,
                claimedNickname: "HonestBob"
            )
            identityManager.setNostrBlocked(framedBlockedNostr.publicKeyHex, isBlocked: true)

            let groupID = Data(repeating: 0x5A, count: 16)
            let group = BitchatGroup(
                groupID: groupID,
                name: "Crew",
                epoch: 1,
                members: [
                    GroupMember(fingerprint: myFP, signingKey: TestHelpers.generateRandomData(length: 32), nickname: "Me"),
                    GroupMember(fingerprint: aliceFP, signingKey: aliceSigningKey, nickname: "AliceGroupBound"),
                    GroupMember(
                        fingerprint: bobFP,
                        signingKey: bobSigningKey,
                        nickname: "HonestBob",
                        nostrPubkeyHex: framedBlockedNostr.publicKeyHex
                    )
                ],
                creatorFingerprint: myFP
            )
            #expect(viewModel.groupStore.upsert(
                group,
                key: Data(repeating: 0xAA, count: BitchatGroup.keyLength)
            ))
            #expect(viewModel.groupStore.recordVerifiedMemberNostrPubkey(
                groupID: groupID,
                memberFingerprint: aliceFP,
                signingKey: aliceSigningKey,
                nostrPubkeyHex: aliceNostr.publicKeyHex
            ))

            transport.connectedPeers.formUnion([aliceShort, bobShort])
            transport.reachablePeers.formUnion([aliceShort, bobShort])
            transport.peerNicknames[aliceShort] = "AliceGroupBound"
            transport.peerNicknames[bobShort] = "HonestBob"
            transport.peerFingerprints[aliceShort] = aliceFP
            transport.peerFingerprints[bobShort] = bobFP
            let snapshots = [
                TransportPeerSnapshot(
                    peerID: aliceShort,
                    nickname: "AliceGroupBound",
                    isConnected: true,
                    noisePublicKey: aliceNoiseKey,
                    lastSeen: now
                ),
                TransportPeerSnapshot(
                    peerID: bobShort,
                    nickname: "HonestBob",
                    isConnected: true,
                    noisePublicKey: bobNoiseKey,
                    lastSeen: now
                )
            ]
            transport.updatePeerSnapshots(snapshots)
            viewModel.unifiedPeerService.didUpdatePeerSnapshots(snapshots)

            _ = viewModel.conversations.append(
                BitchatMessage(
                    id: "alice-group-dm",
                    sender: "AliceGroupBound",
                    content: "group bound dm",
                    timestamp: now,
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: aliceFull
                ),
                to: .directPeer(aliceFull)
            )
            _ = viewModel.conversations.append(
                BitchatMessage(
                    id: "bob-honest-dm",
                    sender: "HonestBob",
                    content: "bob dm",
                    timestamp: now,
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: bobShort
                ),
                to: .directPeer(bobShort)
            )

            // 3. Charlie: unconsolidated `nostr_<16hex>` account-DM thread linked to a Noise fingerprint
            // that is blocked by Noise fingerprint without an associated Nostr block.
            let charlieNoiseKey = TestHelpers.generateRandomData(length: 32)
            let charlieFP = charlieNoiseKey.sha256Fingerprint()
            let charlieNostr = try NostrIdentity.generate()
            let charlieAccountPeerID = PeerID(nostr_: charlieNostr.publicKeyHex)
            _ = viewModel.nostrPeerRouteStore.upsert(
                noisePublicKey: charlieNoiseKey,
                nostrPubkey: charlieNostr.publicKeyHex,
                nickname: "CharlieAccount"
            )
            NostrPeerInteropStore.shared.recordMode(.bitchatNIP44v2, forPubkeyHex: charlieNostr.publicKeyHex)
            defer { NostrPeerInteropStore.shared.resetForPanic() }
            viewModel.registerNostrKeyMapping(charlieNostr.publicKeyHex, for: charlieAccountPeerID)
            _ = viewModel.conversations.append(
                BitchatMessage(
                    id: "charlie-acct-dm",
                    sender: "CharlieAccount",
                    content: "unconsolidated account dm",
                    timestamp: now,
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: charlieAccountPeerID
                ),
                to: .directPeer(charlieAccountPeerID)
            )
            identityManager.setBlocked(charlieFP, isBlocked: true)

            let model = PeerListModel(
                chatViewModel: viewModel,
                conversations: viewModel.conversations,
                locationChannelsModel: LocationChannelsModel(manager: locationManager),
                favoritesProvider: { [:] }
            )
            let ready = await TestHelpers.waitUntil({
                model.meshRows.contains { $0.peerID == aliceShort }
                    && model.meshRows.contains { $0.peerID == bobShort }
            }, timeout: TestConstants.settleTimeout)
            try #require(ready)

            // Before Nostr-blocking Alice: Alice and HonestBob are visible & invitable, while Charlie's account DM is already hidden.
            #expect(model.inboxRows.contains(where: { $0.pinKey == aliceFP || $0.peerID == aliceFull }))
            #expect(model.recentChatRows.contains(where: { $0.peerID == aliceFull || $0.peerID == aliceShort }))
            #expect(model.groupInviteCandidates().contains(where: { $0.fingerprint == aliceFP }))
            #expect(model.meshRows.first(where: { $0.peerID == aliceShort })?.isNostrAvailable == true)

            #expect(model.inboxRows.contains(where: { $0.pinKey == bobFP || $0.peerID == bobShort }))
            #expect(model.groupInviteCandidates().contains(where: { $0.fingerprint == bobFP }))

            #expect(!model.inboxRows.contains(where: { $0.peerID == charlieAccountPeerID || $0.pinKey == charlieFP }))
            #expect(!model.recentChatRows.contains(where: { $0.peerID == charlieAccountPeerID }))

            // Nostr-blocking Alice hides her DM rows, excludes her from groupInviteCandidates, and clears mesh isNostrAvailable.
            identityManager.setNostrBlocked(aliceNostr.publicKeyHex, isBlocked: true)
            let aliceFiltered = await TestHelpers.waitUntil({
                !model.inboxRows.contains { $0.pinKey == aliceFP || $0.peerID == aliceFull || $0.peerID == aliceShort }
                    && !model.recentChatRows.contains { $0.peerID == aliceFull || $0.peerID == aliceShort }
                    && model.meshRows.first(where: { $0.peerID == aliceShort })?.isNostrAvailable == false
            }, timeout: TestConstants.settleTimeout)
            #expect(aliceFiltered)
            #expect(!model.groupInviteCandidates().contains(where: { $0.fingerprint == aliceFP }))
            // HonestBob stays untouched despite unverified blocked hint.
            #expect(model.inboxRows.contains(where: { $0.pinKey == bobFP || $0.peerID == bobShort }))
            #expect(model.groupInviteCandidates().contains(where: { $0.fingerprint == bobFP }))

            // 4. Late `$groups` verified-binding update to an already-blocked Nostr key invalidates `.recent` and invite revision.
            let lateNoiseKey = TestHelpers.generateRandomData(length: 32)
            let lateSigningKey = TestHelpers.generateRandomData(length: 32)
            let lateFP = lateNoiseKey.sha256Fingerprint()
            let lateFull = PeerID(hexData: lateNoiseKey)
            let lateBlockedNostr = try NostrIdentity.generate()
            identityManager.upsertCryptographicIdentity(
                fingerprint: lateFP,
                noisePublicKey: lateNoiseKey,
                signingPublicKey: lateSigningKey,
                claimedNickname: "LateGroupPeer"
            )
            identityManager.setNostrBlocked(lateBlockedNostr.publicKeyHex, isBlocked: true)
            _ = viewModel.conversations.append(
                BitchatMessage(
                    id: "late-group-dm",
                    sender: "LateGroupPeer",
                    content: "before group binding",
                    timestamp: now,
                    isRelay: false,
                    isPrivate: true,
                    senderPeerID: lateFull
                ),
                to: .directPeer(lateFull)
            )
            model.refreshNow()
            #expect(model.recentChatRows.contains(where: { $0.peerID == lateFull }))
            final class Flag: @unchecked Sendable { var fired = false }
            let inviteInvalidated = Flag()
            withObservationTracking {
                _ = model.groupInviteCandidates()
            } onChange: {
                inviteInvalidated.fired = true
            }

            let lateGroupID = Data(repeating: 0x5B, count: 16)
            let lateGroup = BitchatGroup(
                groupID: lateGroupID,
                name: "LateCrew",
                epoch: 1,
                members: [
                    GroupMember(fingerprint: myFP, signingKey: TestHelpers.generateRandomData(length: 32), nickname: "Me"),
                    GroupMember(fingerprint: lateFP, signingKey: lateSigningKey, nickname: "LateGroupPeer")
                ],
                creatorFingerprint: myFP
            )
            #expect(viewModel.groupStore.upsert(
                lateGroup,
                key: Data(repeating: 0xBB, count: BitchatGroup.keyLength)
            ))
            #expect(viewModel.groupStore.recordVerifiedMemberNostrPubkey(
                groupID: lateGroupID,
                memberFingerprint: lateFP,
                signingKey: lateSigningKey,
                nostrPubkeyHex: lateBlockedNostr.publicKeyHex
            ))

            let lateHidden = await TestHelpers.waitUntil({
                !model.recentChatRows.contains { $0.peerID == lateFull }
                    && inviteInvalidated.fired
            }, timeout: TestConstants.settleTimeout)
            #expect(lateHidden)
        }
    }

    /// A `nostr_` account DM finds its Noise identity in the lookup table that
    /// each refresh builds once. A favorite, a learned route and a verified
    /// group binding must each still hide the row when that Noise fingerprint
    /// is blocked and the Nostr key itself is not.
    @Test func blockedAccountDMAliasesResolveThroughRefreshTableForEachBindingSource() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let keychain = MockKeychain()
            let (storage, locationManager) = makeIsolatedStorageAndLocationManager()
            let identityManager = SecureIdentityStateManager(keychain)
            let viewModel = ChatViewModel(
                keychain: keychain,
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                identityManager: identityManager,
                transport: MockTransport(),
                locationManager: locationManager,
                userDefaults: storage,
                panicMediaWipe: {}
            )
            defer { NostrPeerInteropStore.shared.resetForPanic() }
            let now = Date()
            let myFP = viewModel.myNoiseFingerprint()

            @MainActor func appendAccountDM(from nostr: NostrIdentity, id: String) -> PeerID {
                let peerID = PeerID(nostr_: nostr.publicKeyHex)
                NostrPeerInteropStore.shared.recordMode(.bitchatNIP44v2, forPubkeyHex: nostr.publicKeyHex)
                viewModel.registerNostrKeyMapping(nostr.publicKeyHex, for: peerID)
                _ = viewModel.conversations.append(
                    BitchatMessage(
                        id: id,
                        sender: id,
                        content: "account dm",
                        timestamp: now,
                        isRelay: false,
                        isPrivate: true,
                        senderPeerID: peerID
                    ),
                    to: .directPeer(peerID)
                )
                return peerID
            }

            // 1. Favorite: only the favorite record (an npub) binds the Nostr key.
            let favNoiseKey = TestHelpers.generateRandomData(length: 32)
            let favNostr = try NostrIdentity.generate()
            let favorites: [Data: FavoritesPersistenceService.FavoriteRelationship] = [
                favNoiseKey: FavoritesPersistenceService.FavoriteRelationship(
                    peerNoisePublicKey: favNoiseKey,
                    peerNostrPublicKey: favNostr.npub,
                    peerNickname: "FavAccount",
                    isFavorite: true,
                    theyFavoritedUs: true,
                    favoritedAt: now,
                    lastUpdated: now
                )
            ]
            let favAccountPeerID = appendAccountDM(from: favNostr, id: "fav-account-dm")

            // 2. Route: only a learned 1:1 route binds the Nostr key.
            let routeNoiseKey = TestHelpers.generateRandomData(length: 32)
            let routeNostr = try NostrIdentity.generate()
            #expect(viewModel.nostrPeerRouteStore.upsert(
                noisePublicKey: routeNoiseKey,
                nostrPubkey: routeNostr.publicKeyHex,
                nickname: "RouteAccount"
            ))
            let routeAccountPeerID = appendAccountDM(from: routeNostr, id: "route-account-dm")

            // 3. Group: only a verified group binding binds the Nostr key.
            let groupNoiseKey = TestHelpers.generateRandomData(length: 32)
            let groupSigningKey = TestHelpers.generateRandomData(length: 32)
            let groupFP = groupNoiseKey.sha256Fingerprint()
            let groupNostr = try NostrIdentity.generate()
            identityManager.upsertCryptographicIdentity(
                fingerprint: groupFP,
                noisePublicKey: groupNoiseKey,
                signingPublicKey: groupSigningKey,
                claimedNickname: "GroupAccount"
            )
            let groupID = Data(repeating: 0x6A, count: 16)
            #expect(viewModel.groupStore.upsert(
                BitchatGroup(
                    groupID: groupID,
                    name: "Crew",
                    epoch: 1,
                    members: [
                        GroupMember(fingerprint: myFP, signingKey: TestHelpers.generateRandomData(length: 32), nickname: "Me"),
                        GroupMember(fingerprint: groupFP, signingKey: groupSigningKey, nickname: "GroupAccount")
                    ],
                    creatorFingerprint: myFP
                ),
                key: Data(repeating: 0xAC, count: BitchatGroup.keyLength)
            ))
            #expect(viewModel.groupStore.recordVerifiedMemberNostrPubkey(
                groupID: groupID,
                memberFingerprint: groupFP,
                signingKey: groupSigningKey,
                nostrPubkeyHex: groupNostr.publicKeyHex
            ))
            let groupAccountPeerID = appendAccountDM(from: groupNostr, id: "group-account-dm")

            let model = PeerListModel(
                chatViewModel: viewModel,
                conversations: viewModel.conversations,
                locationChannelsModel: LocationChannelsModel(manager: locationManager),
                favoritesProvider: { favorites }
            )
            let accountPeerIDs = [favAccountPeerID, routeAccountPeerID, groupAccountPeerID]

            // No block yet: each account DM has its own row.
            model.refreshNow()
            for peerID in accountPeerIDs {
                #expect(model.recentChatRows.contains { $0.peerID == peerID })
                #expect(model.inboxRows.contains { $0.peerID == peerID })
            }

            // Block the three Noise fingerprints only. No Nostr key is blocked.
            identityManager.setBlocked(favNoiseKey.sha256Fingerprint(), isBlocked: true)
            identityManager.setBlocked(routeNoiseKey.sha256Fingerprint(), isBlocked: true)
            identityManager.setBlocked(groupFP, isBlocked: true)
            #expect(identityManager.getBlockedNostrPubkeys().isEmpty)

            model.refreshNow()
            for peerID in accountPeerIDs {
                #expect(!model.recentChatRows.contains { $0.peerID == peerID })
                #expect(!model.inboxRows.contains { $0.peerID == peerID })
            }
        }
    }

    /// Two favorites can share one Nostr key. The block check must use the
    /// same owner as DM routing: the mutual favorite, else the newer one.
    /// Several pairs, because dictionary order can give the right owner by luck.
    @Test func sharedNostrKeyBlockCheckUsesTheOwnerThatRoutingUses() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let keychain = MockKeychain()
            let (storage, locationManager) = makeIsolatedStorageAndLocationManager()
            let identityManager = SecureIdentityStateManager(keychain)
            let viewModel = ChatViewModel(
                keychain: keychain,
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                identityManager: identityManager,
                transport: MockTransport(),
                locationManager: locationManager,
                userDefaults: storage,
                panicMediaWipe: {}
            )
            defer { NostrPeerInteropStore.shared.resetForPanic() }
            let now = Date()
            var favorites: [Data: FavoritesPersistenceService.FavoriteRelationship] = [:]
            var pairs: [(owner: Data, other: Data, peerID: PeerID)] = []

            for index in 0..<8 {
                let owner = TestHelpers.generateRandomData(length: 32)
                let other = TestHelpers.generateRandomData(length: 32)
                let nostr = try NostrIdentity.generate()
                // Even pairs: the owner is mutual but older. Odd pairs: both
                // are mutual and the owner is newer.
                let ownerIsOnlyMutual = index.isMultiple(of: 2)
                for (noiseKey, isOwner) in [(owner, true), (other, false)] {
                    favorites[noiseKey] = FavoritesPersistenceService.FavoriteRelationship(
                        peerNoisePublicKey: noiseKey,
                        peerNostrPublicKey: nostr.npub,
                        peerNickname: "Shared\(index)",
                        isFavorite: true,
                        theyFavoritedUs: isOwner || !ownerIsOnlyMutual,
                        favoritedAt: now,
                        lastUpdated: isOwner == ownerIsOnlyMutual ? now.addingTimeInterval(-60) : now
                    )
                }
                let peerID = PeerID(nostr_: nostr.publicKeyHex)
                NostrPeerInteropStore.shared.recordMode(.bitchatNIP44v2, forPubkeyHex: nostr.publicKeyHex)
                viewModel.registerNostrKeyMapping(nostr.publicKeyHex, for: peerID)
                _ = viewModel.conversations.append(
                    BitchatMessage(
                        id: "shared-\(index)",
                        sender: "Shared\(index)",
                        content: "account dm",
                        timestamp: now,
                        isRelay: false,
                        isPrivate: true,
                        senderPeerID: peerID
                    ),
                    to: .directPeer(peerID)
                )
                pairs.append((owner, other, peerID))
            }

            let model = PeerListModel(
                chatViewModel: viewModel,
                conversations: viewModel.conversations,
                locationChannelsModel: LocationChannelsModel(manager: locationManager),
                favoritesProvider: { favorites }
            )

            // Only the contact that does not own the chat is blocked.
            for pair in pairs {
                identityManager.setBlocked(pair.other.sha256Fingerprint(), isBlocked: true)
            }
            model.refreshNow()
            for pair in pairs {
                #expect(model.inboxRows.contains { $0.peerID == pair.peerID })
            }

            // Only the owner is blocked.
            for pair in pairs {
                identityManager.setBlocked(pair.other.sha256Fingerprint(), isBlocked: false)
                identityManager.setBlocked(pair.owner.sha256Fingerprint(), isBlocked: true)
            }
            model.refreshNow()
            for pair in pairs {
                #expect(!model.inboxRows.contains { $0.peerID == pair.peerID })
            }
        }
    }

    /// Ordinary external NIP-17 chats are `nostr_` account DMs with no
    /// favorite, route or group binding. Their block check must use the
    /// lookup table that each refresh builds once. It must not scan every
    /// group member again for each row.
    @Test func unboundAccountDMRowsDoNotScanGroupMembersPerRow() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let keychain = MockKeychain()
            let (storage, locationManager) = makeIsolatedStorageAndLocationManager()
            let identityManager = CryptoLookupCountingIdentityManager(SecureIdentityStateManager(keychain))
            let viewModel = ChatViewModel(
                keychain: keychain,
                idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
                identityManager: identityManager,
                transport: MockTransport(),
                locationManager: locationManager,
                userDefaults: storage,
                panicMediaWipe: {}
            )
            defer { NostrPeerInteropStore.shared.resetForPanic() }
            let now = Date()
            let myFP = viewModel.myNoiseFingerprint()

            // One group member with a verified Nostr binding. Each check of
            // that binding looks up the member's crypto identity once.
            let memberNoiseKey = TestHelpers.generateRandomData(length: 32)
            let memberSigningKey = TestHelpers.generateRandomData(length: 32)
            let memberFP = memberNoiseKey.sha256Fingerprint()
            let memberShortID = PeerID(str: String(memberFP.prefix(16)))
            identityManager.upsertCryptographicIdentity(
                fingerprint: memberFP,
                noisePublicKey: memberNoiseKey,
                signingPublicKey: memberSigningKey,
                claimedNickname: "Member"
            )
            let groupID = Data(repeating: 0x6B, count: 16)
            #expect(viewModel.groupStore.upsert(
                BitchatGroup(
                    groupID: groupID,
                    name: "Crew",
                    epoch: 1,
                    members: [
                        GroupMember(fingerprint: myFP, signingKey: TestHelpers.generateRandomData(length: 32), nickname: "Me"),
                        GroupMember(fingerprint: memberFP, signingKey: memberSigningKey, nickname: "Member")
                    ],
                    creatorFingerprint: myFP
                ),
                key: Data(repeating: 0xAD, count: BitchatGroup.keyLength)
            ))
            #expect(viewModel.groupStore.recordVerifiedMemberNostrPubkey(
                groupID: groupID,
                memberFingerprint: memberFP,
                signingKey: memberSigningKey,
                nostrPubkeyHex: try NostrIdentity.generate().publicKeyHex
            ))

            let model = PeerListModel(
                chatViewModel: viewModel,
                conversations: viewModel.conversations,
                locationChannelsModel: LocationChannelsModel(manager: locationManager),
                favoritesProvider: { [:] }
            )

            var externalPeerIDs: [PeerID] = []
            @MainActor func appendExternalChat() throws {
                let external = try NostrIdentity.generate()
                let peerID = PeerID(nostr_: external.publicKeyHex)
                NostrPeerInteropStore.shared.recordMode(.standardNIP17Plaintext, forPubkeyHex: external.publicKeyHex)
                viewModel.registerNostrKeyMapping(external.publicKeyHex, for: peerID)
                _ = viewModel.conversations.append(
                    BitchatMessage(
                        id: "external-nip17-\(externalPeerIDs.count)",
                        sender: "External",
                        content: "hello",
                        timestamp: now,
                        isRelay: false,
                        isPrivate: true,
                        senderPeerID: peerID
                    ),
                    to: .directPeer(peerID)
                )
                // Read rows only: the unread badge check resolves aliases on its own.
                viewModel.conversations.markRead(.directPeer(peerID))
                externalPeerIDs.append(peerID)
            }
            @MainActor func memberLookupsDuringRefresh() -> Int {
                identityManager.resetCryptoPrefixLookups()
                model.refreshNow()
                return identityManager.cryptoPrefixLookups(for: memberShortID)
            }

            try appendExternalChat()
            let lookupsWithOneChat = memberLookupsDuringRefresh()
            for _ in 1..<8 {
                try appendExternalChat()
            }
            let lookupsWithEightChats = memberLookupsDuringRefresh()

            // Every chat has a row, so every chat went through the block check.
            #expect(viewModel.conversations.unreadDirectRoutingPeerIDs().isEmpty)
            for peerID in externalPeerIDs {
                #expect(model.recentChatRows.contains { $0.peerID == peerID })
                #expect(model.inboxRows.contains { $0.peerID == peerID })
            }
            // The table build looks up the member. More rows add no lookups.
            #expect(lookupsWithOneChat > 0)
            #expect(lookupsWithEightChats == lookupsWithOneChat)
        }
    }

    // MARK: - Helpers

    private func makeViewModel(transport: MockTransport = MockTransport()) -> ChatViewModel {
        let keychain = MockKeychain()
        let (storage, locationManager) = makeIsolatedStorageAndLocationManager()
        return ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            transport: transport,
            locationManager: locationManager,
            userDefaults: storage,
            panicMediaWipe: {}
        )
    }

    private func makeIsolatedStorageAndLocationManager() -> (UserDefaults, LocationChannelManager) {
        let suiteName = "PeerListModelTests.\(UUID().uuidString)"
        let storage = UserDefaults(suiteName: suiteName) ?? .standard
        storage.removePersistentDomain(forName: suiteName)
        return (storage, LocationChannelManager(storage: storage))
    }

    private func makeLocationManager() -> LocationChannelManager {
        makeIsolatedStorageAndLocationManager().1
    }

    /// The model's triggers hop to the main queue and then coalesce onto one
    /// more hop, so let a few main-queue turns run.
    private func drainMainQueue() async {
        for _ in 0..<4 {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }
}

/// Forwards every call to a real `SecureIdentityStateManager` and counts
/// crypto identity lookups per peer ID. Each check of a group member's
/// Nostr binding makes one lookup for that member's short ID, so the count
/// shows how often a refresh scans the group members.
private final class CryptoLookupCountingIdentityManager: SecureIdentityStateManagerProtocol, @unchecked Sendable {
    private let base: SecureIdentityStateManager
    private let lock = NSLock()
    private var cryptoPrefixLookupsByPeerID: [PeerID: Int] = [:]

    init(_ base: SecureIdentityStateManager) {
        self.base = base
    }

    func resetCryptoPrefixLookups() {
        lock.withLock { cryptoPrefixLookupsByPeerID.removeAll() }
    }

    func cryptoPrefixLookups(for peerID: PeerID) -> Int {
        lock.withLock { cryptoPrefixLookupsByPeerID[peerID] ?? 0 }
    }

    func getCryptoIdentitiesByPeerIDPrefix(_ peerID: PeerID) -> [CryptographicIdentity] {
        lock.withLock { cryptoPrefixLookupsByPeerID[peerID, default: 0] += 1 }
        return base.getCryptoIdentitiesByPeerIDPrefix(peerID)
    }

    func forceSave() { base.forceSave() }
    func getSocialIdentity(for fingerprint: String) -> SocialIdentity? { base.getSocialIdentity(for: fingerprint) }
    func getBlockedSocialIdentities() -> [SocialIdentity] { base.getBlockedSocialIdentities() }
    func upsertCryptographicIdentity(fingerprint: String, noisePublicKey: Data, signingPublicKey: Data?, claimedNickname: String?) {
        base.upsertCryptographicIdentity(
            fingerprint: fingerprint,
            noisePublicKey: noisePublicKey,
            signingPublicKey: signingPublicKey,
            claimedNickname: claimedNickname
        )
    }
    func updateSocialIdentity(_ identity: SocialIdentity) { base.updateSocialIdentity(identity) }
    func isBlocked(fingerprint: String) -> Bool { base.isBlocked(fingerprint: fingerprint) }
    func setBlocked(_ fingerprint: String, isBlocked: Bool) { base.setBlocked(fingerprint, isBlocked: isBlocked) }
    func isNostrBlocked(pubkeyHexLowercased: String) -> Bool { base.isNostrBlocked(pubkeyHexLowercased: pubkeyHexLowercased) }
    func setNostrBlocked(_ pubkeyHexLowercased: String, isBlocked: Bool) {
        base.setNostrBlocked(pubkeyHexLowercased, isBlocked: isBlocked)
    }
    func setAssociatedNostrBlock(forFingerprint fingerprint: String, nostrPubkeyHex: String) {
        base.setAssociatedNostrBlock(forFingerprint: fingerprint, nostrPubkeyHex: nostrPubkeyHex)
    }
    func getBlockedNostrPubkeys() -> Set<String> { base.getBlockedNostrPubkeys() }
    func clearAllIdentityData() { base.clearAllIdentityData() }
    func setVerified(fingerprint: String, verified: Bool) { base.setVerified(fingerprint: fingerprint, verified: verified) }
    func isVerified(fingerprint: String) -> Bool { base.isVerified(fingerprint: fingerprint) }
    func getVerifiedFingerprints() -> Set<String> { base.getVerifiedFingerprints() }
    @discardableResult
    func recordVouch(voucheeFingerprint: String, voucherFingerprint: String, timestamp: Date) -> Bool {
        base.recordVouch(voucheeFingerprint: voucheeFingerprint, voucherFingerprint: voucherFingerprint, timestamp: timestamp)
    }
    func validVouchers(for fingerprint: String) -> [VouchRecord] { base.validVouchers(for: fingerprint) }
    func isVouched(fingerprint: String) -> Bool { base.isVouched(fingerprint: fingerprint) }
    func lastVouchBatchSent(to fingerprint: String) -> Date? { base.lastVouchBatchSent(to: fingerprint) }
    func markVouchBatchSent(to fingerprint: String, at date: Date) { base.markVouchBatchSent(to: fingerprint, at: date) }
    func signingPublicKey(forFingerprint fingerprint: String) -> Data? { base.signingPublicKey(forFingerprint: fingerprint) }
    func mostRecentlyVerifiedFingerprints(limit: Int, excluding fingerprint: String) -> [String] {
        base.mostRecentlyVerifiedFingerprints(limit: limit, excluding: fingerprint)
    }
    func bindAuthenticatedSigningPublicKey(_ signingPublicKey: Data, fingerprint: String) {
        base.bindAuthenticatedSigningPublicKey(signingPublicKey, fingerprint: fingerprint)
    }
    func bindVouchedSigningPublicKey(_ signingPublicKey: Data, fingerprint: String) {
        base.bindVouchedSigningPublicKey(signingPublicKey, fingerprint: fingerprint)
    }
    func authenticatedSigningPublicKey(forFingerprint fingerprint: String) -> Data? {
        base.authenticatedSigningPublicKey(forFingerprint: fingerprint)
    }
    func markPrivateMediaCapable(fingerprint: String) { base.markPrivateMediaCapable(fingerprint: fingerprint) }
    func hasObservedPrivateMediaCapability(fingerprint: String) -> Bool {
        base.hasObservedPrivateMediaCapability(fingerprint: fingerprint)
    }
    func applyAuthenticatedPeerState(
        fingerprint: String,
        noisePublicKey: Data,
        signingPublicKey: Data,
        markPrivateMediaCapable: Bool
    ) {
        base.applyAuthenticatedPeerState(
            fingerprint: fingerprint,
            noisePublicKey: noisePublicKey,
            signingPublicKey: signingPublicKey,
            markPrivateMediaCapable: markPrivateMediaCapable
        )
    }
}
