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
                NotificationCenter.default.post(name: Notification.Name("peerStatusUpdated"), object: nil)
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
        await drainMainQueue()

        #expect(joined)
        #expect(model.participantCount(for: "u4pru") == 1)
        #expect(invalidations.value == 1)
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
