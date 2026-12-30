import BitFoundation
import BitLogger
import Combine
import Foundation
import Synchronization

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
    struct AssemblyKey: Hashable {
        let peerID: PeerID
        let scope: VoiceBurstScope
        let burstID: Data
    }

    /// Serializes ADTS file writes off `@MainActor` while keeping `finalize`/`cancel`
    /// able to flush and close deterministically before promoting or deleting the file.
    final class LiveCaptureFileWriter: @unchecked Sendable {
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

    final class Assembly {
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

    struct FinishedBurst {
        let messageID: String
        let peerID: PeerID
        let scope: VoiceBurstScope
        let fileURL: URL
        let messageTimestamp: Date
        let expiresAt: Date
    }

    final class QuotaFence: Sendable {
        private let generation = Mutex<UInt64>(0)

        func currentGeneration() -> UInt64 {
            generation.withLock { $0 }
        }

        func invalidate() {
            generation.withLock { $0 &+= 1 }
        }

        func isCurrent(_ expected: UInt64) -> Bool {
            generation.withLock { $0 == expected }
        }
    }

    /// How long a missing packet stalls delivery before being skipped.
    static let gapSkipSeconds: TimeInterval = 0.5
    static let finishedBurstsCap = 32

    weak var context: (any ChatLiveVoiceContext)?
    let fileStore: BLEIncomingFileStore
    private let blossomMediaService: BlossomMediaService
    let idleTimeoutSeconds: TimeInterval
    static let canceledBurstsCap = 40
    static let teardownCutoffsCap = 128
    let pinnedSystemPTTTargetProvider: @MainActor () -> VoiceNoteTarget?
    let systemPTTSpeakerReporter: @MainActor (String?) -> Void
    private let systemPTTChannelLeaver: @MainActor () -> Void
    private var systemPTTObservationCancellables: Set<AnyCancellable> = []
    let ioQueue = DispatchQueue(label: "chat.bitchat.ptt.live-io", qos: .utility)
    let quotaQueue = DispatchQueue(label: "chat.bitchat.ptt.quota", qos: .utility)
    let quotaFence = QuotaFence()
    /// Captures live in the store's directories, so file operations go
    /// through the store's (injectable) file manager.
    var fileManager: FileManager { fileStore.fileManager }
    var assemblies: [AssemblyKey: Assembly] = [:]
    private var panicGeneration: UInt64 = 0
    private var pendingRemoteUpgradeTasks: [String: (burstKey: AssemblyKey, upgradedMessage: BitchatMessage, task: Task<Void, Never>)] = [:]
    var finishedBursts: [AssemblyKey: FinishedBurst] = [:]
    var canceledBursts = BoundedCache<AssemblyKey, Set<PeerID>>(
        capacity: canceledBurstsCap,
        ttl: TransportConfig.pttFinishedBurstRegistrySeconds
    )
    private var teardownCutoffs = BoundedCache<PeerID, Date>(
        capacity: teardownCutoffsCap,
        ttl: TimeInterval(TransportConfig.bleMaxTimestampSkewMs) / 1000
    )
    /// Live capture filenames created by *this* coordinator instance so an
    /// asynchronous startup sweep launched during lazy initialization can never
    /// unlink an in-flight capture that started immediately after `init()`.
    var createdCaptureFileNames: Set<String> = []
    private var startupSweepTask: Task<Void, Never>?
    /// Players still draining after their assembly — the sole strong owner —
    /// was discarded on burst END. Without this hold the player deallocates
    /// mid-tail (or mid session-acquire, killing the whole burst's audio)
    /// and its registered session token would only be reclaimed by the
    /// deinit backstop. Entries remove themselves via `onStopped`.
    var drainingPlayers: [ObjectIdentifier: (key: AssemblyKey, player: PTTBurstPlayer)] = [:]

    deinit {
        for entry in pendingRemoteUpgradeTasks.values {
            entry.task.cancel()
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
        idleTimeoutSeconds: TimeInterval = TransportConfig.pttBurstEndTimeoutSeconds,
        pinnedSystemPTTTarget: (@MainActor () -> VoiceNoteTarget?)? = nil,
        reportSystemPTTRemoteSpeaker: (@MainActor (String?) -> Void)? = nil,
        systemPTTTargetChanges: AnyPublisher<Void, Never>? = nil,
        leaveSystemPTTChannel: (@MainActor () -> Void)? = nil
    ) {
        self.context = context
        self.fileStore = fileStore
        self.blossomMediaService = blossomMediaService ?? .shared
        self.idleTimeoutSeconds = idleTimeoutSeconds
        self.pinnedSystemPTTTargetProvider = pinnedSystemPTTTarget ?? {
            #if os(iOS)
            SystemPTTChannelManager.shared.activeChannel?.target
            #else
            nil
            #endif
        }
        self.systemPTTSpeakerReporter = reportSystemPTTRemoteSpeaker ?? { nickname in
            SystemPTTChannelManager.shared.reportRemoteSpeaker(nickname)
        }
        self.systemPTTChannelLeaver = leaveSystemPTTChannel ?? {
            SystemPTTChannelManager.shared.leaveCurrentChannel(abortActiveCapture: true)
        }
        let resolvedTargetChanges: AnyPublisher<Void, Never>?
        if let systemPTTTargetChanges {
            resolvedTargetChanges = systemPTTTargetChanges
        } else {
            #if os(iOS)
            resolvedTargetChanges = (pinnedSystemPTTTarget == nil && reportSystemPTTRemoteSpeaker == nil && leaveSystemPTTChannel == nil)
                ? Self.systemPTTTargetChanges(for: .shared)
                : nil
            #else
            resolvedTargetChanges = nil
            #endif
        }
        resolvedTargetChanges?
            .sink { [weak self] in
                self?.refreshSystemPTTRemoteSpeaker()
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
            let now = Date()
            if isCanceledBurst(peerID: peerID, scope: resolvedScope, burstID: packet.burstID, now: now) {
                return
            }
            let cutoffKey = Self.teardownCutoffKey(scope: resolvedScope, peerID: peerID)
            if let cutoffKey, let cutoff = teardownCutoffs.value(for: cutoffKey, now: now) {
                if timestamp <= cutoff {
                    canceledBursts.set(key, value: [], now: now)
                    return
                }
                if case .frames = packet.kind {
                    return
                }
            }
            // A data packet with no prior START (lost or mid-burst join)
            // still opens the assembly with the default codec.
            guard assemblies.count < TransportConfig.pttMaxConcurrentAssemblies else {
                SecureLogger.debug("PTT: dropping burst from \(peerID.id.prefix(8))… — assembly cap reached", category: .voice)
                return
            }
            let nickname = resolveNickname()
            guard let assembly = makeAssembly(burstID: packet.burstID, peerID: peerID, scope: resolvedScope, nickname: nickname, timestamp: timestamp) else { return }
            if resolvedScope == .directMessage, let cutoffKey {
                teardownCutoffs.remove(cutoffKey)
            }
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
        let draining = Array(drainingPlayers.values)
        drainingPlayers.removeAll(keepingCapacity: false)
        for entry in draining {
            entry.player.stop()
        }
    }

    /// Cancels active live-voice bursts, closes capture file handles, and
    /// joins background file/quota queues before wiping local media directories
    /// without leaving an active Everyday Mode system PTT channel.
    func cancelActiveBurstsForMediaWipe() {
        panicGeneration &+= 1
        let upgradeTasks = Array(pendingRemoteUpgradeTasks.values)
        pendingRemoteUpgradeTasks.removeAll(keepingCapacity: false)
        for entry in upgradeTasks {
            entry.task.cancel()
        }
        quotaFence.invalidate()
        for assembly in Array(assemblies.values) {
            cancelAssembly(assembly)
        }
        let draining = Array(drainingPlayers.values)
        drainingPlayers.removeAll(keepingCapacity: false)
        for entry in draining {
            entry.player.stop()
        }
        finishedBursts.removeAll(keepingCapacity: false)
        canceledBursts.removeAll(keepingCapacity: false)
        teardownCutoffs.removeAll(keepingCapacity: false)
        createdCaptureFileNames.removeAll(keepingCapacity: false)
        startupSweepTask?.cancel()
        startupSweepTask = nil
        quotaQueue.sync {}
        ioQueue.sync {}
        updatePublicTalkerIndicator()
    }

    /// Stop every live file handle/player before the panic media directory is
    /// removed. This prevents an in-flight assembly from continuing to write
    /// through an unlinked file after the wipe returns.
    func resetForPanic() {
        cancelActiveBurstsForMediaWipe()
        systemPTTChannelLeaver()
    }

    /// Cancels active bursts, draining tails, finished-burst records, pending
    /// remote-media upgrades, and a matching pinned Lock-Screen PTT channel
    /// for conversations that were deleted or groups the user left or lost.
    @discardableResult
    func cancelConversations(for peerIDs: Set<PeerID>) -> [BitchatMessage] {
        guard !peerIDs.isEmpty else { return [] }
        let now = Date()
        let dmAliases: Set<PeerID> = peerIDs.contains(where: Self.isEligibleNoiseAlias)
            ? peerIDs.filter(\.isGeoDM)
            : []
        var canceledUpgradeMessages: [BitchatMessage] = []

        for peerID in peerIDs {
            let scope: VoiceBurstScope = peerID.isGroup ? .group(peerID) : .directMessage
            if let cutoffKey = Self.teardownCutoffKey(scope: scope, peerID: peerID) {
                teardownCutoffs.set(cutoffKey, value: now, now: now)
            }
        }
        // Record lowest-urgency bursts first so active assemblies stay newest
        // under `canceledBursts`'s capacity cap.
        for (id, entry) in pendingRemoteUpgradeTasks
        where Self.matches(scope: entry.burstKey.scope, peerID: entry.burstKey.peerID, in: peerIDs) {
            pendingRemoteUpgradeTasks.removeValue(forKey: id)
            canceledBursts.set(entry.burstKey, value: entry.burstKey.scope == .directMessage ? dmAliases : [], now: now)
            canceledUpgradeMessages.append(entry.upgradedMessage)
            entry.task.cancel()
        }
        for (key, burst) in finishedBursts
        where Self.matches(scope: burst.scope, peerID: burst.peerID, in: peerIDs) {
            canceledBursts.set(key, value: key.scope == .directMessage ? dmAliases : [], now: now)
            finishedBursts.removeValue(forKey: key)
        }
        for (id, entry) in drainingPlayers
        where Self.matches(scope: entry.key.scope, peerID: entry.key.peerID, in: peerIDs) {
            drainingPlayers.removeValue(forKey: id)
            canceledBursts.set(entry.key, value: entry.key.scope == .directMessage ? dmAliases : [], now: now)
            entry.player.stop()
        }
        for assembly in Array(assemblies.values)
        where Self.matches(scope: assembly.scope, peerID: assembly.peerID, in: peerIDs) {
            canceledBursts.set(assembly.key, value: assembly.key.scope == .directMessage ? dmAliases : [], now: now)
            cancelAssembly(assembly)
        }
        if let target = pinnedSystemPTTTargetProvider(), Self.matches(target: target, in: peerIDs) {
            systemPTTChannelLeaver()
        }
        return canceledUpgradeMessages
    }

    private func isCanceledBurst(peerID: PeerID, scope: VoiceBurstScope, burstID: Data, now: Date = Date()) -> Bool {
        guard scope != .publicMesh, canceledBursts.count > 0 else { return false }
        canceledBursts.pruneExpired(now: now)
        return canceledBursts.allValues.contains { canceled, aliases in
            canceled.scope == scope
                && canceled.burstID == burstID
                && (Self.peerMatchesRemoved(peerID, in: [canceled.peerID]) || aliases.contains(peerID))
        }
    }

    static func matches(scope: VoiceBurstScope, peerID: PeerID, in peerIDs: Set<PeerID>) -> Bool {
        switch scope {
        case .publicMesh: false
        case .group(let groupPeerID): peerIDs.contains(groupPeerID)
        case .directMessage: peerMatchesRemoved(peerID, in: peerIDs)
        }
    }

    static func matches(target: VoiceNoteTarget, in peerIDs: Set<PeerID>) -> Bool {
        switch target {
        case .publicMesh: false
        case .privateChat(let id): id.isGroup ? peerIDs.contains(id) : peerMatchesRemoved(id, in: peerIDs)
        }
    }

    static func peerMatchesRemoved(_ candidate: PeerID, in peerIDs: Set<PeerID>) -> Bool {
        if peerIDs.contains(candidate) { return true }
        guard isEligibleNoiseAlias(candidate) else { return false }
        let shortID = candidate.toShort()
        return peerIDs.contains { isEligibleNoiseAlias($0) && $0.toShort() == shortID }
    }

    private static func teardownCutoffKey(scope: VoiceBurstScope, peerID: PeerID) -> PeerID? {
        switch scope {
        case .group(let groupPeerID): groupPeerID
        case .directMessage: isEligibleNoiseAlias(peerID) ? peerID.toShort() : nil
        case .publicMesh: nil
        }
    }

    private static func isEligibleNoiseAlias(_ peerID: PeerID) -> Bool {
        (peerID.prefix == .empty || peerID.prefix == .noise)
            && (peerID.isShort || peerID.isNoiseKeyHex)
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

        let resolvedScope: VoiceBurstScope
        if let groupPeerID {
            resolvedScope = .group(groupPeerID)
        } else {
            resolvedScope = message.isPrivate ? .directMessage : .publicMesh
        }
        if let senderPeerID = message.senderPeerID,
           isCanceledBurst(peerID: senderPeerID, scope: resolvedScope, burstID: burstID) {
            return true
        }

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
                burstKey: entry.key,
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
        burstKey: AssemblyKey,
        peerID: PeerID,
        liveFileURL: URL
    ) {
        guard upgradedMessage.isPrivate else { return }
        let targetPeerID: PeerID
        switch burstKey.scope {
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
        pendingRemoteUpgradeTasks[messageID]?.task.cancel()
        pendingRemoteUpgradeTasks[messageID] = (burstKey: burstKey, upgradedMessage: upgradedMessage, task: Task { @MainActor [weak self] in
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
        })
    }
}
