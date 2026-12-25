import BitFoundation
import BitLogger
import CoreBluetooth
import Foundation
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// The narrow surface `ChatPublicConversationCoordinator` needs from its owner.
///
/// Follows the `ChatDeliveryContext` / `ChatMediaTransferContext` exemplar:
/// the coordinator depends on the minimal context it actually uses instead of
/// holding an `unowned` back-ref to the whole `ChatViewModel`. Held `weak` so
/// owner teardown can never trap (see
/// `ChatPublicConversationCoordinatorContextTests`). The surface is intentionally large — it
/// documents the coordinator's real coupling to the public timeline, the
/// conversation stores, geohash participants, and the inbound public message
/// pipeline.
@MainActor
protocol ChatPublicConversationContext: ChatIdentityContext {
    // MARK: Channel state
    var currentGeohash: String? { get }

    // MARK: Public conversation store (single-writer intents)
    /// Appends a public message in timestamp order. Returns `false` when a
    /// message with the same ID is already in that conversation.
    @discardableResult
    func appendPublicMessage(_ message: BitchatMessage, to conversationID: ConversationID) -> Bool
    @discardableResult
    func appendPublicMessages(_ messages: [BitchatMessage], to conversationID: ConversationID) -> [BitchatMessage]
    func publicConversationContainsMessage(withID messageID: String, in conversationID: ConversationID) -> Bool
    /// Removes a message by ID from whichever public conversation contains it.
    @discardableResult
    func removePublicMessage(withID messageID: String) -> BitchatMessage?
    /// Removes every matching message from a geohash conversation (block purge).
    func removePublicMessages(fromGeohash geohash: String, where predicate: (BitchatMessage) -> Bool)
    /// Empties a public conversation's timeline (`/clear`).
    func clearPublicConversation(_ conversationID: ConversationID)
    /// Erases the on-disk archive of carried public mesh messages, so clearing
    /// the mesh timeline deletes that history instead of only hiding it.
    func purgeArchivedPublicMessages()

    // MARK: Private chats (block cleanup & message removal)
    /// Removes the peer's chat entirely, including unread state
    /// (single-writer store intent; no-op for unknown peers).
    func removePrivateChat(_ peerID: PeerID)
    /// Removes a message by ID from every private chat containing it,
    /// dropping chats that become empty. Returns the removed message.
    @discardableResult
    func removePrivateMessage(withID messageID: String) -> BitchatMessage?
    func cleanupLocalFile(forMessage message: BitchatMessage)

    // MARK: Geohash participants & presence
    var geoNicknames: [String: String] { get }
    var isTeleported: Bool { get }
    var nostrKeyMapping: [PeerID: String] { get }
    /// Returns the geohash channel a GeoDM peer was opened in, if registered.
    func geohashForGeoDM(_ peerID: PeerID) -> String?
    /// Drops every key mapping that resolves to the given (lowercased) Nostr pubkey.
    func removeNostrKeyMappings(matchingPubkeyHexLowercased hex: String)
    func visibleGeoPeople() -> [GeoPerson]
    func geoParticipantCount(for geohash: String) -> Int
    func removeGeoParticipant(pubkeyHex: String)

    // MARK: Nostr identity & blocking (shared with the other contexts)
    func deriveNostrIdentity(forGeohash geohash: String) throws -> NostrIdentity
    func isNostrBlocked(pubkeyHexLowercased: String) -> Bool
    func setNostrBlocked(_ pubkeyHexLowercased: String, isBlocked: Bool)

    // MARK: Mesh transport
    func meshPeerNicknames() -> [PeerID: String]
    func sendMeshMessage(_ content: String, mentions: [String], messageID: String, timestamp: Date)

    // MARK: Inbound public message processing
    func isMessageBlocked(_ message: BitchatMessage) -> Bool
    func allowPublicMessage(senderKey: String, contentKey: String?) -> Bool
    /// Hides public spam (floods, repeats, link bursts); see `SpamFilter`.
    var spamFilter: SpamFilter { get }
    /// Buffers a visible-channel message for the batched (~80 ms) pipeline
    /// flush, which commits it to `conversationID` in the store.
    func enqueuePublicMessage(_ message: BitchatMessage, to conversationID: ConversationID)
    func cachedStablePeerID(for shortPeerID: PeerID) -> PeerID?

    // MARK: Content dedup & formatting
    func normalizedContentKey(_ content: String) -> String
    func contentTimestamp(forKey key: String) -> Date?
    func recordContentKey(_ key: String, timestamp: Date)
    /// Pre-renders the message so the formatting cache is warm before display.
    func prewarmMessageFormatting(_ message: BitchatMessage)

    // MARK: Notifications
    /// Posts the you-were-mentioned local notification.
    func notifyMention(from sender: String, message: String)
    /// Channel-aware mention notification carrying routing metadata (mesh vs geohash).
    func notifyMention(from sender: String, message: String, channel: ChannelID)
}

extension ChatPublicConversationContext {
    @discardableResult
    func appendPublicMessages(_ messages: [BitchatMessage], to conversationID: ConversationID) -> [BitchatMessage] {
        messages.filter { appendPublicMessage($0, to: conversationID) }
    }

    func notifyMention(from sender: String, message: String, channel: ChannelID) {
        notifyMention(from: sender, message: message)
    }

    func geohashForGeoDM(_ peerID: PeerID) -> String? {
        nil
    }
}

extension ChatViewModel: ChatPublicConversationContext {
    // `unreadPrivateMessages`, `nostrKeyMapping`,
    // `nickname`, `activeChannel`, `currentGeohash`, `geoNicknames`,
    // `myPeerID`, `isTeleported`,
    // `geoParticipantCount(for:)`, `isNostrBlocked(pubkeyHexLowercased:)`,
    // `deriveNostrIdentity(forGeohash:)`, the public conversation store
    // intents (`appendPublicMessage(_:to:)`,
    // `publicConversationContainsMessage(withID:in:)`,
    // `removePublicMessage(withID:)`,
    // `removePublicMessages(fromGeohash:where:)`, and
    // `clearPublicConversation(_:)`)
    // are shared requirements with `ChatDeliveryContext` /
    // `ChatPrivateConversationContext` / `ChatNostrContext` or satisfied by
    // existing `ChatViewModel` members. The members below flatten nested
    // service accesses into intent-named calls.

    func visibleGeoPeople() -> [GeoPerson] {
        participantTracker.getVisiblePeople()
    }

    func removeGeoParticipant(pubkeyHex: String) {
        participantTracker.removeParticipant(pubkeyHex: pubkeyHex)
    }

    func setNostrBlocked(_ pubkeyHexLowercased: String, isBlocked: Bool) {
        identityManager.setNostrBlocked(pubkeyHexLowercased, isBlocked: isBlocked)
        if isBlocked {
            privateConversationCoordinator.pruneBlockedPendingGeohashDMs()
        }
    }

    func meshPeerNicknames() -> [PeerID: String] {
        meshService.getPeerNicknames()
    }

    func sendMeshMessage(_ content: String, mentions: [String], messageID: String, timestamp: Date) {
        meshService.sendMessage(content, mentions: mentions, messageID: messageID, timestamp: timestamp)
    }

    func allowPublicMessage(senderKey: String, contentKey: String?) -> Bool {
        publicRateLimiter.allow(senderKey: senderKey, contentKey: contentKey)
    }

    func enqueuePublicMessage(_ message: BitchatMessage, to conversationID: ConversationID) {
        publicMessagePipeline.enqueue(message, to: conversationID)
    }

    func normalizedContentKey(_ content: String) -> String {
        deduplicationService.normalizedContentKey(content)
    }

    func contentTimestamp(forKey key: String) -> Date? {
        deduplicationService.contentTimestamp(forKey: key)
    }

    func recordContentKey(_ key: String, timestamp: Date) {
        deduplicationService.recordContentKey(key, timestamp: timestamp)
    }

    func prewarmMessageFormatting(_ message: BitchatMessage) {
        _ = formatMessageAsText(message, colorScheme: currentColorScheme)
        _ = message.contentScan
    }

    func notifyMention(from sender: String, message: String) {
        NotificationService.shared.sendMentionNotification(from: sender, message: message)
    }

    func notifyMention(from sender: String, message: String, channel: ChannelID) {
        NotificationService.shared.sendMentionNotification(from: sender, message: message, channel: channel)
    }
}

@MainActor
final class ChatPublicConversationCoordinator: PublicMessagePipelineDelegate {
    private weak var context: (any ChatPublicConversationContext)?

    init(context: any ChatPublicConversationContext) {
        self.context = context
    }

    func visibleGeohashPeople() -> [GeoPerson] {
        context?.visibleGeoPeople() ?? []
    }

    func getVisibleGeoParticipants() -> [CommandGeoParticipant] {
        visibleGeohashPeople().map { CommandGeoParticipant(id: $0.id, displayName: $0.displayName) }
    }

    func geohashParticipantCount(for geohash: String) -> Int {
        context?.geoParticipantCount(for: geohash) ?? 0
    }

    func displayNameForPubkey(_ pubkeyHex: String) -> String {
        displayNameForNostrPubkey(pubkeyHex)
    }

    func isBlocked(_ pubkeyHexLowercased: String) -> Bool {
        context?.isNostrBlocked(pubkeyHexLowercased: pubkeyHexLowercased) ?? false
    }

    func isGeohashUserBlocked(pubkeyHexLowercased: String) -> Bool {
        context?.isNostrBlocked(pubkeyHexLowercased: pubkeyHexLowercased) ?? false
    }

    private func resolvedGeohashBlockDestination(
        for pubkeyHexLowercased: String,
        target: ConversationTarget?
    ) -> (geohash: String?, conversation: ConversationID?) {
        guard let context else { return (nil, nil) }
        switch target {
        case .privateChat(let peerID, _):
            if let registered = context.geohashForGeoDM(peerID), !registered.isEmpty {
                return (registered, .geohash(registered))
            }
            if let registered = context.geohashForGeoDM(PeerID(nostr_: pubkeyHexLowercased)), !registered.isEmpty {
                return (registered, .geohash(registered))
            }
            // Unknown private origins must not emit a timeline notice. A
            // later/current Place cannot be trusted to be this DM's origin.
            return (nil, nil)

        case .publicChannel(let channel):
            if let explicitGeohash = target?.geohash, !explicitGeohash.isEmpty {
                return (explicitGeohash, .geohash(explicitGeohash))
            }
            if let registered = context.geohashForGeoDM(PeerID(nostr_: pubkeyHexLowercased)), !registered.isEmpty {
                return (registered, .geohash(registered))
            }
            return (nil, ConversationID(channelID: channel))

        case nil:
            if let current = context.currentGeohash, !current.isEmpty {
                return (current, .geohash(current))
            }
            if let registered = context.geohashForGeoDM(PeerID(nostr_: pubkeyHexLowercased)), !registered.isEmpty {
                return (registered, .geohash(registered))
            }
            return (nil, nil)
        }
    }

    func blockGeohashUser(
        pubkeyHexLowercased: String,
        displayName: String,
        target: ConversationTarget? = nil
    ) {
        guard let context else { return }
        let hex = pubkeyHexLowercased.lowercased()
        let destination = resolvedGeohashBlockDestination(for: hex, target: target)
        context.setNostrBlocked(hex, isBlocked: true)
        context.removeGeoParticipant(pubkeyHex: hex)

        if let gh = destination.geohash {
            let predicate: (BitchatMessage) -> Bool = { message in
                guard let senderPeerID = message.senderPeerID,
                      senderPeerID.isGeoDM || senderPeerID.isGeoChat else {
                    return false
                }
                if let full = context.nostrKeyMapping[senderPeerID]?.lowercased() {
                    return full == hex
                }
                return false
            }
            context.removePublicMessages(fromGeohash: gh, where: predicate)
        }

        // The store intent no-ops when no such chat exists. Location DM
        // threads are keyed per geohash, so remove each one mapped to `hex`.
        let mappedThreads = context.nostrKeyMapping.compactMap { peerID, pubkey in
            peerID.isGeoDM && pubkey.lowercased() == hex ? peerID : nil
        }
        for peerID in Set(mappedThreads).union([PeerID(nostr_: hex)]) {
            context.removePrivateChat(peerID)
        }

        context.removeNostrKeyMappings(matchingPubkeyHexLowercased: hex)

        let confirmation = String(
            format: String(
                localized: "system.geohash.blocked",
                comment: "System message shown when a user is blocked in geohash chats"
            ),
            locale: .current,
            displayName
        )
        if let conversation = destination.conversation {
            addSystemMessage(confirmation, to: conversation)
        }
    }

    func unblockGeohashUser(
        pubkeyHexLowercased: String,
        displayName: String,
        target: ConversationTarget? = nil
    ) {
        guard let context else { return }
        let hex = pubkeyHexLowercased.lowercased()
        let destination = resolvedGeohashBlockDestination(for: hex, target: target)
        context.setNostrBlocked(pubkeyHexLowercased, isBlocked: false)
        let confirmation = String(
            format: String(
                localized: "system.geohash.unblocked",
                comment: "System message shown when a user is unblocked in geohash chats"
            ),
            locale: .current,
            displayName
        )
        if let conversation = destination.conversation {
            addSystemMessage(confirmation, to: conversation)
        }
    }

    /// Runs once per participant on every roster rebuild, so keep it to one
    /// lowercase copy: `publicKeyHex` is already lowercase.
    func displayNameForNostrPubkey(_ pubkeyHex: String) -> String {
        let suffix = String(pubkeyHex.suffix(4))
        guard let context else { return "anon#\(suffix)" }
        let key = pubkeyHex.lowercased()
        if let geohash = context.currentGeohash,
           let myGeoIdentity = try? context.deriveNostrIdentity(forGeohash: geohash),
           myGeoIdentity.publicKeyHex == key {
            return context.nickname + "#" + suffix
        }
        if let nick = context.geoNicknames[key], !nick.isEmpty {
            return nick + "#" + suffix
        }
        return "anon#\(suffix)"
    }

    func currentPublicSender() -> (name: String, peerID: PeerID) {
        guard let context else { return ("", PeerID(str: "")) }
        var displaySender = context.nickname
        var senderPeerID = context.myPeerID
        if case .location(let channel) = context.activeChannel,
           let identity = try? context.deriveNostrIdentity(forGeohash: channel.geohash) {
            let suffix = String(identity.publicKeyHex.suffix(4))
            displaySender = context.nickname + "#" + suffix
            senderPeerID = PeerID(nostr: identity.publicKeyHex)
        }
        return (displaySender, senderPeerID)
    }

    func removeMessage(withID messageID: String, cleanupFile: Bool = false) {
        guard let context else { return }
        var removedMessage = context.removePublicMessage(withID: messageID)

        if let removedPrivateMessage = context.removePrivateMessage(withID: messageID) {
            removedMessage = removedMessage ?? removedPrivateMessage
        }

        if cleanupFile, let removedMessage {
            context.cleanupLocalFile(forMessage: removedMessage)
        }

    }

    func clearCurrentPublicTimeline() {
        guard let context else { return }
        context.clearPublicConversation(ConversationID(channelID: context.activeChannel))

        // Clearing the mesh timeline also dismisses its archived echoes and
        // local mesh media cache. Clearing a geohash timeline must never wipe
        // mesh/DM outgoing photos or voice notes.
        guard case .mesh = context.activeChannel else { return }
        MeshEchoSettings.clearedThrough = Date()
        archivedEchoKeys.removeAll()
        context.purgeArchivedPublicMessages()

        // The SPM test process shares the real Application Support tree, so this
        // detached deletion can land mid-test under parallel scheduling and flake
        // a file-dependent test. Tests never need the on-disk media cleared.
        guard !TestEnvironment.isRunningTests else { return }

        Task.detached(priority: .utility) {
            do {
                let base = try FileManager.default.url(
                    for: .applicationSupportDirectory,
                    in: .userDomainMask,
                    appropriateFor: nil,
                    create: true
                )
                let filesDir = base.appendingPathComponent("files", isDirectory: true)
                let outgoingDirs = [
                    filesDir.appendingPathComponent("voicenotes/outgoing", isDirectory: true),
                    filesDir.appendingPathComponent("images/outgoing", isDirectory: true),
                    filesDir.appendingPathComponent("files/outgoing", isDirectory: true)
                ]

                for dir in outgoingDirs {
                    if FileManager.default.fileExists(atPath: dir.path) {
                        try? FileManager.default.removeItem(at: dir)
                        try? FileManager.default.createDirectory(
                            at: dir,
                            withIntermediateDirectories: true,
                            attributes: nil
                        )
                    }
                }
            } catch {
                SecureLogger.error("Failed to clear media files: \(error)", category: .session)
            }
        }
    }

    func addSystemMessage(_ content: String, timestamp: Date = Date()) {
        guard let context else { return }
        addSystemMessage(content, to: ConversationID(channelID: context.activeChannel), timestamp: timestamp)
    }

    func addSystemMessage(_ content: String, to conversation: ConversationID, timestamp: Date = Date()) {
        guard let context else { return }
        let systemMessage = BitchatMessage(
            sender: "system",
            content: content,
            timestamp: timestamp,
            isRelay: false
        )
        context.appendPublicMessage(systemMessage, to: conversation)
    }

    func addMeshOnlySystemMessage(_ content: String) {
        guard let context else { return }
        let systemMessage = BitchatMessage(
            sender: "system",
            content: content,
            timestamp: Date(),
            isRelay: false
        )
        context.appendPublicMessage(systemMessage, to: .mesh)
    }

    func addPublicSystemMessage(_ content: String) {
        guard let context else { return }
        let systemMessage = BitchatMessage(
            sender: "system",
            content: content,
            timestamp: Date(),
            isRelay: false
        )
        context.appendPublicMessage(systemMessage, to: ConversationID(channelID: context.activeChannel))
        let contentKey = context.normalizedContentKey(systemMessage.content)
        context.recordContentKey(contentKey, timestamp: systemMessage.timestamp)
    }

    func sendPublicRaw(_ content: String, to targetChannel: ChannelID? = nil) {
        guard let context else { return }
        let resolvedChannel = targetChannel ?? context.activeChannel
        if case .location(let channel) = resolvedChannel {
            // Capture sender nickname and teleport flag synchronously before
            // the async hop so a channel switch never tags the event wrong.
            let capturedNickname = context.nickname
            let capturedTeleported = context.isTeleported
            Task { @MainActor [weak self] in
                guard let context = self?.context else { return }
                do {
                    let identity = try context.deriveNostrIdentity(forGeohash: channel.geohash)
                    let event = try NostrProtocol.createEphemeralGeohashEvent(
                        content: content,
                        geohash: channel.geohash,
                        senderIdentity: identity,
                        nickname: capturedNickname,
                        teleported: capturedTeleported
                    )
                    let targetRelays = GeoRelayDirectory.shared.closestRelays(
                        toGeohash: channel.geohash,
                        count: TransportConfig.nostrGeoRelayCount
                    )
                    guard !targetRelays.isEmpty else {
                        SecureLogger.warning("Geo: no geohash relays available for \(channel.geohash); refusing default-relay fallback", category: .nostr)
                        return
                    }
                    NostrRelayManager.shared.sendEvent(event, to: targetRelays)
                } catch {
                    SecureLogger.error("❌ Failed to send geohash raw message: \(error)", category: .session)
                }
            }
            return
        }

        context.sendMeshMessage(
            content,
            mentions: [],
            messageID: UUID().uuidString,
            timestamp: Date()
        )
    }

    /// - Parameter powBits: validated NIP-13 difficulty of the source Nostr
    ///   event (0 for mesh messages). Sufficient PoW relaxes the per-sender
    ///   rate limit; low/no-PoW events keep the strict limits so old clients
    ///   still get through at normal rates.
    /// Identity keys of the archived echoes seeded into the mesh timeline at
    /// launch. Re-synced copies of others' messages now arrive with the same
    /// derived stable ID (`MeshMessageIdentity`), so the store's insert-by-ID
    /// catches those — but the archive-restored rows themselves carry
    /// `echo-`-prefixed IDs, and self echoes get fresh UUIDs, so this content
    /// identity remains the way to recognize a live copy of an
    /// already-rendered echo.
    private var archivedEchoKeys = Set<String>()

    func registerArchivedEcho(senderPeerID: PeerID?, timestamp: Date, content: String) {
        archivedEchoKeys.insert(Self.archivedEchoKey(senderPeerID: senderPeerID, timestamp: timestamp, content: content))
    }

    static func archivedEchoKey(senderPeerID: PeerID?, timestamp: Date, content: String) -> String {
        // The timestamp is peer-chosen: a wire value near UInt64.max comes
        // back from Date as 2^64, so a trapping UInt64(_:) here would be a
        // remote crash. Anything that isn't an exact UInt64 keys on its
        // Double form instead — still deterministic, which is all the dedup
        // needs.
        let ms = (timestamp.timeIntervalSince1970 * 1000).rounded()
        let msKey = UInt64(exactly: ms).map { String($0) } ?? "\(ms)"
        return "\(senderPeerID?.id ?? "")|\(msKey)|\(content)"
    }

    @discardableResult
    func handlePublicMessage(_ message: BitchatMessage) -> Bool {
        guard let context else { return false }
        if context.isMessageBlocked(message) { return false }

        let isGeo = message.senderPeerID?.isGeoChat == true
        let isSystem = message.sender == "system"
        let shouldRateLimit = !isSystem || message.senderPeerID != nil
        if shouldRateLimit {
            let senderKey = normalizedSenderKey(for: message)
            // Bounded reaction controls toggle per-message chips and legitimately repeat
            // across many peers; enforce sender buckets here while skipping the global
            // content bucket so identical emoji reactions are not dropped before SpamFilter.
            let contentKey: String? = SpamFilter.isReactionControl(message)
                ? nil
                : context.normalizedContentKey(message.content)
            if !context.allowPublicMessage(senderKey: senderKey, contentKey: contentKey) {
                return false
            }
        }

        if !isSystem && message.content.count > 16000 { return false }
        // Empty content never rendered before (the old visible-array enqueue
        // filtered it); with the store as the sole timeline it is dropped
        // outright instead of lingering invisibly in a backing buffer.
        guard message.content.hasNonWhitespaceContent else { return false }

        // Resolve the destination conversation. System messages surface on
        // the active channel (matching their old visible-only routing); geo
        // messages require a current geohash, mesh messages always land in
        // the mesh conversation.
        let destination: ConversationID?
        if isSystem {
            destination = ConversationID(channelID: context.activeChannel)
        } else if isGeo {
            destination = context.currentGeohash.map { .geohash($0.lowercased()) }
        } else {
            destination = .mesh
        }
        guard let destination else { return false }

        // A live copy of a message already rendered as an archived echo
        // (e.g. re-served by a peer's gossip sync) would duplicate the row.
        if destination == .mesh, !isSystem {
            let key = Self.archivedEchoKey(
                senderPeerID: message.senderPeerID,
                timestamp: message.timestamp,
                content: message.content
            )
            if archivedEchoKeys.contains(key) { return false }
        }

        // Local notices carry no sender ID and my own gossip or relay echoes
        // are not spam, so neither is judged. Duplicates of a judged message
        // get its first verdict without being counted again.
        if shouldRateLimit, !isOwnMessage(message) {
            let senderKey = normalizedSenderKey(for: message)
            if context.spamFilter.shouldHide(message, senderKey: senderKey) {
                SecureLogger.debug("🧹 Hiding public spam \(message.id.prefix(8))…", category: .session)
                return false
            }
        }

        let channelMatches: Bool = {
            switch context.activeChannel {
            case .mesh: return !isGeo || isSystem
            case .location: return isGeo || isSystem
            }
        }()

        if channelMatches {
            // Visible-channel arrivals are batched: the pipeline's ~80 ms
            // flush commits them to the store (which dedups by ID), keeping
            // the deliberate UI flush cadence.
            guard !context.publicConversationContainsMessage(withID: message.id, in: destination) else {
                return false
            }
            context.enqueuePublicMessage(message, to: destination)
            return true
        } else {
            // Background-channel arrivals have no rendering observers to
            // batch for; they land in the store immediately.
            return context.appendPublicMessage(message, to: destination)
        }
    }

    enum ActionHapticKind: Equatable {
        case hug
        case slap
    }

    private static func isHiddenReactionControl(_ message: BitchatMessage) -> Bool {
        message.sender != "system" && MessageInteractionCodec.parseReaction(from: message.content) != nil
    }

    func checkForMentions(_ message: BitchatMessage) {
        guard let context, !message.isPrivate else { return }
        guard let mentions = message.mentions, !mentions.isEmpty else { return }
        // Reaction controls collapse into chips or hide as orphans in the UI,
        // so forged targets/emojis (`[react:@me:👍]`) must never trigger mentions.
        guard !Self.isHiddenReactionControl(message) else { return }
        let myNickname = context.nickname.normalizedNickname.lowercased()
        let isGeoMessage = message.senderPeerID?.isGeoChat == true
        var myTokens: Set<String> = [myNickname]

        if isGeoMessage {
            let targetGeohash: String? = {
                if case .location(let channel) = context.activeChannel {
                    return channel.geohash
                }
                return context.currentGeohash
            }()
            if let geohash = targetGeohash,
               let identity = try? context.deriveNostrIdentity(forGeohash: geohash) {
                let suffix = "#" + String(identity.publicKeyHex.suffix(4)).lowercased()
                myTokens.insert(myNickname + suffix)
            }
        } else {
            let meshPeers = context.meshPeerNicknames()
            let collisions = meshPeers.values.filter {
                $0.normalizedNickname.lowercased().hasPrefix(myNickname + "#")
            }
            let suffix = "#" + String(context.myPeerID.id.prefix(4)).lowercased()
            if !collisions.isEmpty {
                myTokens = [myNickname + suffix]
            } else {
                myTokens.insert(myNickname + suffix)
            }
        }

        let isMentioned = mentions.contains { myTokens.contains($0.normalizedNickname.lowercased()) }

        if isMentioned && !isOwnMessage(message) && !context.spamFilter.wasHidden(messageID: message.id) {
            let mentionChannel: ChannelID = {
                if isGeoMessage {
                    if case .location(let channel) = context.activeChannel {
                        return .location(channel)
                    }
                    if let geohash = context.currentGeohash {
                        return .location(GeohashChannel(level: GeohashCoverage.level(forLength: geohash.count), geohash: geohash))
                    }
                }
                return .mesh
            }()
            SecureLogger.info("🔔 Mention from \(message.sender)", category: .session)
            context.notifyMention(from: message.sender, message: message.content, channel: mentionChannel)
        }
    }

    func actionHapticKind(for message: BitchatMessage) -> ActionHapticKind? {
        guard let context else { return nil }
        // Fast reject: almost no message is a hug or slap action; avoid
        // geohash identity lookup and token allocations on ordinary chat traffic.
        let hasHugEmoji = message.content.contains("🫂")
        let hasSlapEmoji = message.content.contains("🐟")
        guard hasHugEmoji || hasSlapEmoji else { return nil }
        guard !Self.isHiddenReactionControl(message) else { return nil }
        guard !context.spamFilter.wasHidden(messageID: message.id) else { return nil }
        guard !isOwnMessage(message) else { return nil }

        var tokens: [String] = [context.nickname]
        switch context.activeChannel {
        case .location(let channel):
            if let identity = try? context.deriveNostrIdentity(forGeohash: channel.geohash) {
                tokens.append(context.nickname + "#" + String(identity.publicKeyHex.suffix(4)))
            }
        case .mesh:
            break
        }

        if hasHugEmoji && (tokens.contains { message.content.contains("hugs \($0)") } || message.content.contains("hugs you")) {
            return .hug
        }
        if hasSlapEmoji && (tokens.contains { message.content.contains("slaps \($0) around") } || message.content.contains("slaps you around")) {
            return .slap
        }
        return nil
    }

    func sendHapticFeedback(for message: BitchatMessage) {
        #if os(iOS)
        guard UIApplication.shared.applicationState == .active else { return }
        switch actionHapticKind(for: message) {
        case .hug:
            let impactFeedback = UIImpactFeedbackGenerator(style: .medium)
            impactFeedback.prepare()

            for i in 0..<8 {
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + Double(i) * TransportConfig.uiBatchDispatchStaggerSeconds
                ) {
                    impactFeedback.impactOccurred()
                }
            }
        case .slap:
            let impactFeedback = UIImpactFeedbackGenerator(style: .heavy)
            impactFeedback.prepare()
            impactFeedback.impactOccurred()
        case nil:
            break
        }
        #endif
    }

    func pipeline(_: PublicMessagePipeline, normalizeContent content: String) -> String {
        context?.normalizedContentKey(content) ?? ""
    }

    func pipeline(_: PublicMessagePipeline, contentTimestampForKey key: String) -> Date? {
        context?.contentTimestamp(forKey: key)
    }

    func pipeline(_: PublicMessagePipeline, recordContentKey key: String, timestamp: Date) {
        context?.recordContentKey(key, timestamp: timestamp)
    }

    func pipeline(_: PublicMessagePipeline, commit message: BitchatMessage, to conversationID: ConversationID) -> Bool {
        context?.appendPublicMessage(message, to: conversationID) ?? false
    }

    func pipeline(
        _: PublicMessagePipeline,
        commitBatch messages: [BitchatMessage],
        to conversationID: ConversationID
    ) -> [BitchatMessage] {
        context?.appendPublicMessages(messages, to: conversationID) ?? []
    }

    func pipelinePrewarmMessage(_: PublicMessagePipeline, message: BitchatMessage) {
        context?.prewarmMessageFormatting(message)
    }
}

private extension ChatPublicConversationCoordinator {
    func normalizedSenderKey(for message: BitchatMessage) -> String {
        if let senderPeerID = message.senderPeerID {
            if senderPeerID.isGeoChat || senderPeerID.isGeoDM {
                let full = (context?.nostrKeyMapping[senderPeerID] ?? senderPeerID.bare).lowercased()
                return "nostr:" + full
            } else if senderPeerID.id.count == 16,
                      let full = context?.cachedStablePeerID(for: senderPeerID)?.id.lowercased() {
                return "noise:" + full
            } else {
                return "mesh:" + senderPeerID.id.lowercased()
            }
        }
        return "name:" + message.sender.lowercased()
    }

    /// Whether I wrote an inbound message (a gossip replay of my mesh text, or
    /// a relay echo of my geochat text), by its sender ID rather than its
    /// display name, so a namesake's mention or hug still reaches me.
    func isOwnMessage(_ message: BitchatMessage) -> Bool {
        guard let context else { return false }
        return message.isOwn(
            myPeerID: context.myPeerID,
            // The ID my own public rows carry in the active channel.
            myGeoChatPeerID: currentPublicSender().peerID
        )
    }
}
