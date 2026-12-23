import BitFoundation
import BitLogger
import Combine
import Foundation

/// Remote peer currently streaming a live voice burst in a DM.
struct LiveVoiceTalker: Equatable {
    let peerID: PeerID
    let nickname: String
}

/// The narrow surface `ChatLiveVoiceCoordinator` needs from its owner.
///
/// Follows the `ChatDeliveryContext` / `ChatMediaTransferContext` exemplar:
/// the coordinator depends on the minimal context it actually uses instead of
/// holding an `unowned` back-ref to the whole `ChatViewModel`. Held `weak` so
/// async live-voice tasks can never trap on owner teardown.
@MainActor
protocol ChatLiveVoiceContext: AnyObject {
    var nickname: String { get }
    var myPeerID: PeerID { get }
    var selectedPrivateChatPeer: PeerID? { get }
    var isAppActive: Bool { get }
    var sendReadReceiptsEnabled: Bool { get }
    /// Whether the public mesh timeline is what's on screen (autoplay gate
    /// for public bursts).
    var isViewingPublicMeshTimeline: Bool { get }
    func isPeerBlocked(_ peerID: PeerID) -> Bool
    func resolveNickname(for peerID: PeerID) -> String
    /// Routes an inbound private message through the full pipeline
    /// (store append, unread state, notification, read receipt).
    func handlePrivateMessage(_ message: BitchatMessage)
    /// Appends directly to the public mesh timeline, bypassing the batched
    /// public pipeline: a live bubble must be removable when its burst is
    /// canceled or empty, which a pipeline-buffered entry is not (it would
    /// re-commit at the next flush).
    func appendPublicMeshMessage(_ message: BitchatMessage)
    /// Replace-or-append by message ID via the single-writer store intent.
    func upsertPrivateMessage(_ message: BitchatMessage, in peerID: PeerID)
    /// Replace-or-append by message ID in the public mesh timeline.
    func upsertPublicMeshMessage(_ message: BitchatMessage)
    @discardableResult
    func removePrivateMessage(withID messageID: String) -> BitchatMessage?
    /// Records and sends the finalized note's read receipt after a live
    /// bubble adopts its wire-derivable message ID.
    func hasSentReadReceipt(_ messageID: String) -> Bool
    @discardableResult
    func markReadReceiptSent(_ messageID: String) -> Bool
    /// Whether the read of `messageID` was recorded with its READ withheld.
    func hasWithheldReadReceipt(_ messageID: String) -> Bool
    @discardableResult
    func markReadReceiptWithheld(_ messageID: String) -> Bool
    @discardableResult
    func routeReadReceipt(_ receipt: ReadReceipt, to peerID: PeerID) -> Bool
    /// Removes a message from whichever conversation holds it.
    func removeMessage(withID messageID: String, cleanupFile: Bool)
    /// Publishes who is currently talking live in the public mesh channel
    /// (floor-courtesy indicator on the composer mic), nil when nobody is.
    func setActivePublicVoiceTalker(_ nickname: String?)
    /// Publishes who is currently talking live in a direct message or group, nil when nobody is.
    func setActiveDirectVoiceTalker(_ talker: LiveVoiceTalker?)
    /// Verifies that `senderPeerID` belongs to `groupID` and returns the
    /// group's virtual `PeerID`, or `nil` if unknown/unauthorized.
    func resolveAuthorizedGroupPeerID(forGroupID groupID: Data, senderPeerID: PeerID) -> PeerID?
    /// Appends an inbound live voice bubble into a group conversation, marking
    /// unread and notifying if the user isn't currently viewing that group.
    func appendGroupLiveVoiceMessage(_ message: BitchatMessage, to groupPeerID: PeerID)
    /// Stable preference key for per-chat live voice auto-listen rules.
    func autoListenPolicyKey(for peerID: PeerID) -> String
    /// Legacy alias keys to consult for pre-migration per-chat auto-listen rules.
    func autoListenPolicyFallbackKeys(for peerID: PeerID) -> [String]
    /// Whether notifications/audio are muted for this conversation.
    func isConversationMutedForLiveVoice(_ peerID: PeerID) -> Bool
    /// Whether `peerID`'s conversation still contains a message with `messageID`
    /// (used to avoid resurrecting rows cleared while a remote upgrade downloaded).
    func containsPrivateMessage(withID messageID: String, in peerID: PeerID) -> Bool
    /// Resolves the current direct conversation key holding `messageID` (e.g.
    /// after a short-ID chat migrated to a 64-hex Noise key on disconnect).
    func directConversationPeerID(containingMessageID messageID: String) -> PeerID?
    /// Current delivery status of `messageID` in the conversation store, if any.
    func deliveryStatus(forMessageID messageID: String) -> DeliveryStatus?
    /// Whether `peerID` (DM contact or private group) is trusted for automatic
    /// encrypted remote-media upgrades without an explicit tap.
    func isTrustedRemoteMediaPeer(_ peerID: PeerID) -> Bool
    /// Whether decrypted remote media for `peerID` may be written to disk
    /// (false in Stealth Mode, when local history is disabled, or in
    /// `.ephemeral` `duration == 0` conversations).
    func allowsEncryptedMediaDiskCache(for peerID: PeerID) -> Bool
    /// Currently pinned iOS Lock-Screen / Dynamic Island Push-to-Talk target, if any.
    var pinnedSystemPTTTarget: VoiceNoteTarget? { get }
    /// Publishes whenever the pinned Lock-Screen PTT channel changes or activates.
    var systemPTTTargetChanges: AnyPublisher<Void, Never>? { get }
    /// Reports the active remote speaker nickname for the pinned Lock-Screen PTT channel.
    func reportSystemPTTRemoteSpeaker(_ nickname: String?)
    /// Leaves any active Lock-Screen PTT channel (for example during panic wipe).
    func leaveSystemPTTChannel()
}

extension ChatLiveVoiceContext {
    func setActiveDirectVoiceTalker(_ talker: LiveVoiceTalker?) {}
    func resolveAuthorizedGroupPeerID(forGroupID groupID: Data, senderPeerID: PeerID) -> PeerID? { nil }
    func appendGroupLiveVoiceMessage(_ message: BitchatMessage, to groupPeerID: PeerID) {}
    func isConversationMutedForLiveVoice(_ peerID: PeerID) -> Bool { false }
    func containsPrivateMessage(withID messageID: String, in peerID: PeerID) -> Bool { true }
    func directConversationPeerID(containingMessageID messageID: String) -> PeerID? { nil }
    func deliveryStatus(forMessageID messageID: String) -> DeliveryStatus? { nil }
    func isTrustedRemoteMediaPeer(_ peerID: PeerID) -> Bool { false }
    func allowsEncryptedMediaDiskCache(for peerID: PeerID) -> Bool { false }
    var pinnedSystemPTTTarget: VoiceNoteTarget? { nil }
    var systemPTTTargetChanges: AnyPublisher<Void, Never>? { nil }
    func reportSystemPTTRemoteSpeaker(_ nickname: String?) {}
    func leaveSystemPTTChannel() {}
}

extension ChatViewModel: ChatLiveVoiceContext {
    var isViewingPublicMeshTimeline: Bool {
        selectedPrivateChatPeer == nil && activeChannel == .mesh
    }

    func appendPublicMeshMessage(_ message: BitchatMessage) {
        _ = appendPublicMessage(message, to: ConversationID(channelID: .mesh))
    }

    func upsertPublicMeshMessage(_ message: BitchatMessage) {
        conversations.upsertByID(message, in: ConversationID(channelID: .mesh))
    }

    func setActivePublicVoiceTalker(_ nickname: String?) {
        if activePublicVoiceTalker != nickname {
            activePublicVoiceTalker = nickname
        }
    }

    func setActiveDirectVoiceTalker(_ talker: LiveVoiceTalker?) {
        if activeDirectVoiceTalker != talker {
            activeDirectVoiceTalker = talker
        }
    }

    func resolveAuthorizedGroupPeerID(forGroupID groupID: Data, senderPeerID: PeerID) -> PeerID? {
        guard let group = groupStore.group(withID: groupID),
              let fingerprint = meshFingerprint(for: senderPeerID),
              group.isMember(fingerprint: fingerprint) else {
            return nil
        }
        return group.peerID
    }

    func appendGroupLiveVoiceMessage(_ message: BitchatMessage, to groupPeerID: PeerID) {
        _ = appendPrivateMessage(message, to: groupPeerID)
        let isViewing = isAppActive && selectedPrivateChatPeer == groupPeerID
        if !isViewing {
            markPrivateChatUnread(groupPeerID, firstUnreadMessageID: message.id)
            let groupName = groupStore.group(for: groupPeerID)?.name ?? groupPeerID.id
            notifyGroupMessage(
                from: message.sender,
                groupName: groupName,
                message: message.content,
                groupPeerID: groupPeerID,
                isCatchUp: false
            )
        }
    }

    private func isAutoListenEligibleNoisePeer(_ peerID: PeerID) -> Bool {
        guard !peerID.isGroup,
              peerID.prefix == .empty || peerID.prefix == .noise else {
            return false
        }
        // Reject malformed 64-byte strings (for example "0x...") before
        // `PeerID.noiseKey` / `toShort()` can strip prefixes or decode partial bytes.
        return peerID.bare.utf8.count != 64 || peerID.isNoiseKeyHex
    }

    private func resolvedAutoListenNoiseKey(for peerID: PeerID) -> Data? {
        guard isAutoListenEligibleNoisePeer(peerID) else { return nil }
        if peerID.isNoiseKeyHex,
           let directKey = peerID.noiseKey,
           directKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            return directKey
        }
        if let liveKey = noisePublicKey(for: peerID),
           liveKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            return liveKey
        }
        guard peerID.prefix == .empty, peerID.isShort else { return nil }
        if let cached = cachedStablePeerID(for: peerID),
           cached.prefix == .empty || cached.prefix == .noise,
           cached.isNoiseKeyHex,
           let cachedKey = cached.noiseKey,
           cachedKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            return cachedKey
        }
        var uniqueOfflineKeys: Set<Data> = []
        for identity in identityManager.getCryptoIdentitiesByPeerIDPrefix(peerID)
        where identity.publicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            uniqueOfflineKeys.insert(identity.publicKey)
        }
        for noiseKey in FavoritesPersistenceService.shared.favorites.keys
        where noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength
            && PeerID(publicKey: noiseKey) == peerID {
            uniqueOfflineKeys.insert(noiseKey)
        }
        for noiseKey in nostrPeerRouteStore.routes.keys
        where noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength
            && PeerID(publicKey: noiseKey) == peerID {
            uniqueOfflineKeys.insert(noiseKey)
        }
        return uniqueOfflineKeys.count == 1 ? uniqueOfflineKeys.first : nil
    }

    func autoListenPolicyKey(for peerID: PeerID) -> String {
        guard isAutoListenEligibleNoisePeer(peerID) else {
            return peerID.id
        }
        if peerID.isNoiseKeyHex,
           let directKey = peerID.noiseKey,
           directKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            return directKey.sha256Fingerprint()
        }
        return getFingerprint(for: peerID)
            ?? resolvedAutoListenNoiseKey(for: peerID)?.sha256Fingerprint()
            ?? peerID.id
    }

    func autoListenPolicyFallbackKeys(for peerID: PeerID) -> [String] {
        guard isAutoListenEligibleNoisePeer(peerID) else { return [] }
        let canonicalKey = autoListenPolicyKey(for: peerID)
        var candidates: [String] = []
        func appendIfDistinct(_ key: String) {
            guard !key.isEmpty, key != canonicalKey, !candidates.contains(key) else { return }
            candidates.append(key)
        }
        appendIfDistinct(peerID.id)
        if let noiseKey = resolvedAutoListenNoiseKey(for: peerID) {
            appendIfDistinct(PeerID(hexData: noiseKey).id)
            appendIfDistinct(PeerID(publicKey: noiseKey).id)
        }
        return candidates
    }

    func isConversationMutedForLiveVoice(_ peerID: PeerID) -> Bool {
        isConversationMuted(for: peerID)
    }

    func containsPrivateMessage(withID messageID: String, in peerID: PeerID) -> Bool {
        privateMessages(for: peerID).contains { $0.id == messageID }
    }

    func directConversationPeerID(containingMessageID messageID: String) -> PeerID? {
        conversations.directPeerID(forMessageID: messageID)
    }

    var pinnedSystemPTTTarget: VoiceNoteTarget? {
        #if os(iOS)
        systemPTTChannelManager.activeChannel?.target
        #else
        nil
        #endif
    }

    var systemPTTTargetChanges: AnyPublisher<Void, Never>? {
        #if os(iOS)
        ChatLiveVoiceCoordinator.systemPTTTargetChanges(for: systemPTTChannelManager)
        #else
        nil
        #endif
    }

    func reportSystemPTTRemoteSpeaker(_ nickname: String?) {
        systemPTTChannelManager.reportRemoteSpeaker(nickname)
    }

    func leaveSystemPTTChannel() {
        systemPTTChannelManager.leaveCurrentChannel(abortActiveCapture: true)
    }

    func isTrustedRemoteMediaPeer(_ peerID: PeerID) -> Bool {
        if peerID.isGeoDM || peerID.isGeoChat {
            return false
        }
        if peerID.isGroup {
            guard let group = groupStore.group(for: peerID) else {
                return false
            }
            if group.creatorFingerprint == myNoiseFingerprint()
                || groupStore.isLocallyParticipated(groupID: group.groupID) {
                return true
            }
            return FavoritesPersistenceService.shared.favorite(forFingerprint: group.creatorFingerprint)?.relationship.isFavorite == true
        }
        if let noiseKey = peerID.noiseKey,
           FavoritesPersistenceService.shared.isFavorite(noiseKey) {
            return true
        }
        if FavoritesPersistenceService.shared.getFavoriteStatus(forPeerID: peerID.toShort())?.isFavorite == true {
            return true
        }
        if let fingerprint = getFingerprint(for: peerID),
           isVerifiedFingerprint(fingerprint) {
            return true
        }
        return false
    }
}

/// Where a live voice burst lives: a Noise DM, a mesh group, or the public mesh timeline.
enum VoiceBurstScope: Hashable {
    case directMessage
    case group(PeerID)
    case publicMesh
}

/// Assembles inbound live push-to-talk bursts (`NoisePayloadType.voiceFrame`):
/// orders packets behind a jitter window, persists frames progressively as an
/// ADTS `.aac` so even a partial burst is a replayable voice-note bubble,
/// optionally plays the stream live, and absorbs the sender's finalized
/// `.m4a` voice note (matched by the burst ID in its file name) into the same
/// bubble so nobody sees a duplicate.
@MainActor
final class ChatLiveVoiceCoordinator {
    /// Injectable so tests exercise the live path without racing other
    /// suites through the shared UserDefaults-backed preference (which now
    /// defaults OFF).
    var liveVoiceEnabled: () -> Bool = { PTTSettings.liveVoiceEnabled }
    /// Injectable so tests exercise Stealth Mode fetch gating without mutating
    /// shared `UserDefaults.standard`.
    var isStealthMode: () -> Bool = { PrivacyModeSettings.mode == .stealth }
    /// Builds the speaker player for an auto-played burst. Tests return nil so
    /// no real AVAudioEngine starts in the test host.
    var makeBurstPlayer: () -> PTTBurstPlayer? = { PTTBurstPlayer() }

    /// Burst IDs are sender-chosen, so they only identify a burst *within*
    /// an authenticated (peer, scope) pair: keying assemblies by the full
    /// triple stops an attacker who observed a public burst ID from racing
    /// a START to capture the real talker's frames.
    private struct AssemblyKey: Hashable {
        let peerID: PeerID
        let scope: VoiceBurstScope
        let burstID: Data
    }

    /// Serializes ADTS file writes off `@MainActor` while keeping `finalize`/`cancel`
    /// able to flush and close deterministically before promoting or deleting the file.
    private final class LiveCaptureFileWriter: @unchecked Sendable {
        private let queue: DispatchQueue
        private var handle: FileHandle?

        init(handle: FileHandle, queue: DispatchQueue) {
            self.handle = handle
            self.queue = queue
        }

        func write(_ data: Data) {
            guard !data.isEmpty else { return }
            queue.async { [self] in
                guard let handle else { return }
                do {
                    try handle.write(contentsOf: data)
                } catch {
                    SecureLogger.error("PTT: incoming burst write failed: \(error)", category: .voice)
                    try? handle.close()
                    self.handle = nil
                }
            }
        }

        func closeSynchronously() {
            queue.sync {
                try? handle?.close()
                handle = nil
            }
        }
    }

    private final class Assembly {
        let burstID: Data
        let peerID: PeerID
        let scope: VoiceBurstScope
        let nickname: String
        let message: BitchatMessage
        var messageID: String { message.id }
        var messageTimestamp: Date { message.timestamp }
        let fileURL: URL
        var fileWriter: LiveCaptureFileWriter?
        /// Data packets buffered ahead of `nextSeq` (seq -> frames).
        var buffered: [UInt16: [Data]] = [:]
        /// Next data-packet seq to deliver (seq 0 is START).
        var nextSeq: UInt16 = 1
        var deliveredFrames = 0
        var receivedBytes = 0
        let firstPacketAt: Date
        var endInfo: (totalDataPackets: UInt16, durationMs: UInt32)?
        /// When a seq gap was first observed; after
        /// `ChatLiveVoiceCoordinator.gapSkipSeconds` the gap is skipped.
        var gapSince: Date?
        var player: PTTBurstPlayer?
        var idleDeadline: ContinuousClock.Instant = .now
        var idleTask: Task<Void, Never>?
        var gapRedrain: Task<Void, Never>?

        var key: AssemblyKey { AssemblyKey(peerID: peerID, scope: scope, burstID: burstID) }

        init(
            burstID: Data,
            peerID: PeerID,
            scope: VoiceBurstScope,
            nickname: String,
            message: BitchatMessage,
            fileURL: URL,
            fileWriter: LiveCaptureFileWriter
        ) {
            self.burstID = burstID
            self.peerID = peerID
            self.scope = scope
            self.nickname = nickname
            self.message = message
            self.fileURL = fileURL
            self.fileWriter = fileWriter
            self.firstPacketAt = Date()
        }

        deinit {
            idleTask?.cancel()
            gapRedrain?.cancel()
        }
    }

    private struct FinishedBurst {
        let messageID: String
        let peerID: PeerID
        let scope: VoiceBurstScope
        let fileURL: URL
        let messageTimestamp: Date
        let expiresAt: Date
    }

    private final class QuotaFence: @unchecked Sendable {
        private let lock = NSLock()
        private var generation: UInt64 = 0

        func currentGeneration() -> UInt64 {
            lock.withLock { generation }
        }

        func invalidate() {
            lock.withLock { generation &+= 1 }
        }

        func isCurrent(_ expected: UInt64) -> Bool {
            lock.withLock { generation == expected }
        }
    }

    /// How long a missing packet stalls delivery before being skipped.
    private static let gapSkipSeconds: TimeInterval = 0.5
    private static let finishedBurstsCap = 32

    private weak var context: (any ChatLiveVoiceContext)?
    private let fileStore: BLEIncomingFileStore
    private let blossomMediaService: BlossomMediaService
    private let idleTimeoutSeconds: TimeInterval
    private var systemPTTObservationCancellables: Set<AnyCancellable> = []
    private var isSystemPTTRefreshScheduled = false
    private let ioQueue = DispatchQueue(label: "chat.bitchat.ptt.live-io", qos: .utility)
    private let quotaQueue = DispatchQueue(label: "chat.bitchat.ptt.quota", qos: .utility)
    private let quotaFence = QuotaFence()
    /// Captures live in the store's directories, so file operations go
    /// through the store's (injectable) file manager.
    private var fileManager: FileManager { fileStore.fileManager }
    private var assemblies: [AssemblyKey: Assembly] = [:]
    private var panicGeneration: UInt64 = 0
    private var pendingRemoteUpgradeTasks: [String: Task<Void, Never>] = [:]
    private var finishedBursts: [AssemblyKey: FinishedBurst] = [:]
    /// Live capture filenames created by *this* coordinator instance so an
    /// asynchronous startup sweep launched during lazy initialization can never
    /// unlink an in-flight capture that started immediately after `init()`.
    private var createdCaptureFileNames: Set<String> = []
    private var startupSweepTask: Task<Void, Never>?
    /// Players still draining after their assembly — the sole strong owner —
    /// was discarded on burst END. Without this hold the player deallocates
    /// mid-tail (or mid session-acquire, killing the whole burst's audio)
    /// and its registered session token would only be reclaimed by the
    /// deinit backstop. Entries remove themselves via `onStopped`.
    private var drainingPlayers: [ObjectIdentifier: PTTBurstPlayer] = [:]

    deinit {
        for task in pendingRemoteUpgradeTasks.values {
            task.cancel()
        }
    }

    /// `sweepsOnInit` exists for tests whose coordinator shares the real
    /// application-support directory: they pass `false` so parallel test
    /// runs never sweep each other's in-flight capture files.
    /// `asyncStartupSweep` moves the disk sweep off the main actor for cold launch.
    /// Incoming-media quota enforcement runs asynchronously on `quotaQueue`.
    init(
        context: any ChatLiveVoiceContext,
        fileStore: BLEIncomingFileStore = .shared,
        blossomMediaService: BlossomMediaService? = nil,
        sweepsOnInit: Bool = true,
        asyncStartupSweep: Bool = false,
        idleTimeoutSeconds: TimeInterval = TransportConfig.pttBurstEndTimeoutSeconds
    ) {
        self.context = context
        self.fileStore = fileStore
        self.blossomMediaService = blossomMediaService ?? .shared
        self.idleTimeoutSeconds = idleTimeoutSeconds
        context.systemPTTTargetChanges?
            .sink { [weak self, weak context] in
                guard let self, let context else { return }
                self.scheduleSystemPTTRemoteSpeakerRefresh(using: context)
            }
            .store(in: &systemPTTObservationCancellables)
        // Orphaned partial captures from a previous session (live-only bursts
        // whose finalized note never arrived) are dead weight the quota can
        // never reclaim (eviction skips voice_live_* by design) — sweep them
        // on startup.
        if sweepsOnInit {
            if asyncStartupSweep {
                let store = fileStore
                startupSweepTask = Task.detached(priority: .utility) { [weak self] in
                    let candidates = Self.discoverStaleLiveCaptures(in: store)
                    guard !candidates.isEmpty, !Task.isCancelled else { return }
                    let excluded: Set<String> = await MainActor.run { [weak self] in
                        self?.createdCaptureFileNames ?? []
                    }
                    guard !Task.isCancelled else { return }
                    Self.removeLiveCaptures(candidates, excludingFileNames: excluded, in: store)
                }
            } else {
                Self.sweepStaleLiveCaptures(in: fileStore)
            }
        }
    }

    // MARK: - Inbound frames

    /// Inbound DM burst packet (`NoisePayloadType.voiceFrame`).
    func handleVoiceFramePayload(from peerID: PeerID, payload: Data, timestamp: Date) {
        guard let context else { return }
        handle(payload, from: peerID, scope: .directMessage, resolveNickname: { context.resolveNickname(for: peerID) }, timestamp: timestamp)
    }

    /// Inbound public burst packet (`MessageType.voiceFrame`), already
    /// signature-verified by the transport, which resolved the nickname.
    func handlePublicVoiceFramePayload(from peerID: PeerID, nickname: String, payload: Data, timestamp: Date) {
        handle(payload, from: peerID, scope: .publicMesh, resolveNickname: { nickname }, timestamp: timestamp)
    }

    private func handle(_ payload: Data, from peerID: PeerID, scope: VoiceBurstScope, resolveNickname: () -> String, timestamp: Date) {
        guard let context else { return }
        // Live voice off means classic-notes-only in both directions: no live
        // bubble, no partial file, no early notification — the finalized
        // voice note still arrives through the normal pipeline.
        guard liveVoiceEnabled() else {
            SecureLogger.debug("PTT: dropping inbound voice frame — live voice is toggled off", category: .voice)
            return
        }
        guard let packet = VoiceBurstPacket.decode(payload) else {
            SecureLogger.warning("PTT: undecodable voice frame from \(peerID.id.prefix(8))… (\(payload.count) bytes: \(payload.prefix(16).hexEncodedString())…)", category: .voice)
            return
        }
        guard !context.isPeerBlocked(peerID) else {
            SecureLogger.debug("PTT: dropping voice frame from blocked peer \(peerID.id.prefix(8))…", category: .voice)
            return
        }

        // Group-scoped live bursts ride encrypted Noise sessions (never public
        // broadcast) and carry a 16-byte groupID verified against local membership.
        let resolvedScope: VoiceBurstScope
        if let groupID = packet.groupID {
            guard scope == .directMessage,
                  let groupPeerID = context.resolveAuthorizedGroupPeerID(forGroupID: groupID, senderPeerID: peerID) else {
                SecureLogger.debug("PTT: dropping unauthorized/unknown group voice frame from \(peerID.id.prefix(8))…", category: .security)
                return
            }
            resolvedScope = .group(groupPeerID)
        } else {
            resolvedScope = scope
        }

        // The sender is authenticated (Noise session or packet signature),
        // and the key binds the burst ID to that (peer, scope): a colliding
        // START from another peer opens its own assembly instead of
        // capturing this one's frames.
        let key = AssemblyKey(peerID: peerID, scope: resolvedScope, burstID: packet.burstID)
        let payloadByteCount = payload.count
        if let assembly = assemblies[key] {
            apply(packet, payloadByteCount: payloadByteCount, to: assembly)
            return
        }

        switch packet.kind {
        case .start, .frames:
            // A data packet with no prior START (lost or mid-burst join)
            // still opens the assembly with the default codec.
            guard assemblies.count < TransportConfig.pttMaxConcurrentAssemblies else {
                SecureLogger.debug("PTT: dropping burst from \(peerID.id.prefix(8))… — assembly cap reached", category: .voice)
                return
            }
            let nickname = resolveNickname()
            guard let assembly = makeAssembly(burstID: packet.burstID, peerID: peerID, scope: resolvedScope, nickname: nickname, timestamp: timestamp) else { return }
            assemblies[key] = assembly
            updatePublicTalkerIndicator()
            apply(packet, payloadByteCount: payloadByteCount, to: assembly)
        case .end, .canceled:
            // Control packet for a burst we never saw — nothing to do.
            break
        }
    }

    /// Whether this message is the bubble of a burst still streaming in.
    func isLiveVoiceMessage(_ message: BitchatMessage) -> Bool {
        assemblies.values.contains { $0.messageID == message.id }
    }

    /// Stops any live speaker playback immediately (when the user taps Mute)
    /// while continuing to record the inbound stream into its replayable bubble.
    func muteActivePlayback() {
        for assembly in assemblies.values {
            assembly.player?.stop()
            assembly.player = nil
        }
        for player in drainingPlayers.values {
            player.stop()
        }
        drainingPlayers.removeAll(keepingCapacity: false)
    }

    /// Cancels active live-voice bursts, closes capture file handles, and
    /// joins background file/quota queues before wiping local media directories
    /// without leaving an active Everyday Mode system PTT channel.
    func cancelActiveBurstsForMediaWipe() {
        panicGeneration &+= 1
        isSystemPTTRefreshScheduled = false
        for task in pendingRemoteUpgradeTasks.values {
            task.cancel()
        }
        pendingRemoteUpgradeTasks.removeAll(keepingCapacity: false)
        quotaFence.invalidate()
        let activeAssemblies = Array(assemblies.values)
        assemblies.removeAll(keepingCapacity: false)
        updatePublicTalkerIndicator()
        for assembly in activeAssemblies {
            cancelAssembly(assembly, updateIndicators: false)
        }
        for player in drainingPlayers.values {
            player.stop()
        }
        drainingPlayers.removeAll(keepingCapacity: false)
        finishedBursts.removeAll(keepingCapacity: false)
        createdCaptureFileNames.removeAll(keepingCapacity: false)
        startupSweepTask?.cancel()
        startupSweepTask = nil
        quotaQueue.sync {}
        ioQueue.sync {}
    }

    /// Stop every live file handle/player before the panic media directory is
    /// removed. This prevents an in-flight assembly from continuing to write
    /// through an unlinked file after the wipe returns.
    func resetForPanic() {
        cancelActiveBurstsForMediaWipe()
        context?.leaveSystemPTTChannel()
        // Invalidate again after `leaveSystemPTTChannel()` so any
        // change event from clearing `activeChannel` during panic wipe
        // cannot fire a post-wipe speaker refresh.
        panicGeneration &+= 1
        isSystemPTTRefreshScheduled = false
    }

    /// Called for every inbound private or group message: when it is the
    /// finalized voice note of a burst we assembled (matched by burst ID in
    /// the local audio file name or encrypted remote-media descriptor file
    /// name), swap it into the existing live bubble and report `true` so the
    /// caller skips normal handling — no duplicate row, no second notification.
    func absorbFinalizedVoiceNote(_ message: BitchatMessage, groupPeerID: PeerID? = nil) -> Bool {
        guard let context else { return false }
        let burstID: Data?
        let remoteDescriptor: EncryptedRemoteMediaDescriptor?
        let prefix = MimeType.Category.audio.messagePrefix
        if message.content.hasPrefix(prefix) {
            burstID = Self.burstID(fromVoiceFileName: String(message.content.dropFirst(prefix.count)))
            remoteDescriptor = nil
        } else if message.isPrivate,
                  let remoteMedia = EncryptedRemoteMedia.parseMarker(from: message.content),
                  remoteMedia.isAudio {
            burstID = Self.burstID(fromVoiceFileName: remoteMedia.n)
            remoteDescriptor = remoteMedia
        } else {
            burstID = nil
            remoteDescriptor = nil
        }
        guard let burstID else { return false }

        // Bind the note to the burst's authenticated sender and scope: an
        // attacker's burst reusing the same ID lives under its own key and
        // never matches the real sender's note (registry is capped at
        // `finishedBurstsCap`, so the linear scan is cheap).
        func matches(_ key: AssemblyKey) -> Bool {
            let scopeMatches: Bool
            if let groupPeerID {
                scopeMatches = key.scope == .group(groupPeerID)
            } else {
                scopeMatches = message.isPrivate == (key.scope == .directMessage)
            }
            return key.burstID == burstID
                && Self.senderMatches(key.peerID, messageSender: message.senderPeerID)
                && scopeMatches
        }

        // The note usually lands after END, but a lost END or a fast transfer
        // can beat it — close out the live assembly first.
        if let assembly = assemblies.first(where: { matches($0.key) })?.value {
            finalize(assembly)
        }

        pruneFinishedBursts()
        guard let entry = finishedBursts.first(where: { matches($0.key) }) else { return false }
        let finished = entry.value

        // A DM or group live bubble starts before the finalized file exists and
        // therefore has a receiver-local random ID. Adopt the finalized
        // message's deterministic ID so delivery/read ACKs and group reactions
        // address the same row as the sender's finalized message. Public notes
        // retain their live-bubble ID because public transfers have no private
        // receipts.
        let isPrivateScope: Bool
        switch finished.scope {
        case .directMessage, .group:
            isPrivateScope = true
        case .publicMesh:
            isPrivateScope = false
        }
        let replacementID = isPrivateScope
            ? message.id
            : finished.messageID
        let directTargetPeerID: PeerID? = finished.scope == .directMessage
            ? (context.directConversationPeerID(containingMessageID: finished.messageID) ?? finished.peerID)
            : nil
        let targetConversationPeerID: PeerID?
        switch finished.scope {
        case .directMessage:
            targetConversationPeerID = directTargetPeerID ?? finished.peerID
        case .group(let targetGroupPeerID):
            targetConversationPeerID = targetGroupPeerID
        case .publicMesh:
            targetConversationPeerID = nil
        }
        func row(content: String) -> BitchatMessage {
            BitchatMessage(
                id: replacementID,
                sender: message.sender,
                content: content,
                timestamp: finished.messageTimestamp,
                isRelay: false,
                originalSender: nil,
                isPrivate: isPrivateScope,
                recipientNickname: message.recipientNickname ?? (finished.scope == .directMessage ? context.nickname : nil),
                senderPeerID: directTargetPeerID ?? finished.peerID,
                mentions: nil,
                deliveryStatus: message.deliveryStatus
            )
        }
        let finalizedRow = row(content: message.content)
        // Keep the replayable live capture only while an automatic download can
        // still replace it. Without that download, the row takes the marker at
        // once, so the user can tap to load the full note.
        let preserveLocalCapture: Bool
        if let remoteDescriptor, let target = targetConversationPeerID {
            preserveLocalCapture = allowsAutomaticUpgrade(of: finalizedRow, in: target)
                && BlossomMediaService.cachedDecryptedFileURL(for: remoteDescriptor) == nil
        } else {
            preserveLocalCapture = false
        }
        let replacement = preserveLocalCapture
            ? row(content: "\(MimeType.Category.audio.messagePrefix)\(finished.fileURL.lastPathComponent)")
            : finalizedRow
        switch finished.scope {
        case .directMessage:
            let targetPeerID = directTargetPeerID ?? finished.peerID
            // Capture read state before rekeying. The user may have read the
            // live bubble and navigated away before the finalized .m4a lands.
            // Never emit a read receipt while backgrounded/locked.
            let isViewingTarget = context.isAppActive
                && (context.selectedPrivateChatPeer == targetPeerID
                    || context.selectedPrivateChatPeer?.toShort() == finished.peerID.toShort())
            let wasAdoptedMessageRead = context.hasSentReadReceipt(finished.messageID) || isViewingTarget
            // A live bubble read with receipts off carries that choice to the
            // adopted ID, unless the user reads the finished note now.
            let withholdsAdoptedRead = !context.sendReadReceiptsEnabled
                || (context.hasWithheldReadReceipt(finished.messageID) && !isViewingTarget)

            // Insert first so replacing the only row in a DM never
            // transiently deletes its conversation, unread state, or current
            // selection. Then remove the receiver-local live-bubble alias.
            context.upsertPrivateMessage(replacement, in: targetPeerID)
            if replacementID != finished.messageID {
                context.removePrivateMessage(withID: finished.messageID)
            }
            // The live bubble may already have emitted a receiver-local READ
            // before the sender created its finalized media row. Re-emit once
            // for the adopted stable ID now that the file has arrived.
            if wasAdoptedMessageRead,
               !context.hasSentReadReceipt(replacementID) {
                if withholdsAdoptedRead {
                    // Record the read as handled without a READ, so turning
                    // receipts on later never sends one for it.
                    context.markReadReceiptWithheld(replacementID)
                } else {
                    let receipt = ReadReceipt(
                        originalMessageID: replacementID,
                        readerID: context.myPeerID,
                        readerNickname: context.nickname
                    )
                    if context.routeReadReceipt(receipt, to: targetPeerID) {
                        context.markReadReceiptSent(replacementID)
                    }
                }
            }
        case .publicMesh:
            context.upsertPublicMeshMessage(replacement)
        case .group(let groupPeerID):
            context.upsertPrivateMessage(replacement, in: groupPeerID)
            if replacementID != finished.messageID {
                context.removePrivateMessage(withID: finished.messageID)
            }
        }

        // Delete the partial live capture once the row no longer points at it.
        if !preserveLocalCapture {
            WaveformCache.shared.purge(url: finished.fileURL)
            try? fileManager.removeItem(at: finished.fileURL)
        } else if let remoteDescriptor {
            scheduleRemoteAudioUpgrade(
                descriptor: remoteDescriptor,
                upgradedMessage: finalizedRow,
                scope: finished.scope,
                peerID: directTargetPeerID ?? finished.peerID,
                liveFileURL: finished.fileURL
            )
        }
        finishedBursts.removeValue(forKey: entry.key)

        SecureLogger.debug("PTT: absorbed finalized note for burst \(burstID.hexEncodedString())", category: .voice)
        return true
    }

    /// Whether the app may download this row's remote voice note without a tap.
    private func allowsAutomaticUpgrade(of message: BitchatMessage, in peerID: PeerID) -> Bool {
        guard let context else { return false }
        return context.allowsEncryptedMediaDiskCache(for: peerID)
            && EncryptedRemoteMedia.allowsAutomaticFetch(
                message: message,
                privatePeer: peerID,
                isSentByCurrentUser: message.senderPeerID == context.myPeerID,
                isTrustedPeer: context.isTrustedRemoteMediaPeer(peerID),
                isStealthMode: isStealthMode()
            )
    }

    private func scheduleRemoteAudioUpgrade(
        descriptor: EncryptedRemoteMediaDescriptor,
        upgradedMessage: BitchatMessage,
        scope: VoiceBurstScope,
        peerID: PeerID,
        liveFileURL: URL
    ) {
        guard upgradedMessage.isPrivate else { return }
        let targetPeerID: PeerID
        switch scope {
        case .directMessage:
            targetPeerID = peerID
        case .group(let targetGroupPeerID):
            targetPeerID = targetGroupPeerID
        case .publicMesh:
            return
        }
        guard allowsAutomaticUpgrade(of: upgradedMessage, in: targetPeerID) else { return }
        let messageID = upgradedMessage.id
        let gen = panicGeneration
        let blossomMediaService = self.blossomMediaService
        let fileManager = self.fileManager
        pendingRemoteUpgradeTasks[messageID]?.cancel()
        pendingRemoteUpgradeTasks[messageID] = Task { @MainActor [weak self] in
            defer { self?.pendingRemoteUpgradeTasks.removeValue(forKey: messageID) }
            do {
                _ = try await blossomMediaService.downloadAndDecryptBlob(
                    descriptor,
                    allowDiskCache: true,
                    // The chat can become RAM-only, lose trust or lose the row
                    // while this waits, so check again right before the write.
                    mayWriteDisk: { [weak self] in
                        guard let self, let context = self.context else { return false }
                        return self.allowsAutomaticUpgrade(of: upgradedMessage, in: targetPeerID)
                            && context.containsPrivateMessage(withID: messageID, in: targetPeerID)
                    }
                )
            } catch BlossomMediaError.diskCacheDisabled {
                // Nothing went to disk. Drop the copy held in memory too.
                blossomMediaService.invalidateEncryptedMediaCache(for: descriptor)
                return
            } catch {
                // Offline or unreachable Blossom: keep the replayable local live capture.
                return
            }
            guard let self,
                  let context = self.context,
                  !Task.isCancelled,
                  self.panicGeneration == gen,
                  context.allowsEncryptedMediaDiskCache(for: targetPeerID),
                  context.containsPrivateMessage(withID: messageID, in: targetPeerID) else {
                blossomMediaService.invalidateEncryptedMediaCache(for: descriptor)
                return
            }
            context.upsertPrivateMessage(upgradedMessage, in: targetPeerID)
            WaveformCache.shared.purge(url: liveFileURL)
            try? fileManager.removeItem(at: liveFileURL)
        }
    }

    // MARK: - Assembly lifecycle

    private func makeAssembly(burstID: Data, peerID: PeerID, scope: VoiceBurstScope, nickname: String, timestamp: Date) -> Assembly? {
        guard let context else { return nil }
        guard let fileURL = makeIncomingURL(burstID: burstID, peerID: peerID, scope: scope) else {
            SecureLogger.error("PTT: cannot resolve incoming media directory for burst \(burstID.hexEncodedString())", category: .voice)
            return nil
        }
        // BCH-01-002: live captures share the incoming-media quota with
        // finalized transfers; reserve the burst's worst case up front.
        // Eviction skips voice_live_* names, so partials still streaming in
        // are safe no matter which caller triggers enforcement.
        let store = fileStore
        let fence = quotaFence
        let expectedGeneration = fence.currentGeneration()
        quotaQueue.async {
            guard fence.isCurrent(expectedGeneration) else { return }
            store.enforceQuota(reservingBytes: TransportConfig.pttMaxBurstBytes)
        }
        createdCaptureFileNames.insert(fileURL.lastPathComponent)
        fileManager.createFile(
            atPath: fileURL.path,
            contents: nil,
            attributes: BLEIncomingFileStore.mediaProtectionAttributes
        )
        guard let handle = try? FileHandle(forWritingTo: fileURL) else {
            SecureLogger.error("PTT: cannot open capture file for burst \(burstID.hexEncodedString())", category: .voice)
            try? fileManager.removeItem(at: fileURL)
            return nil
        }

        let isPrivate: Bool = switch scope {
        case .directMessage, .group: true
        case .publicMesh: false
        }
        let message = BitchatMessage(
            sender: nickname,
            content: "\(MimeType.Category.audio.messagePrefix)\(fileURL.lastPathComponent)",
            timestamp: timestamp,
            isRelay: false,
            originalSender: nil,
            isPrivate: isPrivate,
            recipientNickname: isPrivate ? context.nickname : nil,
            senderPeerID: peerID
        )

        let assembly = Assembly(
            burstID: burstID,
            peerID: peerID,
            scope: scope,
            nickname: nickname,
            message: message,
            fileURL: fileURL,
            fileWriter: LiveCaptureFileWriter(handle: handle, queue: ioQueue)
        )

        // DM bubbles ride the full inbound pipeline (store append, unread,
        // notification). Public bubbles append directly to the store: the
        // batched public pipeline can't purge a buffered entry if the burst
        // is canceled before the flush.
        switch scope {
        case .directMessage:
            context.handlePrivateMessage(message)
        case .group(let groupPeerID):
            context.appendGroupLiveVoiceMessage(message, to: groupPeerID)
        case .publicMesh:
            context.appendPublicMeshMessage(message)
        }

        // Live playback only when the user is looking at this conversation
        // with the app frontmost, live voice enabled, speaker unmuted, and the
        // conversation's auto-listen policy allows automatic playback.
        let isViewing: Bool
        let policyAllowsAutoPlay: Bool
        switch scope {
        case .directMessage:
            isViewing = context.selectedPrivateChatPeer?.toShort() == peerID.toShort()
            policyAllowsAutoPlay = PTTSettings.shouldAutoPlayInbound(
                isPublicMesh: false,
                chatKey: context.autoListenPolicyKey(for: peerID),
                fallbackChatKeys: context.autoListenPolicyFallbackKeys(for: peerID),
                isChatMuted: context.isConversationMutedForLiveVoice(peerID),
                liveEnabled: liveVoiceEnabled(),
                isSpeakerMuted: PTTSettings.isAutoListenMuted
            )
        case .group(let groupPeerID):
            isViewing = context.selectedPrivateChatPeer == groupPeerID
            policyAllowsAutoPlay = PTTSettings.shouldAutoPlayInbound(
                isPublicMesh: false,
                chatKey: context.autoListenPolicyKey(for: groupPeerID),
                isChatMuted: context.isConversationMutedForLiveVoice(groupPeerID),
                liveEnabled: liveVoiceEnabled(),
                isSpeakerMuted: PTTSettings.isAutoListenMuted
            )
        case .publicMesh:
            isViewing = context.isViewingPublicMeshTimeline
            policyAllowsAutoPlay = PTTSettings.shouldAutoPlayInbound(
                isPublicMesh: true,
                chatKey: nil,
                isChatMuted: false,
                liveEnabled: liveVoiceEnabled(),
                isSpeakerMuted: PTTSettings.isAutoListenMuted
            )
        }
        if policyAllowsAutoPlay, PTTSettings.isAppActive, isViewing {
            assembly.player = makeBurstPlayer()
            if assembly.player != nil {
                WalkieFeedback.incomingBurstStarted()
            }
        }

        SecureLogger.debug("PTT: burst \(burstID.hexEncodedString()) started from \(peerID.id.prefix(8))…", category: .voice)
        return assembly
    }

    /// Keeps the floor-courtesy, in-app live-talker, and Lock-Screen PTT speaker
    /// indicators aligned on the same deterministic `(firstPacketAt, messageID)` order.
    private func updatePublicTalkerIndicator() {
        guard let context else { return }
        let selected = context.selectedPrivateChatPeer
        let pinnedTarget = context.pinnedSystemPTTTarget

        var earliestPublic: Assembly?
        var earliestSelectedDirect: Assembly?
        var earliestAnyDirect: Assembly?
        var earliestPinned: Assembly?

        for assembly in assemblies.values {
            switch assembly.scope {
            case .publicMesh:
                if let current = earliestPublic {
                    if Self.precedesInTalkerOrder(assembly, current) {
                        earliestPublic = assembly
                    }
                } else {
                    earliestPublic = assembly
                }
            case .directMessage, .group:
                if let current = earliestAnyDirect {
                    if Self.precedesInTalkerOrder(assembly, current) {
                        earliestAnyDirect = assembly
                    }
                } else {
                    earliestAnyDirect = assembly
                }
                if let selected, Self.matchesPinnedTarget(assembly, target: .privateChat(selected)) {
                    if let current = earliestSelectedDirect {
                        if Self.precedesInTalkerOrder(assembly, current) {
                            earliestSelectedDirect = assembly
                        }
                    } else {
                        earliestSelectedDirect = assembly
                    }
                }
            }

            if let pinnedTarget, Self.matchesPinnedTarget(assembly, target: pinnedTarget) {
                if let current = earliestPinned {
                    if Self.precedesInTalkerOrder(assembly, current) {
                        earliestPinned = assembly
                    }
                } else {
                    earliestPinned = assembly
                }
            }
        }

        context.setActivePublicVoiceTalker(earliestPublic?.nickname)

        let matchingDirect = earliestSelectedDirect ?? earliestAnyDirect
        let directTalker: LiveVoiceTalker? = matchingDirect.map { assembly in
            switch assembly.scope {
            case .group(let groupPeerID):
                return LiveVoiceTalker(peerID: groupPeerID, nickname: assembly.nickname)
            case .directMessage, .publicMesh:
                return LiveVoiceTalker(peerID: assembly.peerID, nickname: assembly.nickname)
            }
        }
        context.setActiveDirectVoiceTalker(directTalker)
        context.reportSystemPTTRemoteSpeaker(earliestPinned?.nickname)
    }

    #if os(iOS)
    /// Publishes whenever `manager` pins, switches, activates, or leaves its Lock-Screen PTT channel.
    static func systemPTTTargetChanges(for manager: SystemPTTChannelManager) -> AnyPublisher<Void, Never> {
        let subject = PassthroughSubject<Void, Never>()
        // `ObservationToken` hops once onto the next main-actor turn after `didSet`
        // so `SystemPTTChannelManager` reads the updated `activeChannel.channelUUID`.
        let activeChannelToken = ObservationToken.observe({ [weak manager] in
            manager?.activeChannel
        }) { _ in
            subject.send(())
        }
        let statusToken = ObservationToken.observe({ [weak manager] in
            manager?.status
        }) { status in
            if case .active = status {
                subject.send(())
            }
        }
        return subject
            .handleEvents(receiveCancel: {
                Task { @MainActor in
                    activeChannelToken.cancel()
                    statusToken.cancel()
                }
            })
            .eraseToAnyPublisher()
    }
    #endif

    /// Coalesces target change events onto the next main-actor turn so
    /// `activeChannel` and `status` mutations settle once before reading the target.
    private func scheduleSystemPTTRemoteSpeakerRefresh(using context: any ChatLiveVoiceContext) {
        guard !isSystemPTTRefreshScheduled else { return }
        isSystemPTTRefreshScheduled = true
        let generation = panicGeneration
        DispatchQueue.main.async { [weak self, weak context] in
            guard let self,
                  let context,
                  self.panicGeneration == generation,
                  self.isSystemPTTRefreshScheduled else { return }
            self.isSystemPTTRefreshScheduled = false
            self.refreshSystemPTTRemoteSpeaker(using: context)
        }
    }

    /// Recomputes and reports the remote speaker strictly for the pinned Lock-Screen
    /// / Dynamic Island PTT channel (`activeChannel?.target`).
    private func refreshSystemPTTRemoteSpeaker(using context: any ChatLiveVoiceContext) {
        guard let pinnedTarget = context.pinnedSystemPTTTarget else {
            context.reportSystemPTTRemoteSpeaker(nil)
            return
        }
        var earliestPinned: Assembly?
        for assembly in assemblies.values where Self.matchesPinnedTarget(assembly, target: pinnedTarget) {
            if let current = earliestPinned {
                if Self.precedesInTalkerOrder(assembly, current) {
                    earliestPinned = assembly
                }
            } else {
                earliestPinned = assembly
            }
        }
        context.reportSystemPTTRemoteSpeaker(earliestPinned?.nickname)
    }

    private static func precedesInTalkerOrder(_ lhs: Assembly, _ rhs: Assembly) -> Bool {
        (lhs.firstPacketAt, lhs.messageID) < (rhs.firstPacketAt, rhs.messageID)
    }

    private static func isDirectVoicePeerID(_ peerID: PeerID) -> Bool {
        switch peerID.prefix {
        case .empty:
            return peerID.isShort || peerID.isNoiseKeyHex
        case .noise:
            return peerID.isNoiseKeyHex
        default:
            return false
        }
    }

    private static func matchesPinnedTarget(_ assembly: Assembly, target: VoiceNoteTarget) -> Bool {
        switch (target, assembly.scope) {
        case (.publicMesh, .publicMesh):
            return true
        case (.privateChat(let targetPeerID), .group(let groupPeerID)):
            return targetPeerID == groupPeerID
        case (.privateChat(let targetPeerID), .directMessage):
            guard Self.isDirectVoicePeerID(targetPeerID),
                  Self.isDirectVoicePeerID(assembly.peerID) else {
                return false
            }
            return targetPeerID.toShort() == assembly.peerID.toShort()
        case (.publicMesh, .directMessage),
             (.publicMesh, .group),
             (.privateChat, .publicMesh):
            return false
        }
    }

    private func apply(_ packet: VoiceBurstPacket, payloadByteCount: Int, to assembly: Assembly) {
        assembly.receivedBytes += payloadByteCount
        let elapsed = Date().timeIntervalSince(assembly.firstPacketAt)
        // Flood guards: a real burst arrives at ~2 KB/s.
        guard assembly.receivedBytes <= TransportConfig.pttInboundMaxBytesPerSecond * Int(elapsed + 2),
              assembly.receivedBytes <= TransportConfig.pttMaxBurstBytes
        else {
            SecureLogger.warning("PTT: burst from \(assembly.peerID.id.prefix(8))… exceeded rate/size caps — finalizing", category: .security)
            finalize(assembly)
            return
        }

        rescheduleIdleTimeout(for: assembly)

        switch packet.kind {
        case .start(let codec):
            guard codec == .aacLC16kMono else {
                // Codec we can't decode: drop the burst; the finalized note
                // (whose MIME/magic the file handler validates) still arrives.
                cancelAssembly(assembly)
                return
            }
        case .frames(let frames):
            guard packet.seq >= assembly.nextSeq, assembly.buffered[packet.seq] == nil else { return }
            assembly.buffered[packet.seq] = frames
            drainInOrder(assembly)
        case .end(let totalDataPackets, let durationMs):
            assembly.endInfo = (totalDataPackets, durationMs)
            drainInOrder(assembly)
            finalizeIfComplete(assembly)
        case .canceled:
            cancelAssembly(assembly)
        }
    }

    private func drainInOrder(_ assembly: Assembly) {
        while true {
            if let frames = assembly.buffered.removeValue(forKey: assembly.nextSeq) {
                deliver(frames, to: assembly)
                assembly.nextSeq &+= 1
                assembly.gapSince = nil
                continue
            }
            guard !assembly.buffered.isEmpty else {
                assembly.gapSince = nil
                return
            }
            // Packets buffered ahead of a hole.
            if let since = assembly.gapSince {
                guard Date().timeIntervalSince(since) >= Self.gapSkipSeconds,
                      let smallest = assembly.buffered.keys.min()
                else { return }
                // Give up on the missing packet(s); playback underrun already
                // covered the audible gap.
                assembly.nextSeq = smallest
                assembly.gapSince = nil
            } else {
                assembly.gapSince = Date()
                scheduleGapRedrain(for: assembly)
                return
            }
        }
    }

    private func deliver(_ frames: [Data], to assembly: Assembly) {
        if let writer = assembly.fileWriter, !frames.isEmpty {
            let totalBytes = frames.reduce(0) { $0 + $1.count + 7 }
            var batch = Data()
            batch.reserveCapacity(totalBytes)
            for frame in frames {
                ADTSFramer.appendFrame(frame, to: &batch)
            }
            writer.write(batch)
        }
        assembly.deliveredFrames += frames.count
        assembly.player?.enqueue(frames)
    }

    private func finalizeIfComplete(_ assembly: Assembly) {
        guard let end = assembly.endInfo else { return }
        // All data packets delivered when nextSeq passed the last one
        // (data seqs are 1...totalDataPackets). Otherwise stragglers may
        // still arrive; the gap-redrain or idle timeout closes the burst.
        if assembly.nextSeq > end.totalDataPackets {
            finalize(assembly)
        }
    }

    private func finalize(_ assembly: Assembly) {
        assembly.idleTask?.cancel()
        assembly.idleTask = nil
        assembly.gapRedrain?.cancel()
        // Deliver whatever is decodable past any remaining holes.
        while !assembly.buffered.isEmpty, let smallest = assembly.buffered.keys.min() {
            assembly.nextSeq = smallest
            if let frames = assembly.buffered.removeValue(forKey: smallest) {
                deliver(frames, to: assembly)
                assembly.nextSeq &+= 1
            }
        }
        assembly.fileWriter?.closeSynchronously()
        assembly.fileWriter = nil
        assemblies.removeValue(forKey: assembly.key)
        updatePublicTalkerIndicator()

        guard assembly.deliveredFrames > 0 else {
            // Nothing audible ever arrived — drop the empty bubble.
            removeBubble(of: assembly)
            try? fileManager.removeItem(at: assembly.fileURL)
            return
        }

        if let player = assembly.player, !player.stopped {
            // Park the draining player: this method just dropped the
            // assembly, and nothing else holds the player strongly. It may
            // still be playing out its tail — or still acquiring the audio
            // session off-main — so it must stay alive until it stops.
            let id = ObjectIdentifier(player)
            drainingPlayers[id] = player
            player.onStopped = { [weak self] in
                self?.drainingPlayers.removeValue(forKey: id)
            }
            player.finishAfterDrain()
        }
        // The bubble's waveform may have been computed from a partial file.
        WaveformCache.shared.purge(url: assembly.fileURL)
        // The capture is the bubble's replayable audio from here on (unless a
        // finalized note arrives to swap in): move it off its voice_live_
        // name so only genuinely in-flight files match the startup sweep and
        // the quota's live-capture guard — a kept fallback is never swept,
        // and it ages out of the quota like any finalized media.
        let fileURL = promoteToFallback(assembly.fileURL)
        // Republish so the row re-renders without its LIVE treatment — and
        // points at the promoted file — even if no note ever arrives.
        republishBubble(of: assembly, fileURL: fileURL)

        pruneFinishedBursts()
        finishedBursts[assembly.key] = FinishedBurst(
            messageID: assembly.messageID,
            peerID: assembly.peerID,
            scope: assembly.scope,
            fileURL: fileURL,
            messageTimestamp: assembly.messageTimestamp,
            expiresAt: Date().addingTimeInterval(TransportConfig.pttFinishedBurstRegistrySeconds)
        )
        SecureLogger.debug("PTT: burst \(assembly.burstID.hexEncodedString()) finalized (\(assembly.deliveredFrames) frames)", category: .voice)
    }

    private func removeBubble(of assembly: Assembly) {
        guard let context else { return }
        switch assembly.scope {
        case .directMessage, .group:
            context.removePrivateMessage(withID: assembly.messageID)
        case .publicMesh:
            context.removeMessage(withID: assembly.messageID, cleanupFile: false)
        }
    }

    private func republishBubble(of assembly: Assembly, fileURL: URL) {
        guard let context else { return }
        // Same row (same ID), content re-pointed at `fileURL`; read the live
        // delivery status from the store so any receipt applied after the
        // burst began is preserved across the upsert.
        let isPrivate: Bool = switch assembly.scope {
        case .directMessage, .group: true
        case .publicMesh: false
        }
        let targetPeerID: PeerID? = assembly.scope == .directMessage
            ? (context.directConversationPeerID(containingMessageID: assembly.messageID) ?? assembly.peerID)
            : nil
        let deliveryStatus = context.deliveryStatus(forMessageID: assembly.messageID) ?? assembly.message.deliveryStatus
        let message = BitchatMessage(
            id: assembly.messageID,
            sender: assembly.nickname,
            content: "\(MimeType.Category.audio.messagePrefix)\(fileURL.lastPathComponent)",
            timestamp: assembly.messageTimestamp,
            isRelay: false,
            isPrivate: isPrivate,
            recipientNickname: isPrivate ? context.nickname : nil,
            senderPeerID: targetPeerID ?? assembly.peerID,
            deliveryStatus: deliveryStatus
        )
        switch assembly.scope {
        case .directMessage:
            context.upsertPrivateMessage(message, in: targetPeerID ?? assembly.peerID)
        case .group(let groupPeerID):
            context.upsertPrivateMessage(message, in: groupPeerID)
        case .publicMesh:
            context.upsertPublicMeshMessage(message)
        }
    }

    /// Moves a finished capture off its `voice_live_` prefix (onto plain
    /// `voice_`), so the in-flight patterns — the startup sweep and the
    /// quota's eviction guard — only ever match captures still streaming in.
    /// On failure the live name is kept: worst case the file is reclaimed at
    /// the next startup, exactly the pre-promotion behavior.
    private func promoteToFallback(_ liveURL: URL) -> URL {
        let liveName = liveURL.lastPathComponent
        guard liveName.hasPrefix(BLEIncomingFileStore.liveCapturePrefix) else { return liveURL }
        let fallbackName = "voice_" + liveName.dropFirst(BLEIncomingFileStore.liveCapturePrefix.count)
        let destination = liveURL.deletingLastPathComponent().appendingPathComponent(fallbackName)
        do {
            // A leftover from an earlier burst that reused the same
            // (peer, scope, burstID) triple would block the move.
            try? fileManager.removeItem(at: destination)
            try fileManager.moveItem(at: liveURL, to: destination)
            return destination
        } catch {
            SecureLogger.warning("PTT: keeping live-capture name for finished burst — promotion failed: \(error)", category: .voice)
            return liveURL
        }
    }

    private func cancelAssembly(_ assembly: Assembly, updateIndicators: Bool = true) {
        assembly.idleTask?.cancel()
        assembly.idleTask = nil
        assembly.gapRedrain?.cancel()
        assembly.player?.stop()
        assembly.fileWriter?.closeSynchronously()
        assembly.fileWriter = nil
        assemblies.removeValue(forKey: assembly.key)
        if updateIndicators {
            updatePublicTalkerIndicator()
        }
        removeBubble(of: assembly)
        WaveformCache.shared.purge(url: assembly.fileURL)
        try? fileManager.removeItem(at: assembly.fileURL)
    }

    // MARK: - Timers

    private func rescheduleIdleTimeout(for assembly: Assembly) {
        assembly.idleDeadline = ContinuousClock.now.advanced(by: .seconds(idleTimeoutSeconds))
        guard assembly.idleTask == nil else { return }
        let key = assembly.key
        assembly.idleTask = Task { @MainActor [weak self, weak assembly] in
            while !Task.isCancelled {
                // Compute the next deadline or finalize synchronously so strong
                // references to `self` and `assembly` are never held across
                // `Task.sleep`.
                let nextDeadline: ContinuousClock.Instant? = {
                    guard let self,
                          let assembly,
                          self.assemblies[key] === assembly else { return nil }
                    if ContinuousClock.now >= assembly.idleDeadline {
                        // Talker went silent/out of range without an END.
                        self.finalize(assembly)
                        return nil
                    }
                    return assembly.idleDeadline
                }()
                guard let nextDeadline else { return }
                try? await Task.sleep(until: nextDeadline, clock: .continuous)
            }
        }
    }

    private func scheduleGapRedrain(for assembly: Assembly) {
        assembly.gapRedrain?.cancel()
        let key = assembly.key
        assembly.gapRedrain = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((Self.gapSkipSeconds + 0.05) * 1_000_000_000))
            guard !Task.isCancelled, let self, let assembly = self.assemblies[key] else { return }
            self.drainInOrder(assembly)
            self.finalizeIfComplete(assembly)
        }
    }

    // MARK: - Helpers

    private func pruneFinishedBursts() {
        let now = Date()
        finishedBursts = finishedBursts.filter { $0.value.expiresAt > now }
        while finishedBursts.count >= Self.finishedBurstsCap {
            guard let oldest = finishedBursts.min(by: { $0.value.expiresAt < $1.value.expiresAt }) else { break }
            finishedBursts.removeValue(forKey: oldest.key)
        }
    }

    private static func senderMatches(_ assemblyPeerID: PeerID, messageSender: PeerID?) -> Bool {
        guard let messageSender else { return true }
        if assemblyPeerID == messageSender { return true }
        guard !assemblyPeerID.isGeoDM, !assemblyPeerID.isGeoChat, !assemblyPeerID.isGroup,
              !messageSender.isGeoDM, !messageSender.isGeoChat, !messageSender.isGroup else {
            return false
        }
        return assemblyPeerID.toShort() == messageSender.toShort()
    }

    /// Extracts the 8-byte burst ID from a finalized note's file name
    /// (`voice_<16 hex>.m4a`, including `BLEIncomingFileStore`'s
    /// `<UUID>_voice_<16 hex>.m4a` prefix and legacy collision suffixes).
    static func burstID(fromVoiceFileName fileName: String) -> Data? {
        guard !fileName.contains("/"), !fileName.contains("\\") else { return nil }
        var normalized = Substring(fileName)
        // `BLEIncomingFileStore.uniqueFileURL` prefixes every saved file with
        // `"<36-char UUID>_"`. Strip that exact prefix when present so live
        // bursts absorb finalized BLE transfers without duplicating bubbles.
        if normalized.count > 37 {
            let uuidEnd = normalized.index(normalized.startIndex, offsetBy: 36)
            if normalized[uuidEnd] == "_",
               UUID(uuidString: String(normalized[..<uuidEnd])) != nil {
                normalized = normalized[normalized.index(after: uuidEnd)...]
            }
        }
        guard normalized.hasPrefix("voice_") else { return nil }
        let afterPrefix = normalized.dropFirst("voice_".count)
        let hex = String(afterPrefix.prefix(16))
        guard hex.count == 16, hex.allSatisfy(\.isHexDigit) else { return nil }
        let lowerSuffix = afterPrefix.dropFirst(16).lowercased()
        guard lowerSuffix == ".m4a"
            || (lowerSuffix.hasSuffix(".m4a") && (lowerSuffix.hasPrefix(" ") || lowerSuffix.hasPrefix("_"))) else {
            return nil
        }
        return Data(hexString: hex)
    }

    nonisolated private static let incomingSubdirectory = "\(MimeType.Category.audio.mediaDir)/incoming"

    /// The peer ID and scope in the name mirror the assembly key: colliding
    /// burst IDs from different senders — or from the same sender across DM
    /// and public — land on distinct files instead of truncating each other.
    /// `burstID(fromVoiceFileName:)` still rejects every `voice_live_*` name,
    /// so live captures can never absorb a note.
    private func makeIncomingURL(burstID: Data, peerID: PeerID, scope: VoiceBurstScope) -> URL? {
        guard let directory = try? fileStore.incomingDirectory(subdirectory: Self.incomingSubdirectory) else { return nil }
        let scopeTag: String = switch scope {
        case .directMessage: "dm"
        case .publicMesh: "mesh"
        case .group(let groupPeerID): "grp_\(groupPeerID.id.prefix(12))"
        }
        return directory.appendingPathComponent("\(BLEIncomingFileStore.liveCapturePrefix)\(burstID.hexEncodedString())_\(peerID.id)_\(scopeTag).aac")
    }

    /// Deletes partial live captures left behind by a previous session.
    /// In-session cleanup needs no sweep: absorb, cancel, and empty-finalize
    /// delete their capture file, and finalize promotes keepers off the
    /// `voice_live_` name. So anything the sweep matches was orphaned by a
    /// crash mid-burst — safe to delete, because chat rows are in-memory
    /// only (ConversationStore never persists; the gossip archive replays
    /// `MessageType.message` packets only), so no row from a previous
    /// process can reference the file.
    nonisolated private static func discoverStaleLiveCaptures(in fileStore: BLEIncomingFileStore) -> [URL] {
        let fileManager = fileStore.fileManager
        guard let directory = try? fileStore.incomingDirectory(subdirectory: Self.incomingSubdirectory),
              let contents = try? fileManager.contentsOfDirectory(
                  at: directory,
                  includingPropertiesForKeys: nil,
                  options: [.skipsHiddenFiles]
              )
        else { return [] }
        return contents.filter {
            $0.lastPathComponent.hasPrefix(BLEIncomingFileStore.liveCapturePrefix) && $0.pathExtension == "aac"
        }
    }

    nonisolated private static func removeLiveCaptures(
        _ urls: [URL],
        excludingFileNames: Set<String>,
        in fileStore: BLEIncomingFileStore
    ) {
        let fileManager = fileStore.fileManager
        for url in urls where !excludingFileNames.contains(url.lastPathComponent) {
            try? fileManager.removeItem(at: url)
        }
    }

    nonisolated private static func sweepStaleLiveCaptures(in fileStore: BLEIncomingFileStore) {
        let candidates = discoverStaleLiveCaptures(in: fileStore)
        removeLiveCaptures(candidates, excludingFileNames: [], in: fileStore)
    }

    #if DEBUG
    func _test_drainQuotaQueue() async {
        let queue = quotaQueue
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume()
            }
        }
    }

    func _test_idleDeadline(forBurstID burstID: Data, peerID: PeerID) -> ContinuousClock.Instant? {
        assemblies[AssemblyKey(peerID: peerID, scope: .directMessage, burstID: burstID)]?.idleDeadline
    }
    #endif
}
