import BitLogger
import Combine
import Foundation

/// Dependencies for location notes, allowing tests to stub relay/identity behavior.

@MainActor
extension LocationNotesManager {
    // MARK: - Publishing (Posts, NIP-10 Replies, NIP-25 Reactions)

    /// Signs synchronously and publishes a kind-1 Place Feed post or NIP-10
    /// reply. Supports dual-posture identity: `.placePersona` (unlinkable
    /// per-geohash key, default) or `.publicHandle` (persistent primary key,
    /// published to both geo relays and default relays), with automatic BLE
    /// gateway uplink when internet relays are unreachable.
    @discardableResult
    func sendFeedPost(
        content: String,
        nickname: String,
        expiresAt: Date? = nil,
        urgent: Bool = false,
        teleported: Bool = false,
        replyTo: NostrProtocol.ThreadReference? = nil,
        identityMode: PostingIdentityMode = .placePersona,
        attachments: [NostrProtocol.MediaAttachment] = []
    ) -> Bool {
        guard let trimmed = content.trimmedOrNilIfEmpty else { return false }
        let relays = dependencies.relayLookup(geohash, TransportConfig.nostrGeoRelayCount)

        let identity: NostrIdentity
        do {
            switch identityMode {
            case .placePersona:
                identity = try dependencies.deriveIdentity(geohash)
                ownPubkey = identity.publicKeyHex.lowercased()
            case .publicHandle:
                guard let persistent = try dependencies.publicIdentity() else {
                    throw NostrError.cryptographicFailure
                }
                identity = persistent
                ownPublicPubkey = persistent.publicKeyHex.lowercased()
            }
        } catch {
            SecureLogger.error("LocationNotesManager: failed to derive identity: \(error)", category: .nostr)
            errorMessage = Strings.failedToSend(error.localizedDescription)
            return false
        }

        let mirrorToDefaultRelays = (identityMode == .publicHandle)

        do {
            let event = try NostrProtocol.createGeohashTextNote(
                content: trimmed,
                geohash: geohash,
                senderIdentity: identity,
                nickname: nickname,
                expiresAt: expiresAt,
                urgent: urgent,
                replyTo: replyTo,
                teleported: teleported,
                attachments: attachments,
                createdAt: dependencies.now()
            )
            let canSendToRelays = dependencies.activationAllowed() && !relays.isEmpty
            let hasConnectedRelays = canSendToRelays && dependencies.anyRelayConnected(relays)
            let uplinked = !hasConnectedRelays
                && dependencies.uplinkViaMesh(event, geohash, mirrorToDefaultRelays)
            guard canSendToRelays || uplinked else {
                state = relays.isEmpty ? .noRelays : .connecting
                errorMessage = Strings.noRelays
                return false
            }
            if canSendToRelays && mirrorToDefaultRelays {
                dependencies.sendToDefaultRelays(event)
            }
            publishAndEcho(
                event: event,
                relays: canSendToRelays ? relays : [],
                content: trimmed,
                nickname: nickname,
                expiresAt: expiresAt,
                urgent: urgent,
                teleported: teleported,
                replyTo: replyTo,
                attachments: attachments
            )
            return true
        } catch {
            SecureLogger.error("LocationNotesManager: failed to send feed note: \(error)", category: .nostr)
            errorMessage = Strings.failedToSend(error.localizedDescription)
            return false
        }
    }

    private func publishAndEcho(
        event: NostrEvent,
        relays: [String],
        content: String,
        nickname: String,
        expiresAt: Date?,
        urgent: Bool,
        teleported: Bool,
        replyTo: NostrProtocol.ThreadReference?,
        attachments: [NostrProtocol.MediaAttachment] = []
    ) {
        if !relays.isEmpty {
            publish(event, to: relays, geohash: geohash)
        }
        let normalizedID = event.id.lowercased()
        let powDifficulty = NostrProtocol.validatedPoWDifficulty(idHex: event.id, tags: event.tags)
        let echo = Note(
            id: normalizedID,
            pubkey: event.pubkey.lowercased(),
            content: content,
            createdAt: Date(timeIntervalSince1970: TimeInterval(event.created_at)),
            nickname: nickname,
            geohash: geohash,
            expiresAt: expiresAt,
            isUrgent: urgent,
            rootEventID: replyTo?.rootEventID,
            replyToEventID: replyTo?.replyEventID,
            powDifficulty: powDifficulty,
            isTeleported: teleported,
            attachments: attachments
        )
        recordNoteID(normalizedID)
        if let rootID = echo.rootEventID {
            insertReplySorted(echo, forRootID: rootID)
        } else {
            insertNoteSorted(echo)
            enforceMemoryCap()
        }
        if echo.expiresAt != nil {
            armExpiryPruneTimerIfNeeded()
        }
        state = .ready
        errorMessage = nil
    }

    /// Toggles a NIP-25 emoji reaction on a note. Adding publishes a kind-7
    /// reaction (with automatic BLE gateway uplink when relays are offline);
    /// removing sends a geohash-tagged NIP-09 deletion of our own kind-7 event.
    @discardableResult
    func toggleReaction(emoji: String, on note: Note) -> Bool {
        guard let normalizedEmoji = NostrProtocol.normalizeReactionContent(emoji) else {
            return false
        }
        let relays = dependencies.relayLookup(geohash, TransportConfig.nostrGeoRelayCount)
        do {
            let identity = try dependencies.deriveIdentity(geohash)
            let ownHex = identity.publicKeyHex.lowercased()
            ownPubkey = ownHex
            let targetID = note.id.lowercased()
            let key = Self.reactionTargetKey(targetID: targetID, emoji: normalizedEmoji)

            let byEmoji = reactionActorsByTarget[targetID, default: [:]]
            let actors = byEmoji[normalizedEmoji, default: []]

            // Match either per-place identity or public handle so toggling off
            // a reaction originally created under `.publicHandle` deletes it
            // cleanly instead of publishing a duplicate under `ownHex`.
            let existingOwnActor: (hex: String, signer: NostrIdentity)? = {
                if actors.contains(ownHex) {
                    return (ownHex, identity)
                }
                if let publicIdentity = try? dependencies.publicIdentity(),
                   actors.contains(publicIdentity.publicKeyHex.lowercased()) {
                    return (publicIdentity.publicKeyHex.lowercased(), publicIdentity)
                }
                return nil
            }()

            if let existing = existingOwnActor {
                guard dependencies.activationAllowed(), !relays.isEmpty else {
                    state = relays.isEmpty ? .noRelays : .connecting
                    errorMessage = Strings.noRelays
                    return false
                }
                // Toggle off: remove locally and emit geohash-tagged NIP-09 deletion.
                removeReaction(targetID: targetID, emoji: normalizedEmoji, actorPubkey: existing.hex)

                if let reactionEventID = ownReactionEventIDs.removeValue(forKey: key) {
                    reactionMetaByEventID.removeValue(forKey: reactionEventID)
                    recordDeletedEventID(reactionEventID)
                    let deletion = try NostrProtocol.createDeleteEvent(
                        ofEventID: reactionEventID,
                        senderIdentity: existing.signer,
                        geohash: geohash
                    )
                    publish(deletion, to: relays, geohash: geohash)
                }
                return true
            } else {
                let reactionEvent = try NostrProtocol.createGeohashReactionEvent(
                    emoji: normalizedEmoji,
                    targetEventID: targetID,
                    targetAuthorPubkey: note.pubkey,
                    geohash: geohash,
                    senderIdentity: identity,
                    createdAt: dependencies.now()
                )
                let canSendToRelays = dependencies.activationAllowed() && !relays.isEmpty
                let hasConnectedRelays = canSendToRelays && dependencies.anyRelayConnected(relays)
                // Reactions are signed per geohash and never mirrored.
                let uplinked = !hasConnectedRelays && dependencies.uplinkViaMesh(reactionEvent, geohash, false)
                guard canSendToRelays || uplinked else {
                    state = relays.isEmpty ? .noRelays : .connecting
                    errorMessage = Strings.noRelays
                    return false
                }
                if canSendToRelays {
                    publish(reactionEvent, to: relays, geohash: geohash)
                }
                let reactionID = reactionEvent.id.lowercased()
                recordReactionEventID(reactionID)
                applyReaction(
                    targetID: targetID,
                    emoji: normalizedEmoji,
                    actorPubkey: ownHex,
                    eventID: reactionID
                )
                return true
            }
        } catch {
            SecureLogger.error("LocationNotesManager: failed to toggle reaction: \(error)", category: .nostr)
            errorMessage = Strings.failedToSend(error.localizedDescription)
            return false
        }
    }

    /// Whether the note was published by either this device's per-geohash
    /// identity or its persistent public handle (and can be deleted with NIP-09).
    func isOwnNote(_ note: Note) -> Bool {
        isOwnPubkey(note.pubkey)
    }

    private func publish(_ event: NostrEvent, to relays: [String], geohash targetGeohash: String) {
        if let sendGeoEvent = dependencies.sendGeoEvent {
            sendGeoEvent(event, relays, targetGeohash)
        } else {
            dependencies.sendEvent(event, relays)
        }
    }

    /// Requests NIP-09 deletion of one of our own notes (top-level or reply) and removes it locally.
    @discardableResult
    func delete(note: Note) -> Bool {
        guard isOwnNote(note) else { return false }
        let relays = dependencies.relayLookup(geohash, TransportConfig.nostrGeoRelayCount)
        guard dependencies.activationAllowed(), !relays.isEmpty else {
            state = relays.isEmpty ? .noRelays : .connecting
            errorMessage = Strings.noRelays
            return false
        }
        do {
            let usedPublicHandle = ownPublicPubkey.map { note.pubkey.lowercased() == $0.lowercased() } ?? false
            let identity: NostrIdentity
            if usedPublicHandle, let persistent = try dependencies.publicIdentity() {
                identity = persistent
            } else {
                identity = try dependencies.deriveIdentity(geohash)
            }
            let targetGeohash = note.geohash.isEmpty ? geohash : note.geohash
            let deletion = try NostrProtocol.createDeleteEvent(
                ofEventID: note.id,
                senderIdentity: identity,
                geohash: targetGeohash
            )
            publish(deletion, to: relays, geohash: targetGeohash)
            if usedPublicHandle {
                dependencies.sendToDefaultRelays(deletion)
            }
            // Record in deletedEventIDs so neither relay replays nor pull-to-refresh
            // can resurrect the note before relays finish honoring NIP-09.
            recordDeletedEventID(note.id.lowercased())
            if let rootID = note.rootEventID {
                var thread = repliesByRootID[rootID] ?? []
                thread.removeAll { $0.id == note.id }
                liveNoteIDs.remove(note.id)
                if thread.isEmpty {
                    repliesByRootID.removeValue(forKey: rootID)
                } else {
                    repliesByRootID[rootID] = thread
                }
            } else {
                notes.removeAll { $0.id == note.id }
                liveRootNoteIDs.remove(note.id)
                liveNoteIDs.remove(note.id)
            }
            return true
        } catch {
            SecureLogger.error("LocationNotesManager: failed to delete note: \(error)", category: .nostr)
            return false
        }
    }

    /// Enforces defensive memory cap on notes array (keeps newest) and prunes
    /// reaction/reply tracking for evicted notes so memory stays bounded.
    func enforceMemoryCap() {
        if notes.count > maxNotesInMemory {
            let removed = notes.count - maxNotesInMemory
            var evictedTargetIDs: Set<String> = []
            for evictedNote in notes.suffix(removed) {
                let id = evictedNote.id.lowercased()
                evictedTargetIDs.insert(id)
                liveRootNoteIDs.remove(evictedNote.id)
                liveNoteIDs.remove(evictedNote.id)
                if let thread = repliesByRootID.removeValue(forKey: id) {
                    for reply in thread {
                        evictedTargetIDs.insert(reply.id.lowercased())
                        liveNoteIDs.remove(reply.id)
                    }
                }
            }
            if repliesByRootID.count < Self.maxTrackedReplyThreads {
                nextReplyOrphanSweepAt = Self.maxTrackedReplyThreads
            }
            notes = Array(notes.prefix(maxNotesInMemory))
            pruneReactionState(forEvictedTargetIDs: evictedTargetIDs)
            SecureLogger.debug("LocationNotesManager: trimmed \(removed) old notes (cap: \(maxNotesInMemory))", category: .nostr)
        }
    }

    func pruneReactionState(forEvictedTargetIDs evictedTargetIDs: Set<String>) {
        guard !evictedTargetIDs.isEmpty else { return }
        for targetID in evictedTargetIDs {
            reactionActorsByTarget.removeValue(forKey: targetID)
            reactionEmojiOrderByTarget.removeValue(forKey: targetID)
            reactionsByNoteID.removeValue(forKey: targetID)
        }
        if reactionActorsByTarget.count < Self.maxTrackedReactionTargets {
            nextReactionOrphanSweepAt = Self.maxTrackedReactionTargets
        }
        if !reactionMetaByEventID.isEmpty {
            reactionMetaByEventID = reactionMetaByEventID.filter { !evictedTargetIDs.contains($0.value.targetID) }
        }
        if !ownReactionEventIDs.isEmpty {
            ownReactionEventIDs = ownReactionEventIDs.filter { key, _ in
                guard let sep = key.firstIndex(of: "\u{0}") else { return true }
                return !evictedTargetIDs.contains(String(key[..<sep]))
            }
        }
    }
}
