//
// GroupStore.swift
// bitchat
//
// Persistence for private groups: symmetric keys in the keychain, metadata
// (roster, name, epoch, and verified Nostr bindings) sealed at rest with
// ChaCha20-Poly1305 in Application Support (RAM-only in Stealth Mode).
// Both are dropped by the panic wipe.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import CryptoKit
import Foundation
import Observation
import os
import Security
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

@Observable
@MainActor
final class GroupStore {
    struct VerifiedMemberNostrBinding: Codable, Equatable, Sendable {
        let signingKey: Data
        let nostrPubkeyHex: String
    }

    struct PendingKeyDelivery: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Equatable, Sendable {
            case invite
            case keyUpdate
        }

        let kind: Kind
        let epoch: UInt32
    }

    /// The key of an epoch the group has left. Kept for a limited time so a
    /// copy sealed before a roster change can still be opened. Never used to seal.
    private struct RetiredKey: Codable, Sendable {
        let epoch: UInt32
        let key: Data
        let retiredAt: Date
    }

    /// An epoch floor without a group key, roster, or conversation history.
    private struct RemovedMembership: Codable, Sendable {
        let groupID: Data
        let epoch: UInt32
    }

    private struct PersistedEnvelope: Codable, Sendable {
        static let currentVersion = 1

        let version: Int
        let removedMemberships: [RemovedMembership]
        let groups: [BitchatGroup]
        let verifiedMemberBindingsByGroupHex: [String: [String: VerifiedMemberNostrBinding]]
        let locallyParticipatedGroupHexes: [String]
        let pendingKeyDeliveriesByGroupHex: [String: [String: PendingKeyDelivery]]

        private enum CodingKeys: String, CodingKey {
            case version
            case removedMemberships
            case groups
            case verifiedMemberBindingsByGroupHex
            case locallyParticipatedGroupHexes
            case pendingKeyDeliveriesByGroupHex
        }

        init(
            version: Int,
            removedMemberships: [RemovedMembership] = [],
            groups: [BitchatGroup],
            verifiedMemberBindingsByGroupHex: [String: [String: VerifiedMemberNostrBinding]],
            locallyParticipatedGroupHexes: [String],
            pendingKeyDeliveriesByGroupHex: [String: [String: PendingKeyDelivery]] = [:]
        ) {
            self.version = version
            self.removedMemberships = removedMemberships
            self.groups = groups
            self.verifiedMemberBindingsByGroupHex = verifiedMemberBindingsByGroupHex
            self.locallyParticipatedGroupHexes = locallyParticipatedGroupHexes
            self.pendingKeyDeliveriesByGroupHex = pendingKeyDeliveriesByGroupHex
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.removedMemberships = try container.decodeIfPresent([RemovedMembership].self, forKey: .removedMemberships) ?? []
            self.version = try container.decode(Int.self, forKey: .version)
            self.groups = try container.decode([BitchatGroup].self, forKey: .groups)
            self.verifiedMemberBindingsByGroupHex = try container.decodeIfPresent(
                [String: [String: VerifiedMemberNostrBinding]].self,
                forKey: .verifiedMemberBindingsByGroupHex
            ) ?? [:]
            self.locallyParticipatedGroupHexes = try container.decodeIfPresent(
                [String].self,
                forKey: .locallyParticipatedGroupHexes
            ) ?? []
            self.pendingKeyDeliveriesByGroupHex = try container.decodeIfPresent(
                [String: [String: PendingKeyDelivery]].self,
                forKey: .pendingKeyDeliveriesByGroupHex
            ) ?? [:]
        }
    }

    private nonisolated static let sealedMagic = Data("BCGS1\0".utf8)
    private nonisolated static let encryptionKeychainKey = "groupStoreEncryptionKey"
    /// Start of every per-group key name; see `keychainKey(for:)`.
    private nonisolated static let groupKeyPrefix = "groupKey-"
    /// Start of every retired-key item name; see `retiredKeysKeychainKey(for:)`.
    private nonisolated static let retiredKeysPrefix = "groupRetiredKeys-"

    nonisolated static var keyScrubRecoveryNotifications: [Notification.Name] {
        var names: [Notification.Name] = [EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification]
        #if os(iOS)
        names.append(UIApplication.willEnterForegroundNotification)
        names.append(UIApplication.didBecomeActiveNotification)
        #elseif os(macOS)
        names.append(NSApplication.didBecomeActiveNotification)
        #endif
        return names
    }

    /// All groups this device is a member of, in creation/join order.
    private(set) var groups: [BitchatGroup] = [] {
        didSet { verifiedMemberIndexDirty = true }
    }

    @ObservationIgnored private let keychain: KeychainManagerProtocol
    @ObservationIgnored private let fileStore: AppSupportFileStore
    typealias RosterReadCompletion = @Sendable (Result<Data?, Error>) -> Void
    @ObservationIgnored private let readRosterAsync: (@escaping RosterReadCompletion) -> Void
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let notificationCenter: NotificationCenter
    @ObservationIgnored private nonisolated(unsafe) var privacyModeObserver: NSObjectProtocol?
    @ObservationIgnored private nonisolated(unsafe) var keyScrubRecoveryObservers: [NSObjectProtocol] = []
    /// True when a key scrub (RAM-only switch or `wipe()`) failed because the
    /// keychain was locked or blocked. See `retryKeyScrubIfPending()`.
    @ObservationIgnored private var keyScrubPending = false
    @ObservationIgnored private var lastPersistenceEnabled: Bool
    @ObservationIgnored private var cachedEncryptionKey: SymmetricKey?
    @ObservationIgnored private var keyCache: [Data: Data] = [:]
    /// Retired keys per group, oldest first. An empty list caches a keychain miss.
    @ObservationIgnored private var retiredKeysByGroupID: [Data: [RetiredKey]] = [:]
    /// A read fault must not overwrite the durable list, but must not lose new keys either.
    @ObservationIgnored private var pendingRetiredKeysByGroupID: [Data: [RetiredKey]] = [:]
    @ObservationIgnored private var dirtyRetiredKeyGroups: Set<Data> = []
    @ObservationIgnored private nonisolated(unsafe) var retiredKeyRetryTask: Task<Void, Never>?
    private(set) var verifiedMemberBindingsByGroupID: [Data: [String: VerifiedMemberNostrBinding]] = [:] {
        didSet { verifiedMemberIndexDirty = true }
    }
    /// Reverse index (`lowercasedNostrPubkeyHex -> [(group, member)]`) rebuilt
    /// lazily on read whenever `groups` or `verifiedMemberBindingsByGroupID` mutates.
    @ObservationIgnored private var verifiedMemberIndexDirty = true
    @ObservationIgnored private var verifiedMembersByNostrPubkey: [String: [(group: BitchatGroup, member: GroupMember)]] = [:]
    /// Latest-wins write coalescing gate so bursty group mutations skip stale
    /// queued JSON + ChaChaPoly off-main writes without stalling callers.
    @ObservationIgnored private let writeGate = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private(set) var locallyParticipatedGroupIDs: Set<Data> = []
    @ObservationIgnored private var pendingKeyDeliveriesByGroupID: [Data: [String: PendingKeyDelivery]] = [:]
    @ObservationIgnored private var removedMemberships: [RemovedMembership] = []
    @ObservationIgnored private var lifecycleGeneration: UInt64 = 0
    /// True when initial disk or keychain load failed with a transient error
    /// (such as locked background boot). Prevents `persist()` from overwriting
    /// durable group metadata on disk with a truncated in-memory roster.
    private var loadUnavailable = false
    private var isInitialLoadPending = false
    @ObservationIgnored private nonisolated(unsafe) var rosterWaiters: [CheckedContinuation<Bool, Never>] = []
    /// The clock that stamps and expires retired keys.
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private nonisolated(unsafe) var retiredKeyPurgeTask: Task<Void, Never>?
    @ObservationIgnored private var needsPersistAfterLoad = false
    /// Group IDs explicitly removed while `loadUnavailable` or initial async
    /// load was pending so a subsequent load completion does not resurrect them.
    @ObservationIgnored private var removedGroupIDsWhileUnavailable: Set<Data> = []

    /// True once initial disk/keychain load has settled with a complete roster.
    /// Callers must not prune cross-store state (such as `GroupOutboxStore`)
    /// against `groups` while this is false.
    var hasCompleteRosterState: Bool {
        let pending = isInitialLoadPending
        let unavailable = loadUnavailable
        return !pending && !unavailable
    }

    /// True once the initial asynchronous load has finished, even if
    /// transient disk or keychain unavailability left `loadUnavailable` set.
    var isInitialLoadSettled: Bool {
        !isInitialLoadPending
    }

    private var shouldPersistToDisk: Bool {
        fileStore.fileURL != nil && PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults)
    }

    /// - Parameters:
    ///   - fileURL: Overrides the on-disk location (tests). Ignored when `persistsToDisk` is false.
    ///   - defaults: `UserDefaults` read for Stealth / RAM-only persistence policy.
    ///   - loadSynchronously: Pass `false` on production cold launch to avoid main-thread disk reads.
    init(
        keychain: KeychainManagerProtocol,
        persistsToDisk: Bool = true,
        fileURL: URL? = nil,
        defaults: UserDefaults = .standard,
        notificationCenter: NotificationCenter = .default,
        loadSynchronously: Bool = true,
        readRosterAsync: ((@escaping RosterReadCompletion) -> Void)? = nil,
        now: @escaping () -> Date = Date.init,
        retiredKeyPurgeInterval: TimeInterval = 60 * 60
    ) {
        self.now = now
        self.keychain = keychain
        self.defaults = defaults
        self.notificationCenter = notificationCenter
        self.lastPersistenceEnabled = PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults)
        let fileStore = AppSupportFileStore(
            persistsToDisk: persistsToDisk,
            fileURL: fileURL,
            subdirectory: "groups",
            fileName: "groups.json",
            protection: .untilFirstUserAuthentication
        )
        self.fileStore = fileStore
        self.readRosterAsync = readRosterAsync ?? fileStore.readRawAsync
        if persistsToDisk {
            privacyModeObserver = notificationCenter.addObserver(
                forName: PrivacyModeSettings.didChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handlePrivacyModeChanged()
                }
            }
            keyScrubRecoveryObservers = Self.keyScrubRecoveryNotifications.map { name in
                notificationCenter.addObserver(
                    forName: name,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        if name == EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification {
                            self?.handleProtectedDataAvailable()
                        } else {
                            self?.retryKeyScrubIfPending()
                        }
                    }
                }
            }
        }
        if !PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults) {
            // Stealth / RAM-only mode: never restore durable disk history and
            // securely scrub any leftover on-disk group metadata.
            if let diskURL = self.fileStore.fileURL {
                AppSupportFileStore.performOffMain {
                    Self.secureDeleteFile(at: diskURL)
                }
            }
            scrubDurableKeys()
        } else if loadSynchronously {
            loadFromDisk()
        } else {
            loadFromDiskAsync()
        }
        startRetiredKeyPurge(every: retiredKeyPurgeInterval)
    }

    deinit {
        retiredKeyPurgeTask?.cancel()
        retiredKeyRetryTask?.cancel()
        for waiter in rosterWaiters {
            waiter.resume(returning: false)
        }
        if let privacyModeObserver {
            notificationCenter.removeObserver(privacyModeObserver)
        }
        for observer in keyScrubRecoveryObservers {
            notificationCenter.removeObserver(observer)
        }
    }

    // MARK: - Reads

    /// Share the background roster read across simultaneous group arrivals.
    /// A locked keychain leaves relay events eligible for the next delivery.
    func waitForInboundState() async -> Bool {
        if hasCompleteRosterState { return true }
        if !isInitialLoadPending { loadFromDiskAsync() }
        guard isInitialLoadPending else { return hasCompleteRosterState }
        return await withCheckedContinuation { rosterWaiters.append($0) }
    }

    private func finishRosterWaiters(ready: Bool) {
        let waiters = rosterWaiters
        rosterWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: ready) }
    }

    func isRemoved(groupID: Data, throughEpoch epoch: UInt32) -> Bool {
        removedMemberships.contains { $0.groupID == groupID && epoch <= $0.epoch }
    }

    func group(withID groupID: Data) -> BitchatGroup? {
        groups.first { $0.groupID == groupID }
    }

    func group(for peerID: PeerID) -> BitchatGroup? {
        guard let groupID = peerID.groupIDData else { return nil }
        return group(withID: groupID)
    }

    /// Current-epoch symmetric key for the group, cached in memory after first keychain read.
    func key(forGroupID groupID: Data) -> Data? {
        if let cached = keyCache[groupID] {
            return cached
        }
        guard PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults),
              let fetched = keychain.getIdentityKey(forKey: Self.keychainKey(for: groupID)) else {
            return nil
        }
        keyCache[groupID] = fetched
        return fetched
    }

    /// The key of an older `epoch` of `groupID`, if this device moved past that
    /// epoch at most `GroupOutboxStore.messageTTLSeconds` ago, the longest a
    /// queued copy sealed before a roster change can wait. Only for opening messages.
    func retiredKey(forGroupID groupID: Data, epoch: UInt32, at currentDate: Date) -> Data? {
        liveRetiredKeys(forGroupID: groupID, at: currentDate).first { $0.epoch == epoch }?.key
    }

    /// False while the keychain cannot be read, so a retired key may still exist.
    func canReadRetiredKeys(forGroupID groupID: Data) -> Bool {
        loadRetiredKeys(forGroupID: groupID) != nil
    }

    /// Deletes retired keys past their lifetime. A quiet group never looks its
    /// keys up again, so this runs when the roster loads and then on a timer.
    private func purgeExpiredRetiredKeys() {
        for group in groups {
            _ = liveRetiredKeys(forGroupID: group.groupID, at: now())
        }
    }

    private func startRetiredKeyPurge(every interval: TimeInterval) {
        retiredKeyPurgeTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                self?.purgeExpiredRetiredKeys()
            }
        }
    }

    /// Returns a member's x-only Nostr pubkey (64-hex) ONLY when that exact member
    /// (`member.fingerprint` + `member.signingKey`) cryptographically proved ownership
    /// via a bidirectional Ed25519 + BIP-340 Schnorr `SignedNostrBinding`.
    /// Unverified third-party `GroupStatePayload.memberRouting` assertions return `nil`.
    func verifiedMemberNostrPubkeyHex(inGroup groupID: Data, member: GroupMember) -> String? {
        guard let binding = verifiedMemberBindingsByGroupID[groupID]?[member.fingerprint],
              binding.signingKey == member.signingKey else {
            return nil
        }
        return binding.nostrPubkeyHex
    }

    /// O(1) reverse lookup of every `(group, member)` whose verified Nostr binding
    /// matches `normalizedHex` (64-hex lowercased). Callers still apply live trust
    /// and block checks on the matched candidates.
    func verifiedMembers(forNostrPubkeyHex normalizedHex: String) -> [(group: BitchatGroup, member: GroupMember)] {
        if verifiedMemberIndexDirty {
            rebuildVerifiedMemberNostrIndex()
        }
        return verifiedMembersByNostrPubkey[normalizedHex] ?? []
    }

    private func rebuildVerifiedMemberNostrIndex() {
        verifiedMemberIndexDirty = false
        verifiedMembersByNostrPubkey.removeAll(keepingCapacity: true)
        guard !verifiedMemberBindingsByGroupID.isEmpty, !groups.isEmpty else { return }
        for group in groups {
            guard let bindings = verifiedMemberBindingsByGroupID[group.groupID], !bindings.isEmpty else {
                continue
            }
            for member in group.members {
                if let binding = bindings[member.fingerprint],
                   binding.signingKey == member.signingKey {
                    verifiedMembersByNostrPubkey[binding.nostrPubkeyHex, default: []].append((group, member))
                }
            }
        }
    }

    /// True when the local user created, managed, or sent messages in `groupID`.
    /// Unsolicited zero-click BLE `groupInvite`s from strangers remain `false`
    /// until local participation so they cannot force internet/Nostr activation.
    func isLocallyParticipated(groupID: Data) -> Bool {
        locallyParticipatedGroupIDs.contains(groupID)
    }

    func markLocallyParticipated(groupID: Data) {
        guard groups.contains(where: { $0.groupID == groupID }) else { return }
        guard locallyParticipatedGroupIDs.insert(groupID).inserted else { return }
        persist()
    }

    // MARK: - Durable Pending Key Deliveries

    func pendingKeyDeliveries(forGroupID groupID: Data) -> [String: PendingKeyDelivery] {
        pendingKeyDeliveriesByGroupID[groupID] ?? [:]
    }

    func pendingKeyDelivery(groupID: Data, memberFingerprint: String) -> PendingKeyDelivery? {
        pendingKeyDeliveriesByGroupID[groupID]?[memberFingerprint]
    }

    func pendingKeyDeliveries(forMemberFingerprint fingerprint: String) -> [(groupID: Data, delivery: PendingKeyDelivery)] {
        guard !fingerprint.isEmpty else { return [] }
        var matches: [(groupID: Data, delivery: PendingKeyDelivery)] = []
        for group in groups {
            if let delivery = pendingKeyDeliveriesByGroupID[group.groupID]?[fingerprint] {
                matches.append((group.groupID, delivery))
            }
        }
        return matches
    }

    func hasPendingKeyDeliveries(forMemberFingerprint fingerprint: String) -> Bool {
        guard !fingerprint.isEmpty else { return false }
        return pendingKeyDeliveriesByGroupID.values.contains { $0[fingerprint] != nil }
    }

    /// Returns any member fingerprints with pending key deliveries whose 16-hex
    /// BLE short peer ID matches `peerID`. Used on BLE connect before lazy Noise
    /// authentication completes so the sender can trigger a handshake immediately.
    func pendingKeyDeliveryFingerprints(matchingShortPeerID peerID: PeerID) -> [String] {
        let prefix = peerID.bare.lowercased()
        guard prefix.count == 16 else { return [] }
        var seen = Set<String>()
        var result: [String] = []
        for map in pendingKeyDeliveriesByGroupID.values {
            for fp in map.keys where fp.lowercased().hasPrefix(prefix) && seen.insert(fp).inserted {
                result.append(fp)
            }
        }
        return result
    }

    func recordPendingKeyDelivery(
        groupID: Data,
        memberFingerprint: String,
        kind: PendingKeyDelivery.Kind,
        epoch: UInt32
    ) {
        recordPendingKeyDeliveries(
            groupID: groupID,
            entries: [(memberFingerprint: memberFingerprint, kind: kind, epoch: epoch)]
        )
    }

    func recordPendingKeyDeliveries(
        groupID: Data,
        entries: [(memberFingerprint: String, kind: PendingKeyDelivery.Kind, epoch: UInt32)]
    ) {
        guard !entries.isEmpty, let group = group(withID: groupID) else { return }
        var changed = false
        for item in entries {
            guard group.isMember(fingerprint: item.memberFingerprint) else { continue }
            let existing = pendingKeyDeliveriesByGroupID[groupID]?[item.memberFingerprint]
            // Keep `.invite` sticky if the member never received their initial invite
            // before a subsequent rotation bumped the epoch.
            let effectiveKind: PendingKeyDelivery.Kind = (existing?.kind == .invite) ? .invite : item.kind
            let effectiveEpoch = max(existing?.epoch ?? 0, item.epoch)
            let next = PendingKeyDelivery(kind: effectiveKind, epoch: effectiveEpoch)
            guard existing != next else { continue }
            pendingKeyDeliveriesByGroupID[groupID, default: [:]][item.memberFingerprint] = next
            changed = true
        }
        if changed {
            persist()
        }
    }

    func clearPendingKeyDelivery(groupID: Data, memberFingerprint: String) {
        clearPendingKeyDeliveries(groupID: groupID, memberFingerprints: [memberFingerprint])
    }

    func clearPendingKeyDeliveries(groupID: Data, memberFingerprints: [String]) {
        guard !memberFingerprints.isEmpty,
              var groupPending = pendingKeyDeliveriesByGroupID[groupID] else {
            return
        }
        var changed = false
        for fp in memberFingerprints {
            if groupPending.removeValue(forKey: fp) != nil {
                changed = true
            }
        }
        guard changed else { return }
        if groupPending.isEmpty {
            pendingKeyDeliveriesByGroupID.removeValue(forKey: groupID)
        } else {
            pendingKeyDeliveriesByGroupID[groupID] = groupPending
        }
        persist()
    }

    func clearAllPendingKeyDeliveries(forGroupID groupID: Data) {
        guard pendingKeyDeliveriesByGroupID.removeValue(forKey: groupID) != nil else { return }
        persist()
    }

    // MARK: - Mutations

    /// Creates a new group with a random 16-byte ID and 32-byte key at
    /// epoch 1, with the creator as sole member. Returns nil when key
    /// generation or persistence fails.
    func createGroup(named name: String, creator: GroupMember) -> BitchatGroup? {
        guard let groupID = Self.randomBytes(BitchatGroup.groupIDLength),
              let key = Self.randomBytes(BitchatGroup.keyLength) else { return nil }
        let group = BitchatGroup(
            groupID: groupID,
            name: name,
            epoch: 1,
            members: [creator],
            creatorFingerprint: creator.fingerprint
        )
        locallyParticipatedGroupIDs.insert(groupID)
        guard upsert(group, key: key) else {
            locallyParticipatedGroupIDs.remove(groupID)
            return nil
        }
        return group
    }

    /// Batch-restores groups from an identity recovery backup, persisting the
    /// sealed group envelope once instead of once per group.
    func restoreFromBackupBatch(_ items: [(group: BitchatGroup, key: Data)]) {
        guard !items.isEmpty else { return }
        if (isInitialLoadPending || loadUnavailable) && PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults) {
            loadFromDisk()
        }
        var restoredAny = false
        for item in items {
            if let current = self.group(withID: item.group.groupID), current.epoch > item.group.epoch {
                continue
            }
            if upsert(item.group, key: item.key, shouldPersist: false) {
                restoredAny = true
            }
        }
        if restoredAny {
            persist()
        }
    }

    /// Inserts or replaces a group and its current key. Rejects rosters over
    /// the hard cap, groups whose creator is missing from the roster, new
    /// groups beyond the store cap, and any change to the creator (fingerprint
    /// or signing key) of a group already held, so no caller can hand a known
    /// groupID to a different creator.
    @discardableResult
    func upsert(_ group: BitchatGroup, key: Data, isUnsolicitedInvite: Bool = false) -> Bool {
        upsert(group, key: key, isUnsolicitedInvite: isUnsolicitedInvite, shouldPersist: true)
    }

    @discardableResult
    private func upsert(
        _ group: BitchatGroup,
        key: Data,
        isUnsolicitedInvite: Bool = false,
        shouldPersist: Bool
    ) -> Bool {
        guard key.count == BitchatGroup.keyLength,
              Self.isWellFormed(group) else { return false }
        if loadUnavailable && PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults) {
            removedGroupIDsWhileUnavailable.remove(group.groupID)
            loadFromDisk()
        }
        if isRemoved(groupID: group.groupID, throughEpoch: group.epoch) { return false }
        let existingIndex = groups.firstIndex(where: { $0.groupID == group.groupID })
        if let existingIndex {
            let existing = groups[existingIndex]
            if !existing.hasSameCreator(as: group) {
                SecureLogger.warning(
                    "Refusing group state: creator \(group.creatorFingerprint.prefix(8))… does not match stored creator \(existing.creatorFingerprint.prefix(8))…",
                    category: .security
                )
                return false
            }
        } else {
            if isUnsolicitedInvite {
                let unsolicitedGroups = groups.filter { !locallyParticipatedGroupIDs.contains($0.groupID) }
                let fromCreatorCount = unsolicitedGroups.filter { $0.creatorFingerprint == group.creatorFingerprint }.count
                if fromCreatorCount >= BitchatGroup.maxUnsolicitedGroupsPerCreator {
                    SecureLogger.warning(
                        "Refusing unsolicited group invite from \(group.creatorFingerprint.prefix(8))…: per-creator quota (\(BitchatGroup.maxUnsolicitedGroupsPerCreator)) reached",
                        category: .security
                    )
                    return false
                }
                if unsolicitedGroups.count >= BitchatGroup.maxTotalUnsolicitedGroups {
                    SecureLogger.warning(
                        "Refusing unsolicited group invite \(group.groupID.hexEncodedString().prefix(8))…: unsolicited group quota (\(BitchatGroup.maxTotalUnsolicitedGroups)) reached",
                        category: .security
                    )
                    return false
                }
            }
            if groups.count >= BitchatGroup.maxGroups {
                SecureLogger.warning(
                    "Refusing new group \(group.groupID.hexEncodedString().prefix(8))…: group store at cap (\(BitchatGroup.maxGroups))",
                    category: .security
                )
                return false
            }
        }
        // Only a newer epoch retires the old key. A same-epoch replacement
        // (concurrent rotations) keeps no copy of the losing key.
        var retiringKey: RetiredKey?
        if let existingIndex, group.epoch > groups[existingIndex].epoch,
           let previousKey = self.key(forGroupID: group.groupID) {
            retiringKey = RetiredKey(epoch: groups[existingIndex].epoch, key: previousKey, retiredAt: now())
        }
        if PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults) {
            retryKeyScrubIfPending(repersistEverydayState: false)
            // While the scrub is pending, keep the key in RAM only. The retry
            // saves it after the stale keys are deleted.
            if !keyScrubPending,
               !keychain.saveIdentityKey(key, forKey: Self.keychainKey(for: group.groupID)) {
                SecureLogger.error("Failed to store group key in keychain", category: .security)
                return false
            }
        }
        removedMemberships.removeAll { $0.groupID == group.groupID }
        keyCache[group.groupID] = key
        if let retiringKey {
            retire(retiringKey, groupID: group.groupID)
        }
        var sanitized = group
        reconcileVerifiedBindings(for: &sanitized)
        reconcilePendingKeyDeliveries(for: sanitized)
        if let existingIndex {
            groups[existingIndex] = sanitized
        } else {
            groups.append(sanitized)
        }
        if shouldPersist {
            persist()
        }
        return true
    }

    /// Updates the roster of an existing group without changing key or epoch
    /// (creator-side invite). Enforces the member cap and keeps the creator's
    /// roster entry (fingerprint and signing key) pinned.
    @discardableResult
    func updateRoster(groupID: Data, members: [GroupMember]) -> BitchatGroup? {
        guard let index = groups.firstIndex(where: { $0.groupID == groupID }) else { return nil }
        var updated = groups[index]
        updated.members = members
        guard Self.isWellFormed(updated), groups[index].hasSameCreator(as: updated) else { return nil }
        reconcileVerifiedBindings(for: &updated)
        reconcilePendingKeyDeliveries(for: updated)
        groups[index] = updated
        persist()
        return updated
    }

    /// Records a member's cryptographically proven x-only Nostr public key (verified
    /// via `GroupCrypto.SignedNostrBinding` against `signingKey`), superseding any
    /// unverified third-party `memberRouting` assertion for that member or conflicting
    /// unverified claim on another roster slot.
    @discardableResult
    func recordVerifiedMemberNostrPubkey(
        groupID: Data,
        memberFingerprint: String,
        signingKey: Data,
        nostrPubkeyHex: String
    ) -> Bool {
        guard signingKey.count == 32,
              let normalized = Self.validatedNostrPubkeyHex(nostrPubkeyHex),
              let index = groups.firstIndex(where: { $0.groupID == groupID }) else {
            return false
        }
        var updated = groups[index]
        guard let memberIndex = updated.members.firstIndex(where: {
            $0.fingerprint == memberFingerprint && $0.signingKey == signingKey
        }) else {
            return false
        }
        // Reject only if another member in this group already proved ownership of the same Nostr key.
        if let existingVerified = verifiedMemberBindingsByGroupID[groupID],
           existingVerified.contains(where: { $0.key != memberFingerprint && $0.value.nostrPubkeyHex == normalized }) {
            return false
        }
        var changed = false
        // Scrub any unverified `TLV 0x08` assertion on another member claiming this proven Nostr key.
        for idx in updated.members.indices where idx != memberIndex {
            if FavoritesPersistenceService.nostrPubkeyHex(from: updated.members[idx].nostrPubkeyHex) == normalized,
               verifiedMemberBindingsByGroupID[groupID]?[updated.members[idx].fingerprint]?.nostrPubkeyHex != normalized {
                updated.members[idx].nostrPubkeyHex = nil
                changed = true
            }
        }
        let nextBinding = VerifiedMemberNostrBinding(signingKey: signingKey, nostrPubkeyHex: normalized)
        if verifiedMemberBindingsByGroupID[groupID]?[memberFingerprint] != nextBinding {
            verifiedMemberBindingsByGroupID[groupID, default: [:]][memberFingerprint] = nextBinding
            changed = true
        }
        if updated.members[memberIndex].nostrPubkeyHex != normalized {
            updated.members[memberIndex].nostrPubkeyHex = normalized
            changed = true
        }
        guard changed else { return false }
        groups[index] = updated
        persist()
        return true
    }

    /// Records learned Nostr x-only public keys (64-hex) for roster members
    /// without rotating the epoch. Existing keys are preserved unless
    /// `overwriteExisting` is true (used when authoritative favorite records
    /// supply a newer key). Returns true if any member changed.
    @discardableResult
    func updateMemberNostrPubkeys(
        groupID: Data,
        updates: [String: String],
        overwriteExisting: Bool = false
    ) -> Bool {
        guard !updates.isEmpty,
              let index = groups.firstIndex(where: { $0.groupID == groupID }) else { return false }
        var updated = groups[index]
        var changed = false
        for memberIndex in updated.members.indices {
            let fp = updated.members[memberIndex].fingerprint
            guard let rawHex = updates[fp],
                  let normalized = Self.validatedNostrPubkeyHex(rawHex) else { continue }
            if updated.members[memberIndex].nostrPubkeyHex == nil || overwriteExisting {
                if updated.members[memberIndex].nostrPubkeyHex != normalized {
                    updated.members[memberIndex].nostrPubkeyHex = normalized
                    // If an authoritative local favorite overwrote a stale verified binding,
                    // drop the superseded binding entry unless it matches.
                    if let existingBinding = verifiedMemberBindingsByGroupID[groupID]?[fp],
                       existingBinding.nostrPubkeyHex != normalized {
                        verifiedMemberBindingsByGroupID[groupID]?.removeValue(forKey: fp)
                    }
                    changed = true
                }
            }
        }
        guard changed else { return false }
        groups[index] = updated
        persist()
        return true
    }

    /// True when the user belongs to any multi-member group.
    var hasActiveMultiMemberGroup: Bool {
        groups.contains { $0.members.count > 1 }
    }

    private static func validatedNostrPubkeyHex(_ raw: String) -> String? {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard lower.count == 64, Data(hexString: lower)?.count == 32 else { return nil }
        return lower
    }

    /// Rotates the group key (admin-side removal/rotation/admin change): new random key,
    /// epoch + 1, and updated roster/admins/crewMode. Returns the updated group and new key.
    func rotateKey(
        groupID: Data,
        members: [GroupMember],
        adminFingerprints: [String]? = nil,
        crewModeEnabled: Bool? = nil
    ) -> (group: BitchatGroup, key: Data)? {
        guard let existing = group(withID: groupID),
              existing.epoch < BitchatGroup.maxEpoch,
              let newKey = Self.randomBytes(BitchatGroup.keyLength) else { return nil }
        var rotated = existing
        rotated.epoch = existing.epoch + 1
        rotated.members = members
        let memberFPs = Set(members.map(\.fingerprint))
        let nextAdmins = (adminFingerprints ?? existing.adminFingerprints).filter { memberFPs.contains($0) }
        rotated.adminFingerprints = nextAdmins.isEmpty ? [existing.creatorFingerprint] : nextAdmins
        if let crewModeEnabled {
            rotated.crewModeEnabled = crewModeEnabled
        }
        guard upsert(rotated, key: newKey) else { return nil }
        return (rotated, newKey)
    }

    func removeGroup(withID groupID: Data, throughEpoch removalEpoch: UInt32? = nil) {
        if loadUnavailable && PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults) {
            loadFromDisk()
        }
        if loadUnavailable || isInitialLoadPending {
            removedGroupIDsWhileUnavailable.insert(groupID)
        }
        if let epoch = removalEpoch ?? group(withID: groupID)?.epoch {
            rememberRemoval(RemovedMembership(groupID: groupID, epoch: epoch))
        }
        groups.removeAll { $0.groupID == groupID }
        keyCache.removeValue(forKey: groupID)
        retiredKeysByGroupID.removeValue(forKey: groupID)
        pendingRetiredKeysByGroupID.removeValue(forKey: groupID)
        dirtyRetiredKeyGroups.remove(groupID)
        verifiedMemberBindingsByGroupID.removeValue(forKey: groupID)
        locallyParticipatedGroupIDs.remove(groupID)
        pendingKeyDeliveriesByGroupID.removeValue(forKey: groupID)
        _ = keychain.deleteIdentityKey(forKey: Self.keychainKey(for: groupID))
        _ = keychain.deleteIdentityKey(forKey: Self.retiredKeysKeychainKey(for: groupID))
        persist()
    }

    /// Panic wipe: drop all group keys and metadata from memory and disk.
    /// (The panic flow also nukes the whole keychain; deleting per-group keys
    /// here keeps the store safe to wipe on its own.)
    func wipe() {
        lifecycleGeneration &+= 1
        _ = writeGate.withLock { $0 &+= 1; return $0 }
        finishRosterWaiters(ready: false)
        isInitialLoadPending = false
        needsPersistAfterLoad = false
        loadUnavailable = false
        removedGroupIDsWhileUnavailable.removeAll()
        // Delete by prefix: groups with a pending or failed load are not in `groups`.
        scrubDurableKeys()
        for group in groups {
            _ = keychain.deleteIdentityKey(forKey: Self.keychainKey(for: group.groupID))
            _ = keychain.deleteIdentityKey(forKey: Self.retiredKeysKeychainKey(for: group.groupID))
        }
        cachedEncryptionKey = nil
        groups.removeAll()
        keyCache.removeAll()
        retiredKeysByGroupID.removeAll()
        pendingRetiredKeysByGroupID.removeAll()
        dirtyRetiredKeyGroups.removeAll()
        retiredKeyRetryTask?.cancel()
        retiredKeyRetryTask = nil
        removedMemberships.removeAll()
        verifiedMemberBindingsByGroupID.removeAll()
        locallyParticipatedGroupIDs.removeAll()
        pendingKeyDeliveriesByGroupID.removeAll()
        AppSupportFileStore.drainPendingWrites()
        if let fileURL = fileStore.fileURL {
            Self.secureDeleteFile(at: fileURL)
        }
        fileStore.removeIgnoringErrors()
    }

    // MARK: - Internals

    private nonisolated static func keychainKey(for groupID: Data) -> String {
        "\(groupKeyPrefix)\(groupID.hexEncodedString())"
    }

    private nonisolated static func retiredKeysKeychainKey(for groupID: Data) -> String {
        "\(retiredKeysPrefix)\(groupID.hexEncodedString())"
    }

    private func retire(_ retired: RetiredKey, groupID: Data) {
        if let stored = loadRetiredKeys(forGroupID: groupID) {
            storeRetiredKeys(Self.mergingRetiredKeys(stored, with: [retired], at: retired.retiredAt), forGroupID: groupID)
        } else {
            pendingRetiredKeysByGroupID[groupID] = Self.mergingRetiredKeys(
                pendingRetiredKeysByGroupID[groupID] ?? [], with: [retired], at: retired.retiredAt
            )
            scheduleRetiredKeyRetry()
        }
    }

    private static func mergingRetiredKeys(_ stored: [RetiredKey], with pending: [RetiredKey], at now: Date) -> [RetiredKey] {
        var epochs = Set<UInt32>()
        let newestFirst = (stored + pending).reversed().filter {
            isLive($0, at: now) && epochs.insert($0.epoch).inserted
        }
        return Array(newestFirst.prefix(BitchatGroup.maxMembers).reversed())
    }

    private func liveRetiredKeys(forGroupID groupID: Data, at now: Date) -> [RetiredKey] {
        guard let stored = loadRetiredKeys(forGroupID: groupID) else {
            let live = pendingRetiredKeysByGroupID[groupID]?.filter { Self.isLive($0, at: now) } ?? []
            pendingRetiredKeysByGroupID[groupID] = live.isEmpty ? nil : live
            return live
        }
        let live = stored.filter { Self.isLive($0, at: now) }
        if live.count != stored.count || dirtyRetiredKeyGroups.contains(groupID) {
            storeRetiredKeys(live, forGroupID: groupID)
        }
        return live
    }

    private func scheduleRetiredKeyRetry() {
        guard retiredKeyRetryTask == nil else { return }
        retiredKeyRetryTask = Task { @MainActor [weak self] in
            // Recover quickly from transient errors without polling a locked Keychain indefinitely.
            // Lookups and the periodic purge still retry after this short backoff.
            for delay in [2, 4, 8] {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                let groups = self.dirtyRetiredKeyGroups.union(self.pendingRetiredKeysByGroupID.keys)
                for groupID in groups {
                    _ = self.liveRetiredKeys(forGroupID: groupID, at: self.now())
                }
                if self.dirtyRetiredKeyGroups.isEmpty && self.pendingRetiredKeysByGroupID.isEmpty {
                    break
                }
            }
            self?.retiredKeyRetryTask = nil
        }
    }

    /// Kept for the outbox lifetime after this device left the epoch.
    /// `abs` also bounds a retirement stamped ahead of a clock that later moved back.
    private static func isLive(_ retired: RetiredKey, at now: Date) -> Bool {
        abs(now.timeIntervalSince(retired.retiredAt)) <= GroupOutboxStore.messageTTLSeconds
    }

    /// The stored retired keys, or nil when the keychain cannot be read right now.
    private func loadRetiredKeys(forGroupID groupID: Data) -> [RetiredKey]? {
        let stored: [RetiredKey]?
        if let cached = retiredKeysByGroupID[groupID] {
            stored = cached
        } else if !PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults) {
            stored = []
        } else {
            stored = Self.retiredKeys(
                in: keychain.getIdentityKeyWithResult(forKey: Self.retiredKeysKeychainKey(for: groupID))
            )
        }
        guard let stored else { return nil }
        guard let pending = pendingRetiredKeysByGroupID.removeValue(forKey: groupID) else {
            retiredKeysByGroupID[groupID] = stored
            return stored
        }
        let merged = Self.mergingRetiredKeys(stored, with: pending, at: now())
        storeRetiredKeys(merged, forGroupID: groupID)
        return merged
    }

    /// The retired keys a keychain read holds, or nil when the read failed.
    private nonisolated static func retiredKeys(in read: KeychainReadResult) -> [RetiredKey]? {
        switch read {
        case .success(let data):
            return (try? JSONDecoder().decode([RetiredKey].self, from: data)) ?? []
        case .itemNotFound:
            return []
        case .accessDenied, .deviceLocked, .authenticationFailed, .otherError:
            return nil
        }
    }

    private func storeRetiredKeys(_ keys: [RetiredKey], forGroupID groupID: Data) {
        retiredKeysByGroupID[groupID] = keys
        guard PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults) else {
            dirtyRetiredKeyGroups.remove(groupID)
            return
        }
        let keychainKey = Self.retiredKeysKeychainKey(for: groupID)
        let saved: Bool
        if keys.isEmpty {
            saved = keychain.deleteIdentityKey(forKey: keychainKey)
        } else if let data = try? JSONEncoder().encode(keys) {
            saved = keychain.saveIdentityKey(data, forKey: keychainKey)
        } else {
            saved = false
        }
        if saved {
            dirtyRetiredKeyGroups.remove(groupID)
        } else {
            dirtyRetiredKeyGroups.insert(groupID)
            scheduleRetiredKeyRetry()
        }
    }

    /// Structural invariants every stored group satisfies: a well-sized ID,
    /// a non-empty bounded name, a non-empty roster within the cap, and the
    /// creator in that roster.
    private nonisolated static func isWellFormed(_ group: BitchatGroup) -> Bool {
        let trimmedName = group.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return group.groupID.count == BitchatGroup.groupIDLength
            && group.epoch <= BitchatGroup.maxEpoch
            && !trimmedName.isEmpty
            && trimmedName.count <= BitchatGroup.maxNameLength
            && group.name.utf8.count <= BitchatGroup.maxNameUTF8Bytes
            && !group.members.isEmpty
            && group.members.count <= BitchatGroup.maxMembers
            && group.creator != nil
    }

    private static func randomBytes(_ count: Int) -> Data? {
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes { buffer -> OSStatus in
            guard let baseAddress = buffer.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, count, baseAddress)
        }
        return status == errSecSuccess ? bytes : nil
    }

    /// Overwrites an existing file's contents with zeros and fsyncs before
    /// unlinking so legacy plaintext `groups.json` bytes do not linger.
    private nonisolated static func secureDeleteFile(at url: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        if let handle = try? FileHandle(forUpdating: url) {
            let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            if size > 0 {
                let zeroChunk = Data(count: min(size, 64 * 1024))
                var remaining = size
                try? handle.seek(toOffset: 0)
                while remaining > 0 {
                    let count = min(remaining, zeroChunk.count)
                    try? handle.write(contentsOf: count == zeroChunk.count ? zeroChunk : zeroChunk.prefix(count))
                    remaining -= count
                }
                try? handle.synchronize()
            }
            try? handle.close()
        }
        try? fm.removeItem(at: url)
    }

    private nonisolated static func sealEnvelope(_ envelope: PersistedEnvelope, using key: SymmetricKey) throws -> Data {
        let plaintext = try JSONEncoder().encode(envelope)
        let sealed = try ChaChaPoly.seal(plaintext, using: key, authenticating: sealedMagic)
        var out = sealedMagic
        out.append(sealed.combined)
        return out
    }

    private nonisolated static func openSealedEnvelope(_ data: Data, using key: SymmetricKey) throws -> PersistedEnvelope {
        guard data.starts(with: sealedMagic) else {
            throw CocoaError(.coderReadCorrupt)
        }
        let boxBytes = data.dropFirst(sealedMagic.count)
        let box = try ChaChaPoly.SealedBox(combined: boxBytes)
        let plaintext = try ChaChaPoly.open(box, using: key, authenticating: sealedMagic)
        return try JSONDecoder().decode(PersistedEnvelope.self, from: plaintext)
    }

    private func loadOrCreateEncryptionKey() -> SymmetricKey? {
        if let cachedEncryptionKey {
            return cachedEncryptionKey
        }
        switch keychain.getIdentityKeyWithResult(forKey: Self.encryptionKeychainKey) {
        case .success(let keyData) where keyData.count == 32:
            let key = SymmetricKey(data: keyData)
            cachedEncryptionKey = key
            return key
        case .itemNotFound, .success:
            guard let bytes = Self.randomBytes(32),
                  case .success = keychain.saveIdentityKeyWithResult(bytes, forKey: Self.encryptionKeychainKey) else {
                return nil
            }
            let key = SymmetricKey(data: bytes)
            cachedEncryptionKey = key
            return key
        case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
            loadUnavailable = true
            return nil
        }
    }

    private func handlePrivacyModeChanged() {
        let persistenceEnabled = PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults)
        guard persistenceEnabled != lastPersistenceEnabled else { return }
        lastPersistenceEnabled = persistenceEnabled
        if !persistenceEnabled {
            // Transitioning into Stealth / RAM-only mode: keep live groups in RAM
            // for the active session, but scrub durable disk and Keychain artifacts.
            lifecycleGeneration &+= 1
            finishRosterWaiters(ready: false)
            isInitialLoadPending = false
            needsPersistAfterLoad = false
            loadUnavailable = false
            cachedEncryptionKey = nil
            // Delete by prefix: groups with a pending or failed load are not in `groups`.
            scrubDurableKeys()
            for group in groups {
                _ = keychain.deleteIdentityKey(forKey: Self.keychainKey(for: group.groupID))
                _ = keychain.deleteIdentityKey(forKey: Self.retiredKeysKeychainKey(for: group.groupID))
            }
            if let fileURL = fileStore.fileURL {
                AppSupportFileStore.performOffMain {
                    Self.secureDeleteFile(at: fileURL)
                }
            }
        } else if keyScrubPending {
            retryKeyScrubIfPending()
        } else if !groups.isEmpty || !removedMemberships.isEmpty {
            // Re-entering persistent Everyday Mode: seal current in-memory groups.
            saveCachedGroupKeys()
            persist()
        }
    }

    private func saveCachedGroupKeys() {
        for group in groups {
            if let key = keyCache[group.groupID] {
                _ = keychain.saveIdentityKey(key, forKey: Self.keychainKey(for: group.groupID))
            }
            if let retired = retiredKeysByGroupID[group.groupID] {
                storeRetiredKeys(retired, forGroupID: group.groupID)
            }
        }
    }

    /// Deletes the store key and the current and retired keys of every group.
    /// The deletion goes by name prefix, because the IDs of unloaded groups were
    /// only in the deleted file. A failure stays pending for
    /// `retryKeyScrubIfPending()`.
    private func scrubDurableKeys() {
        let storeKeyDeleted = keychain.deleteIdentityKey(forKey: Self.encryptionKeychainKey)
        let groupKeysDeleted = keychain.deleteIdentityKeys(withPrefix: Self.groupKeyPrefix)
        let retiredKeysDeleted = keychain.deleteIdentityKeys(withPrefix: Self.retiredKeysPrefix)
        keyScrubPending = !(storeKeyDeleted && groupKeysDeleted && retiredKeysDeleted)
    }

    /// Finishes a failed key scrub once the keychain unlocks. In Everyday Mode,
    /// live in-memory group keys are saved again after the stale keys are deleted.
    private func retryKeyScrubIfPending(repersistEverydayState: Bool = true) {
        guard keyScrubPending else { return }
        cachedEncryptionKey = nil
        scrubDurableKeys()
        guard !keyScrubPending else { return }
        if PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults) {
            saveCachedGroupKeys()
            if repersistEverydayState, !groups.isEmpty || !removedMemberships.isEmpty {
                persist()
            }
        }
    }

    private func reconcileVerifiedBindings(for group: inout BitchatGroup) {
        guard var bindings = verifiedMemberBindingsByGroupID[group.groupID] else { return }
        var keptBindings: [String: VerifiedMemberNostrBinding] = [:]
        for index in group.members.indices {
            let fp = group.members[index].fingerprint
            let signingKey = group.members[index].signingKey
            if let verified = bindings[fp], verified.signingKey == signingKey {
                keptBindings[fp] = verified
                // Preserve member-proven Nostr key if incoming state omitted or tried to alter it.
                if group.members[index].nostrPubkeyHex == nil {
                    group.members[index].nostrPubkeyHex = verified.nostrPubkeyHex
                }
            }
        }
        bindings = keptBindings
        if bindings.isEmpty {
            verifiedMemberBindingsByGroupID.removeValue(forKey: group.groupID)
        } else {
            verifiedMemberBindingsByGroupID[group.groupID] = bindings
        }
    }

    private func reconcilePendingKeyDeliveries(for group: BitchatGroup) {
        guard let pending = pendingKeyDeliveriesByGroupID[group.groupID] else { return }
        let memberFPs = Set(group.members.map(\.fingerprint))
        let kept = pending.filter { memberFPs.contains($0.key) }
        if kept.isEmpty {
            pendingKeyDeliveriesByGroupID.removeValue(forKey: group.groupID)
        } else {
            pendingKeyDeliveriesByGroupID[group.groupID] = kept
        }
    }

    private func rememberRemoval(_ removal: RemovedMembership) {
        guard removal.groupID.count == BitchatGroup.groupIDLength else { return }
        if let previous = removedMemberships.firstIndex(where: { $0.groupID == removal.groupID }) {
            guard removedMemberships[previous].epoch < removal.epoch else { return }
            removedMemberships.remove(at: previous)
        }
        removedMemberships.append(removal)
        if removedMemberships.count > BitchatGroup.maxGroups * 2 {
            removedMemberships.removeFirst()
        }
    }

    private func makePersistedEnvelope() -> PersistedEnvelope {
        let validGroupIDs = Set(groups.map(\.groupID))
        var encodedBindings: [String: [String: VerifiedMemberNostrBinding]] = [:]
        for (groupID, map) in verifiedMemberBindingsByGroupID where validGroupIDs.contains(groupID) && !map.isEmpty {
            encodedBindings[groupID.hexEncodedString()] = map
        }
        let participatedHexes = locallyParticipatedGroupIDs
            .filter { validGroupIDs.contains($0) }
            .map { $0.hexEncodedString() }
            .sorted()
        var encodedPendingDeliveries: [String: [String: PendingKeyDelivery]] = [:]
        for (groupID, map) in pendingKeyDeliveriesByGroupID where validGroupIDs.contains(groupID) && !map.isEmpty {
            encodedPendingDeliveries[groupID.hexEncodedString()] = map
        }
        return PersistedEnvelope(
            version: PersistedEnvelope.currentVersion,
            removedMemberships: removedMemberships,
            groups: groups,
            verifiedMemberBindingsByGroupHex: encodedBindings,
            locallyParticipatedGroupHexes: participatedHexes,
            pendingKeyDeliveriesByGroupHex: encodedPendingDeliveries
        )
    }

    private func persist() {
        retryKeyScrubIfPending(repersistEverydayState: false)
        guard let fileURL = fileStore.fileURL else { return }
        let expectedWrite = writeGate.withLock { state -> UInt64 in
            state &+= 1
            return state
        }
        let gate = writeGate
        if !shouldPersistToDisk {
            AppSupportFileStore.performOffMain {
                guard gate.withLock({ $0 == expectedWrite }) else { return }
                Self.secureDeleteFile(at: fileURL)
            }
            return
        }
        guard !keyScrubPending else {
            SecureLogger.warning("⚠️ Skipping group store save while a key scrub is pending", category: .security)
            return
        }
        if isInitialLoadPending {
            needsPersistAfterLoad = true
            return
        }
        if loadUnavailable {
            loadFromDisk()
        }
        guard !loadUnavailable else {
            needsPersistAfterLoad = true
            SecureLogger.warning("⚠️ Skipping group store save while prior disk/keychain load was unavailable", category: .security)
            return
        }
        if groups.isEmpty && removedMemberships.isEmpty {
            AppSupportFileStore.performOffMain {
                guard gate.withLock({ $0 == expectedWrite }) else { return }
                Self.secureDeleteFile(at: fileURL)
            }
            return
        }
        guard let encryptionKey = loadOrCreateEncryptionKey() else {
            SecureLogger.error("Failed to obtain group store encryption key", category: .security)
            return
        }
        let envelope = makePersistedEnvelope()
        let store = fileStore
        AppSupportFileStore.performOffMain {
            guard gate.withLock({ $0 == expectedWrite }) else { return }
            do {
                let sealed = try Self.sealEnvelope(envelope, using: encryptionKey)
                guard gate.withLock({ $0 == expectedWrite }) else { return }
                try store.writeRaw(sealed)
            } catch {
                SecureLogger.error("Failed to persist sealed group store: \(error)", category: .session)
            }
        }
    }

    private func handleProtectedDataAvailable() {
        retryKeyScrubIfPending()
        if loadUnavailable && !isInitialLoadPending && shouldPersistToDisk {
            loadFromDiskAsync()
        }
    }

    private func loadFromDisk() {
        lifecycleGeneration &+= 1
        isInitialLoadPending = false
        defer {
            purgeExpiredRetiredKeys()
            finishRosterWaiters(ready: hasCompleteRosterState)
        }
        AppSupportFileStore.drainPendingWrites()
        guard let fileURL = fileStore.fileURL else {
            loadUnavailable = false
            removedGroupIDsWhileUnavailable.removeAll()
            return
        }
        guard shouldPersistToDisk else {
            loadUnavailable = false
            removedGroupIDsWhileUnavailable.removeAll()
            Self.secureDeleteFile(at: fileURL)
            return
        }

        let rawData: Data
        do {
            rawData = try Data(contentsOf: fileURL)
        } catch {
            if AppSupportFileStore.isMissingFileError(error) {
                loadUnavailable = false
                removedGroupIDsWhileUnavailable.removeAll()
            } else {
                loadUnavailable = true
                SecureLogger.warning("⚠️ Group store disk read unavailable at launch; deferring writes: \(error)", category: .security)
            }
            return
        }

        if rawData.starts(with: Self.sealedMagic) {
            switch keychain.getIdentityKeyWithResult(forKey: Self.encryptionKeychainKey) {
            case .success(let keyData) where keyData.count == 32:
                let symKey = SymmetricKey(data: keyData)
                cachedEncryptionKey = symKey
                do {
                    let envelope = try Self.openSealedEnvelope(rawData, using: symKey)
                    applyLoadedEnvelope(envelope, migratedFromPlaintext: false)
                } catch {
                    loadUnavailable = true
                    SecureLogger.warning("⚠️ Group store sealed envelope corrupt or unreadable; deferring writes: \(error)", category: .security)
                }
            case .itemNotFound, .success:
                // Keychain was wiped while the sealed metadata file remained; drop orphaned metadata.
                loadUnavailable = false
                removedGroupIDsWhileUnavailable.removeAll()
                Self.secureDeleteFile(at: fileURL)
            case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
                loadUnavailable = true
                SecureLogger.warning("⚠️ Group store encryption key unavailable at launch; deferring writes", category: .security)
            }
        } else {
            // Backward-compatible migration from legacy unencrypted `groups.json`.
            let legacyGroups: [BitchatGroup]
            do {
                legacyGroups = try JSONDecoder().decode([BitchatGroup].self, from: rawData)
            } catch {
                loadUnavailable = true
                SecureLogger.warning("⚠️ Legacy group store JSON corrupt; deferring writes: \(error)", category: .security)
                return
            }
            let migratedEnvelope = PersistedEnvelope(
                version: PersistedEnvelope.currentVersion,
                groups: legacyGroups,
                verifiedMemberBindingsByGroupHex: [:],
                locallyParticipatedGroupHexes: legacyGroups.map { $0.groupID.hexEncodedString() }
            )
            applyLoadedEnvelope(migratedEnvelope, migratedFromPlaintext: true)
        }
    }

    private func loadFromDiskAsync() {
        guard shouldPersistToDisk else {
            isInitialLoadPending = false
            loadUnavailable = false
            if let fileURL = fileStore.fileURL {
                AppSupportFileStore.performOffMain {
                    Self.secureDeleteFile(at: fileURL)
                }
            }
            return
        }
        let generation = lifecycleGeneration
        isInitialLoadPending = true
        let keychainRef = keychain
        readRosterAsync { [weak self] result in
            enum PreloadedResult {
                case loaded(
                    pairs: [(BitchatGroup, Data)],
                    retiredKeys: [Data: [RetiredKey]],
                    removedMemberships: [RemovedMembership],
                    verifiedBindings: [Data: [String: VerifiedMemberNostrBinding]],
                    participatedIDs: Set<Data>,
                    pendingDeliveries: [Data: [String: PendingKeyDelivery]],
                    encryptionKey: SymmetricKey?,
                    migratedFromPlaintext: Bool
                )
                case orphanedKeychainWiped
                case keyReadUnavailable
                case empty
                case readFailure(Error)
            }

            let preloaded: PreloadedResult = {
                switch result {
                case .success(nil):
                    return .empty
                case .success(let rawData?):
                    let envelope: PersistedEnvelope
                    let loadedSymKey: SymmetricKey?
                    let migrated: Bool
                    if rawData.starts(with: Self.sealedMagic) {
                        switch keychainRef.getIdentityKeyWithResult(forKey: Self.encryptionKeychainKey) {
                        case .success(let keyData) where keyData.count == 32:
                            let symKey = SymmetricKey(data: keyData)
                            do {
                                envelope = try Self.openSealedEnvelope(rawData, using: symKey)
                                loadedSymKey = symKey
                                migrated = false
                            } catch {
                                return .readFailure(error)
                            }
                        case .itemNotFound, .success:
                            return .orphanedKeychainWiped
                        case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
                            return .keyReadUnavailable
                        }
                    } else {
                        do {
                            let legacyGroups = try JSONDecoder().decode([BitchatGroup].self, from: rawData)
                            envelope = PersistedEnvelope(
                                version: PersistedEnvelope.currentVersion,
                                groups: legacyGroups,
                                verifiedMemberBindingsByGroupHex: [:],
                                locallyParticipatedGroupHexes: legacyGroups.map { $0.groupID.hexEncodedString() }
                            )
                            loadedSymKey = nil
                            migrated = true
                        } catch {
                            return .readFailure(error)
                        }
                    }

                    var pairs: [(BitchatGroup, Data)] = []
                    pairs.reserveCapacity(envelope.groups.count)
                    // Read here too, so the purge after the load stays off the keychain.
                    // A failed read leaves no entry and is read again later.
                    var retired: [Data: [RetiredKey]] = [:]
                    var seenIDs = Set<Data>()
                    for group in envelope.groups {
                        guard Self.isWellFormed(group), seenIDs.insert(group.groupID).inserted else { continue }
                        switch keychainRef.getIdentityKeyWithResult(forKey: Self.keychainKey(for: group.groupID)) {
                        case .success(let keyData):
                            pairs.append((group, keyData))
                            retired[group.groupID] = Self.retiredKeys(
                                in: keychainRef.getIdentityKeyWithResult(forKey: Self.retiredKeysKeychainKey(for: group.groupID))
                            )
                        case .itemNotFound:
                            continue
                        case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
                            return .keyReadUnavailable
                        }
                    }

                    var decodedBindings: [Data: [String: VerifiedMemberNostrBinding]] = [:]
                    for (groupHex, map) in envelope.verifiedMemberBindingsByGroupHex {
                        if let gid = Data(hexString: groupHex), gid.count == BitchatGroup.groupIDLength {
                            decodedBindings[gid] = map
                        }
                    }
                    var decodedParticipated: Set<Data> = []
                    for groupHex in envelope.locallyParticipatedGroupHexes {
                        if let gid = Data(hexString: groupHex), gid.count == BitchatGroup.groupIDLength {
                            decodedParticipated.insert(gid)
                        }
                    }
                    var decodedPending: [Data: [String: PendingKeyDelivery]] = [:]
                    for (groupHex, map) in envelope.pendingKeyDeliveriesByGroupHex {
                        if let gid = Data(hexString: groupHex), gid.count == BitchatGroup.groupIDLength {
                            decodedPending[gid] = map
                        }
                    }
                    return .loaded(
                        pairs: pairs,
                        retiredKeys: retired,
                        removedMemberships: envelope.removedMemberships,
                        verifiedBindings: decodedBindings,
                        participatedIDs: decodedParticipated,
                        pendingDeliveries: decodedPending,
                        encryptionKey: loadedSymKey,
                        migratedFromPlaintext: migrated
                    )
                case .failure(let error):
                    return .readFailure(error)
                }
            }()

            Task { @MainActor [weak self] in
                guard let self, self.lifecycleGeneration == generation else { return }
                self.isInitialLoadPending = false
                var shouldFlush = self.needsPersistAfterLoad
                self.needsPersistAfterLoad = false
                switch preloaded {
                case .loaded(let pairs, let retired, let removals, let bindings, let participatedIDs, let pendingDeliveries, let encryptionKey, let migratedFromPlaintext):
                    if let encryptionKey {
                        self.cachedEncryptionKey = encryptionKey
                    }
                    for removal in removals where self.group(withID: removal.groupID) == nil {
                        self.rememberRemoval(removal)
                    }
                    var seenGroupIDs = Set(self.groups.map(\.groupID))
                    var loaded: [BitchatGroup] = []
                    for (var group, keyData) in pairs {
                        guard !self.removedGroupIDsWhileUnavailable.contains(group.groupID),
                              seenGroupIDs.insert(group.groupID).inserted else { continue }
                        if let groupBindings = bindings[group.groupID] {
                            self.verifiedMemberBindingsByGroupID[group.groupID] = groupBindings
                            self.reconcileVerifiedBindings(for: &group)
                        }
                        if participatedIDs.contains(group.groupID) {
                            self.locallyParticipatedGroupIDs.insert(group.groupID)
                        }
                        if let groupPending = pendingDeliveries[group.groupID] {
                            self.pendingKeyDeliveriesByGroupID[group.groupID] = groupPending
                            self.reconcilePendingKeyDeliveries(for: group)
                        }
                        self.keyCache[group.groupID] = keyData
                        self.retiredKeysByGroupID[group.groupID] = retired[group.groupID]
                        loaded.append(group)
                    }
                    self.loadUnavailable = false
                    self.removedGroupIDsWhileUnavailable.removeAll()
                    if !loaded.isEmpty {
                        self.groups = loaded + self.groups
                    }
                    if migratedFromPlaintext {
                        shouldFlush = true
                    }
                case .orphanedKeychainWiped:
                    self.loadUnavailable = false
                    self.removedGroupIDsWhileUnavailable.removeAll()
                    if let fileURL = self.fileStore.fileURL {
                        AppSupportFileStore.performOffMain {
                            Self.secureDeleteFile(at: fileURL)
                        }
                    }
                case .keyReadUnavailable:
                    self.loadUnavailable = true
                    SecureLogger.warning("⚠️ Group key keychain read unavailable at launch; deferring writes", category: .security)
                case .empty:
                    self.loadUnavailable = false
                    self.removedGroupIDsWhileUnavailable.removeAll()
                case .readFailure(let error):
                    if AppSupportFileStore.isMissingFileError(error) {
                        self.loadUnavailable = false
                        self.removedGroupIDsWhileUnavailable.removeAll()
                    } else {
                        self.loadUnavailable = true
                        SecureLogger.warning("⚠️ Group store disk read unavailable at launch; deferring writes: \(error)", category: .security)
                    }
                }
                if shouldFlush && !self.loadUnavailable {
                    self.persist()
                }
                self.purgeExpiredRetiredKeys()
                self.finishRosterWaiters(ready: self.hasCompleteRosterState)
            }
        }
    }

    private func applyLoadedEnvelope(_ envelope: PersistedEnvelope, migratedFromPlaintext: Bool) {
        for removal in envelope.removedMemberships where group(withID: removal.groupID) == nil {
            rememberRemoval(removal)
        }
        var decodedBindings: [Data: [String: VerifiedMemberNostrBinding]] = [:]
        for (groupHex, map) in envelope.verifiedMemberBindingsByGroupHex {
            if let gid = Data(hexString: groupHex), gid.count == BitchatGroup.groupIDLength {
                decodedBindings[gid] = map
            }
        }
        var decodedParticipated: Set<Data> = []
        for groupHex in envelope.locallyParticipatedGroupHexes {
            if let gid = Data(hexString: groupHex), gid.count == BitchatGroup.groupIDLength {
                decodedParticipated.insert(gid)
            }
        }
        var decodedPending: [Data: [String: PendingKeyDelivery]] = [:]
        for (groupHex, map) in envelope.pendingKeyDeliveriesByGroupHex {
            if let gid = Data(hexString: groupHex), gid.count == BitchatGroup.groupIDLength {
                decodedPending[gid] = map
            }
        }

        var seenGroupIDs = Set(groups.map(\.groupID))
        var loaded: [BitchatGroup] = []
        for var group in envelope.groups {
            guard Self.isWellFormed(group),
                  !removedGroupIDsWhileUnavailable.contains(group.groupID),
                  seenGroupIDs.insert(group.groupID).inserted else { continue }
            switch keychain.getIdentityKeyWithResult(forKey: Self.keychainKey(for: group.groupID)) {
            case .success(let keyData):
                if let groupBindings = decodedBindings[group.groupID] {
                    verifiedMemberBindingsByGroupID[group.groupID] = groupBindings
                    reconcileVerifiedBindings(for: &group)
                }
                if decodedParticipated.contains(group.groupID) {
                    locallyParticipatedGroupIDs.insert(group.groupID)
                }
                if let groupPending = decodedPending[group.groupID] {
                    pendingKeyDeliveriesByGroupID[group.groupID] = groupPending
                    reconcilePendingKeyDeliveries(for: group)
                }
                keyCache[group.groupID] = keyData
                loaded.append(group)
            case .itemNotFound:
                continue
            case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
                loadUnavailable = true
                SecureLogger.warning("⚠️ Group key keychain read unavailable at launch; deferring writes", category: .security)
                return
            }
        }
        loadUnavailable = false
        removedGroupIDsWhileUnavailable.removeAll()
        if !loaded.isEmpty {
            groups = loaded + groups
        }
        if migratedFromPlaintext {
            persist()
        }
    }
}
