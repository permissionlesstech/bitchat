import BitFoundation
import BitLogger
import Foundation
import Security

/// Encodes an installation-scoped creation `(millis, seq)` order key and bounded
/// linked-writer causal context inside `PrivateMessagePacket.messageID`
/// (`fc1:<writerID>:<millis>:<seq>:<uuid>[:<peerWriter>.<pMillis>.<pSeq>,...]`).
/// Keeping the metadata inside `messageID` ensures it is AEAD-authenticated by
/// both BLE Noise ciphertexts (unlike the mutable outer `BitchatPacket.timestamp`
/// header on multi-hop relays) and Nostr NIP-44/NIP-17 gift wraps, scopes each
/// physical device's HLC stream so clock skew across linked Mac/iPhone installs
/// never blocks a sibling device's newer toggle, propagates causal supersession
/// when linked writers have synced, and leaves the 255-byte `content` TLV
/// untouched for 1.x/2.x compatibility.
enum FavoriteControlID {
    struct OrderKey: Comparable, Equatable {
        let millis: UInt64
        let seq: UInt64

        static func == (lhs: OrderKey, rhs: OrderKey) -> Bool {
            lhs.millis == rhs.millis && lhs.seq == rhs.seq
        }

        static func < (lhs: OrderKey, rhs: OrderKey) -> Bool {
            lhs.millis != rhs.millis ? lhs.millis < rhs.millis : lhs.seq < rhs.seq
        }
    }

    struct CausalPeerEntry: Codable, Equatable, Sendable {
        let writerID: String
        let millis: UInt64
        let seq: UInt64

        static func == (lhs: CausalPeerEntry, rhs: CausalPeerEntry) -> Bool {
            lhs.writerID == rhs.writerID && lhs.millis == rhs.millis && lhs.seq == rhs.seq
        }
    }

    struct ParsedControl: Equatable {
        let writerID: String
        let order: OrderKey
        let causalPeers: [CausalPeerEntry]

        static func == (lhs: ParsedControl, rhs: ParsedControl) -> Bool {
            lhs.writerID == rhs.writerID
                && lhs.order == rhs.order
                && lhs.causalPeers == rhs.causalPeers
        }
    }

    private static let prefix = "fc1"
    static let writerIDHexLength = 16
    static let maxStoredCausalPeers = 8
    private static let maxWireCausalPeers = 4

    static func isValidWriterID(_ raw: Substring) -> Bool {
        guard raw.count == writerIDHexLength else { return false }
        return raw.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x66)
        }
    }

    static func isValidCausalSnapshot(_ data: Data) -> Bool {
        guard data.count <= 4096,
              let entries = try? JSONDecoder().decode([CausalPeerEntry].self, from: data),
              entries.count <= maxStoredCausalPeers + 1 else {
            return false
        }
        var seenWriters: Set<String> = []
        for entry in entries {
            guard isValidWriterID(Substring(entry.writerID)),
                  entry.millis > 0,
                  entry.seq > 0,
                  seenWriters.insert(entry.writerID).inserted else {
                return false
            }
        }
        return true
    }

    /// Hybrid Logical Clock generator that keeps each installation's `(millis, seq)`
    /// strictly monotonic across same-millisecond toggles, backward wall-clock/NTP
    /// corrections, and app restarts, while tracking causal watermarks observed
    /// from linked sibling devices via pairing/restore or Nostr self-sync.
    final class Generator: @unchecked Sendable {
        static let keychainService = "chat.bitchat.favorites"
        private static let storageKey = "chat.bitchat.favorites.controlClock.v1"
        private static let maxTransientLockedKeychains = 32

        private struct PersistedState: Codable {
            let writerID: String
            let senderNostrPubkeyHex: String?
            let senderNoiseFingerprint: String?
            let lastMillis: UInt64
            let lastSeq: UInt64
            let causalPeers: [CausalPeerEntry]?
        }

        private struct ClockState {
            var writerID: String
            var senderNostrPubkeyHex: String?
            var senderNoiseFingerprint: String?
            var lastMillis: UInt64
            var lastSeq: UInt64
            var causalPeers: [CausalPeerEntry]
        }

        private struct CachedKeychainState {
            weak var owner: AnyObject?
            var state: ClockState
        }

        private let lock = NSLock()
        private var inMemoryState: ClockState?
        private var cachedKeychainOrder: [ObjectIdentifier] = []
        private var cachedStatesByKeychain: [ObjectIdentifier: CachedKeychainState] = [:]
        private var fallbackCachedState: ClockState?

        private static func makeWriterID() -> String {
            var bytes = [UInt8](repeating: 0, count: 8)
            let status = bytes.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return errSecParam }
                return SecRandomCopyBytes(kSecRandomDefault, raw.count, base)
            }
            if status == errSecSuccess {
                return bytes.map { String(format: "%02x", $0) }.joined()
            }
            return String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(writerIDHexLength))
        }

        private static func normalizedIdentifier(_ raw: String?) -> String? {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }

        private static func isConflictingSender(
            existingNostr: String?,
            existingNoise: String?,
            currentNostr: String?,
            currentNoise: String?
        ) -> Bool {
            if let existingNoise, let currentNoise {
                return existingNoise != currentNoise
            }
            if let existingNostr, let currentNostr {
                return existingNostr != currentNostr
            }
            return false
        }

        private static func keychainIdentifier(_ keychain: KeychainManagerProtocol) -> ObjectIdentifier? {
            guard type(of: keychain) is AnyClass else { return nil }
            return ObjectIdentifier(keychain as AnyObject)
        }

        private static func upsertCausalPeer(_ incoming: CausalPeerEntry, into state: inout ClockState) {
            guard isValidWriterID(Substring(incoming.writerID)),
                  incoming.millis > 0,
                  incoming.seq > 0 else {
                return
            }
            let incomingOrder = OrderKey(millis: incoming.millis, seq: incoming.seq)
            if incoming.writerID == state.writerID {
                let currentOrder = OrderKey(millis: state.lastMillis, seq: state.lastSeq)
                if incomingOrder > currentOrder {
                    state.lastMillis = incoming.millis
                    state.lastSeq = incoming.seq
                }
                return
            }
            if let idx = state.causalPeers.firstIndex(where: { $0.writerID == incoming.writerID }) {
                let existing = state.causalPeers[idx]
                let existingOrder = OrderKey(millis: existing.millis, seq: existing.seq)
                let merged = incomingOrder > existingOrder ? incoming : existing
                state.causalPeers.remove(at: idx)
                state.causalPeers.append(merged)
                return
            }
            if state.causalPeers.count >= FavoriteControlID.maxStoredCausalPeers {
                state.causalPeers.removeFirst()
            }
            state.causalPeers.append(incoming)
        }

        private static func mergeState(_ overlay: ClockState, into base: inout ClockState) {
            if base.senderNostrPubkeyHex == nil {
                base.senderNostrPubkeyHex = overlay.senderNostrPubkeyHex
            }
            if base.senderNoiseFingerprint == nil {
                base.senderNoiseFingerprint = overlay.senderNoiseFingerprint
            }
            let overlayOrder = OrderKey(millis: overlay.lastMillis, seq: overlay.lastSeq)
            let baseOrder = OrderKey(millis: base.lastMillis, seq: base.lastSeq)
            if overlayOrder > baseOrder {
                base.lastMillis = overlay.lastMillis
                base.lastSeq = overlay.lastSeq
            }
            for peer in overlay.causalPeers {
                upsertCausalPeer(peer, into: &base)
            }
            if overlay.writerID != base.writerID, overlay.lastMillis > 0, overlay.lastSeq > 0 {
                upsertCausalPeer(
                    CausalPeerEntry(writerID: overlay.writerID, millis: overlay.lastMillis, seq: overlay.lastSeq),
                    into: &base
                )
            }
        }

        private func removeCachedState(for keychain: KeychainManagerProtocol) {
            if let id = Self.keychainIdentifier(keychain) {
                if let idx = cachedKeychainOrder.firstIndex(of: id) {
                    cachedKeychainOrder.remove(at: idx)
                }
                cachedStatesByKeychain.removeValue(forKey: id)
            } else {
                fallbackCachedState = nil
            }
        }

        private func peekCachedState(for keychain: KeychainManagerProtocol) -> ClockState? {
            if let id = Self.keychainIdentifier(keychain) {
                guard let entry = cachedStatesByKeychain[id] else { return nil }
                guard let owner = entry.owner, owner === (keychain as AnyObject) else {
                    cachedStatesByKeychain.removeValue(forKey: id)
                    if let idx = cachedKeychainOrder.firstIndex(of: id) {
                        cachedKeychainOrder.remove(at: idx)
                    }
                    return nil
                }
                return entry.state
            }
            return fallbackCachedState
        }

        private func storeCachedState(_ state: ClockState, for keychain: KeychainManagerProtocol) {
            if let id = Self.keychainIdentifier(keychain) {
                if let idx = cachedKeychainOrder.firstIndex(of: id) {
                    cachedKeychainOrder.remove(at: idx)
                } else {
                    cachedKeychainOrder.removeAll { existingID in
                        if cachedStatesByKeychain[existingID]?.owner == nil {
                            cachedStatesByKeychain.removeValue(forKey: existingID)
                            return true
                        }
                        return false
                    }
                    if cachedKeychainOrder.count >= Self.maxTransientLockedKeychains {
                        let evicted = cachedKeychainOrder.removeFirst()
                        cachedStatesByKeychain.removeValue(forKey: evicted)
                    }
                }
                cachedKeychainOrder.append(id)
                cachedStatesByKeychain[id] = CachedKeychainState(
                    owner: keychain as AnyObject,
                    state: state
                )
            } else {
                fallbackCachedState = state
            }
        }

        private func loadStateLocked(
            keychain: KeychainManagerProtocol?,
            currentNostr: String?,
            currentNoise: String?
        ) -> (state: ClockState, canPersist: Bool) {
            guard let keychain else {
                if var existing = inMemoryState,
                   !Self.isConflictingSender(
                       existingNostr: existing.senderNostrPubkeyHex,
                       existingNoise: existing.senderNoiseFingerprint,
                       currentNostr: currentNostr,
                       currentNoise: currentNoise
                   ) {
                    if let currentNostr { existing.senderNostrPubkeyHex = currentNostr }
                    if let currentNoise { existing.senderNoiseFingerprint = currentNoise }
                    return (existing, false)
                }
                let fresh = ClockState(
                    writerID: Self.makeWriterID(),
                    senderNostrPubkeyHex: currentNostr,
                    senderNoiseFingerprint: currentNoise,
                    lastMillis: 0,
                    lastSeq: 0,
                    causalPeers: []
                )
                return (fresh, false)
            }

            let cached = peekCachedState(for: keychain)
            switch keychain.loadWithResult(key: Self.storageKey, service: Self.keychainService) {
            case .success(let data):
                if let persisted = try? JSONDecoder().decode(PersistedState.self, from: data),
                   FavoriteControlID.isValidWriterID(Substring(persisted.writerID)) {
                    if !Self.isConflictingSender(
                        existingNostr: persisted.senderNostrPubkeyHex,
                        existingNoise: persisted.senderNoiseFingerprint,
                        currentNostr: currentNostr,
                        currentNoise: currentNoise
                    ) {
                        var loaded = ClockState(
                            writerID: persisted.writerID,
                            senderNostrPubkeyHex: currentNostr ?? persisted.senderNostrPubkeyHex,
                            senderNoiseFingerprint: currentNoise ?? persisted.senderNoiseFingerprint,
                            lastMillis: persisted.lastMillis,
                            lastSeq: persisted.lastSeq,
                            causalPeers: []
                        )
                        for peer in persisted.causalPeers ?? [] {
                            Self.upsertCausalPeer(peer, into: &loaded)
                        }
                        if let cached,
                           !Self.isConflictingSender(
                               existingNostr: cached.senderNostrPubkeyHex,
                               existingNoise: cached.senderNoiseFingerprint,
                               currentNostr: loaded.senderNostrPubkeyHex,
                               currentNoise: loaded.senderNoiseFingerprint
                           ) {
                            Self.mergeState(cached, into: &loaded)
                        }
                        return (loaded, true)
                    }
                    removeCachedState(for: keychain)
                } else if var cached,
                          !Self.isConflictingSender(
                              existingNostr: cached.senderNostrPubkeyHex,
                              existingNoise: cached.senderNoiseFingerprint,
                              currentNostr: currentNostr,
                              currentNoise: currentNoise
                          ) {
                    if let currentNostr { cached.senderNostrPubkeyHex = currentNostr }
                    if let currentNoise { cached.senderNoiseFingerprint = currentNoise }
                    return (cached, true)
                }
                let fresh = ClockState(
                    writerID: Self.makeWriterID(),
                    senderNostrPubkeyHex: currentNostr,
                    senderNoiseFingerprint: currentNoise,
                    lastMillis: 0,
                    lastSeq: 0,
                    causalPeers: []
                )
                return (fresh, true)

            case .itemNotFound:
                if var cached,
                   !Self.isConflictingSender(
                       existingNostr: cached.senderNostrPubkeyHex,
                       existingNoise: cached.senderNoiseFingerprint,
                       currentNostr: currentNostr,
                       currentNoise: currentNoise
                   ) {
                    if let currentNostr { cached.senderNostrPubkeyHex = currentNostr }
                    if let currentNoise { cached.senderNoiseFingerprint = currentNoise }
                    return (cached, true)
                }
                let fresh = ClockState(
                    writerID: Self.makeWriterID(),
                    senderNostrPubkeyHex: currentNostr,
                    senderNoiseFingerprint: currentNoise,
                    lastMillis: 0,
                    lastSeq: 0,
                    causalPeers: []
                )
                return (fresh, true)

            case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
                if var cached,
                   !Self.isConflictingSender(
                       existingNostr: cached.senderNostrPubkeyHex,
                       existingNoise: cached.senderNoiseFingerprint,
                       currentNostr: currentNostr,
                       currentNoise: currentNoise
                   ) {
                    if let currentNostr { cached.senderNostrPubkeyHex = currentNostr }
                    if let currentNoise { cached.senderNoiseFingerprint = currentNoise }
                    return (cached, false)
                }
                let fresh = ClockState(
                    writerID: Self.makeWriterID(),
                    senderNostrPubkeyHex: currentNostr,
                    senderNoiseFingerprint: currentNoise,
                    lastMillis: 0,
                    lastSeq: 0,
                    causalPeers: []
                )
                return (fresh, false)
            }
        }

        private func commitStateLocked(
            _ state: ClockState,
            keychain: KeychainManagerProtocol?,
            canPersist: Bool
        ) {
            guard let keychain else {
                inMemoryState = state
                return
            }
            // Retain the latest emitted clock state in memory regardless of whether
            // Keychain persistence succeeds so a silent save error after a backward
            // clock correction cannot re-emit a duplicate `(millis, seq)`.
            storeCachedState(state, for: keychain)
            guard canPersist else { return }
            let persisted = PersistedState(
                writerID: state.writerID,
                senderNostrPubkeyHex: state.senderNostrPubkeyHex,
                senderNoiseFingerprint: state.senderNoiseFingerprint,
                lastMillis: state.lastMillis,
                lastSeq: state.lastSeq,
                causalPeers: state.causalPeers.isEmpty ? nil : state.causalPeers
            )
            if let encoded = try? JSONEncoder().encode(persisted) {
                keychain.save(
                    key: Self.storageKey,
                    data: encoded,
                    service: Self.keychainService,
                    accessible: nil
                )
            }
        }

        private static func advanceClock(physicalMillis: UInt64, state: inout ClockState) {
            if physicalMillis > state.lastMillis {
                state.lastMillis = physicalMillis
                state.lastSeq = 1
            } else if state.lastSeq < UInt64.max {
                state.lastSeq += 1
            } else {
                state.lastMillis &+= 1
                state.lastSeq = 1
            }
        }

        private static func formatControlID(state: ClockState, uuid: String = UUID().uuidString) -> String {
            let base = "\(FavoriteControlID.prefix):\(state.writerID):\(state.lastMillis):\(state.lastSeq):\(uuid)"
            guard !state.causalPeers.isEmpty else { return base }
            var selectedSegments: [String] = []
            var runningUTF8Count = base.utf8.count
            for entry in state.causalPeers.reversed() {
                guard selectedSegments.count < FavoriteControlID.maxWireCausalPeers else { break }
                let segment = "\(entry.writerID).\(entry.millis).\(entry.seq)"
                let separatorBytes = 1 // ":" for first, "," for subsequent
                let candidateCount = runningUTF8Count + separatorBytes + segment.utf8.count
                guard candidateCount <= PrivateMessagePacket.maxContentUTF8Bytes else { break }
                selectedSegments.append(segment)
                runningUTF8Count = candidateCount
            }
            guard !selectedSegments.isEmpty else { return base }
            return "\(base):\(selectedSegments.joined(separator: ","))"
        }

        func nextID(
            at date: Date = Date(),
            keychain: KeychainManagerProtocol? = nil,
            senderNostrPubkeyHex: String? = nil,
            senderNoiseFingerprint: String? = nil
        ) -> String {
            let physicalMillis = max(
                1,
                UInt64(max(0, (date.timeIntervalSince1970 * 1000).rounded(.down)))
            )
            let currentNostr = Self.normalizedIdentifier(senderNostrPubkeyHex)
            let currentNoise = Self.normalizedIdentifier(senderNoiseFingerprint)
            let snapshot: ClockState = lock.withLock {
                var (state, canPersist) = loadStateLocked(
                    keychain: keychain,
                    currentNostr: currentNostr,
                    currentNoise: currentNoise
                )
                Self.advanceClock(physicalMillis: physicalMillis, state: &state)
                commitStateLocked(state, keychain: keychain, canPersist: canPersist)
                return state
            }
            return Self.formatControlID(state: snapshot)
        }

        func observeControlID(
            _ rawMessageID: String,
            keychain: KeychainManagerProtocol?,
            senderNostrPubkeyHex: String?,
            senderNoiseFingerprint: String?
        ) {
            guard let parsed = FavoriteControlID.parse(rawMessageID) else { return }
            let currentNostr = Self.normalizedIdentifier(senderNostrPubkeyHex)
            let currentNoise = Self.normalizedIdentifier(senderNoiseFingerprint)
            lock.withLock {
                var (state, canPersist) = loadStateLocked(
                    keychain: keychain,
                    currentNostr: currentNostr,
                    currentNoise: currentNoise
                )
                Self.upsertCausalPeer(
                    CausalPeerEntry(
                        writerID: parsed.writerID,
                        millis: parsed.order.millis,
                        seq: parsed.order.seq
                    ),
                    into: &state
                )
                for entry in parsed.causalPeers {
                    Self.upsertCausalPeer(entry, into: &state)
                }
                commitStateLocked(state, keychain: keychain, canPersist: canPersist)
            }
        }

        func exportCausalSnapshot(
            keychain: KeychainManagerProtocol,
            senderNostrPubkeyHex: String?,
            senderNoiseFingerprint: String?
        ) -> Data? {
            let currentNostr = Self.normalizedIdentifier(senderNostrPubkeyHex)
            let currentNoise = Self.normalizedIdentifier(senderNoiseFingerprint)
            return lock.withLock {
                let (state, _) = loadStateLocked(
                    keychain: keychain,
                    currentNostr: currentNostr,
                    currentNoise: currentNoise
                )
                var entries = state.causalPeers
                if state.lastMillis > 0, state.lastSeq > 0 {
                    entries.append(
                        CausalPeerEntry(
                            writerID: state.writerID,
                            millis: state.lastMillis,
                            seq: state.lastSeq
                        )
                    )
                }
                guard !entries.isEmpty else { return nil }
                return try? JSONEncoder().encode(entries)
            }
        }

        func importCausalSnapshot(
            _ data: Data?,
            keychain: KeychainManagerProtocol,
            senderNostrPubkeyHex: String?,
            senderNoiseFingerprint: String?
        ) {
            guard let data,
                  FavoriteControlID.isValidCausalSnapshot(data),
                  let entries = try? JSONDecoder().decode([CausalPeerEntry].self, from: data),
                  !entries.isEmpty else {
                return
            }
            let currentNostr = Self.normalizedIdentifier(senderNostrPubkeyHex)
            let currentNoise = Self.normalizedIdentifier(senderNoiseFingerprint)
            lock.withLock {
                var (state, canPersist) = loadStateLocked(
                    keychain: keychain,
                    currentNostr: currentNostr,
                    currentNoise: currentNoise
                )
                for entry in entries {
                    Self.upsertCausalPeer(entry, into: &state)
                }
                commitStateLocked(state, keychain: keychain, canPersist: canPersist)
            }
        }

        func hasAdvancedPast(
            _ rawMessageID: String,
            keychain: KeychainManagerProtocol?,
            senderNostrPubkeyHex: String?,
            senderNoiseFingerprint: String?
        ) -> Bool {
            guard let parsed = FavoriteControlID.parse(rawMessageID) else { return true }
            let currentNostr = Self.normalizedIdentifier(senderNostrPubkeyHex)
            let currentNoise = Self.normalizedIdentifier(senderNoiseFingerprint)
            return lock.withLock {
                let (state, _) = loadStateLocked(
                    keychain: keychain,
                    currentNostr: currentNostr,
                    currentNoise: currentNoise
                )
                guard state.writerID == parsed.writerID else { return true }
                let currentOrder = OrderKey(millis: state.lastMillis, seq: state.lastSeq)
                return currentOrder > parsed.order
            }
        }

        func reset(keychain: KeychainManagerProtocol? = nil) {
            lock.withLock {
                if let keychain {
                    removeCachedState(for: keychain)
                    keychain.delete(key: Self.storageKey, service: Self.keychainService)
                } else {
                    inMemoryState = nil
                    cachedKeychainOrder.removeAll()
                    cachedStatesByKeychain.removeAll()
                    fallbackCachedState = nil
                }
            }
        }
    }

    static let live = Generator()

    static func parse(_ rawMessageID: String) -> ParsedControl? {
        let trimmed = rawMessageID.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard (parts.count == 5 || parts.count == 6),
              parts[0] == Substring(prefix),
              isValidWriterID(parts[1]),
              let millis = UInt64(parts[2]),
              millis > 0,
              let seq = UInt64(parts[3]),
              seq > 0,
              !parts[4].isEmpty else {
            return nil
        }
        let writerID = String(parts[1])
        var causalPeers: [CausalPeerEntry] = []
        if parts.count == 6 {
            let rawCausal = parts[5]
            guard !rawCausal.isEmpty else { return nil }
            let rawEntries = rawCausal.split(separator: ",", omittingEmptySubsequences: false)
            guard rawEntries.count <= maxWireCausalPeers else { return nil }
            var seenWriters: Set<String> = [writerID]
            for rawEntry in rawEntries {
                let fields = rawEntry.split(separator: ".", omittingEmptySubsequences: false)
                guard fields.count == 3,
                      isValidWriterID(fields[0]),
                      let peerMillis = UInt64(fields[1]),
                      peerMillis > 0,
                      let peerSeq = UInt64(fields[2]),
                      peerSeq > 0 else {
                    return nil
                }
                let peerWriterID = String(fields[0])
                guard seenWriters.insert(peerWriterID).inserted else { return nil }
                causalPeers.append(
                    CausalPeerEntry(
                        writerID: peerWriterID,
                        millis: peerMillis,
                        seq: peerSeq
                    )
                )
            }
        }
        return ParsedControl(
            writerID: writerID,
            order: OrderKey(millis: millis, seq: seq),
            causalPeers: causalPeers
        )
    }
}

/// In-memory relationship changes have different delivery rules from
/// private messages. Keep only the latest toggle per peer and sender.
@MainActor
final class FavoriteNotificationQueue {
    private static let ttlSeconds = PrivateMessageRetention.lifetime
    private static let maxNostrAttempts = 8

    private let routes: MessageRoutes
    private let now: () -> Date
    private let controlIDGenerator = FavoriteControlID.Generator()
    var controlClockKeychain: KeychainManagerProtocol?
    var isRecipientBlocked: ((PeerID, String?) -> Bool)?
    var onNostrRetryNeeded: (@MainActor () -> Void)?
    var onPendingNostrStateChanged: (@MainActor () -> Void)? {
        didSet {
            lastReportedPendingNostrState = hasPendingNostrNotifications
        }
    }
    private var lastReportedPendingNostrState = false

    init(
        routes: MessageRoutes,
        now: @escaping () -> Date = Date.init,
        controlClockKeychain: KeychainManagerProtocol? = nil
    ) {
        self.routes = routes
        self.now = now
        self.controlClockKeychain = controlClockKeychain
        routes.nostrTransport?.onDirectFavoriteControlAllocated = { [weak self] peerID, controlID in
            self?.cancelSuperseded(for: peerID, byControlID: controlID)
        }
    }

    private struct InFlightNostrPublish {
        let token: UUID
        let messageID: String
        let recipientNpub: String
    }

    private struct PendingMeshSend {
        let targetID: PeerID
        let messageID: String
    }

    private struct PendingFavoriteNotification {
        let messageID: String
        let isFavorite: Bool
        var cachedNostrNpub: String?
        let senderNostrPubkeyHex: String?
        let senderNoiseFingerprint: String?
        let customFavoritePayload: String?
        var queuedAt: Date
        var nostrAttempts: Int = 0
        var inFlightNostr: InFlightNostrPublish?
        var sentOverUnconnectedMesh: Bool = false
    }

    /// Latest desired `[FAVORITED]` / `[UNFAVORITED]` notification for a peer
    /// awaiting direct BLE delivery or confirmed Nostr relay `OK`. Captures any
    /// known Nostr npub so unfavoriting or deleting a contact immediately after
    /// queueing still delivers `[UNFAVORITED]` across offline windows, stale 60s
    /// BLE reachability ghosts, and transient relay rejections.
    private var pending: [PeerID: PendingFavoriteNotification] = [:]
    private var pendingMeshSendsByShortPeer: [PeerID: PendingMeshSend] = [:]

    /// True while at least one non-expired, sender-bound notification has a
    /// Nostr recipient npub awaiting confirmed DM relay delivery.
    var hasPendingNostrNotifications: Bool {
        guard let nostr = routes.nostrTransport else { return false }
        let currentDate = now()
        return pending.contains { peerID, entry in
            let effectiveQueuedAt = currentDate < entry.queuedAt ? currentDate : entry.queuedAt
            guard currentDate.timeIntervalSince(effectiveQueuedAt) <= Self.ttlSeconds,
                  entry.senderNostrPubkeyHex != nil else {
                return false
            }
            return entry.cachedNostrNpub != nil || nostr.favoriteNotificationNpub(for: peerID) != nil
        }
    }

    func cancel(for peerID: PeerID) {
        cancelPendingMeshSend(for: peerID)
        _ = clearPendingFavoriteNotification(for: peerID)
        notifyPendingNostrStateIfChanged()
    }

    func cancelSuperseded(for peerID: PeerID, byControlID controlID: String) {
        let short = peerID.toShort()
        let bound = FavoriteControlID.parse(controlID)
        var didChange = false
        for key in Array(pending.keys) where key == peerID || key.toShort() == short {
            guard let existing = pending[key] else { continue }
            if let existingParsed = FavoriteControlID.parse(existing.messageID),
               let bound,
               existingParsed.writerID == bound.writerID,
               existingParsed.order > bound.order {
                continue
            }
            pending.removeValue(forKey: key)
            didChange = true
        }
        if let meshSend = pendingMeshSendsByShortPeer[short] {
            let shouldKeepMeshSend: Bool
            if let meshParsed = FavoriteControlID.parse(meshSend.messageID),
               let bound,
               meshParsed.writerID == bound.writerID,
               meshParsed.order > bound.order {
                shouldKeepMeshSend = true
            } else {
                shouldKeepMeshSend = false
            }
            if !shouldKeepMeshSend {
                pendingMeshSendsByShortPeer.removeValue(forKey: short)
                cancelPendingMeshMessage(meshSend)
            }
        }
        if didChange {
            notifyPendingNostrStateIfChanged()
        }
    }

    func removeAll() {
        for send in pendingMeshSendsByShortPeer.values {
            cancelPendingMeshMessage(send)
        }
        pendingMeshSendsByShortPeer.removeAll()
        pending.removeAll()
        notifyPendingNostrStateIfChanged()
    }

    func resetForIdentityReload() {
        removeAll()
        controlIDGenerator.reset(keychain: nil)
    }

    func resetForPanic() {
        removeAll()
        let keychain = effectiveControlClockKeychain()
        controlIDGenerator.reset(keychain: keychain)
        controlIDGenerator.reset(keychain: nil)
        FavoriteControlID.live.reset(keychain: keychain)
        FavoriteControlID.live.reset(keychain: nil)
    }

    func removeExpired() {
        guard !pending.isEmpty else { return }
        let currentDate = now()
        for (peerID, var entry) in Array(pending) {
            if currentDate < entry.queuedAt {
                entry.queuedAt = currentDate
                pending[peerID] = entry
            }
            if currentDate.timeIntervalSince(entry.queuedAt) > Self.ttlSeconds {
                pending.removeValue(forKey: peerID)
            }
        }
        notifyPendingNostrStateIfChanged()
    }

    func send(
        to peerID: PeerID,
        isFavorite: Bool,
        recipientNpubHint: String? = nil,
        customFavoritePayload: String? = nil
    ) {
        defer { notifyPendingNostrStateIfChanged() }
        let currentSenderPubkeyHex = routes.nostrTransport?.currentFavoriteNotificationSenderPubkeyHex()
        let currentNoiseFingerprint = currentSenderNoiseFingerprint()
        let normalizedHintNpub = FavoritesPersistenceService.normalizeNostrNpub(recipientNpubHint)
        let liveNpub = routes.nostrTransport?.favoriteNotificationNpub(for: peerID) ?? normalizedHintNpub
        if isBlocked(peerIDs: [peerID], npubs: [liveNpub]) {
            cancelPendingMeshSend(for: peerID)
            _ = clearPendingFavoriteNotification(for: peerID)
            return
        }
        let prior = clearPendingFavoriteNotification(
            for: peerID,
            preservingForSender: currentSenderPubkeyHex,
            senderNoiseFingerprint: currentNoiseFingerprint
        )
        let cachedNostrNpub = liveNpub ?? prior.preservedNpub
        if isBlocked(peerIDs: [peerID], npubs: [liveNpub, cachedNostrNpub]) {
            cancelPendingMeshSend(for: peerID)
            return
        }
        let effectiveCustomPayload = isFavorite ? (customFavoritePayload ?? prior.preservedCustomPayload) : nil
        let keychain = effectiveControlClockKeychain()
        let activeGenerator = keychain != nil ? FavoriteControlID.live : controlIDGenerator
        let messageID: String
        let queuedAt: Date
        if let priorToggle = prior.lastToggle,
           priorToggle.isFavorite == isFavorite,
           prior.preservedCustomPayload == effectiveCustomPayload,
           !activeGenerator.hasAdvancedPast(
               priorToggle.messageID,
               keychain: keychain,
               senderNostrPubkeyHex: currentSenderPubkeyHex,
               senderNoiseFingerprint: currentNoiseFingerprint
           ) {
            let currentDate = now()
            messageID = priorToggle.messageID
            queuedAt = currentDate < priorToggle.queuedAt ? currentDate : priorToggle.queuedAt
        } else {
            cancelPendingMeshSend(for: peerID)
            queuedAt = now()
            messageID = activeGenerator.nextID(
                at: queuedAt,
                keychain: keychain,
                senderNostrPubkeyHex: currentSenderPubkeyHex,
                senderNoiseFingerprint: currentNoiseFingerprint
            )
        }
        if let (transport, targetID) = directNonNostrTransport(for: [peerID]) {
            recordPendingMeshSend(for: peerID, transport: transport, targetID: targetID, messageID: messageID)
            transport.sendFavoriteNotification(to: targetID, isFavorite: isFavorite, messageID: messageID)
            return
        }
        var sentOverUnconnectedMesh = false
        if let (mesh, targetID) = promptUnconnectedMeshTransport(for: [peerID]) {
            recordPendingMeshSend(for: peerID, transport: mesh, targetID: targetID, messageID: messageID)
            mesh.sendFavoriteNotification(to: targetID, isFavorite: isFavorite, messageID: messageID)
            if cachedNostrNpub == nil {
                return
            }
            // Keep Nostr-capable peers queued across BLE's 60-second post-disconnect
            // reachability window so a stale mesh ghost cannot drop [UNFAVORITED].
            sentOverUnconnectedMesh = true
        }
        pending[peerID] = PendingFavoriteNotification(
            messageID: messageID,
            isFavorite: isFavorite,
            cachedNostrNpub: cachedNostrNpub,
            senderNostrPubkeyHex: currentSenderPubkeyHex,
            senderNoiseFingerprint: currentNoiseFingerprint,
            customFavoritePayload: effectiveCustomPayload,
            queuedAt: queuedAt,
            nostrAttempts: 0,
            inFlightNostr: prior.inFlightNostr,
            sentOverUnconnectedMesh: sentOverUnconnectedMesh
        )
        notifyPendingNostrStateIfChanged()
        beginNostrPublishIfLive(for: peerID, hintPeerID: nil)
        if pending[peerID]?.inFlightNostr == nil {
            SecureLogger.debug("Queued FAVORITE(\(isFavorite)) for \(peerID.id.prefix(8))… until reconnect", category: .routing)
        }
    }

    private func notifyPendingNostrStateIfChanged() {
        let current = hasPendingNostrNotifications
        guard current != lastReportedPendingNostrState else { return }
        lastReportedPendingNostrState = current
        onPendingNostrStateChanged?()
    }

    private func recordPendingMeshSend(
        for peerID: PeerID,
        transport: Transport,
        targetID: PeerID,
        messageID: String
    ) {
        guard transport is PendingPrivateMessageTransport else { return }
        let short = peerID.toShort()
        if let previous = pendingMeshSendsByShortPeer[short], previous.messageID != messageID {
            cancelPendingMeshMessage(previous)
        }
        if pendingMeshSendsByShortPeer.count >= 512, pendingMeshSendsByShortPeer[short] == nil {
            pendingMeshSendsByShortPeer.removeAll(keepingCapacity: true)
        }
        pendingMeshSendsByShortPeer[short] = PendingMeshSend(targetID: targetID, messageID: messageID)
    }

    private func cancelPendingMeshSend(for peerID: PeerID) {
        guard let previous = pendingMeshSendsByShortPeer.removeValue(forKey: peerID.toShort()) else {
            return
        }
        cancelPendingMeshMessage(previous)
    }

    private func cancelPendingMeshMessage(_ send: PendingMeshSend) {
        for transport in routes.transports {
            if let pendingTransport = transport as? PendingPrivateMessageTransport {
                pendingTransport.cancelPendingPrivateMessage(send.messageID, for: send.targetID)
            }
        }
    }

    private func currentSenderNoiseFingerprint() -> String? {
        for transport in routes.transports where !(transport is NostrTransport) {
            let fp = transport.noiseIdentityFingerprint()
            if !fp.isEmpty {
                return fp
            }
        }
        return nil
    }

    private func effectiveControlClockKeychain() -> KeychainManagerProtocol? {
        if let controlClockKeychain {
            return controlClockKeychain
        }
        if let nostrKeychain = routes.nostrTransport?.keychain {
            return nostrKeychain
        }
        for transport in routes.transports {
            if let ble = transport as? BLEService {
                return ble.keychain
            }
        }
        return nil
    }

    private func directNonNostrTransport(for peerIDs: [PeerID]) -> (Transport, PeerID)? {
        for id in peerIDs {
            if let transport = routes.connectedTransport(for: id),
               !(transport is NostrTransport) {
                return (transport, id)
            }
        }
        return nil
    }

    private func promptUnconnectedMeshTransport(for peerIDs: [PeerID]) -> (Transport, PeerID)? {
        for id in peerIDs {
            if let transport = routes.transports.first(where: {
                $0 !== routes.nostrTransport
                    && routes.isTransportAllowed($0)
                    && $0.isPeerReachable(id)
                    && $0.canDeliverPromptly(to: id)
            }) {
                return (transport, id)
            }
        }
        return nil
    }

    private func isBlocked(peerIDs: [PeerID], npubs: [String?]) -> Bool {
        guard let isRecipientBlocked else { return false }
        var uniquePeerIDs: [PeerID] = []
        for id in peerIDs where !uniquePeerIDs.contains(id) {
            uniquePeerIDs.append(id)
        }
        var candidateNpubs: [String?] = []
        for raw in npubs {
            let normalized = FavoritesPersistenceService.normalizeNostrNpub(raw) ?? raw
            if let normalized, !candidateNpubs.contains(where: { $0 == normalized }) {
                candidateNpubs.append(normalized)
            }
        }
        if candidateNpubs.isEmpty {
            candidateNpubs.append(nil)
        }
        for id in uniquePeerIDs {
            for npub in candidateNpubs where isRecipientBlocked(id, npub) {
                return true
            }
        }
        return false
    }

    private func beginNostrPublishIfLive(for storedPeerID: PeerID, hintPeerID: PeerID?) {
        guard var entry = pending[storedPeerID],
              entry.inFlightNostr == nil else {
            return
        }
        let publishDate = now()
        if publishDate < entry.queuedAt {
            entry.queuedAt = publishDate
            pending[storedPeerID] = entry
        }
        if publishDate.timeIntervalSince(entry.queuedAt) > Self.ttlSeconds
            || entry.nostrAttempts >= Self.maxNostrAttempts {
            _ = clearPendingFavoriteNotification(for: storedPeerID)
            return
        }
        guard (routes.isNostrDeliveryAllowed?() ?? true),
              let nostr = routes.nostrTransport,
              nostr.hasConnectedDMRelay,
              let expectedSenderHex = entry.senderNostrPubkeyHex else {
            return
        }
        let currentSenderHex = nostr.currentFavoriteNotificationSenderPubkeyHex()
        guard currentSenderHex == expectedSenderHex else {
            if currentSenderHex != nil {
                _ = clearPendingFavoriteNotification(for: storedPeerID)
                SecureLogger.warning("Dropped queued FAVORITE(\(entry.isFavorite)) for \(storedPeerID.id.prefix(8))… after identity change", category: .routing)
            }
            return
        }
        let liveNpub = (hintPeerID.flatMap { nostr.favoriteNotificationNpub(for: $0) })
            ?? nostr.favoriteNotificationNpub(for: storedPeerID)
        let fallbackNpub = FavoritesPersistenceService.normalizeNostrNpub(entry.cachedNostrNpub)
        let candidateIDs = hintPeerID.map { $0 == storedPeerID ? [storedPeerID] : [$0, storedPeerID] } ?? [storedPeerID]
        if isBlocked(peerIDs: candidateIDs, npubs: [liveNpub, fallbackNpub]) {
            _ = clearPendingFavoriteNotification(for: storedPeerID)
            return
        }
        guard let resolvedNpub = liveNpub ?? fallbackNpub else {
            return
        }
        let token = UUID()
        entry.cachedNostrNpub = resolvedNpub
        entry.inFlightNostr = InFlightNostrPublish(
            token: token,
            messageID: entry.messageID,
            recipientNpub: resolvedNpub
        )
        pending[storedPeerID] = entry
        nostr.sendFavoriteNotificationConfirmed(
            to: hintPeerID ?? storedPeerID,
            isFavorite: entry.isFavorite,
            messageID: entry.messageID,
            timestamp: publishDate,
            recipientNpubOverride: resolvedNpub,
            expectedSenderPubkeyHex: expectedSenderHex,
            customFavoritePayload: entry.isFavorite ? entry.customFavoritePayload : nil
        ) { [weak self] accepted in
            self?.handleNostrPublishResult(
                accepted: accepted,
                for: storedPeerID,
                token: token
            )
        }
    }

    private func handleNostrPublishResult(
        accepted: Bool,
        for storedPeerID: PeerID,
        token: UUID
    ) {
        defer { notifyPendingNostrStateIfChanged() }
        let short = storedPeerID.toShort()
        guard let key = pending[storedPeerID] != nil
            ? storedPeerID
            : pending.keys.first(where: { $0.toShort() == short }),
              var current = pending[key],
              let inFlight = current.inFlightNostr,
              inFlight.token == token else {
            return
        }
        current.inFlightNostr = nil
        let latestNpub = FavoritesPersistenceService.normalizeNostrNpub(current.cachedNostrNpub) ?? current.cachedNostrNpub
        let superseded = inFlight.messageID != current.messageID
            || (latestNpub != nil && latestNpub != inFlight.recipientNpub)
        if superseded {
            pending[key] = current
            flush(for: key)
            return
        }
        if accepted {
            pending.removeValue(forKey: key)
            SecureLogger.debug("Flushed queued FAVORITE(\(current.isFavorite)) for \(key.id.prefix(8))…", category: .routing)
            return
        }
        current.nostrAttempts += 1
        let currentDate = now()
        if currentDate < current.queuedAt {
            current.queuedAt = currentDate
        }
        if current.nostrAttempts >= Self.maxNostrAttempts
            || currentDate.timeIntervalSince(current.queuedAt) > Self.ttlSeconds {
            pending.removeValue(forKey: key)
            SecureLogger.warning("Dropped unconfirmed Nostr FAVORITE(\(current.isFavorite)) for \(key.id.prefix(8))… after \(current.nostrAttempts) attempts", category: .routing)
            return
        }
        pending[key] = current
        onNostrRetryNeeded?()
    }

    @discardableResult
    private func clearPendingFavoriteNotification(
        for peerID: PeerID,
        preservingForSender expectedSenderPubkeyHex: String? = nil,
        senderNoiseFingerprint expectedNoiseFingerprint: String? = nil
    ) -> (
        preservedNpub: String?,
        preservedCustomPayload: String?,
        lastToggle: (isFavorite: Bool, messageID: String, queuedAt: Date)?,
        inFlightNostr: InFlightNostrPublish?
    ) {
        let short = peerID.toShort()
        var preservedNpub: String?
        var preservedCustomPayload: String?
        var lastToggle: (isFavorite: Bool, messageID: String, queuedAt: Date)?
        var inFlightNostr: InFlightNostrPublish?
        func matchesSender(_ entry: PendingFavoriteNotification) -> Bool {
            guard entry.senderNostrPubkeyHex == expectedSenderPubkeyHex else { return false }
            if let expectedNoiseFingerprint, let entryNoise = entry.senderNoiseFingerprint {
                return entryNoise == expectedNoiseFingerprint
            }
            return true
        }
        if let existing = pending[peerID], matchesSender(existing) {
            preservedNpub = existing.cachedNostrNpub
            if existing.isFavorite {
                preservedCustomPayload = existing.customFavoritePayload
            }
            lastToggle = (existing.isFavorite, existing.messageID, existing.queuedAt)
            inFlightNostr = existing.inFlightNostr
        }
        for key in Array(pending.keys) where key == peerID || key.toShort() == short {
            if let removed = pending.removeValue(forKey: key), matchesSender(removed) {
                if preservedNpub == nil {
                    preservedNpub = removed.cachedNostrNpub
                }
                if preservedCustomPayload == nil, removed.isFavorite {
                    preservedCustomPayload = removed.customFavoritePayload
                }
                if lastToggle == nil {
                    lastToggle = (removed.isFavorite, removed.messageID, removed.queuedAt)
                }
                if inFlightNostr == nil {
                    inFlightNostr = removed.inFlightNostr
                }
            }
        }
        return (preservedNpub, preservedCustomPayload, lastToggle, inFlightNostr)
    }

    func flush(for peerID: PeerID? = nil) {
        guard !pending.isEmpty else { return }
        defer { notifyPendingNostrStateIfChanged() }
        let currentSenderPubkeyHex = routes.nostrTransport?.currentFavoriteNotificationSenderPubkeyHex()
        let currentNoiseFingerprint = currentSenderNoiseFingerprint()
        let targetShort = peerID?.toShort()
        let candidates = pending.filter { key, _ in
            guard let peerID, let targetShort else { return true }
            return key == peerID || key.toShort() == targetShort
        }
        for (storedPeerID, _) in candidates {
            guard var current = pending[storedPeerID] else { continue }
            let currentDate = now()
            if currentDate < current.queuedAt {
                current.queuedAt = currentDate
                pending[storedPeerID] = current
            }
            if currentDate.timeIntervalSince(current.queuedAt) > Self.ttlSeconds {
                _ = clearPendingFavoriteNotification(for: storedPeerID)
                continue
            }
            if let expectedNoise = current.senderNoiseFingerprint,
               let currentNoiseFingerprint,
               currentNoiseFingerprint != expectedNoise {
                cancelPendingMeshSend(for: storedPeerID)
                _ = clearPendingFavoriteNotification(for: storedPeerID)
                SecureLogger.warning("Dropped queued FAVORITE(\(current.isFavorite)) for \(storedPeerID.id.prefix(8))… after Noise identity change", category: .routing)
                continue
            }
            if routes.nostrTransport != nil,
               current.senderNostrPubkeyHex != currentSenderPubkeyHex {
                if currentSenderPubkeyHex != nil {
                    cancelPendingMeshSend(for: storedPeerID)
                    _ = clearPendingFavoriteNotification(for: storedPeerID)
                    SecureLogger.warning("Dropped queued FAVORITE(\(current.isFavorite)) for \(storedPeerID.id.prefix(8))… after identity change", category: .routing)
                }
                continue
            }
            let recipients = peerID.map { $0 == storedPeerID ? [storedPeerID] : [$0, storedPeerID] } ?? [storedPeerID]
            let liveNpub = (peerID.flatMap { routes.nostrTransport?.favoriteNotificationNpub(for: $0) })
                ?? routes.nostrTransport?.favoriteNotificationNpub(for: storedPeerID)
            if isBlocked(peerIDs: recipients, npubs: [liveNpub, current.cachedNostrNpub]) {
                cancelPendingMeshSend(for: storedPeerID)
                _ = clearPendingFavoriteNotification(for: storedPeerID)
                SecureLogger.debug("Dropped queued FAVORITE(\(current.isFavorite)) for blocked peer \(storedPeerID.id.prefix(8))…", category: .routing)
                continue
            }
            if let (transport, targetID) = directNonNostrTransport(for: recipients) {
                recordPendingMeshSend(for: storedPeerID, transport: transport, targetID: targetID, messageID: current.messageID)
                transport.sendFavoriteNotification(to: targetID, isFavorite: current.isFavorite, messageID: current.messageID)
                _ = clearPendingFavoriteNotification(for: storedPeerID)
                SecureLogger.debug("Flushed queued FAVORITE(\(current.isFavorite)) for \(storedPeerID.id.prefix(8))…", category: .routing)
                continue
            }
            let resolvedNpub = liveNpub ?? FavoritesPersistenceService.normalizeNostrNpub(current.cachedNostrNpub)
            if !current.sentOverUnconnectedMesh,
               let (mesh, targetID) = promptUnconnectedMeshTransport(for: recipients) {
                recordPendingMeshSend(for: storedPeerID, transport: mesh, targetID: targetID, messageID: current.messageID)
                mesh.sendFavoriteNotification(to: targetID, isFavorite: current.isFavorite, messageID: current.messageID)
                if resolvedNpub == nil {
                    _ = clearPendingFavoriteNotification(for: storedPeerID)
                    SecureLogger.debug("Flushed queued FAVORITE(\(current.isFavorite)) for \(storedPeerID.id.prefix(8))…", category: .routing)
                    continue
                }
                current.sentOverUnconnectedMesh = true
                current.cachedNostrNpub = resolvedNpub
                pending[storedPeerID] = current
            }
            beginNostrPublishIfLive(for: storedPeerID, hintPeerID: peerID)
        }
    }
}
