import BitFoundation
import BitLogger
import Foundation

/// The narrow surface `ChatLifecycleCoordinator` needs from its owner.
///
/// Follows the `ChatDeliveryContext` exemplar: the coordinator depends on the
/// minimal context it actually uses instead of holding an `unowned` back-ref
/// to the whole `ChatViewModel`. This keeps the coordinator independently
/// testable (see `ChatLifecycleCoordinatorContextTests`) and makes its true
/// dependencies explicit.
@MainActor
protocol ChatLifecycleContext: ChatIdentityContext, ChatDirectMessageStoreContext {
    // MARK: Chat & receipt state
    var unreadPrivateMessages: Set<PeerID> { get }
    var selectedPrivateChatPeer: PeerID? { get }
    var isAppActive: Bool { get }
    var sendReadReceiptsEnabled: Bool { get }
    var sentReadReceipts: Set<String> { get }
    var nostrKeyMapping: [PeerID: String] { get }
    /// Originating geohash bound to a GeoDM conversation, if recorded.
    func geohashForGeoDM(_ peerID: PeerID) -> String?
    /// Whether Nostr network activation permits sending a GeoDM read receipt now.
    var canSendGeohashReadReceipt: Bool { get }
    /// Records that a read receipt is being sent for `messageID`.
    /// Returns `false` when one was already recorded — the caller must skip sending.
    @discardableResult
    func markReadReceiptSent(_ messageID: String) -> Bool
    /// Records the read of `messageID` as handled without a READ (receipts off).
    /// Returns `false` when the read was already recorded.
    @discardableResult
    func markReadReceiptWithheld(_ messageID: String) -> Bool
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
    func stopMeshServices()
    /// Re-reads the transport's current Bluetooth state and updates the alert UI.
    func refreshBluetoothState()

    // MARK: Routing & receipts
    func routePrivateMessage(_ content: String, to peerID: PeerID, recipientNickname: String, messageID: String)
    @discardableResult
    func routeReadReceipt(_ receipt: ReadReceipt, to peerID: PeerID) -> Bool
    func sendGeohashReadReceipt(_ messageID: String, toRecipientHex recipientHex: String, from identity: NostrIdentity)

    // MARK: Nostr & geohash
    func deriveNostrIdentity(forGeohash geohash: String) throws -> NostrIdentity

    // MARK: Identity persistence
    /// Forces the identity manager to persist its state now.
    func forceSaveIdentity()
    /// Confirms the Noise identity key is still present in the keychain.
    @discardableResult
    func verifyIdentityKeyExists() -> Bool
}

extension ChatViewModel: ChatLifecycleContext {
    // `messages`, `privateMessages(for:)`, `unreadPrivateMessages`,
    // `selectedPrivateChatPeer`, `sentReadReceipts`, `nickname`, `myPeerID`,
    // `activeChannel`, `nostrKeyMapping`, `markReadReceiptSent(_:)`,
    // `markReadReceiptWithheld(_:)`, `markPrivateMessagesAsRead(from:)`,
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

    var canSendGeohashReadReceipt: Bool {
        // Require network activation AND at least one connected DM relay so
        // offline GeoDM reads stay unmarked instead of entering
        // NostrRelayManager's bounded in-memory send queue (cap 200), where
        // evicted or pre-termination receipts would be permanently lost.
        // ChatViewModelBootstrapper re-scans the open chat when
        // `$isDMRelayConnected` or `$activationAllowed` becomes true.
        networkActivationAllowed
            && NetworkActivationService.shared.activationAllowed
            && NostrRelayManager.shared.isDMRelayConnected
    }

    func scheduleOnMainAfter(_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            Task { @MainActor in
                work()
            }
        }
    }

    func stopMeshServices() {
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
    private unowned let context: any ChatLifecycleContext
    private let now: () -> Date
    private var lastScreenshotNotificationAtByPeer: [PeerID: Date] = [:]

    init(
        context: any ChatLifecycleContext,
        now: @escaping () -> Date = Date.init
    ) {
        self.context = context
        self.now = now
    }

    func handleDidBecomeActive() {
        context.refreshBluetoothState()

        guard let peerID = context.selectedPrivateChatPeer else { return }

        markPrivateMessagesAsRead(from: peerID)

        // Group chats have no wire read receipts; local unread was cleared above.
        guard !peerID.isGroup else { return }

        let context = self.context
        context.scheduleOnMainAfter(TransportConfig.uiAnimationMediumSeconds) { [weak context] in
            guard let context,
                  context.isAppActive,
                  context.selectedPrivateChatPeer == peerID else { return }
            context.markPrivateMessagesAsRead(from: peerID)
        }
    }

    func handleScreenshotCaptured() {
        // Public channels never announce screenshots. The old broadcast told
        // everyone in radio range — and, on geohash channels, public Nostr
        // relays, permanently — that this nickname was present and active
        // here right now. Documenting something (or someone) is a core use
        // of a protest app; it must not out the person doing it. Screenshot
        // notices remain a DM-only courtesy between the two people involved.
        guard let peerID = context.selectedPrivateChatPeer else { return }

        let currentTime = now()
        if let lastSent = lastScreenshotNotificationAtByPeer[peerID],
           currentTime.timeIntervalSince(lastSent) < Self.screenshotDebounceSeconds {
            return
        }

        let screenshotMessage = "* \(context.nickname) took a screenshot *"
        // Only echo "you took a screenshot" when the peer was actually
        // notified — the unconditional echo used to imply a notice that
        // frequently was never sent (no established session).
        if sendPrivateScreenshotNotificationIfPossible(screenshotMessage, to: peerID) {
            lastScreenshotNotificationAtByPeer = lastScreenshotNotificationAtByPeer.filter {
                currentTime.timeIntervalSince($0.value) < Self.screenshotDebounceSeconds
            }
            lastScreenshotNotificationAtByPeer[peerID] = currentTime
            appendPrivateScreenshotNotice(for: peerID)
        }
    }

    func saveIdentityState() {
        context.forceSaveIdentity()
        context.verifyIdentityKeyExists()
    }

    func applicationWillTerminate() {
        context.stopMeshServices()
        saveIdentityState()
    }

    func markPrivateMessagesAsRead(from peerID: PeerID) {
        context.markChatAsRead(from: peerID)

        // Group chats are keyed under a virtual group_ peerID; no member IS the
        // conversation peer, so the receipt loops below (which gate on
        // senderPeerID == peerID) must never emit a read/delivered receipt for
        // one. This guard makes that explicit so a future refactor of the
        // receipt matching can't silently start leaking receipts into groups.
        guard !peerID.isGroup else { return }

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
                    context.markReadReceiptWithheld(message.id)
                }
                return
            }
            guard context.canSendGeohashReadReceipt,
                  let recipientHex = context.nostrKeyMapping[peerID],
                  NostrPeerInteropStore.shared.mode(forPubkeyHex: recipientHex)?.expectsPlaintextRumor != true else {
                return
            }
            let geohash: String? = context.geohashForGeoDM(peerID) ?? {
                if case .location(let channel) = context.activeChannel {
                    return channel.geohash
                }
                return nil
            }()
            guard let geohash,
                  let identity = try? context.deriveNostrIdentity(forGeohash: geohash) else {
                return
            }

            let messages = context.privateMessages(for: peerID)
            for message in messages where message.senderPeerID == peerID && !message.isRelay {
                guard !context.sentReadReceipts.contains(message.id) else { continue }

                SecureLogger.debug(
                    "GeoDM: sending READ for mid=\(message.id.prefix(8))… to=\(recipientHex.prefix(8))…",
                    category: .session
                )
                context.sendGeohashReadReceipt(
                    message.id,
                    toRecipientHex: recipientHex,
                    from: identity
                )
                context.markReadReceiptSent(message.id)
            }
            return
        }

        var noiseKeyHex: PeerID?

        if peerID.noiseKey != nil {
            noiseKeyHex = peerID
            let shortAlias = peerID.toShort()
            if shortAlias != peerID, context.unreadPrivateMessages.contains(shortAlias) {
                context.markPrivateChatRead(shortAlias)
            }
        } else if let peer = context.unifiedPeer(for: peerID),
                  peer.noisePublicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            let derivedNoiseKeyHex = PeerID(hexData: peer.noisePublicKey)
            noiseKeyHex = derivedNoiseKeyHex

            if context.unreadPrivateMessages.contains(derivedNoiseKeyHex) {
                context.markPrivateChatRead(derivedNoiseKeyHex)
            }
        }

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
                  senderPeerID == peerID || senderPeerID == noiseKeyHex || senderPeerID == shortPeerID,
                  !message.isRelay else {
                continue
            }

            guard !context.sentReadReceipts.contains(message.id) else { continue }
            guard sendsReadReceipts else {
                context.markReadReceiptWithheld(message.id)
                continue
            }

            let receipt = ReadReceipt(
                originalMessageID: message.id,
                readerID: context.myPeerID,
                readerNickname: context.nickname
            )
            let recipientPeerID = peerID.isHex
                ? peerID
                : (context.unifiedPeer(for: peerID)?.peerID ?? peerID)

            // Only record the receipt as sent when it actually left via a
            // reachable transport; a dropped receipt stays unmarked so the
            // next read scan retries it instead of burning it forever.
            if context.routeReadReceipt(receipt, to: recipientPeerID) {
                context.markReadReceiptSent(message.id)
            }
        }
    }

    func getPrivateChatMessages(for peerID: PeerID) -> [BitchatMessage] {
        var combined: [BitchatMessage] = []

        combined.append(contentsOf: context.privateMessages(for: peerID))

        if peerID.noiseKey != nil {
            let shortPeerID = peerID.toShort()
            if shortPeerID != peerID {
                combined.append(contentsOf: context.privateMessages(for: shortPeerID))
            }
        } else if let peer = context.unifiedPeer(for: peerID),
                  peer.noisePublicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            let noiseKeyHex = PeerID(hexData: peer.noisePublicKey)
            if noiseKeyHex != peerID {
                combined.append(contentsOf: context.privateMessages(for: noiseKeyHex))
            }
        }

        var bestByID: [String: BitchatMessage] = [:]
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
    /// Returns whether the notice actually went out, so the caller can keep
    /// the local echo honest.
    func sendPrivateScreenshotNotificationIfPossible(_ message: String, to peerID: PeerID) -> Bool {
        guard let peerNickname = context.peerNickname(for: peerID) else { return false }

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
        case .sent: return 3
        case .carried: return 4
        case .partiallyDelivered: return 5
        case .delivered: return 6
        case .read: return 7
        }
    }
}
