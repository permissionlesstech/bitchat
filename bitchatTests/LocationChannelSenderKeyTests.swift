//
// LocationChannelSenderKeyTests.swift
// bitchatTests
//
// A row in a location channel stands for the one key that signed it. Two
// different keys can begin with the same eight characters, and end with the
// same four, which is all a `name#abcd` label shows. So what a row does (open
// a direct message, block, show Contact Info) and whether it counts as mine
// follow the whole key, whichever of two such keys was heard last.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation
import Testing
@testable import bitchat

/// `key` with everything between its first eight and its last four
/// characters changed: a different key that reads the same at both ends.
private func twin(of key: String) -> String {
    let middle: [Character] = key.dropFirst(8).dropLast(4).map { (character: Character) -> Character in
        character == "0" ? "1" : "0"
    }
    return "\(key.prefix(8))\(String(middle))\(key.suffix(4))"
}

private let patKey = "5eed5eed" + String(repeating: "1a", count: 26) + "c0de"
private let twinKey = twin(of: patKey)

/// A chat stack that shows a location channel.
///
/// The channel is written straight into the view model, with no location
/// manager or relay involved, and no test here suspends, so nothing switches
/// it back.
@MainActor
private struct LocationChannel {
    static let geohash = "u4pruy"

    let viewModel: ChatViewModel
    let privateModel: PrivateConversationModel
    let uiModel: ConversationUIModel

    init(nickname: String = "sam") throws {
        let keychain = MockKeychain()
        let suiteName = "LocationChannelSenderKeyTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let locationStorage = try #require(UserDefaults(suiteName: suiteName + ".loc"))
        viewModel = ChatViewModel(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: MockKeychainHelper()),
            identityManager: MockIdentityManager(keychain),
            transport: MockTransport(),
            locationManager: LocationChannelManager(storage: locationStorage),
            userDefaults: defaults,
            panicMediaWipe: {}
        )
        viewModel.nickname = nickname
        let channel = ChannelID.location(GeohashChannel(level: .city, geohash: Self.geohash))
        viewModel.activeChannel = channel
        viewModel.currentGeohash = Self.geohash

        // Contact Info reads the channel on screen from the location model.
        // Its own manager starts on the channel, and the view model does not
        // follow it.
        let sheetStorage = try #require(UserDefaults(suiteName: suiteName + ".sheet"))
        sheetStorage.set(try JSONEncoder().encode(channel), forKey: "locationChannel.selected")
        privateModel = PrivateConversationModel(
            chatViewModel: viewModel,
            conversations: viewModel.conversations,
            locationChannelsModel: LocationChannelsModel(manager: LocationChannelManager(storage: sheetStorage))
        )
        uiModel = ConversationUIModel(
            chatViewModel: viewModel,
            privateConversationModel: privateModel,
            conversations: viewModel.conversations
        )
    }

    var rows: [BitchatMessage] {
        viewModel.conversations.conversationsByID[.geohash(Self.geohash)]?.messages ?? []
    }

    /// A channel event as the relay boundary hands it on. Signatures are
    /// checked there, before the pipeline, so these carry none.
    func event(
        from pubkey: String,
        kind: NostrProtocol.EventKind = .ephemeralEvent,
        content: String,
        nickname: String = "pat"
    ) throws -> NostrEvent {
        try NostrEvent(
            pubkey: pubkey,
            createdAt: Date(),
            kind: kind,
            tags: [["g", Self.geohash], ["n", nickname]],
            content: content
        ).withComputedEventId()
    }

    /// Takes the events in order and returns the row of each one that has one.
    func hear(_ events: [NostrEvent]) -> [BitchatMessage?] {
        for event in events {
            viewModel.handleNostrEvent(event)
        }
        viewModel.publicMessagePipeline.flushIfNeeded()
        let heard = rows
        return events.map { event in heard.first { $0.id == event.id } }
    }

    /// Pat writes a message; the twin key is heard before or after it.
    func hearPat(
        and activity: LocationChannelSenderKeyTests.TwinActivity
    ) throws -> (pat: BitchatMessage, twin: BitchatMessage?) {
        let fromPat = try event(from: patKey, content: "the ferry leaves at nine")
        let fromTwin: NostrEvent
        if activity == .onlyAnnouncedLast {
            fromTwin = try event(from: twinKey, kind: .geohashPresence, content: "")
        } else {
            fromTwin = try event(from: twinKey, content: "which pier is it")
        }
        let heard = hear(activity == .wroteFirst ? [fromTwin, fromPat] : [fromPat, fromTwin])
        let patRow = try #require(activity == .wroteFirst ? heard[1] : heard[0])
        return (patRow, activity == .wroteFirst ? heard[0] : heard[1])
    }

    func isBlocked(_ pubkey: String) -> Bool {
        viewModel.identityManager.isNostrBlocked(pubkeyHexLowercased: pubkey)
    }
}

struct LocationChannelSenderKeyTests {
    /// What the other key did in the channel, and when.
    enum TwinActivity: CaseIterable, Sendable {
        case wroteFirst
        case wroteLast
        /// Sent presence only, so it has no row of its own.
        case onlyAnnouncedLast
    }

    @MainActor private static let patThread = PeerID(nostr_: patKey, geohash: LocationChannel.geohash)
    @MainActor private static let twinThread = PeerID(nostr_: twinKey, geohash: LocationChannel.geohash)

    @Test @MainActor
    func theTwoKeysReadTheSameAtBothEndsAndGetTheirOwnRows() throws {
        let channel = try LocationChannel()
        let rows = try channel.hearPat(and: .wroteLast)
        let twinRow = try #require(rows.twin)

        #expect(patKey != twinKey)
        #expect(patKey.prefix(8) == twinKey.prefix(8))
        #expect(rows.pat.sender == "pat#c0de")
        #expect(twinRow.sender == "pat#c0de")
        // Rows are grouped, coloured and counted by sender ID.
        #expect(rows.pat.senderPeerID != twinRow.senderPeerID)
    }

    @Test(arguments: TwinActivity.allCases) @MainActor
    func directMessageFromARowGoesToTheKeyThatSignedIt(twin activity: TwinActivity) throws {
        let channel = try LocationChannel()
        let rows = try channel.hearPat(and: activity)

        channel.privateModel.openConversation(for: try #require(rows.pat.senderPeerID))
        #expect(channel.viewModel.selectedPrivateChatPeer == Self.patThread)
        // The key that messages in the open thread are encrypted to.
        #expect(channel.viewModel.nostrKeyMapping[Self.patThread] == patKey)

        if let twinRow = rows.twin {
            channel.privateModel.openConversation(for: try #require(twinRow.senderPeerID))
            #expect(channel.viewModel.selectedPrivateChatPeer == Self.twinThread)
            #expect(channel.viewModel.nostrKeyMapping[Self.twinThread] == twinKey)
        }
    }

    @Test(arguments: [TwinActivity.wroteFirst, .wroteLast]) @MainActor
    func blockFromARowBlocksOnlyTheKeyThatSignedIt(twin activity: TwinActivity) throws {
        let channel = try LocationChannel()
        let rows = try channel.hearPat(and: activity)
        let twinRow = try #require(rows.twin)

        channel.uiModel.block(peerID: twinRow.senderPeerID, displayName: twinRow.sender)

        #expect(channel.isBlocked(twinKey))
        #expect(!channel.isBlocked(patKey))
        // A block takes the blocked key's rows out of the channel, and no one else's.
        let remaining = channel.rows.map(\.id)
        #expect(!remaining.contains(twinRow.id))
        #expect(remaining.contains(rows.pat.id))
        // Pat's row still stands for Pat.
        #expect(channel.viewModel.fullNostrHex(forSenderPeerID: try #require(rows.pat.senderPeerID)) == patKey)
    }

    @Test(arguments: [TwinActivity.wroteFirst, .wroteLast]) @MainActor
    func contactInfoOfARowIsAboutTheKeyThatSignedIt(twin activity: TwinActivity) throws {
        let channel = try LocationChannel()
        let rows = try channel.hearPat(and: activity)
        let patID = try #require(rows.pat.senderPeerID)
        let twinRow = try #require(rows.twin)
        let twinID = try #require(twinRow.senderPeerID)

        let patInfo = channel.privateModel.contactProfileSummary(for: patID, fallbackDisplayName: rows.pat.sender)
        #expect(patInfo.nostrPubkeyHex == patKey)
        // The thread that the sheet's message, mute, timer and clear controls act on.
        #expect(patInfo.conversationPeerID == Self.patThread)
        let twinInfo = channel.privateModel.contactProfileSummary(for: twinID, fallbackDisplayName: twinRow.sender)
        #expect(twinInfo.nostrPubkeyHex == twinKey)
        #expect(twinInfo.conversationPeerID == Self.twinThread)

        // Block on the twin's sheet.
        channel.privateModel.toggleBlock(for: twinID, displayName: twinRow.sender)
        #expect(channel.isBlocked(twinKey))
        #expect(!channel.isBlocked(patKey))
        #expect(!channel.privateModel.isBlocked(peerID: patID))
        let patInfoAfter = channel.privateModel.contactProfileSummary(for: patID, fallbackDisplayName: rows.pat.sender)
        #expect(patInfoAfter.nostrPubkeyHex == patKey)
        #expect(patInfoAfter.canBlock)
    }

    @Test @MainActor
    func aRowFromAKeyThatReadsLikeMineIsNotMine() throws {
        let channel = try LocationChannel(nickname: "sam")
        let myKey = try channel.viewModel.idBridge.deriveIdentity(forGeohash: LocationChannel.geohash).publicKeyHex
        let myLabel = "sam#\(myKey.suffix(4))"

        // The other key also sends my nickname, so its row shows my exact label.
        let fromTwin = try channel.event(from: twin(of: myKey), content: "hello from me", nickname: "sam")
        let twinRow = try #require(channel.hear([fromTwin])[0])
        #expect(twinRow.sender == myLabel)

        // A row that is not mine keeps its mention, direct message and block actions.
        #expect(!channel.uiModel.isSentByCurrentUser(twinRow))
        // My own row, as the send path stamps it, is still mine.
        let ownRow = BitchatMessage(
            sender: myLabel,
            content: "hello",
            timestamp: Date(),
            isRelay: false,
            senderPeerID: PeerID(nostr: myKey)
        )
        #expect(channel.uiModel.isSentByCurrentUser(ownRow))
    }

    @Test @MainActor
    func aSenderWithNoRecordedKeyIsNamedAfterItsOwnKey() throws {
        let channel = try LocationChannel()
        // A row can carry a sender ID before the channel has recorded its key.
        let senderID = PeerID(nostr: patKey)
        #expect(channel.viewModel.fullNostrHex(forSenderPeerID: senderID) == nil)

        #expect(channel.viewModel.geohashDisplayName(for: senderID) == "anon#c0de")
    }

    @Test
    func aSenderIDHoldsTheWholeKeyAndIsNeverReadAsAMeshIdentity() {
        let senderID = PeerID(nostr: patKey)
        #expect(senderID.isGeoChat)
        #expect(senderID.id == "nostr:" + patKey)
        #expect(senderID != PeerID(nostr: twinKey))
        #expect(senderID.isValid)

        // It is as long as a Noise key and all hex, but it is a Nostr key:
        // no fingerprint, short mesh ID or route may be derived from it.
        #expect(senderID.noiseKey == nil)
        #expect(!senderID.isNoiseKeyHex)
        #expect(senderID.toShort() == senderID)
        #expect(senderID.routingData == nil)
    }
}
