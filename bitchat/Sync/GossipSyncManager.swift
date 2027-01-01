import Foundation
import BitLogger
import BitFoundation

// Gossip-based sync manager using on-demand GCS filters
final class GossipSyncManager: @unchecked Sendable {
    protocol Delegate: AnyObject {
        func sendPacket(_ packet: BitchatPacket)
        func sendPacket(to peerID: PeerID, packet: BitchatPacket)
        func signPacketForBroadcast(_ packet: BitchatPacket) -> BitchatPacket
        func getConnectedPeers() -> [PeerID]
        func hasSyncTargets() -> Bool
    }

    enum ArchiveAccess: Sendable {
        case enabled
        case disabled
        case unknown
    }

    static let pendingArchiveDeletionKey = "chat.bitchat.gossipArchive.deletePending"

    private struct StoredEntry {
        let packet: BitchatPacket
        let hash64: UInt64
        let persistable: Bool
    }

    private struct PacketStore {
        private(set) var packets: [String: StoredEntry] = [:]
        private var order: [String] = []
        private var orderHead: Int = 0
        /// Sum of retained payload sizes, maintained on every insert/remove.
        private var payloadBytes = 0

        private var activeOrderCount: Int { order.count - orderHead }

        /// Evicts oldest-first until both the count and the byte budget hold.
        /// The count cap alone let a few max-size packets per slot pin
        /// hundreds of MB; the budget bounds memory whatever the sizes.
        @discardableResult
        mutating func insert(
            idHex: String,
            hash64: UInt64,
            packet: BitchatPacket,
            capacity: Int,
            byteBudget: Int,
            persistable: Bool = true
        ) -> Bool {
            let packetBytes = packet.retainedPayloadBytes
            guard capacity > 0, packetBytes <= byteBudget else { return false }
            let storedPersistable: Bool
            if let existing = packets[idHex] {
                storedPersistable = existing.persistable && persistable
                let entry = StoredEntry(
                    packet: packet,
                    hash64: hash64,
                    persistable: storedPersistable
                )
                payloadBytes += packetBytes - existing.packet.retainedPayloadBytes
                packets[idHex] = entry
            } else {
                storedPersistable = persistable
                let entry = StoredEntry(packet: packet, hash64: hash64, persistable: persistable)
                packets[idHex] = entry
                order.append(idHex)
                payloadBytes += packetBytes
            }
            evictIfNeeded(capacity: capacity, byteBudget: byteBudget)
            return storedPersistable
        }

        /// Inserts restored disk entries ahead of live entries so older disk
        /// items evict before newer live ones, and promotes matching live entries.
        mutating func mergeRestored(
            _ restored: [(idHex: String, hash64: UInt64, packet: BitchatPacket)],
            capacity: Int,
            byteBudget: Int
        ) {
            guard capacity > 0 else { return }
            var mergedOrder: [String] = []
            mergedOrder.reserveCapacity(restored.count + activeOrderCount)
            for item in restored {
                if let existing = packets[item.idHex] {
                    if !existing.persistable {
                        packets[item.idHex] = StoredEntry(
                            packet: existing.packet,
                            hash64: existing.hash64,
                            persistable: true
                        )
                    }
                    continue
                }
                let packetBytes = item.packet.retainedPayloadBytes
                guard packetBytes <= byteBudget else { continue }
                packets[item.idHex] = StoredEntry(
                    packet: item.packet,
                    hash64: item.hash64,
                    persistable: true
                )
                payloadBytes += packetBytes
                mergedOrder.append(item.idHex)
            }
            for key in order[orderHead...] {
                mergedOrder.append(key)
            }
            order = mergedOrder
            orderHead = 0
            evictIfNeeded(capacity: capacity, byteBudget: byteBudget)
        }

        private mutating func evictIfNeeded(capacity: Int, byteBudget: Int) {
            while activeOrderCount > capacity || payloadBytes > byteBudget {
                let victim = order[orderHead]
                orderHead += 1
                if let evicted = packets.removeValue(forKey: victim) {
                    payloadBytes -= evicted.packet.retainedPayloadBytes
                }
            }
            if orderHead == order.count {
                order.removeAll(keepingCapacity: true)
                orderHead = 0
            } else if orderHead >= 64 && orderHead * 2 >= order.count {
                order.removeFirst(orderHead)
                orderHead = 0
            }
        }

        mutating func markAllNonPersistable() {
            for (key, entry) in packets where entry.persistable {
                packets[key] = StoredEntry(packet: entry.packet, hash64: entry.hash64, persistable: false)
            }
        }

        func freshCount(isFresh: (BitchatPacket) -> Bool) -> Int {
            var count = 0
            for key in order[orderHead...] {
                guard let entry = packets[key], isFresh(entry.packet) else { continue }
                count &+= 1
            }
            return count
        }

        func forEachFreshEntry(isFresh: (BitchatPacket) -> Bool, _ body: (StoredEntry) -> Void) {
            for key in order[orderHead...] {
                guard let entry = packets[key], isFresh(entry.packet) else { continue }
                body(entry)
            }
        }

        func allEntries(isFresh: (BitchatPacket) -> Bool) -> [StoredEntry] {
            var result: [StoredEntry] = []
            result.reserveCapacity(activeOrderCount)
            for key in order[orderHead...] {
                guard let entry = packets[key], isFresh(entry.packet) else { continue }
                result.append(entry)
            }
            return result
        }

        func allPackets(isFresh: (BitchatPacket) -> Bool) -> [BitchatPacket] {
            allEntries(isFresh: isFresh).map(\.packet)
        }

        func allPersistablePackets(isFresh: (BitchatPacket) -> Bool) -> [BitchatPacket] {
            allEntries(isFresh: isFresh).filter(\.persistable).map(\.packet)
        }

        @discardableResult
        mutating func remove(where shouldRemove: (BitchatPacket) -> Bool) -> Bool {
            var removedPersistable = false
            var nextOrder: [String] = []
            nextOrder.reserveCapacity(activeOrderCount)
            for key in order[orderHead...] {
                guard let entry = packets[key] else { continue }
                if shouldRemove(entry.packet) {
                    if entry.persistable { removedPersistable = true }
                    packets.removeValue(forKey: key)
                    payloadBytes -= entry.packet.retainedPayloadBytes
                } else {
                    nextOrder.append(key)
                }
            }
            order = nextOrder
            orderHead = 0
            return removedPersistable
        }

        @discardableResult
        mutating func removeExpired(isFresh: (BitchatPacket) -> Bool) -> Bool {
            remove { !isFresh($0) }
        }
    }

    private struct SyncSchedule {
        let types: SyncTypeFlags
        let interval: TimeInterval
        var lastSent: Date
    }

    struct Config {
        var seenCapacity: Int = TransportConfig.syncSeenCapacity
        var gcsMaxBytes: Int = TransportConfig.syncGCSMaxBytes
        var gcsTargetFpr: Double = TransportConfig.syncGCSTargetFpr
        var maxMessageAgeSeconds: TimeInterval = TransportConfig.syncMaxMessageAgeSeconds
        // Whole public messages stay sync-able much longer so devices carry
        // the room's recent history between partitions and across restarts.
        var publicMessageMaxAgeSeconds: TimeInterval = TransportConfig.syncPublicMessageMaxAgeSeconds
        var maintenanceIntervalSeconds: TimeInterval = TransportConfig.syncMaintenanceIntervalSeconds
        var stalePeerCleanupIntervalSeconds: TimeInterval = TransportConfig.syncStalePeerCleanupIntervalSeconds
        var stalePeerTimeoutSeconds: TimeInterval = TransportConfig.syncStalePeerTimeoutSeconds
        var fragmentCapacity: Int = TransportConfig.syncFragmentCapacity
        var fileTransferCapacity: Int = TransportConfig.syncFileTransferCapacity
        var groupMessageCapacity: Int = 200
        // Payload byte budgets on top of the count caps. Each sits well above
        // what the count cap holds in ordinary traffic (1000 chat messages,
        // 600 fragments of ~500 B), so it only binds when packets are
        // oversized — e.g. 200 file transfers at the 1.1 MB frame cap.
        var messageByteBudget: Int = 8 * 1024 * 1024
        var fragmentByteBudget: Int = 1024 * 1024
        var fileTransferByteBudget: Int = 32 * 1024 * 1024
        var groupMessageByteBudget: Int = 4 * 1024 * 1024
        var fragmentSyncIntervalSeconds: TimeInterval = TransportConfig.syncFragmentIntervalSeconds
        var fileTransferSyncIntervalSeconds: TimeInterval = TransportConfig.syncFileTransferIntervalSeconds
        var messageSyncIntervalSeconds: TimeInterval = TransportConfig.syncMessageIntervalSeconds
        // Board posts are few but long-lived (days, until each post's own
        // expiry), so they get a slow round with their own capacity instead
        // of competing with the 15-minute message window.
        var boardCapacity: Int = 200
        var boardSyncIntervalSeconds: TimeInterval = 60.0
        var responseRateLimitMaxResponses: Int = TransportConfig.syncResponseRateLimitMaxResponses
        var responseRateLimitWindowSeconds: TimeInterval = TransportConfig.syncResponseRateLimitWindowSeconds
        // Prekey bundles: one per peer, own sync round, long freshness so
        // bundles persist mesh-wide while their owners are offline.
        var prekeyBundleCapacity: Int = TransportConfig.syncPrekeyBundleCapacity
        var prekeyBundleSyncIntervalSeconds: TimeInterval = TransportConfig.syncPrekeyBundleIntervalSeconds
        var prekeyBundleMaxAgeSeconds: TimeInterval = TransportConfig.syncPrekeyBundleMaxAgeSeconds
        // Future bound for every store: matches the ingress skew so nothing
        // the radio accepts is refused here.
        var maxFutureSkewMs: UInt64 = TransportConfig.bleMaxTimestampSkewMs
    }

    private var mySenderIDData: Data
    private let config: Config
    private let requestSyncManager: RequestSyncManager
    private let archive: GossipMessageArchive?
    private let archiveDefaults: UserDefaults?
    private let isSenderBlocked: (@Sendable (Data) -> Bool)?
    weak var delegate: Delegate?

    /// Source of raw signed board packets (posts + tombstones). The board
    /// store is the single owner of board retention (expiry, tombstones,
    /// caps, persistence), so sync rounds query it instead of keeping a
    /// second copy here. Must be thread-safe; set before `start()`.
    var boardPacketsProvider: (() -> [BitchatPacket])?

    // Storage: broadcast packets by type, and latest announce per sender
    private var messages = PacketStore()
    private var fragments = PacketStore()
    private var fileTransfers = PacketStore()
    private var groupMessages = PacketStore()
    private var latestAnnouncementByPeer: [PeerID: StoredEntry] = [:]
    // Latest verified prekey bundle per owner. Unlike announces, bundles are
    // NOT dropped on leave/stale peer: their whole purpose is reaching a
    // sender while the owner is away.
    private var latestPrekeyBundleByPeer: [PeerID: StoredEntry] = [:]
    private var archiveAccess: ArchiveAccess
    private var needsRestore: Bool
    private var pendingArchiveDeletion: Bool
    private var pendingPurgedSenderIDs: Set<PeerID> = []
    private var archiveDirty = false
    private var isStopped = false

    // Timer
    private var periodicTimer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "mesh.sync", qos: .utility)
    private var lastStalePeerCleanup: Date = .distantPast
    private var syncSchedules: [SyncSchedule] = []
    private var responseRateLimiter: SyncResponseRateLimiter

    init(
        myPeerID: PeerID,
        config: Config = Config(),
        requestSyncManager: RequestSyncManager,
        archive: GossipMessageArchive? = nil,
        initialArchiveAccess: ArchiveAccess = .enabled,
        archiveDefaults: UserDefaults? = nil,
        isSenderBlocked: (@Sendable (Data) -> Bool)? = nil
    ) {
        let persistedPendingDeletion = archiveDefaults?.bool(forKey: Self.pendingArchiveDeletionKey) ?? false
        self.mySenderIDData = Data(hexString: myPeerID.id) ?? Data()
        self.config = config
        self.requestSyncManager = requestSyncManager
        self.archive = archive
        self.archiveDefaults = archiveDefaults
        self.isSenderBlocked = isSenderBlocked
        self.archiveAccess = initialArchiveAccess
        self.pendingArchiveDeletion = persistedPendingDeletion
        self.needsRestore = (archive != nil && !persistedPendingDeletion && initialArchiveAccess != .disabled)
        self.responseRateLimiter = SyncResponseRateLimiter(
            maxResponses: config.responseRateLimitMaxResponses,
            window: config.responseRateLimitWindowSeconds
        )
        var schedules: [SyncSchedule] = []
        if config.seenCapacity > 0 && config.messageSyncIntervalSeconds > 0 {
            // Group messages ride the public-message cadence; old clients
            // ignore the extended bit and answer with announces/messages only.
            var messageTypes: SyncTypeFlags = .publicMessages
            if config.groupMessageCapacity > 0 {
                messageTypes.formUnion(.groupMessage)
            }
            schedules.append(SyncSchedule(types: messageTypes, interval: config.messageSyncIntervalSeconds, lastSent: .distantPast))
        }
        if config.fragmentCapacity > 0 && config.fragmentSyncIntervalSeconds > 0 {
            schedules.append(SyncSchedule(types: .fragment, interval: config.fragmentSyncIntervalSeconds, lastSent: .distantPast))
        }
        if config.fileTransferCapacity > 0 && config.fileTransferSyncIntervalSeconds > 0 {
            schedules.append(SyncSchedule(types: .fileTransfer, interval: config.fileTransferSyncIntervalSeconds, lastSent: .distantPast))
        }
        if config.prekeyBundleCapacity > 0 && config.prekeyBundleSyncIntervalSeconds > 0 {
            schedules.append(SyncSchedule(types: .prekeyBundle, interval: config.prekeyBundleSyncIntervalSeconds, lastSent: .distantPast))
        }
        if config.boardCapacity > 0 && config.boardSyncIntervalSeconds > 0 {
            schedules.append(SyncSchedule(types: .board, interval: config.boardSyncIntervalSeconds, lastSent: .distantPast))
        }
        syncSchedules = schedules

        if archive != nil {
            queue.async { [weak self] in
                guard let self, !self.isStopped else { return }
                if self.archiveAccess == .disabled
                    || self.pendingArchiveDeletion
                    || self.archiveDefaults?.bool(forKey: Self.pendingArchiveDeletionKey) == true {
                    _ = self.wipeArchiveLocked()
                } else if self.archiveAccess == .enabled {
                    self.restoreArchivedMessagesIfReadyLocked()
                }
            }
        }
    }

    deinit {
        periodicTimer?.cancel()
        periodicTimer = nil
    }

    func start() {
        queue.async { [weak self] in
            self?.startLocked()
        }
    }

    private func startLocked() {
        periodicTimer?.cancel()
        periodicTimer = nil
        isStopped = false
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let interval = max(0.1, config.maintenanceIntervalSeconds)
        // Generous leeway on long maintenance cadences lets the OS coalesce CPU wakeups.
        let leeway: DispatchTimeInterval = interval >= 10.0 ? .seconds(5) : .seconds(1)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: leeway)
        timer.setEventHandler { [weak self] in
            self?.performPeriodicMaintenance()
        }
        timer.resume()
        periodicTimer = timer
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopLocked()
        }
    }

    private func stopLocked() {
        isStopped = true
        periodicTimer?.cancel()
        periodicTimer = nil
    }

    /// Synchronously stops periodic maintenance, drains in-flight sync-queue work,
    /// clears retained gossip buffers, and wipes the persisted public-message archive
    /// so no pending `persistNow()` or maintenance pass can recreate it after panic.
    func stopAndWipeSynchronously() {
        queue.sync {
            stopLocked()
            clearAllStoresLocked()
            _ = wipeArchiveLocked()
        }
    }

    func disableArchive() {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            self.applyArchiveAccessLocked(.disabled)
        }
    }

    func refreshArchiveAccess(evaluate: @escaping @Sendable () -> ArchiveAccess?) {
        queue.async { [weak self] in
            guard let self, !self.isStopped, let resolved = evaluate() else { return }
            self.applyArchiveAccessLocked(resolved)
        }
    }

    func updateLocalIdentity(_ peerID: PeerID) {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            let oldPeerID = PeerID(hexData: self.mySenderIDData)
            if oldPeerID != peerID {
                self.latestAnnouncementByPeer.removeValue(forKey: oldPeerID)
                self.latestPrekeyBundleByPeer.removeValue(forKey: oldPeerID)
            }
            self.mySenderIDData = Data(hexString: peerID.id) ?? Data()
        }
    }

    func resetForIdentityChange(newPeerID: PeerID, deferArchiveAccess: Bool) {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            self.clearAllStoresLocked()
            self.mySenderIDData = Data(hexString: newPeerID.id) ?? Data()
            if deferArchiveAccess, self.archiveAccess != .disabled {
                self.archiveAccess = .unknown
            }
            _ = self.wipeArchiveLocked()
        }
    }

    private func clearAllStoresLocked() {
        messages.remove { _ in true }
        fragments.remove { _ in true }
        fileTransfers.remove { _ in true }
        groupMessages.remove { _ in true }
        latestAnnouncementByPeer.removeAll()
        latestPrekeyBundleByPeer.removeAll()
        pendingPurgedSenderIDs.removeAll()
    }

    private func setPendingArchiveDeletionLocked(_ pending: Bool) {
        pendingArchiveDeletion = pending
        if pending {
            archiveDefaults?.set(true, forKey: Self.pendingArchiveDeletionKey)
        } else {
            archiveDefaults?.removeObject(forKey: Self.pendingArchiveDeletionKey)
        }
    }

    @discardableResult
    private func wipeArchiveLocked() -> Bool {
        archiveDirty = false
        needsRestore = false
        guard let archive else {
            setPendingArchiveDeletionLocked(false)
            pendingPurgedSenderIDs.removeAll()
            return true
        }
        let deleted = archive.wipe()
        setPendingArchiveDeletionLocked(!deleted)
        if deleted {
            pendingPurgedSenderIDs.removeAll()
        }
        return deleted
    }

    private func retryPendingArchiveDeletionLocked() -> Bool {
        guard pendingArchiveDeletion || archiveDefaults?.bool(forKey: Self.pendingArchiveDeletionKey) == true else {
            return true
        }
        return wipeArchiveLocked()
    }

    private func applyArchiveAccessLocked(_ access: ArchiveAccess) {
        switch access {
        case .disabled:
            archiveAccess = .disabled
            messages.markAllNonPersistable()
            _ = wipeArchiveLocked()
        case .enabled:
            archiveAccess = .enabled
            guard retryPendingArchiveDeletionLocked() else { return }
            restoreArchivedMessagesIfReadyLocked()
        case .unknown:
            archiveAccess = .unknown
            _ = retryPendingArchiveDeletionLocked()
        }
    }

    func scheduleInitialSyncToPeer(_ peerID: PeerID, delaySeconds: TimeInterval = 5.0) {
        queue.asyncAfter(deadline: .now() + delaySeconds) { [weak self] in
            guard let self = self, !self.isStopped else { return }

            var coreTypes: SyncTypeFlags = .publicMessages
            if self.config.groupMessageCapacity > 0 {
                coreTypes.formUnion(.groupMessage)
            }
            if self.config.prekeyBundleCapacity > 0 && self.config.prekeyBundleSyncIntervalSeconds > 0 {
                coreTypes.formUnion(.prekeyBundle)
            }
            if self.config.boardCapacity > 0 && self.config.boardSyncIntervalSeconds > 0 && self.boardPacketsProvider != nil {
                coreTypes.formUnion(.board)
            }

            var mediaTypes: SyncTypeFlags = []
            if self.config.fragmentCapacity > 0 && self.config.fragmentSyncIntervalSeconds > 0 {
                mediaTypes.formUnion(.fragment)
            }
            if self.config.fileTransferCapacity > 0 && self.config.fileTransferSyncIntervalSeconds > 0 {
                mediaTypes.formUnion(.fileTransfer)
            }

            if self.shouldSplitInitialSync(coreTypes: coreTypes, mediaTypes: mediaTypes) {
                // Separate text/presence/boards/prekeys from high-volume media
                // fragments when combining them would overflow the GCS filter
                // budget and pull the `sinceTimestamp` cursor past older chat.
                let corePayload = self.buildGcsPayload(for: coreTypes)
                self.sendRequestSync(to: peerID, payload: corePayload)
                let mediaPayload = self.buildGcsPayload(for: mediaTypes)
                self.sendRequestSync(to: peerID, payload: mediaPayload)
            } else {
                let allTypes = coreTypes.union(mediaTypes)
                let payload = self.buildGcsPayload(for: allTypes)
                self.sendRequestSync(to: peerID, payload: payload)
            }
        }
    }

    private func shouldSplitInitialSync(coreTypes: SyncTypeFlags, mediaTypes: SyncTypeFlags) -> Bool {
        guard !mediaTypes.isEmpty else { return false }
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        func isFresh(_ pkt: BitchatPacket) -> Bool {
            isPacketFresh(pkt, nowMs: nowMs)
        }
        var mediaCount = 0
        if mediaTypes.contains(.fragment) {
            mediaCount += fragments.freshCount(isFresh: isFresh)
        }
        if mediaTypes.contains(.fileTransfer) {
            mediaCount += fileTransfers.freshCount(isFresh: isFresh)
        }
        guard mediaCount > 0 else { return false }

        var coreCount = 0
        if coreTypes.contains(.announce) {
            for (_, entry) in latestAnnouncementByPeer where isFresh(entry.packet) {
                coreCount += 1
            }
        }
        if coreTypes.contains(.message) {
            coreCount += messages.freshCount(isFresh: isFresh)
        }
        if coreTypes.contains(.groupMessage) {
            coreCount += groupMessages.freshCount(isFresh: isFresh)
        }
        if coreTypes.contains(.prekeyBundle) {
            for (_, entry) in latestPrekeyBundleByPeer where isFresh(entry.packet) {
                coreCount += 1
            }
        }
        if coreTypes.contains(.boardPost) {
            coreCount += (boardPacketsProvider?() ?? []).count
        }

        let p = GCSFilter.deriveP(targetFpr: config.gcsTargetFpr)
        let nMax = GCSFilter.estimateMaxElements(sizeBytes: config.gcsMaxBytes, p: p)
        let cap = max(1, config.seenCapacity)
        return (coreCount + mediaCount) > min(nMax, cap)
    }

    func onPublicPacketSeen(_ packet: BitchatPacket) {
        queue.async { [weak self] in
            self?._onPublicPacketSeen(packet)
        }
    }

    // Helper to check if a packet is within the age threshold. Whole public
    // messages get the long town-crier window; fragments, file transfers and
    // announces keep the short one.
    private func isPacketFresh(_ packet: BitchatPacket, nowMs: UInt64) -> Bool {
        // Group messages share the whole-message window: members off the mesh
        // for a while should backfill their crew's history like public chat.
        let maxAgeSeconds: TimeInterval
        switch packet.type {
        case MessageType.message.rawValue, MessageType.groupMessage.rawValue:
            maxAgeSeconds = config.publicMessageMaxAgeSeconds
        case MessageType.prekeyBundle.rawValue:
            maxAgeSeconds = config.prekeyBundleMaxAgeSeconds
        default:
            maxAgeSeconds = config.maxMessageAgeSeconds
        }
        // Age windows only bound the past. A future-dated packet would never
        // expire, sort ahead of everything in each GCS filter, and push the
        // requester's since-cursor past all real history, so anything dated
        // beyond the ingress skew is never stored, served or restored.
        if packet.timestamp > nowMs, packet.timestamp - nowMs > config.maxFutureSkewMs {
            return false
        }
        let ageThresholdMs = UInt64(maxAgeSeconds * 1000)

        // If current time is less than threshold, accept all (handle clock issues gracefully)
        guard nowMs >= ageThresholdMs else { return true }

        let cutoffMs = nowMs - ageThresholdMs
        return packet.timestamp >= cutoffMs
    }

    private func isAnnouncementFresh(_ packet: BitchatPacket, nowMs: UInt64) -> Bool {
        guard config.stalePeerTimeoutSeconds > 0 else { return true }
        let timeoutMs = UInt64(config.stalePeerTimeoutSeconds * 1000)
        guard nowMs >= timeoutMs else { return true }
        let cutoffMs = nowMs - timeoutMs
        return packet.timestamp >= cutoffMs
    }

    private static func makeEntry(_ packet: BitchatPacket) -> (idHex: String, entry: StoredEntry) {
        let idBytes = PacketIdUtil.computeId(packet)
        let hash64 = GCSFilter.hash64(idBytes)
        return (idBytes.hexEncodedString(), StoredEntry(packet: packet, hash64: hash64, persistable: true))
    }

    private func _onPublicPacketSeen(_ packet: BitchatPacket) {
        guard !isStopped, let messageType = MessageType(rawValue: packet.type) else { return }
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)

        if messageType == .announce {
            guard isPacketFresh(packet, nowMs: nowMs) else { return }
            let sender = PeerID(hexData: packet.senderID)
            guard isAnnouncementFresh(packet, nowMs: nowMs) else {
                expireStalePresence(for: sender)
                return
            }
            let maxAnnouncements = max(1, config.seenCapacity)
            if latestAnnouncementByPeer[sender] == nil,
               latestAnnouncementByPeer.count >= maxAnnouncements,
               let oldestPeer = latestAnnouncementByPeer.min(by: { $0.value.packet.timestamp < $1.value.packet.timestamp })?.key {
                latestAnnouncementByPeer.removeValue(forKey: oldestPeer)
            }
            latestAnnouncementByPeer[sender] = Self.makeEntry(packet).entry
            return
        }

        guard BLEPacketFreshnessPolicy.isBroadcastRecipient(packet.recipientID),
              isPacketFresh(packet, nowMs: nowMs) else { return }

        switch messageType {
        case .message:
            let canPersist = (archiveAccess == .enabled && !pendingArchiveDeletion)
            let (idHex, entry) = Self.makeEntry(packet)
            let storedPersistable = messages.insert(
                idHex: idHex,
                hash64: entry.hash64,
                packet: packet,
                capacity: max(1, config.seenCapacity),
                byteBudget: config.messageByteBudget,
                persistable: canPersist
            )
            if storedPersistable {
                archiveDirty = true
            }
        case .fragment:
            guard let originalType = BLEFragmentHeader.originalType(in: packet.payload),
                  SyncTypeFlags.isGossipServedPayloadType(originalType) else { return }
            let (idHex, entry) = Self.makeEntry(packet)
            fragments.insert(idHex: idHex, hash64: entry.hash64, packet: packet, capacity: max(1, config.fragmentCapacity), byteBudget: config.fragmentByteBudget)
        case .fileTransfer:
            let (idHex, entry) = Self.makeEntry(packet)
            fileTransfers.insert(idHex: idHex, hash64: entry.hash64, packet: packet, capacity: max(1, config.fileTransferCapacity), byteBudget: config.fileTransferByteBudget)
        case .groupMessage:
            // Carried and served like public chat so offline members get BLE
            // backfill on reconnect, but kept in memory only: Crew Radar pins and
            // located check-ins carry exact coordinates, which the privacy policy keeps in RAM.
            let (idHex, entry) = Self.makeEntry(packet)
            groupMessages.insert(idHex: idHex, hash64: entry.hash64, packet: packet, capacity: max(1, config.groupMessageCapacity), byteBudget: config.groupMessageByteBudget)
        case .prekeyBundle:
            // Callers only feed verified bundles here (own bundles at send
            // time, peers' after signature verification), so gossip never
            // spreads a bundle this node couldn't attribute.
            // Key by the bundle's authenticated identity (its noise static key),
            // NOT the unauthenticated packet senderID. Otherwise one valid
            // bundle re-broadcast under many fabricated sender IDs would create
            // one cache entry each and exhaust the per-owner cap, starving
            // legitimate bundles. One owner ⇒ at most one entry.
            guard let bundle = PrekeyBundle.decode(packet.payload) else { return }
            let owner = PeerID(publicKey: bundle.noiseStaticPublicKey)
            if let existing = latestPrekeyBundleByPeer[owner],
               existing.packet.timestamp >= packet.timestamp {
                return
            }
            // Bounded owner count; replacing a known owner's bundle is always
            // allowed so the cap can't block refreshes.
            guard latestPrekeyBundleByPeer[owner] != nil
                    || latestPrekeyBundleByPeer.count < max(1, config.prekeyBundleCapacity) else { return }
            latestPrekeyBundleByPeer[owner] = Self.makeEntry(packet).entry
        default:
            break
        }
    }

    private func sendPeriodicSync(for types: SyncTypeFlags) {
        guard let delegate, delegate.hasSyncTargets() else { return }
        // Build the GCS filter ONCE per periodic round and reuse it across all peers.
        let payload = buildGcsPayload(for: types)
        let connectedPeers = delegate.getConnectedPeers()
        if !connectedPeers.isEmpty {
            SecureLogger.debug("Sending periodic sync (\(types.logDescription)) to \(connectedPeers.count) connected peers", category: .sync)
            for peerID in connectedPeers {
                sendRequestSync(to: peerID, payload: payload)
            }
        } else {
            // Fallback to broadcast (discovery phase)
            sendRequestSync(payload: payload)
        }
    }

    private func sendRequestSync(payload: Data) {
        requestSyncManager.registerBroadcastRequest()

        let pkt = BitchatPacket(
            type: MessageType.requestSync.rawValue,
            senderID: mySenderIDData,
            recipientID: nil, // broadcast
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: payload,
            signature: nil,
            ttl: 0 // local-only
        )
        let signed = delegate?.signPacketForBroadcast(pkt) ?? pkt
        delegate?.sendPacket(signed)
    }

    /// Targeted fragment recovery: ask connected peers for the specific
    /// fragment streams whose reassembly has stalled, instead of waiting on
    /// the next periodic GCS fragment round to cover them.
    func requestMissingFragments(fragmentIDs: [Data]) {
        queue.async { [weak self] in
            self?._requestMissingFragments(fragmentIDs)
        }
    }

    private func _requestMissingFragments(_ fragmentIDs: [Data]) {
        guard let filter = RequestSyncPacket.encodeFragmentIdFilter(fragmentIDs) else { return }
        guard let connectedPeers = delegate?.getConnectedPeers(), !connectedPeers.isEmpty else { return }
        SecureLogger.debug("Requesting \(fragmentIDs.count) stalled fragment stream(s) from \(connectedPeers.count) peer(s)", category: .sync)
        let payload = buildGcsPayload(for: .fragment, fragmentIdFilter: filter)
        for peerID in connectedPeers {
            sendRequestSync(to: peerID, payload: payload)
        }
    }

    private func sendRequestSync(to peerID: PeerID, payload: Data) {
        // Responders and RSR validation use the 8-byte routing ID, so derive it
        // once, also for a long-form peer ID.
        guard let recipient = peerID.routingData else { return }
        let target = PeerID(hexData: recipient)
        // Register the request for RSR validation
        requestSyncManager.registerRequest(to: target)

        let pkt = BitchatPacket(
            type: MessageType.requestSync.rawValue,
            senderID: mySenderIDData,
            recipientID: recipient,
            timestamp: UInt64(Date().timeIntervalSince1970 * 1000),
            payload: payload,
            signature: nil,
            ttl: 0 // local-only
        )
        let signed = delegate?.signPacketForBroadcast(pkt) ?? pkt
        delegate?.sendPacket(to: target, packet: signed)
    }

    func handleRequestSync(from peerID: PeerID, request: RequestSyncPacket) {
        queue.async { [weak self] in
            self?._handleRequestSync(from: peerID, request: request)
        }
    }

    private func _handleRequestSync(from peerID: PeerID, request: RequestSyncPacket) {
        // A response can replay the whole store, so bound how often one peer
        // can trigger a diff pass regardless of how fast it asks.
        guard responseRateLimiter.shouldRespond(to: peerID, now: ContinuousClock.now) else {
            SecureLogger.warning("Rate-limited REQUEST_SYNC from \(peerID.id.prefix(8))…", category: .sync)
            return
        }
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let requestedTypes = (request.types ?? .publicMessages)
        // The requester's filter only covers packets at or after this cursor;
        // older packets are outside the filter but not missing, and without
        // the cursor they would be re-sent every round.
        let since = request.sinceTimestamp
        // Decode GCS into sorted set and prepare membership checker
        let sorted = GCSFilter.decodeToSortedSet(p: request.p, m: request.m, data: request.data)
        let fastMod = GCSFilter.FastMod(modulo: request.m)
        func mightContain(hash64: UInt64) -> Bool {
            let bucket = fastMod.bucket(forHash64: hash64)
            return GCSFilter.contains(sortedValues: sorted, candidate: bucket)
        }
        func isFresh(_ pkt: BitchatPacket) -> Bool {
            isPacketFresh(pkt, nowMs: nowMs)
        }

        let requesterSenderID = Data(hexString: peerID.id)

        func sendIfMissing(_ packet: BitchatPacket, hash64: UInt64) {
            if let requesterSenderID, packet.senderID == requesterSenderID { return }
            guard !mightContain(hash64: hash64) else { return }
            var toSend = packet
            toSend.ttl = 0
            toSend.isRSR = true // Mark as solicited response
            delegate?.sendPacket(to: peerID, packet: toSend)
        }

        // Announces are exempt from the since-cursor: they carry the signing
        // keys needed to verify everything else, and there is at most one per
        // peer, so the resend cost is negligible.
        if requestedTypes.contains(.announce) {
            for (sender, entry) in latestAnnouncementByPeer {
                guard sender != peerID, isFresh(entry.packet) else { continue }
                sendIfMissing(entry.packet, hash64: entry.hash64)
            }
        }

        if requestedTypes.contains(.message) {
            messages.forEachFreshEntry(isFresh: isFresh) { entry in
                if let since, entry.packet.timestamp < since { return }
                sendIfMissing(entry.packet, hash64: entry.hash64)
            }
        }

        if requestedTypes.contains(.fragment) {
            // A fragment-ID filter narrows the diff to exactly the named
            // fragment streams (targeted resync for stalled reassemblies)
            // and bypasses the since-cursor for them; the GCS filter still
            // excludes the pieces the requester already holds. Fragment
            // payloads start with the 8-byte stream ID.
            let fragmentIdFilter = RequestSyncPacket.decodeFragmentIdFilter(request.fragmentIdFilter)
            fragments.forEachFreshEntry(isFresh: isFresh) { entry in
                if let fragmentIdFilter {
                    guard fragmentIdFilter.contains(Data(entry.packet.payload.prefix(8))) else { return }
                } else if let since, entry.packet.timestamp < since {
                    return
                }
                sendIfMissing(entry.packet, hash64: entry.hash64)
            }
        }

        if requestedTypes.contains(.fileTransfer) {
            fileTransfers.forEachFreshEntry(isFresh: isFresh) { entry in
                if let since, entry.packet.timestamp < since { return }
                sendIfMissing(entry.packet, hash64: entry.hash64)
            }
        }

        if requestedTypes.contains(.groupMessage) {
            groupMessages.forEachFreshEntry(isFresh: isFresh) { entry in
                if let since, entry.packet.timestamp < since { return }
                sendIfMissing(entry.packet, hash64: entry.hash64)
            }
        }
        // Like announces, prekey bundles are exempt from the since-cursor:
        // there is at most one per owner (newer replaces older), so the
        // resend cost is bounded and a joining peer must be able to learn
        // bundles generated long before it arrived.
        if requestedTypes.contains(.prekeyBundle) {
            for (_, entry) in latestPrekeyBundleByPeer {
                guard isFresh(entry.packet) else { continue }
                sendIfMissing(entry.packet, hash64: entry.hash64)
            }
        }
        if requestedTypes.contains(.boardPost) {
            // The board store already filters to live posts and tombstones;
            // no freshness window applies (posts sync until their own expiry).
            let boardPackets = boardPacketsProvider?() ?? []
            for pkt in boardPackets {
                if let since, pkt.timestamp < since { continue }
                sendIfMissing(pkt, hash64: GCSFilter.hash64(PacketIdUtil.computeId(pkt)))
            }
        }
    }

    // Build REQUEST_SYNC payload using current candidates and GCS params
    private func buildGcsPayload(for types: SyncTypeFlags, fragmentIdFilter: String? = nil) -> Data {
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        func isFresh(_ pkt: BitchatPacket) -> Bool {
            isPacketFresh(pkt, nowMs: nowMs)
        }
        var candidates: [(timestamp: UInt64, hash64: UInt64)] = []
        if types.contains(.announce) {
            for (_, entry) in latestAnnouncementByPeer where isFresh(entry.packet) {
                candidates.append((entry.packet.timestamp, entry.hash64))
            }
        }
        if types.contains(.message) {
            messages.forEachFreshEntry(isFresh: isFresh) { entry in
                candidates.append((entry.packet.timestamp, entry.hash64))
            }
        }
        if types.contains(.fragment) {
            fragments.forEachFreshEntry(isFresh: isFresh) { entry in
                candidates.append((entry.packet.timestamp, entry.hash64))
            }
        }
        if types.contains(.fileTransfer) {
            fileTransfers.forEachFreshEntry(isFresh: isFresh) { entry in
                candidates.append((entry.packet.timestamp, entry.hash64))
            }
        }
        if types.contains(.groupMessage) {
            groupMessages.forEachFreshEntry(isFresh: isFresh) { entry in
                candidates.append((entry.packet.timestamp, entry.hash64))
            }
        }
        if types.contains(.prekeyBundle) {
            for (_, entry) in latestPrekeyBundleByPeer where isFresh(entry.packet) {
                candidates.append((entry.packet.timestamp, entry.hash64))
            }
        }
        if types.contains(.boardPost) {
            for pkt in boardPacketsProvider?() ?? [] {
                candidates.append((pkt.timestamp, GCSFilter.hash64(PacketIdUtil.computeId(pkt))))
            }
        }
        if candidates.isEmpty {
            let p = GCSFilter.deriveP(targetFpr: config.gcsTargetFpr)
            let req = RequestSyncPacket(p: p, m: 1, data: Data(), types: types, fragmentIdFilter: fragmentIdFilter)
            return req.encode()
        }

        // Sort by timestamp desc
        candidates.sort { $0.timestamp > $1.timestamp }

        let p = GCSFilter.deriveP(targetFpr: config.gcsTargetFpr)
        let cap: Int
        if types == .fragment {
            cap = max(1, config.fragmentCapacity)
        } else if types == .fileTransfer {
            cap = max(1, config.fileTransferCapacity)
        } else if types == .prekeyBundle {
            cap = max(1, config.prekeyBundleCapacity)
        } else if types == .board {
            cap = max(1, config.boardCapacity)
        } else {
            cap = max(1, config.seenCapacity)
        }
        var effectiveMaxBytes = config.gcsMaxBytes
        var nMax = GCSFilter.estimateMaxElements(sizeBytes: effectiveMaxBytes, p: p)
        // Fragments from one media packet all share `packet.timestamp`. If the
        // GCS coverage boundary would split an equal-timestamp fragment stream,
        // omitted fragments share `sinceTimestamp` and get re-sent every round
        // even between synchronized peers. Expand the fragment filter budget
        // within RequestSyncPacket's 1024-byte decoder cap so equal-timestamp
        // streams stay intact.
        if types.contains(.fragment),
           nMax > 0,
           candidates.count > nMax,
           candidates[nMax - 1].timestamp == candidates[nMax].timestamp {
            let targetCount = min(candidates.count, cap)
            let neededBytes = (targetCount * (p + 2) + 7) / 8 + 16
            effectiveMaxBytes = min(1024, max(effectiveMaxBytes, neededBytes))
            nMax = GCSFilter.estimateMaxElements(sizeBytes: effectiveMaxBytes, p: p)
        }
        var takeN = min(candidates.count, min(nMax, cap))
        if takeN <= 0 {
            let req = RequestSyncPacket(p: p, m: 1, data: Data(), types: types, fragmentIdFilter: fragmentIdFilter)
            return req.encode()
        }
        var hashes: [UInt64] = []
        hashes.reserveCapacity(takeN)
        for i in 0..<takeN {
            hashes.append(candidates[i].hash64)
        }
        var params = GCSFilter.buildFilter(precomputedHashes: hashes, maxBytes: effectiveMaxBytes, targetFpr: config.gcsTargetFpr)
        // If encoder tail-trimming landed on an equal-timestamp fragment split
        // and we still have headroom below the 1024-byte wire cap, retry once
        // with the full wire budget.
        if types.contains(.fragment),
           effectiveMaxBytes < 1024,
           params.includedCount > 0,
           params.includedCount < candidates.count,
           candidates[params.includedCount - 1].timestamp == candidates[params.includedCount].timestamp {
            effectiveMaxBytes = 1024
            nMax = GCSFilter.estimateMaxElements(sizeBytes: effectiveMaxBytes, p: p)
            takeN = min(candidates.count, min(nMax, cap))
            hashes.removeAll(keepingCapacity: true)
            hashes.reserveCapacity(takeN)
            for i in 0..<takeN {
                hashes.append(candidates[i].hash64)
            }
            params = GCSFilter.buildFilter(precomputedHashes: hashes, maxBytes: effectiveMaxBytes, targetFpr: config.gcsTargetFpr)
        }
        // When the filter can't cover every candidate — either the store
        // exceeds `takeN` or the encoder trimmed the tail to fit the byte
        // budget — tell the responder how far back the filter actually
        // reaches. `includedCount` counts inputs in newest-first order, so the
        // covered set is a contiguous newest-prefix and the oldest included
        // timestamp is an exact cursor. Packets older than it are outside the
        // filter but not missing; without the cursor the responder would
        // re-send that entire tail every round.
        let covered = params.includedCount
        let sinceTimestamp: UInt64? = (covered < candidates.count && covered > 0)
            ? candidates[covered - 1].timestamp
            : nil
        let req = RequestSyncPacket(p: params.p, m: params.m, data: params.data, types: types, sinceTimestamp: sinceTimestamp, fragmentIdFilter: fragmentIdFilter)
        return req.encode()
    }

    // Periodic cleanup of expired messages and announcements
    private func cleanupExpiredMessages(nowMs: UInt64) {
        func isFresh(_ pkt: BitchatPacket) -> Bool {
            isPacketFresh(pkt, nowMs: nowMs)
        }
        // Remove expired announcements
        if !latestAnnouncementByPeer.isEmpty {
            latestAnnouncementByPeer = latestAnnouncementByPeer.filter { _, entry in
                isFresh(entry.packet)
            }
        }

        if !messages.packets.isEmpty {
            let removedPersistable = messages.removeExpired(isFresh: isFresh)
            if removedPersistable && archiveAccess == .enabled && !pendingArchiveDeletion && !needsRestore {
                archiveDirty = true
            }
        }
        if !fragments.packets.isEmpty {
            fragments.removeExpired(isFresh: isFresh)
        }
        if !fileTransfers.packets.isEmpty {
            fileTransfers.removeExpired(isFresh: isFresh)
        }
        if !groupMessages.packets.isEmpty {
            groupMessages.removeExpired(isFresh: isFresh)
        }
        if !latestPrekeyBundleByPeer.isEmpty {
            latestPrekeyBundleByPeer = latestPrekeyBundleByPeer.filter { _, entry in
                isFresh(entry.packet)
            }
        }
    }

    // MARK: - Archive (public message persistence)

    /// Rebuild the public message store from disk on launch, dropping
    /// anything that aged out while the app was dead — or that is dated in
    /// the future, which an older build could have archived from a sync
    /// reply. Any drop rewrites the file so it is purged from disk too.
    ///
    /// Bounded like live intake: entries are stored oldest-first, so walk
    /// them newest-first and stop once the count or byte budget is spent. An
    /// oversized archive then costs at most one budget of decode work at
    /// launch instead of re-inflating everything it holds.
    ///
    /// Group packets that an older build archived are dropped and purged:
    /// they can hold Crew Radar coordinates, which must not outlive RAM.
    private func restoreArchivedMessagesIfReadyLocked() {
        guard !isStopped,
              archiveAccess == .enabled,
              !pendingArchiveDeletion,
              needsRestore,
              let archive else { return }
        if archiveDefaults?.bool(forKey: Self.pendingArchiveDeletionKey) == true {
            _ = wipeArchiveLocked()
            return
        }
        needsRestore = false
        let purgedPending = pendingPurgedSenderIDs
        pendingPurgedSenderIDs.removeAll()

        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let publicCapacity = max(1, config.seenCapacity)
        var keptPublic: [(idHex: String, hash64: UInt64, packet: BitchatPacket)] = []
        var keptPublicBytes = 0
        var droppedAny = false
        var blockedCache: [Data: Bool] = [:]
        for data in archive.load().reversed() {
            guard let packet = BitchatPacket.from(data),
                  packet.type == MessageType.message.rawValue,
                  isPacketFresh(packet, nowMs: nowMs) else {
                droppedAny = true
                continue
            }
            if purgedPending.contains(PeerID(hexData: packet.senderID)) {
                droppedAny = true
                continue
            }
            if let isSenderBlocked {
                let blocked = blockedCache[packet.senderID] ?? isSenderBlocked(packet.senderID)
                blockedCache[packet.senderID] = blocked
                if blocked {
                    droppedAny = true
                    continue
                }
            }
            let packetBytes = packet.retainedPayloadBytes
            guard keptPublic.count < publicCapacity,
                  keptPublicBytes + packetBytes <= config.messageByteBudget else {
                droppedAny = true
                continue
            }
            keptPublicBytes += packetBytes
            let (idHex, entry) = Self.makeEntry(packet)
            keptPublic.append((idHex, entry.hash64, packet))
        }
        messages.mergeRestored(keptPublic.reversed(), capacity: publicCapacity, byteBudget: config.messageByteBudget)
        if !keptPublic.isEmpty {
            SecureLogger.debug("Restored \(keptPublic.count) public message(s) for gossip sync", category: .sync)
        }
        if droppedAny {
            // Rewrite now rather than at the first maintenance pass, so dropped
            // group or blocked-sender packets leave the disk even if the app ends before it.
            archiveDirty = true
            persistArchiveIfDirty()
        }
    }

    private func persistArchiveIfDirty() {
        guard !isStopped,
              archiveAccess == .enabled,
              !pendingArchiveDeletion,
              !needsRestore,
              archiveDirty,
              let archive else { return }
        archiveDirty = false
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        let packets = messages.allPersistablePackets { isPacketFresh($0, nowMs: nowMs) }
            .compactMap { $0.toBinaryData(padding: false) }
        if packets.isEmpty {
            setPendingArchiveDeletionLocked(!archive.wipe())
        } else {
            archive.save(packets)
        }
    }

    /// Flush the archive outside the maintenance cadence (app backgrounding).
    func persistNow() {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            _ = self.retryPendingArchiveDeletionLocked()
            self.persistArchiveIfDirty()
        }
    }

    /// Snapshot of the carried public-message packets (fresh window only),
    /// for the "heard here earlier" timeline echoes. Completion runs on the
    /// sync queue.
    func collectPublicMessagePackets(completion: @escaping @Sendable ([BitchatPacket]) -> Void) {
        queue.async { [weak self] in
            guard let self else {
                completion([])
                return
            }
            let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
            completion(self.messages.allPackets { self.isPacketFresh($0, nowMs: nowMs) })
        }
    }

    private func performPeriodicMaintenance(now: Date = Date()) {
        guard !isStopped else { return }
        let nowMs = UInt64(now.timeIntervalSince1970 * 1000)
        cleanupExpiredMessages(nowMs: nowMs)
        cleanupStaleAnnouncementsIfNeeded(now: now)
        _ = retryPendingArchiveDeletionLocked()
        persistArchiveIfDirty()
        requestSyncManager.cleanup() // Cleanup expired sync requests
        responseRateLimiter.prune(now: ContinuousClock.now)

        // Skip sync filter construction and signing when no peer links exist.
        guard delegate?.hasSyncTargets() == true else { return }
        
        // One request per due schedule rather than a union filter: each type
        // group gets the full GCS capacity and its own since-cursor, so heavy
        // fragment traffic can't crowd messages out of the filter.
        for index in syncSchedules.indices {
            guard syncSchedules[index].interval > 0 else { continue }
            // No board source wired up means nothing to offer or store;
            // skip the round entirely.
            if syncSchedules[index].types == .board && boardPacketsProvider == nil { continue }
            if syncSchedules[index].lastSent == .distantPast || now.timeIntervalSince(syncSchedules[index].lastSent) >= syncSchedules[index].interval {
                syncSchedules[index].lastSent = now
                sendPeriodicSync(for: syncSchedules[index].types)
            }
        }
    }

    private func cleanupStaleAnnouncementsIfNeeded(now: Date) {
        guard now.timeIntervalSince(lastStalePeerCleanup) >= config.stalePeerCleanupIntervalSeconds else {
            return
        }
        lastStalePeerCleanup = now
        cleanupStaleAnnouncements(now: now)
    }

    private func cleanupStaleAnnouncements(now: Date) {
        guard !latestAnnouncementByPeer.isEmpty else { return }
        let timeoutMs = UInt64(config.stalePeerTimeoutSeconds * 1000)
        let nowMs = UInt64(now.timeIntervalSince1970 * 1000)
        guard nowMs >= timeoutMs else { return }
        let cutoff = nowMs - timeoutMs
        let stalePeerIDs = latestAnnouncementByPeer.compactMap { peerID, entry in
            entry.packet.timestamp < cutoff ? peerID : nil
        }
        guard !stalePeerIDs.isEmpty else { return }
        var staleSenderData = Set<Data>()
        var staleFallbackPeers = Set<PeerID>()
        staleSenderData.reserveCapacity(stalePeerIDs.count)
        for peerKey in stalePeerIDs {
            _ = latestAnnouncementByPeer.removeValue(forKey: peerKey)
            if let routingData = peerKey.routingData {
                staleSenderData.insert(routingData)
            } else {
                staleFallbackPeers.insert(peerKey)
            }
        }
        fragments.remove { packet in
            if staleSenderData.contains(packet.senderID) {
                return true
            }
            guard !staleFallbackPeers.isEmpty else { return false }
            return staleFallbackPeers.contains(PeerID(hexData: packet.senderID))
        }
    }

    // Explicit removal hook for LEAVE or identity rotation
    func removeAnnouncementForPeer(_ peerID: PeerID) {
        queue.async { [weak self] in
            self?.removeState(for: peerID)
        }
    }

    /// Passive reachability timeout: expire live presence and transient
    /// fragments without wiping 6-hour public and group messages or
    /// 15-minute file history, which age out on their own TTLs.
    func expireStaleAnnouncementForPeer(_ peerID: PeerID) {
        queue.async { [weak self] in
            self?.expireStalePresence(for: peerID)
        }
    }

    /// Block-time hygiene: drop the carried public messages from a blocked
    /// sender and persist immediately, so nothing of theirs can resurface as
    /// an archived echo on the next launch. Narrower than `removeState(for:)`
    /// — the peer's announcement and in-flight fragments are untouched.
    func removePublicMessages(from peerID: PeerID) {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            let removedPersistable = self.messages.remove { PeerID(hexData: $0.senderID) == peerID }
            if self.needsRestore {
                self.pendingPurgedSenderIDs.insert(peerID)
                return
            }
            guard removedPersistable, self.archiveAccess == .enabled else { return }
            self.archiveDirty = true
            // Persist now rather than waiting for maintenance: a relaunch in
            // the gap would restore the purged messages from disk.
            self.persistArchiveIfDirty()
        }
    }

    /// Drop every carried public message and clear the archive on disk.
    ///
    /// Used when someone clears the mesh timeline: the watermark already stops
    /// cleared messages from being shown again, so anything left in the
    /// archive is retained purely to serve other peers — and a person who
    /// clears a timeline reasonably reads that as "this is gone from my
    /// phone". The cost is that this device stops offering the recent public
    /// backlog to peers until it hears fresh traffic.
    func removeAllPublicMessages() {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            self.messages.remove { _ in true }
            // Wipe the file now regardless of archive access state so a
            // relaunch or unlock cannot restore cleared messages from disk.
            _ = self.wipeArchiveLocked()
        }
    }

    /// Purges cached broadcast fragments belonging to `key` (`(sender, id)`) when completed
    /// reassembly proves the buffered stream is corrupted or forged, preventing poisoned chunks
    /// from being re-served or permanently suppressing GCS resync without affecting another
    /// sender's stream sharing the same 64-bit stream ID.
    func removeFragments(forKey key: BLEFragmentKey) {
        queue.async { [weak self] in
            self?.fragments.remove { BLEFragmentHeader.fragmentKey(for: $0) == key }
        }
    }

    private func expireStalePresence(for peerID: PeerID) {
        _ = latestAnnouncementByPeer.removeValue(forKey: peerID)
        fragments.remove { PeerID(hexData: $0.senderID) == peerID }
    }

    private func removeState(for peerID: PeerID) {
        // Deliberately keeps the peer's prekey bundle: bundles exist to reach
        // owners who left the mesh, and they age out on their own schedule.
        _ = latestAnnouncementByPeer.removeValue(forKey: peerID)
        let removedPersistable = messages.remove { PeerID(hexData: $0.senderID) == peerID }
        if needsRestore {
            pendingPurgedSenderIDs.insert(peerID)
        } else if removedPersistable && archiveAccess == .enabled && !pendingArchiveDeletion {
            archiveDirty = true
        }
        fragments.remove { PeerID(hexData: $0.senderID) == peerID }
        fileTransfers.remove { PeerID(hexData: $0.senderID) == peerID }
        groupMessages.remove { PeerID(hexData: $0.senderID) == peerID }
    }
}

extension GossipSyncManager.Delegate {
    func hasSyncTargets() -> Bool { true }
}

#if DEBUG
extension GossipSyncManager {
    func _performMaintenanceSynchronously(now: Date = Date()) {
        queue.sync {
            performPeriodicMaintenance(now: now)
        }
    }

    func _drainSyncQueue() {
        queue.sync {}
    }

    func _hasAnnouncement(for peerID: PeerID) -> Bool {
        queue.sync {
            latestAnnouncementByPeer[peerID] != nil
        }
    }

    func _hasPrekeyBundle(for peerID: PeerID) -> Bool {
        queue.sync {
            latestPrekeyBundleByPeer[peerID] != nil
        }
    }

    func _messageCount(for peerID: PeerID) -> Int {
        queue.sync {
            messages.allPackets { _ in true }.filter { PeerID(hexData: $0.senderID) == peerID }.count
        }
    }
}
#endif
