//
// ChatViewModel+ChannelAndPeerActions.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitLogger
import BitFoundation
import Foundation
import SwiftUI
import Combine
import CommonCrypto
import CoreBluetooth
#if os(iOS)
import UIKit
#endif
import UniformTypeIdentifiers


@MainActor
extension ChatViewModel {
    // MARK: - Nickname Management

    func loadNickname() {
        if let savedNickname = userDefaults.string(forKey: nicknameKey) {
            nickname = savedNickname.trimmed
        } else {
            nickname = "anon\(Int.random(in: 1000...9999))"
            saveNickname()
        }
    }

    func saveNickname() {
        userDefaults.set(nickname, forKey: nicknameKey)
        // Persist nickname; no need to force synchronize

        // Send announce with new nickname to all peers
        meshService.sendBroadcastAnnounce()
    }

    func validateAndSaveNickname() {
        nickname = nickname.trimmedOrNilIfEmpty ?? "anon\(Int.random(in: 1000...9999))"
        saveNickname()
    }

    // MARK: - Blocked Users Management (Delegated to PeerStateManager)

    /// Check if a peer has unread messages, including messages stored under stable Noise keys and temporary Nostr peer IDs
    @MainActor
    func hasUnreadMessages(for peerID: PeerID, unreadPeerIDs: Set<PeerID>? = nil) -> Bool {
        peerIdentityCoordinator.hasUnreadMessages(for: peerID, unreadPrivateMessages: unreadPeerIDs)
    }

    // MARK: - Public Key and Identity Management

    @MainActor
    func isPeerBlocked(_ peerID: PeerID) -> Bool {
        peerIdentityCoordinator.isPeerBlocked(peerID)
    }

    // Helper method to update selectedPrivateChatPeer if fingerprint matches
    @MainActor
    func updatePrivateChatPeerIfNeeded() {
        peerIdentityCoordinator.updatePrivateChatPeerIfNeeded()
    }

    // MARK: - Message Sending

    /// Sends a message through the BitChat network.
    /// - Parameter content: The message content to send
    /// - Note: Automatically handles command processing if content starts with '/'
    ///         Routes to private chat if one is selected, otherwise broadcasts
    @MainActor
    func sendMessage(_ content: String) {
        outgoingCoordinator.sendMessage(content)
    }

    /// Sends a 👋 to the mesh channel regardless of the active channel.
    @MainActor
    func sendMeshWave() {
        outgoingCoordinator.sendMeshWave()
    }

    // MARK: - Geohash Participants

    @MainActor
    func isSelfSender(peerID: PeerID?, displayName: String?) -> Bool {
        guard let peerID else { return false }
        if peerID == meshService.myPeerID { return true }
        guard peerID.isGeoDM || peerID.isGeoChat else { return false }
        guard let gh = currentGeohash,
              let myIdentity = geohashIdentity(for: gh) else { return false }

        let myPubkeyHex = myIdentity.publicKeyHex.lowercased()
        if let mapped = nostrKeyMapping[peerID]?.lowercased(), mapped == myPubkeyHex {
            return true
        }
        if peerID == PeerID(nostr: myIdentity.publicKeyHex) {
            return true
        }
        let suffix = myIdentity.publicKeyHex.suffix(4)
        let expected = (nickname + "#" + suffix).lowercased()
        if let display = displayName?.lowercased(), display == expected {
            return true
        }

        return false
    }

    /// This device's identity in `geohash`'s location channel, through the
    /// `cachedGeohashIdentity` slot the message formatter shares (cleared on
    /// panic), so per-row callers pay no derivation.
    @MainActor
    func geohashIdentity(for geohash: String) -> NostrIdentity? {
        if let cached = cachedGeohashIdentity, cached.geohash == geohash {
            return cached.identity
        }
        guard let identity = try? idBridge.deriveIdentity(forGeohash: geohash) else { return nil }
        cachedGeohashIdentity = (geohash, identity)
        return identity
    }

    // MARK: - Public helpers

    /// Return the current, pruned, sorted people list for the active geohash without mutating state.
    @MainActor
    func visibleGeohashPeople() -> [GeoPerson] {
        publicConversationCoordinator.visibleGeohashPeople()
    }

    /// CommandContextProvider conformance - returns visible geo participants
    func getVisibleGeoParticipants() -> [CommandGeoParticipant] {
        publicConversationCoordinator.getVisibleGeoParticipants()
    }
    /// Returns the current participant count for a specific geohash, using the 5-minute activity window.
    @MainActor
    func geohashParticipantCount(for geohash: String) -> Int {
        publicConversationCoordinator.geohashParticipantCount(for: geohash)
    }

    // MARK: - GeohashParticipantContext Protocol

    func displayNameForPubkey(_ pubkeyHex: String) -> String {
        publicConversationCoordinator.displayNameForPubkey(pubkeyHex)
    }

    func isBlocked(_ pubkeyHexLowercased: String) -> Bool {
        publicConversationCoordinator.isBlocked(pubkeyHexLowercased)
    }

    // Geohash block helpers
    @MainActor
    func isGeohashUserBlocked(pubkeyHexLowercased: String) -> Bool {
        publicConversationCoordinator.isGeohashUserBlocked(pubkeyHexLowercased: pubkeyHexLowercased)
    }
    @MainActor
    func blockGeohashUser(
        pubkeyHexLowercased: String,
        displayName: String,
        target: ConversationTarget? = nil
    ) {
        publicConversationCoordinator.blockGeohashUser(
            pubkeyHexLowercased: pubkeyHexLowercased,
            displayName: displayName,
            target: target
        )
    }
    @MainActor
    func unblockGeohashUser(
        pubkeyHexLowercased: String,
        displayName: String,
        target: ConversationTarget? = nil
    ) {
        publicConversationCoordinator.unblockGeohashUser(
            pubkeyHexLowercased: pubkeyHexLowercased,
            displayName: displayName,
            target: target
        )
    }

    // Mesh (Noise identity) block helpers. Unlike the `/block <nickname>`
    // command, these resolve and persist the block by the peer's stable
    // fingerprint (derived from `peerID`), so the exact tapped peer is
    // (un)blocked — unambiguous across nickname collisions and functional for
    // offline peers that can no longer be resolved through the mesh service.
    @MainActor
    func blockMeshPeer(peerID: PeerID, displayName: String) {
        setMeshPeerBlocked(peerID, blocked: true, displayName: displayName)
    }

    @MainActor
    func unblockMeshPeer(peerID: PeerID, displayName: String) {
        setMeshPeerBlocked(peerID, blocked: false, displayName: displayName)
    }

    @MainActor
    private func setMeshPeerBlocked(_ peerID: PeerID, blocked: Bool, displayName: String) {
        guard let fingerprint = unifiedPeerService.setBlocked(peerID, blocked: blocked) else {
            addCommandOutput(
                String(
                    format: String(
                        localized: blocked ? "system.mesh.block_failed" : "system.mesh.unblock_failed",
                        comment: "System message shown when a mesh peer cannot be blocked or unblocked"
                    ),
                    locale: .current,
                    displayName
                )
            )
            return
        }
        if blocked {
            nostrPeerRouteStore.removeRoute(forFingerprint: fingerprint)
        }
        syncDirectNostrRoutes()
        addCommandOutput(
            String(
                format: String(
                    localized: blocked ? "system.mesh.blocked" : "system.mesh.unblocked",
                    comment: "System message shown when a mesh peer is blocked or unblocked"
                ),
                locale: .current,
                displayName
            )
        )
    }

    func displayNameForNostrPubkey(_ pubkeyHex: String) -> String {
        publicConversationCoordinator.displayNameForNostrPubkey(pubkeyHex)
    }

    @MainActor
    func nicknameForPeer(_ peerID: PeerID) -> String {
        peerIdentityCoordinator.nicknameForPeer(peerID)
    }

    @MainActor
    func removeMessage(withID messageID: String, cleanupFile: Bool = false) {
        publicConversationCoordinator.removeMessage(withID: messageID, cleanupFile: cleanupFile)
    }

    /// Add a local system message to a private chat (no network send)
    @MainActor
    func addLocalPrivateSystemMessage(_ content: String, to peerID: PeerID) {
        let systemMessage = BitchatMessage(
            sender: "system",
            content: content,
            timestamp: Date(),
            isRelay: false,
            originalSender: nil,
            isPrivate: true,
            recipientNickname: meshService.peerNickname(peerID: peerID),
            senderPeerID: meshService.myPeerID
        )
        appendPrivateMessage(systemMessage, to: peerID)
    }

    // MARK: - Bluetooth State Management

    /// Updates the Bluetooth state and shows appropriate alerts
    /// - Parameter state: The current Bluetooth manager state
    @MainActor
    func updateBluetoothState(_ state: CBManagerState) {
        bluetoothState = state
        let alertUpdate = ChatBluetoothAlertPolicy.update(for: state)
        showBluetoothAlert = alertUpdate.isPresented
        if let message = alertUpdate.message {
            bluetoothAlertMessage = message
        }
    }

    // MARK: - Private Chat Management

    /// Initiates a private chat session with a peer.
    /// - Parameter peerID: The peer's ID to start chatting with
    /// - Note: Switches the UI to private chat mode and loads message history
    @MainActor
    func startPrivateChat(with peerID: PeerID) {
        peerIdentityCoordinator.startPrivateChat(with: peerID)
    }

    @MainActor
    func endPrivateChat() {
        peerIdentityCoordinator.endPrivateChat()
    }

    @MainActor
    @objc func handlePeerStatusUpdate(_: Notification) {
        peerIdentityCoordinator.handlePeerStatusUpdate()
    }

    @objc func handleFavoriteStatusChanged(_ notification: Notification) {
        peerIdentityCoordinator.handleFavoriteStatusChanged(notification)
        groupCoordinator.refreshMemberNostrRoutingFromFavorites()
        syncDirectNostrRoutes()
    }

    /// Rebuilds supplemental 1:1 Nostr DM routes from mutual-DM key exchanges
    /// (`nostrPeerRouteStore`) and shared encrypted private groups (`groupStore`),
    /// pushing them to `NostrTransport` and keeping default Nostr relay
    /// activation alive when any hybrid route exists.
    func syncDirectNostrRoutes() {
        var routes: [PeerID: String] = [:]
        let myFingerprint = myNoiseFingerprint()

        // 1. Learned mutual-DM Nostr routes (cryptographically bound over Noise).
        for (noiseKey, route) in nostrPeerRouteStore.routes {
            let fingerprint = noiseKey.sha256Fingerprint()
            guard !identityManager.isBlocked(fingerprint: fingerprint),
                  !identityManager.isNostrBlocked(pubkeyHexLowercased: route.nostrPubkeyHex) else { continue }
            routes[PeerID(hexData: noiseKey)] = route.nostrPubkeyHex
            routes[PeerID(publicKey: noiseKey)] = route.nostrPubkeyHex
        }

        // 2. Shared encrypted private-group members with known Nostr pubkeys.
        for group in groupStore.groups {
            for member in group.members where member.fingerprint != myFingerprint {
                guard !identityManager.isBlocked(fingerprint: member.fingerprint),
                      let pubkeyHex = FavoritesPersistenceService.nostrPubkeyHex(from: member.nostrPubkeyHex),
                      !identityManager.isNostrBlocked(pubkeyHexLowercased: pubkeyHex) else { continue }
                let shortID = PeerID(str: String(member.fingerprint.prefix(16)))
                if routes[shortID] == nil {
                    routes[shortID] = pubkeyHex
                }
                if let identity = identityManager.getCryptoIdentitiesByPeerIDPrefix(shortID)
                    .first(where: { $0.fingerprint == member.fingerprint }) {
                    let fullID = PeerID(hexData: identity.publicKey)
                    if routes[fullID] == nil {
                        routes[fullID] = pubkeyHex
                    }
                }
            }
        }

        // 3. External NIP-17 account DM peers without a Noise identity or geohash.
        for (peerID, rawPubkey) in nostrKeyMapping where peerID.isGeoDM && geoDMGeohashByPeerID[peerID] == nil {
            guard let pubkeyHex = FavoritesPersistenceService.nostrPubkeyHex(from: rawPubkey),
                  !identityManager.isNostrBlocked(pubkeyHexLowercased: pubkeyHex),
                  NostrPeerInteropStore.shared.mode(forPubkeyHex: pubkeyHex) == .standardNIP17Plaintext else {
                continue
            }
            if routes[peerID] == nil {
                routes[peerID] = pubkeyHex
            }
        }

        messageRouter.nostrTransport?.updateAdditionalNostrRoutes(routes)
        let hasHybridNostr = groupStore.hasActiveMultiMemberGroup || !routes.isEmpty
        if networkActivationAllowed && !TestEnvironment.isRunningTests {
            NetworkActivationService.shared.setHasNostrGroups(hasHybridNostr)
            if hasHybridNostr && NetworkActivationService.shared.activationAllowed {
                ensureNostrMessageHandlingSubscribed()
            }
        }
    }

    /// Precomputes the set of 16-hex short peer IDs reachable via shared
    /// encrypted groups so list rebuilds don't scan every group on every row.
    func groupNostrShortPeerIDs() -> Set<String> {
        let myFingerprint = myNoiseFingerprint()
        var shortIDs: Set<String> = []
        for group in groupStore.groups {
            for member in group.members {
                guard member.fingerprint != myFingerprint,
                      FavoritesPersistenceService.nostrPubkeyHex(from: member.nostrPubkeyHex) != nil else {
                    continue
                }
                shortIDs.insert(String(member.fingerprint.prefix(16)))
            }
        }
        return shortIDs
    }

    /// True when `peerID` has a known 1:1 Nostr route via mutual favorite,
    /// mutual-DM Noise exchange, or shared encrypted group membership.
    func hasDirectNostrRoute(for peerID: PeerID, precomputedGroupShortIDs: Set<String>? = nil) -> Bool {
        if let nostr = messageRouter.nostrTransport, nostr.isPeerReachable(peerID) {
            return true
        }
        if nostrPeerRouteStore.nostrPubkeyHex(forPeerID: peerID) != nil {
            return true
        }
        let short = peerID.toShort()
        if let precomputedGroupShortIDs {
            return precomputedGroupShortIDs.contains(short.id)
        }
        let myFingerprint = myNoiseFingerprint()
        for group in groupStore.groups {
            if group.members.contains(where: {
                $0.fingerprint != myFingerprint
                    && String($0.fingerprint.prefix(16)) == short.id
                    && FavoritesPersistenceService.nostrPubkeyHex(from: $0.nostrPubkeyHex) != nil
            }) {
                return true
            }
        }
        return false
    }

}
