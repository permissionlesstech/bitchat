//
// ChatLiveVoiceCoordinator+Assembly.swift
// bitchat
//

import BitFoundation
import BitLogger
import Combine
import Foundation

extension ChatLiveVoiceCoordinator {
    // MARK: - Assembly lifecycle

    func makeAssembly(burstID: Data, peerID: PeerID, scope: VoiceBurstScope, nickname: String, timestamp: Date) -> Assembly? {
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
    func updatePublicTalkerIndicator() {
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
        return ObservationToken.cancelTokensOnDispose(
            [activeChannelToken, statusToken],
            for: subject
        )
    }
    #endif

    /// Coalesces target change events onto the next main-actor turn so
    /// `activeChannel` and `status` mutations settle once before reading the target.
    func scheduleSystemPTTRemoteSpeakerRefresh(using context: any ChatLiveVoiceContext) {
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

    func apply(_ packet: VoiceBurstPacket, payloadByteCount: Int, to assembly: Assembly) {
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

    func finalize(_ assembly: Assembly) {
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

    func cancelAssembly(_ assembly: Assembly, updateIndicators: Bool = true) {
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

    func pruneFinishedBursts() {
        let now = Date()
        finishedBursts = finishedBursts.filter { $0.value.expiresAt > now }
        while finishedBursts.count >= Self.finishedBurstsCap {
            guard let oldest = finishedBursts.min(by: { $0.value.expiresAt < $1.value.expiresAt }) else { break }
            finishedBursts.removeValue(forKey: oldest.key)
        }
    }

    static func senderMatches(_ assemblyPeerID: PeerID, messageSender: PeerID?) -> Bool {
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
    nonisolated static func discoverStaleLiveCaptures(in fileStore: BLEIncomingFileStore) -> [URL] {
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

    nonisolated static func removeLiveCaptures(
        _ urls: [URL],
        excludingFileNames: Set<String>,
        in fileStore: BLEIncomingFileStore
    ) {
        let fileManager = fileStore.fileManager
        for url in urls where !excludingFileNames.contains(url.lastPathComponent) {
            try? fileManager.removeItem(at: url)
        }
    }

    nonisolated static func sweepStaleLiveCaptures(in fileStore: BLEIncomingFileStore) {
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
