import BitFoundation
import BitLogger
import Foundation

/// The narrow surface `ChatLifecycleCoordinator` needs from its owner.
///
/// Follows the `ChatDeliveryContext` / `ChatMediaTransferContext` exemplar:
/// the coordinator depends on the minimal context it actually uses instead of
/// holding an `unowned` back-ref to the whole `ChatViewModel`. Held `weak` so
/// owner teardown can never trap (see `ChatLifecycleCoordinatorContextTests`).
@MainActor
protocol ChatLifecycleContext: ChatIdentityContext, ChatDirectMessageStoreContext {
    // MARK: Chat & receipt state
    var unreadPrivateMessages: Set<PeerID> { get }
    var selectedPrivateChatPeer: PeerID? { get }
    var isAppActive: Bool { get }
    var sendReadReceiptsEnabled: Bool { get }
    var nostrKeyMapping: [PeerID: String] { get }
    /// Originating geohash bound to a GeoDM conversation, if recorded.
    func geohashForGeoDM(_ peerID: PeerID) -> String?
    /// Authenticated aliases bound to `peerID` (unprefixed 64-hex Noise key and
    /// non-GeoDM `nostr_<16hex>` account-DM alias), matching unread badge resolution.
    func peerUnreadAliases(for peerID: PeerID) -> (noiseKeyPeerID: PeerID?, nostrPeerID: PeerID?)
    /// Whether Nostr network activation permits sending a GeoDM read receipt now.
    var canSendGeohashReadReceipt: Bool { get }
    /// Whether the read of `messageID` in `peerID`'s thread is handled (READ
    /// sent or withheld). Location and account Nostr threads keep their own
    /// records, so the same ID in another identity's thread is a separate read.
    func hasHandledRead(_ messageID: String, in peerID: PeerID) -> Bool
    /// Records that a READ for `messageID` in `peerID`'s thread is being sent.
    /// Returns `false` when one was already recorded — the caller must skip sending.
    @discardableResult
    func markReadReceiptSent(_ messageID: String, in peerID: PeerID) -> Bool
    /// Records the read of `messageID` in `peerID`'s thread as handled without
    /// a READ (receipts off). Returns `false` when the read was already recorded.
    @discardableResult
    func markReadReceiptWithheld(_ messageID: String, in peerID: PeerID) -> Bool
    /// The owner-level read pass (chat manager + receipts); used for the
    /// delayed re-run after the app becomes active.
    func markPrivateMessagesAsRead(from peerID: PeerID)
    /// Clears the chat's unread state in the private chat manager. Sends no READ.
    func markChatAsRead(from peerID: PeerID)
    /// Schedules main-actor work after a UI-timing delay. Injected so tests
    /// can run the work synchronously instead of polling wall-clock queues.
    func scheduleOnMainAfter(_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void)

    // MARK: Peers & sessions
    func peerNickname(for peerID: PeerID) -> String?
    /// The peer's current entry in the unified peer service, if known.
    func unifiedPeer(for peerID: PeerID) -> BitchatPeer?
    func noiseSessionState(for peerID: PeerID) -> LazyHandshakeState
    func isPeerBlocked(_ peerID: PeerID) -> Bool
    func isNostrBlocked(pubkeyHexLowercased: String) -> Bool
    func stopMeshServices()
    /// Re-reads the transport's current Bluetooth state and updates the alert UI.
    func refreshBluetoothState()

    // MARK: Routing & receipts
    func routePrivateMessage(_ content: String, to peerID: PeerID, recipientNickname: String, messageID: String)
    @discardableResult
    func routeReadReceipt(_ receipt: ReadReceipt, to peerID: PeerID) -> Bool
    func sendGeohashReadReceipt(_ messageID: String, toRecipientHex recipientHex: String, from identity: NostrIdentity)
    func sendGeohashReadReceipt(_ messageID: String, toRecipientHex recipientHex: String, from identity: NostrIdentity, in peerID: PeerID)
    @discardableResult
    func sendAccountReadReceipt(_ messageID: String, toRecipientHex recipientHex: String, in peerID: PeerID) -> Bool

    // MARK: Nostr & geohash
    func deriveNostrIdentity(forGeohash geohash: String) throws -> NostrIdentity

    // MARK: Identity persistence
    /// Forces the identity manager to persist its state now.
    func forceSaveIdentity()
    /// Confirms the Noise identity key is still present in the keychain.
    @discardableResult
    func verifyIdentityKeyExists() -> Bool
}

extension ChatLifecycleContext {
    func sendGeohashReadReceipt(
        _ messageID: String,
        toRecipientHex recipientHex: String,
        from identity: NostrIdentity,
        in _: PeerID
    ) {
        sendGeohashReadReceipt(messageID, toRecipientHex: recipientHex, from: identity)
    }
}

extension ChatViewModel: ChatLifecycleContext {
    // `messages`, `privateMessages(for:)`, `unreadPrivateMessages`,
    // `selectedPrivateChatPeer`, `nickname`, `myPeerID`, `activeChannel`,
    // `nostrKeyMapping`, `hasHandledRead(_:in:)`, `markReadReceiptSent(_:in:)`,
    // `markReadReceiptWithheld(_:in:)`, `markPrivateMessagesAsRead(from:)`,
    // `appendPrivateMessage(_:to:)`, `markPrivateChatRead(_:)`,
    // `peerNickname(for:)`, `unifiedPeer(for:)`, `noiseSessionState(for:)`,
    // the routing/ack members, and
    // `deriveNostrIdentity(forGeohash:)`
    // are shared requirements with the other contexts or satisfied by
    // existing `ChatViewModel` members. The members below flatten nested
    // service accesses into intent-named calls.

    func markChatAsRead(from peerID: PeerID) {
        privateChatManager.markAsRead(from: peerID)
    }

    func peerUnreadAliases(for peerID: PeerID) -> (noiseKeyPeerID: PeerID?, nostrPeerID: PeerID?) {
        peerIdentityCoordinator.peerUnreadAliases(for: peerID)
    }

    var canSendGeohashReadReceipt: Bool {
        // Require network activation AND at least one connected DM relay so
        // offline GeoDM reads stay unmarked instead of entering
        // NostrRelayManager's bounded in-memory send queue (cap 200), where
        // evicted or pre-termination receipts would be permanently lost.
        // ChatViewModelBootstrapper re-scans the open chat when
        // `$isDMRelayConnected` or `$activationAllowed` becomes true.
        isNostrDMRelayConnected()
    }

    @discardableResult
    func sendAccountReadReceipt(_ messageID: String, toRecipientHex recipientHex: String, in peerID: PeerID) -> Bool {
        let normalizedHex = FavoritesPersistenceService.nostrPubkeyHex(from: recipientHex)
            ?? recipientHex.lowercased()
        guard canSendGeohashReadReceipt,
              !normalizedHex.isEmpty,
              !isNostrBlocked(pubkeyHexLowercased: normalizedHex),
              !nostrKeyMapping.contains(where: { key, value in
                  value.caseInsensitiveCompare(normalizedHex) == .orderedSame && isPeerBlocked(key)
              }),
              let identity = currentNostrIdentity() else {
            return false
        }
        if let mappedNoiseKey = FavoritesPersistenceService.shared.noisePublicKey(forNostrPubkey: normalizedHex)
            ?? nostrPeerRouteStore.noisePublicKey(forNostrPubkey: normalizedHex),
           isPeerBlocked(PeerID(hexData: mappedNoiseKey)) {
            return false
        }
        sendNostrReadReceipt(messageID, toRecipientHex: normalizedHex, from: identity, in: peerID, isGeohashDM: false)
        return true
    }

    func scheduleOnMainAfter(_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            Task { @MainActor in
                work()
            }
        }
    }

    func stopMeshServices() {
        #if os(iOS)
        // On iOS, `applicationWillTerminate` fires during OS background
        // termination as well as user force-quit (where iOS tears down BLE on
        // its own). Calling `stopScan`/`stopAdvertising`/`cancelPeripheralConnection`
        // here clears CoreBluetooth State Restoration and stops iOS from
        // relaunching bitchat when a nearby peer appears.
        if let backgroundLifecycle = meshService as? MeshBackgroundLifecycleControlling {
            backgroundLifecycle.prepareForSystemTerminationPreservingRestoration()
            return
        }
        #endif
        meshService.stopServices()
    }

    func refreshBluetoothState() {
        if let radio = meshService as? BluetoothStateReporting {
            updateBluetoothState(radio.getCurrentBluetoothState())
        }
    }

    func forceSaveIdentity() {
        identityManager.forceSave()
    }

    @discardableResult
    func verifyIdentityKeyExists() -> Bool {
        keychain.verifyIdentityKeyExists()
    }
}

@MainActor
final class ChatLifecycleCoordinator {
    static let screenshotDebounceSeconds: TimeInterval = 1.5
    private weak var context: (any ChatLifecycleContext)?
    private let now: () -> Date
    private var lastScreenshotNotificationAtByPeer: [PeerID: Date] = [:]
    private var activeReadPassGeneration: UInt64 = 0
    private var pendingActiveReadPeer: PeerID?

    init(
        context: any ChatLifecycleContext,
        now: @escaping () -> Date = Date.init
    ) {
        self.context = context
        self.now = now
    }

    func handleDidBecomeActive() {
        guard let context else { return }
        context.refreshBluetoothState()
        activeReadPassGeneration &+= 1
        pendingActiveReadPeer = nil

        guard let peerID = context.selectedPrivateChatPeer else { return }

        markPrivateMessagesAsRead(from: peerID)

        // Group chats have no wire read receipts; local unread was cleared above.
        guard !peerID.isGroup else { return }

        pendingActiveReadPeer = peerID
        let generation = activeReadPassGeneration
        context.scheduleOnMainAfter(TransportConfig.uiAnimationMediumSeconds) { [weak self] in
            guard let self,
                  self.activeReadPassGeneration == generation,
                  let scheduledPeerID = self.pendingActiveReadPeer else { return }
            self.pendingActiveReadPeer = nil
            guard let context = self.context,
                  context.isAppActive,
                  context.selectedPrivateChatPeer == scheduledPeerID else { return }
            context.markPrivateMessagesAsRead(from: scheduledPeerID)
        }
    }

    func resetForPanic() {
        activeReadPassGeneration &+= 1
        pendingActiveReadPeer = nil
        lastScreenshotNotificationAtByPeer.removeAll(keepingCapacity: false)
    }

    func handleScreenshotCaptured() {
        guard let context else { return }
        let currentTime = now()
        pruneExpiredScreenshotNotifications(at: currentTime)

        // Public channels never announce screenshots. The old broadcast told
        // everyone in radio range — and, on geohash channels, public Nostr
        // relays, permanently — that this nickname was present and active
        // here right now. Documenting something (or someone) is a core use
        // of a protest app; it must not out the person doing it. Screenshot
        // notices remain a DM-only courtesy between the two people involved.
        guard let peerID = context.selectedPrivateChatPeer else { return }

        if let lastSent = lastScreenshotNotificationAtByPeer[peerID] {
            let elapsed = currentTime.timeIntervalSince(lastSent)
            if elapsed >= 0, elapsed < Self.screenshotDebounceSeconds {
                return
            }
        }

        let screenshotMessage = "* \(context.nickname) took a screenshot *"
        // Only echo "you took a screenshot" when the peer was actually
        // notified — the unconditional echo used to imply a notice that
        // frequently was never sent (no established session).
        if sendPrivateScreenshotNotificationIfPossible(screenshotMessage, to: peerID) {
            lastScreenshotNotificationAtByPeer[peerID] = currentTime
            appendPrivateScreenshotNotice(for: peerID)
        }
    }

    private func pruneExpiredScreenshotNotifications(at currentTime: Date) {
        guard !lastScreenshotNotificationAtByPeer.isEmpty else { return }
        var expiredPeers: [PeerID] = []
        for (peer, sentAt) in lastScreenshotNotificationAtByPeer {
            let elapsed = currentTime.timeIntervalSince(sentAt)
            if elapsed < 0 || elapsed >= Self.screenshotDebounceSeconds {
                expiredPeers.append(peer)
            }
        }
        if expiredPeers.count == lastScreenshotNotificationAtByPeer.count {
            lastScreenshotNotificationAtByPeer.removeAll(keepingCapacity: true)
        } else {
            for peer in expiredPeers {
                lastScreenshotNotificationAtByPeer.removeValue(forKey: peer)
            }
        }
    }

    func saveIdentityState() {
        guard let context else { return }
        context.forceSaveIdentity()
        context.verifyIdentityKeyExists()
    }

    func applicationWillTerminate() {
        guard let context else { return }
        context.stopMeshServices()
        saveIdentityState()
    }

    func markPrivateMessagesAsRead(from peerID: PeerID) {
        guard let context else { return }
        context.markChatAsRead(from: peerID)

        // Group chats are keyed under a virtual group_ peerID; no member IS the
        // conversation peer, so the receipt loops below (which gate on
        // senderPeerID == peerID) must never emit a read/delivered receipt for
        // one. This guard makes that explicit so a future refactor of the
        // receipt matching can't silently start leaking receipts into groups.
        guard !peerID.isGroup else { return }

        let resolvedAliases = resolvedReadAliases(for: peerID)
        for alias in resolvedAliases.allUnreadAliases
        where alias != peerID && context.unreadPrivateMessages.contains(alias) {
            context.markPrivateChatRead(alias)
        }

        let accountMode = NostrPeerInteropStore.shared.accountDMMode(
            for: peerID, mappedPubkey: context.nostrKeyMapping[peerID], geohash: context.geohashForGeoDM(peerID)
        )
        if accountMode?.expectsPlaintextRumor == true { return }
        if peerID.isGeoDM && accountMode == nil {
            // GeoDMs are always handled exclusively on the Nostr path — never
            // fall through into BLE/favorite routing even when the active
            // channel is `.mesh` or read receipts are disabled.
            guard context.isAppActive else { return }
            guard context.sendReadReceiptsEnabled else {
                // Receipts are off: record each read as handled, so turning
                // receipts on later (or leaving Stealth Mode) never sends a
                // READ for it after the fact.
                for message in context.privateMessages(for: peerID)
                where message.senderPeerID == peerID && !message.isRelay {
                    context.markReadReceiptWithheld(message.id, in: peerID)
                }
                return
            }
            guard context.canSendGeohashReadReceipt,
                  let recipientHex = context.nostrKeyMapping[peerID],
                  !context.isNostrBlocked(
                      pubkeyHexLowercased: FavoritesPersistenceService.nostrPubkeyHex(from: recipientHex)
                          ?? recipientHex.lowercased()
                  ),
                  NostrPeerInteropStore.shared.mode(forPubkeyHex: recipientHex)?.expectsPlaintextRumor != true else {
                return
            }
            // Only the thread's own geohash signs, never the active channel's.
            guard let geohash = context.geohashForGeoDM(peerID),
                  let identity = try? context.deriveNostrIdentity(forGeohash: geohash) else {
                return
            }

            let messages = context.privateMessages(for: peerID)
            for message in messages where message.senderPeerID == peerID && !message.isRelay {
                guard !context.hasHandledRead(message.id, in: peerID) else { continue }

                SecureLogger.debug(
                    "GeoDM: sending READ for mid=\(message.id.prefix(8))… to=\(recipientHex.prefix(8))…",
                    category: .session
                )
                context.sendGeohashReadReceipt(
                    message.id,
                    toRecipientHex: recipientHex,
                    from: identity,
                    in: peerID
                )
                context.markReadReceiptSent(message.id, in: peerID)
            }
            return
        }

        let noiseKeyHex = resolvedAliases.noiseKeyPeerID
        let shortAlias = resolvedAliases.shortAlias
        let nostrAlias = resolvedAliases.nostrAlias

        // Unread state is already cleared above; only emit wire read receipts
        // when the app is active in the foreground and the user's privacy
        // posture permits read receipts. With receipts off, each read is
        // recorded as handled instead, so turning receipts on later (or
        // leaving Stealth Mode) never sends a READ for it after the fact.
        guard context.isAppActive else { return }
        let sendsReadReceipts = context.sendReadReceiptsEnabled

        // No Nostr-key gate here: the router picks whatever transport can
        // reach the peer (mesh included), so read receipts must flow for
        // non-favorite mesh peers too. The router drops receipts it can't route.

        // A full-key conversation can contain mesh rows whose sender IDs stay short.
        let shortPeerID = peerID.toShort()
        for message in getPrivateChatMessages(for: peerID) {
            guard let senderPeerID = message.senderPeerID,
                  senderPeerID == peerID || senderPeerID == noiseKeyHex
                      || senderPeerID == shortPeerID || senderPeerID == shortAlias
                      || senderPeerID == nostrAlias,
                  !message.isRelay else {
                continue
            }

            // A row from a not yet folded account Nostr alias keeps that
            // thread's READ scope.
            let readThread = senderPeerID == nostrAlias ? senderPeerID : peerID
            guard !context.hasHandledRead(message.id, in: readThread) else { continue }
            guard sendsReadReceipts else {
                context.markReadReceiptWithheld(message.id, in: readThread)
                continue
            }

            let receipt = ReadReceipt(
                originalMessageID: message.id,
                readerID: context.myPeerID,
                readerNickname: context.nickname
            )
            let recipientPeerID = (peerID.prefix == .empty && peerID.isHex)
                ? peerID
                : (context.unifiedPeer(for: peerID)?.peerID ?? noiseKeyHex ?? peerID)

            // Only record the receipt as sent when it actually left via a
            // reachable transport; a dropped receipt stays unmarked so the
            // next read scan retries it instead of burning it forever. When no
            // direct/BLE route is reachable (for example a one-sided favorite
            // or non-mutual peer who DMed our account mailbox), fall back to a
            // recipient-less account READ on `.nostrDM`.
            if context.routeReadReceipt(receipt, to: recipientPeerID) {
                context.markReadReceiptSent(message.id, in: readThread)
            } else if context.geohashForGeoDM(readThread) == nil,
                      context.geohashForGeoDM(peerID) == nil,
                      let recipientHex = context.nostrKeyMapping[readThread] ?? context.nostrKeyMapping[peerID],
                      !isAccountReadFallbackBlocked(
                          peerID: peerID,
                          recipientPeerID: recipientPeerID,
                          senderPeerID: senderPeerID,
                          readThread: readThread,
                          aliases: resolvedAliases,
                          recipientHex: recipientHex,
                          in: context
                      ),
                      NostrPeerInteropStore.shared.mode(forPubkeyHex: recipientHex)?.expectsPlaintextRumor != true,
                      context.sendAccountReadReceipt(message.id, toRecipientHex: recipientHex, in: readThread) {
                context.markReadReceiptSent(message.id, in: readThread)
            }
        }
    }

    func getPrivateChatMessages(for peerID: PeerID) -> [BitchatMessage] {
        guard let context else { return [] }
        let primary = context.privateMessages(for: peerID)
        var visited: Set<PeerID> = [peerID]
        var extraMessages: [[BitchatMessage]] = []

        for alias in resolvedReadAliases(for: peerID).allUnreadAliases where visited.insert(alias).inserted {
            let aliasMessages = context.privateMessages(for: alias)
            if !aliasMessages.isEmpty {
                extraMessages.append(aliasMessages)
            }
        }

        // Fast zero-copy path: when no alias thread holds messages, the primary
        // conversation's messages are already deduplicated and timestamp-ordered.
        guard !extraMessages.isEmpty else {
            return primary
        }

        var combined = primary
        for chunk in extraMessages {
            combined.append(contentsOf: chunk)
        }

        var bestByID: [String: BitchatMessage] = [:]
        bestByID.reserveCapacity(combined.count)
        for message in combined {
            if let existing = bestByID[message.id] {
                let existingRank = deliveryStatusRank(existing.deliveryStatus)
                let candidateRank = deliveryStatusRank(message.deliveryStatus)
                if candidateRank > existingRank || (candidateRank == existingRank && message.timestamp > existing.timestamp) {
                    bestByID[message.id] = message
                }
            } else {
                bestByID[message.id] = message
            }
        }

        return bestByID.values.sorted { $0.timestamp < $1.timestamp }
    }
}

private extension ChatLifecycleCoordinator {
    struct ResolvedReadAliases {
        let noiseKeyPeerID: PeerID?
        let shortAlias: PeerID?
        let nostrAlias: PeerID?

        var allUnreadAliases: [PeerID] {
            [noiseKeyPeerID, shortAlias, nostrAlias].compactMap { $0 }
        }
    }

    func resolvedReadAliases(for peerID: PeerID) -> ResolvedReadAliases {
        guard let context else {
            return ResolvedReadAliases(noiseKeyPeerID: nil, shortAlias: nil, nostrAlias: nil)
        }
        let contextAliases = context.peerUnreadAliases(for: peerID)
        let noiseKeyPeerID: PeerID? = contextAliases.noiseKeyPeerID ?? {
            if (peerID.prefix == .empty || peerID.prefix == .noise),
               peerID.isNoiseKeyHex,
               let noiseKey = peerID.noiseKey,
               noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
                return PeerID(hexData: noiseKey)
            }
            if let peer = context.unifiedPeer(for: peerID),
               peer.noisePublicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
                return PeerID(hexData: peer.noisePublicKey)
            }
            return nil
        }()
        let shortAlias = noiseKeyPeerID?.toShort()
        return ResolvedReadAliases(
            noiseKeyPeerID: noiseKeyPeerID,
            shortAlias: shortAlias,
            nostrAlias: contextAliases.nostrPeerID
        )
    }

    func isAccountReadFallbackBlocked(
        peerID: PeerID,
        recipientPeerID: PeerID,
        senderPeerID: PeerID,
        readThread: PeerID,
        aliases: ResolvedReadAliases,
        recipientHex: String,
        in context: any ChatLifecycleContext
    ) -> Bool {
        let normalizedHex = FavoritesPersistenceService.nostrPubkeyHex(from: recipientHex)
            ?? recipientHex.lowercased()
        if !normalizedHex.isEmpty,
           context.isNostrBlocked(pubkeyHexLowercased: normalizedHex) {
            return true
        }
        var checked: Set<PeerID> = []
        let candidates: [PeerID?] = [
            peerID,
            recipientPeerID,
            senderPeerID,
            readThread,
            aliases.noiseKeyPeerID,
            aliases.shortAlias,
            aliases.nostrAlias
        ]
        for candidate in candidates.compactMap({ $0 }) where checked.insert(candidate).inserted {
            if context.isPeerBlocked(candidate) {
                return true
            }
        }
        return false
    }

    /// Returns whether the notice actually went out, so the caller can keep
    /// the local echo honest.
    func sendPrivateScreenshotNotificationIfPossible(_ message: String, to peerID: PeerID) -> Bool {
        guard let context, let peerNickname = context.peerNickname(for: peerID) else { return false }

        let sessionState = context.noiseSessionState(for: peerID)
        switch sessionState {
        case .established:
            context.routePrivateMessage(
                message,
                to: peerID,
                recipientNickname: peerNickname,
                messageID: UUID().uuidString
            )
            return true

        case .none, .failed, .handshakeQueued, .handshaking:
            SecureLogger.debug(
                "Skipping screenshot notification to \(peerID) - no established session",
                category: .security
            )
            return false
        }
    }

    func appendPrivateScreenshotNotice(for peerID: PeerID) {
        guard let context else { return }
        let notice = BitchatMessage(
            sender: "system",
            content: String(localized: "system.screenshot.you", defaultValue: "you took a screenshot", comment: "Local system line after your screenshot notice was sent to the DM peer"),
            timestamp: Date(),
            isRelay: false,
            originalSender: nil,
            isPrivate: true,
            recipientNickname: context.peerNickname(for: peerID),
            senderPeerID: context.myPeerID
        )

        context.appendPrivateMessage(notice, to: peerID)
    }

    func deliveryStatusRank(_ status: DeliveryStatus) -> Int {
        switch status {
        case .notSentYet: return 0
        case .failed: return 1
        case .sending: return 2
        case .carried: return 3
        case .sent: return 4
        case .partiallyDelivered: return 5
        case .delivered: return 6
        case .read: return 7
        }
    }
}
