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
    /// - Returns: Whether the outgoing coordinator accepted the message for processing.
    @discardableResult
    @MainActor
    func sendMessage(_ content: String) -> Bool {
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
            handleTriBandPeerBlocked(peerID)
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

    @MainActor
    func handleTriBandPeerBlocked(_ peerID: PeerID) {
        let cancelledWiFiTransferIDs = TriBandRadioCoordinator.shared.handlePeerBlocked(peerID)
        failBlockedWiFiMediaTransfers(cancelledWiFiTransferIDs)
    }

    @MainActor
    func failBlockedWiFiMediaTransfers(_ transferIDs: [String]) {
        for transferID in transferIDs {
            for messageID in mediaTransferCoordinator.transferIdToMessageIDs[transferID] ?? [] {
                mediaTransferCoordinator.handleMediaSendFailure(
                    messageID: messageID,
                    reason: mediaTransferCoordinator.privateMediaNotDeliveredReason
                )
            }
        }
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
        guard !isPanicResetting else { return }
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

    /// Returns the cryptographically verified `(pubkeyHex, noisePublicKey)` pair
    /// for `member` in `group` ONLY when:
    /// 1. `member` cryptographically proved ownership of `pubkeyHex` via a bidirectional
    ///    Ed25519 + BIP-340 Schnorr `SignedNostrBinding` in `groupStore` (never an
    ///    unverified third-party `GroupStatePayload.memberRouting` assertion), and
    /// 2. `identityManager` holds a verified `CryptoIdentity` for `member.fingerprint`
    ///    whose Ed25519 `signingPublicKey` matches `member.signingKey` (so a rogue
    ///    group creator cannot pair a victim's Noise fingerprint with a fake signing key), and
    /// 3. `pubkeyHex` is not already bound to a different Noise static key in
    ///    `FavoritesPersistenceService` or `nostrPeerRouteStore`.
    func verifiedGroupMemberNostrBinding(
        for member: GroupMember,
        in group: BitchatGroup,
        myFingerprint: String? = nil
    ) -> (pubkeyHex: String, noisePublicKey: Data)? {
        guard let pubkeyHex = groupStore.verifiedMemberNostrPubkeyHex(inGroup: group.groupID, member: member),
              member.fingerprint != (myFingerprint ?? myNoiseFingerprint()) else {
            return nil
        }
        let shortID = PeerID(str: String(member.fingerprint.prefix(16)))
        guard let identity = identityManager.getCryptoIdentitiesByPeerIDPrefix(shortID)
            .first(where: { $0.fingerprint == member.fingerprint }),
              identity.signingPublicKey == member.signingKey else {
            return nil
        }
        if let favoriteOwner = FavoritesPersistenceService.shared.noisePublicKey(forNostrPubkey: pubkeyHex),
           favoriteOwner != identity.publicKey {
            return nil
        }
        if let routeOwner = nostrPeerRouteStore.noisePublicKey(forNostrPubkey: pubkeyHex),
           routeOwner != identity.publicKey {
            return nil
        }
        return (pubkeyHex, identity.publicKey)
    }

    func verifiedGroupMemberDirectNostrRoute(
        for member: GroupMember,
        in group: BitchatGroup
    ) -> (pubkeyHex: String, noisePublicKey: Data)? {
        guard !identityManager.isBlocked(fingerprint: member.fingerprint),
              let verified = verifiedGroupMemberNostrBinding(for: member, in: group),
              !identityManager.isNostrBlocked(pubkeyHexLowercased: verified.pubkeyHex) else {
            return nil
        }
        return verified
    }

    /// Builds a single per-refresh lookup table of verified group-member Nostr
    /// bindings so `UnifiedPeerService.updatePeers()` performs O(1) contact checks.
    func verifiedGroupMemberNostrBindingSnapshot() -> UnifiedPeerService.VerifiedNostrBindingSnapshot {
        let groups = groupStore.groups
        guard !groups.isEmpty else { return .empty }
        var byFingerprint: [String: [String]] = [:]
        var byShortPeerID: [PeerID: [String]] = [:]
        var cachedMyFingerprint: String?
        for group in groups {
            for member in group.members {
                guard groupStore.verifiedMemberNostrPubkeyHex(inGroup: group.groupID, member: member) != nil else {
                    continue
                }
                let localFP = cachedMyFingerprint ?? {
                    let fp = myNoiseFingerprint()
                    cachedMyFingerprint = fp
                    return fp
                }()
                guard let verified = verifiedGroupMemberNostrBinding(
                    for: member,
                    in: group,
                    myFingerprint: localFP
                ) else {
                    continue
                }
                if !(byFingerprint[member.fingerprint]?.contains(verified.pubkeyHex) ?? false) {
                    byFingerprint[member.fingerprint, default: []].append(verified.pubkeyHex)
                }
                if member.fingerprint.count >= 16 {
                    let shortID = PeerID(str: String(member.fingerprint.prefix(16)))
                    if !(byShortPeerID[shortID]?.contains(verified.pubkeyHex) ?? false) {
                        byShortPeerID[shortID, default: []].append(verified.pubkeyHex)
                    }
                }
            }
        }
        guard !byFingerprint.isEmpty else { return .empty }
        return UnifiedPeerService.VerifiedNostrBindingSnapshot(
            byFingerprint: byFingerprint,
            byShortPeerID: byShortPeerID
        )
    }

    /// Cryptographically proven Nostr pubkeys (`SignedNostrBinding`) for `peerID`
    /// across shared groups, retained even when a key is Nostr-blocked so BLE
    /// favorite controls and toggles still enforce the Nostr blocklist after
    /// `computedDirectNostrRoutes()` removes the active DM route.
    func verifiedGroupMemberNostrPubkeys(
        for peerID: PeerID,
        resolvedFingerprint: String? = nil
    ) -> [String] {
        let targetNoiseKey: Data? = (peerID.prefix == .empty || peerID.prefix == .noise) && peerID.isNoiseKeyHex
            ? peerID.noiseKey.flatMap {
                $0.count == FavoritesPersistenceService.expectedNoiseKeyLength ? $0 : nil
            }
            : nil
        let effectiveFingerprint = resolvedFingerprint
            ?? targetNoiseKey.map { unifiedPeerService.cachedFingerprint(forNoiseKey: $0) }
        let targetShortID: PeerID? = (effectiveFingerprint == nil && (peerID.prefix == .empty || peerID.prefix == .noise))
            ? peerID.toShort()
            : nil
        guard effectiveFingerprint != nil || targetShortID != nil else { return [] }

        var result: [String] = []
        var cachedMyFingerprint: String?
        for group in groupStore.groups {
            for member in group.members {
                if let effectiveFingerprint {
                    guard member.fingerprint == effectiveFingerprint else { continue }
                } else if let targetShortID {
                    guard String(member.fingerprint.prefix(16)) == targetShortID.id else { continue }
                }
                guard groupStore.verifiedMemberNostrPubkeyHex(inGroup: group.groupID, member: member) != nil else {
                    continue
                }
                let localFP = cachedMyFingerprint ?? {
                    let fp = myNoiseFingerprint()
                    cachedMyFingerprint = fp
                    return fp
                }()
                guard let verified = verifiedGroupMemberNostrBinding(
                    for: member,
                    in: group,
                    myFingerprint: localFP
                ) else {
                    continue
                }
                if let targetNoiseKey, verified.noisePublicKey != targetNoiseKey {
                    continue
                }
                if !result.contains(verified.pubkeyHex) {
                    result.append(verified.pubkeyHex)
                }
            }
        }
        return result
    }

    /// Computes supplemental 1:1 Nostr DM routes from verified per-peer sources only.
    func computedDirectNostrRoutes() -> [PeerID: String] {
        var routes: [PeerID: String] = [:]

        // 1. Learned mutual-DM Nostr routes (cryptographically bound over Noise).
        if !isStealthMode {
            for (noiseKey, route) in nostrPeerRouteStore.routes {
                let fingerprint = noiseKey.sha256Fingerprint()
                guard !identityManager.isBlocked(fingerprint: fingerprint),
                      !identityManager.isNostrBlocked(pubkeyHexLowercased: route.nostrPubkeyHex) else { continue }
                routes[PeerID(hexData: noiseKey)] = route.nostrPubkeyHex
                routes[PeerID(publicKey: noiseKey)] = route.nostrPubkeyHex
            }
        }

        // 2. Shared encrypted private-group members whose Nostr pubkeys were
        //    cryptographically proven by the member itself (`SignedNostrBinding`).
        for group in groupStore.groups {
            for member in group.members {
                guard let verified = verifiedGroupMemberDirectNostrRoute(for: member, in: group) else {
                    continue
                }
                let shortID = PeerID(str: String(member.fingerprint.prefix(16)))
                if routes[shortID] == nil {
                    routes[shortID] = verified.pubkeyHex
                }
                let fullID = PeerID(hexData: verified.noisePublicKey)
                if routes[fullID] == nil {
                    routes[fullID] = verified.pubkeyHex
                }
            }
        }

        // 3. Peers known through the account mailbox without a Noise identity.
        // Iterate only interop-tracked pubkeys instead of scanning the full
        // `nostrKeyMapping` dictionary (which also holds ephemeral geohash speakers).
        for (rawPubkey, _) in NostrPeerInteropStore.shared.allModes() {
            guard let pubkeyHex = FavoritesPersistenceService.nostrPubkeyHex(from: rawPubkey) else {
                continue
            }
            let peerID = PeerID(nostr_: pubkeyHex)
            guard geoDMGeohashByPeerID[peerID] == nil,
                  let mappedRaw = nostrKeyMapping[peerID],
                  FavoritesPersistenceService.nostrPubkeyHex(from: mappedRaw) == pubkeyHex,
                  !identityManager.isNostrBlocked(pubkeyHexLowercased: pubkeyHex) else {
                continue
            }
            if routes[peerID] == nil {
                routes[peerID] = pubkeyHex
            }
        }

        return routes
    }

    /// True when at least one verified 1:1 Nostr route exists OR the user belongs
    /// to an authorized multi-member group (locally created/participated, or created
    /// by a user-favorited / verified 1:1 Nostr contact). Unsolicited BLE `groupInvite`s
    /// from strangers never auto-activate Nostr/Tor on a mesh-only device.
    func shouldActivateHybridNostr(forRoutes routes: [PeerID: String]) -> Bool {
        if !routes.isEmpty {
            return true
        }
        let myFingerprint = myNoiseFingerprint()
        return groupStore.groups.contains { group in
            guard group.members.count > 1 else { return false }
            if group.creatorFingerprint == myFingerprint
                || groupStore.isLocallyParticipated(groupID: group.groupID) {
                return true
            }
            let creatorFP = group.creatorFingerprint
            guard !identityManager.isBlocked(fingerprint: creatorFP) else { return false }
            if let fav = FavoritesPersistenceService.shared.favorite(forFingerprint: creatorFP),
               fav.relationship.isFavorite {
                return true
            }
            if !isStealthMode, nostrPeerRouteStore.route(forFingerprint: creatorFP) != nil {
                return true
            }
            return false
        }
    }

    /// Rebuilds supplemental 1:1 Nostr DM routes from mutual-DM key exchanges
    /// (`nostrPeerRouteStore`) and member-proven group bindings (`groupStore`),
    /// pushing them to `NostrTransport` and keeping default Nostr relay
    /// activation alive when authorized hybrid Nostr activity exists.
    func syncDirectNostrRoutes() {
        let routes = computedDirectNostrRoutes()
        if let addedRoutes = messageRouter.nostrTransport?.updateAdditionalNostrRoutes(routes) {
            for peerID in addedRoutes {
                messageRouter.flushOutbox(for: peerID)
            }
        }
        let hasHybridNostr = shouldActivateHybridNostr(forRoutes: routes)
        if networkActivationAllowed && !TestEnvironment.isRunningTests {
            NetworkActivationService.shared.setHasNostrGroups(hasHybridNostr)
            if hasHybridNostr && NetworkActivationService.shared.activationAllowed {
                ensureNostrMessageHandlingSubscribed()
            }
        }
    }

    /// Precomputes the set of 16-hex short peer IDs reachable via member-proven
    /// shared encrypted group bindings so list rebuilds don't scan every group per row.
    func groupNostrShortPeerIDs() -> Set<String> {
        var shortIDs: Set<String> = []
        for group in groupStore.groups {
            for member in group.members {
                guard verifiedGroupMemberDirectNostrRoute(for: member, in: group) != nil else {
                    continue
                }
                shortIDs.insert(String(member.fingerprint.prefix(16)))
            }
        }
        return shortIDs
    }

    /// True when `peerID` has a known 1:1 Nostr route via mutual favorite,
    /// mutual-DM Noise exchange, or member-proven shared encrypted group binding.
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
        for group in groupStore.groups {
            if group.members.contains(where: { member in
                String(member.fingerprint.prefix(16)) == short.id
                    && verifiedGroupMemberDirectNostrRoute(for: member, in: group) != nil
            }) {
                return true
            }
        }
        return false
    }

}
