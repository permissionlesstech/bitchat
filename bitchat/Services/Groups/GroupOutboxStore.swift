//
// GroupOutboxStore.swift
// bitchat
//
// Encrypted disk persistence for pending hybrid Nostr group message deliveries,
// so group messages sent while offline or while relays are reconnecting survive
// app restarts and flush automatically once a DM relay confirms NIP-01 OK.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import CryptoKit
import Foundation
import os
import Security

@MainActor
final class GroupOutboxStore {
    struct Entry: Codable, Equatable {
        let groupID: Data
        let messageID: String
        /// Already ChaCha20-Poly1305 sealed group message envelope (`MessageType.groupMessage`).
        let payload: Data
        /// Read once from the wire envelope, including when restoring older outboxes.
        let epoch: UInt32?
        /// Fingerprints of roster members still awaiting a confirmed Nostr relay `OK`.
        var pendingMemberFingerprints: Set<String>
        /// True once the envelope was broadcast with a roster member reachable on mesh.
        var hadMeshDelivery: Bool
        /// True once at least one Nostr relay confirmed `OK` for any member.
        var hadAnyNostrConfirmation: Bool
        let createdAt: Date
        /// Delivery attempts made per pending member while a DM relay was connected.
        var attemptsByMember: [String: Int]

        private enum CodingKeys: String, CodingKey {
            case groupID
            case messageID
            case payload
            case pendingMemberFingerprints
            case hadMeshDeliveryAtSend
            case hadAnyNostrConfirmation
            case createdAt
            case attemptsByMember
            /// Legacy entry-wide attempt counter decoded for backwards compatibility.
            case sendAttempts
        }

        init(
            groupID: Data,
            messageID: String,
            payload: Data,
            pendingMemberFingerprints: Set<String>,
            hadMeshDeliveryAtSend: Bool,
            hadAnyNostrConfirmation: Bool = false,
            createdAt: Date,
            attemptsByMember: [String: Int] = [:]
        ) {
            self.groupID = groupID
            self.messageID = messageID
            self.payload = payload
            self.epoch = GroupMessageEnvelope.decode(payload)?.epoch
            self.pendingMemberFingerprints = pendingMemberFingerprints
            self.hadMeshDelivery = hadMeshDeliveryAtSend
            self.hadAnyNostrConfirmation = hadAnyNostrConfirmation
            self.createdAt = createdAt
            self.attemptsByMember = attemptsByMember
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            groupID = try container.decode(Data.self, forKey: .groupID)
            messageID = try container.decode(String.self, forKey: .messageID)
            payload = try container.decode(Data.self, forKey: .payload)
            epoch = GroupMessageEnvelope.decode(payload)?.epoch
            pendingMemberFingerprints = try container.decode(Set<String>.self, forKey: .pendingMemberFingerprints)
            hadMeshDelivery = try container.decode(Bool.self, forKey: .hadMeshDeliveryAtSend)
            hadAnyNostrConfirmation = try container.decode(Bool.self, forKey: .hadAnyNostrConfirmation)
            createdAt = try container.decode(Date.self, forKey: .createdAt)
            if let perMember = try container.decodeIfPresent([String: Int].self, forKey: .attemptsByMember) {
                attemptsByMember = perMember
            } else if let legacyAttempts = try container.decodeIfPresent(Int.self, forKey: .sendAttempts),
                      legacyAttempts > 0 {
                attemptsByMember = Dictionary(
                    uniqueKeysWithValues: pendingMemberFingerprints.map { ($0, legacyAttempts) }
                )
            } else {
                attemptsByMember = [:]
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(groupID, forKey: .groupID)
            try container.encode(messageID, forKey: .messageID)
            try container.encode(payload, forKey: .payload)
            try container.encode(pendingMemberFingerprints, forKey: .pendingMemberFingerprints)
            try container.encode(hadMeshDelivery, forKey: .hadMeshDeliveryAtSend)
            try container.encode(hadAnyNostrConfirmation, forKey: .hadAnyNostrConfirmation)
            try container.encode(createdAt, forKey: .createdAt)
            try container.encode(attemptsByMember, forKey: .attemptsByMember)
        }
    }

    static let maxMessagesPerGroup = 100
    static let maxTotalMessages = 400
    static let messageTTLSeconds: TimeInterval = 24 * 60 * 60
    static let maxSendAttempts = 8

    private nonisolated static let encryptionKeychainKey = "groupOutboxEncryptionKey"

    private let keychain: KeychainManagerProtocol
    private let fileStore: AppSupportFileStore
    private let defaults: UserDefaults
    private let notificationCenter: NotificationCenter
    private nonisolated(unsafe) var privacyModeObserver: NSObjectProtocol?
    private nonisolated(unsafe) var keyScrubRecoveryObservers: [NSObjectProtocol] = []
    /// True when a RAM-only key scrub failed (keychain locked or blocked).
    /// See `retryKeyScrubIfPending()`.
    private var keyScrubPending = false
    private var lastPersistenceEnabled: Bool
    private var cachedKey: SymmetricKey?
    private var loadUnavailable = false
    private var isInitialLoadPending = false
    private var needsPersistAfterLoad = false
    private var removedGroupIDsDuringLoad: Set<Data> = []
    private var lifecycleGeneration: UInt64 = 0
    private var onEntriesRestored: (() -> Void)?
    private(set) var entries: [Entry] = []

    private var shouldPersistToDisk: Bool {
        fileStore.fileURL != nil && PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults)
    }

    private var hasActivePersistenceState: Bool {
        lastPersistenceEnabled
            || cachedKey != nil
            || isInitialLoadPending
            || needsPersistAfterLoad
            || loadUnavailable
    }

    /// Registers a callback invoked on `@MainActor` when an asynchronous cold-launch
    /// disk load restores persisted outbox entries (or immediately if entries are
    /// already loaded and non-empty), so delivery recovery flushes restored items.
    func setOnEntriesRestored(_ handler: @escaping () -> Void) {
        onEntriesRestored = handler
        if !isInitialLoadPending && !entries.isEmpty {
            handler()
        }
    }

    /// - Parameters:
    ///   - defaults: `UserDefaults` read for Stealth / RAM-only persistence policy.
    ///   - notificationCenter: Notification center observed for privacy mode and protected-data changes.
    init(
        keychain: KeychainManagerProtocol,
        persistsToDisk: Bool = true,
        fileURL: URL? = nil,
        defaults: UserDefaults = .standard,
        notificationCenter: NotificationCenter = .default,
        loadSynchronously: Bool = TestEnvironment.isRunningTests
    ) {
        self.keychain = keychain
        self.defaults = defaults
        self.notificationCenter = notificationCenter
        let persistenceEnabled = PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults)
        self.lastPersistenceEnabled = persistenceEnabled
        self.fileStore = AppSupportFileStore(
            persistsToDisk: persistsToDisk,
            fileURL: fileURL,
            subdirectory: "groups",
            fileName: "group_outbox.sealed",
            protection: .untilFirstUserAuthentication
        )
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
            keyScrubRecoveryObservers = GroupStore.keyScrubRecoveryNotifications.map { name in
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
            if !persistenceEnabled {
                // Stealth / RAM-only mode: never restore durable disk entries and
                // scrub any leftover file and Keychain encryption key.
                scrubForRamOnlyMode()
            } else if loadSynchronously {
                loadFromDisk()
            } else {
                loadFromDiskAsync()
            }
        }
    }

    deinit {
        if let privacyModeObserver {
            notificationCenter.removeObserver(privacyModeObserver)
        }
        for observer in keyScrubRecoveryObservers {
            notificationCenter.removeObserver(observer)
        }
    }

    @discardableResult
    func enqueue(_ entry: Entry) -> [Entry] {
        guard !entry.pendingMemberFingerprints.isEmpty else { return [] }
        if loadUnavailable && shouldPersistToDisk {
            loadFromDisk()
        }
        entries.removeAll { $0.groupID == entry.groupID && $0.messageID == entry.messageID }
        entries.append(entry)

        var evicted: [Entry] = []
        // Enforce per-group FIFO cap.
        let groupIndices = entries.indices.filter { entries[$0].groupID == entry.groupID }
        if groupIndices.count > Self.maxMessagesPerGroup {
            let overflowCount = groupIndices.count - Self.maxMessagesPerGroup
            let indicesToDrop = Set(groupIndices.prefix(overflowCount))
            for idx in indicesToDrop.sorted() {
                evicted.append(entries[idx])
            }
            entries = entries.enumerated().compactMap { indicesToDrop.contains($0.offset) ? nil : $0.element }
        }
        // Enforce global FIFO cap.
        if entries.count > Self.maxTotalMessages {
            let overflow = entries.count - Self.maxTotalMessages
            evicted.append(contentsOf: entries.prefix(overflow))
            entries.removeFirst(overflow)
        }
        persist()
        return evicted
    }

    /// Preserve relay fanout after a mesh handoff, while retaining the local
    /// send status across restarts and later expiration of the relay copies.
    func markMeshDeliveries(_ messageIDsByGroup: [Data: Set<String>]) {
        guard !messageIDsByGroup.isEmpty else { return }
        for index in entries.indices {
            if messageIDsByGroup[entries[index].groupID]?.contains(entries[index].messageID) == true {
                entries[index].hadMeshDelivery = true
            }
        }
        persist()
    }

    /// Marks `memberFingerprint` as confirmed for `messageID`. Returns the
    /// updated entry (or nil if the entry is now complete and removed) along
    /// with whether this was the first confirmation for the message.
    @discardableResult
    func markDelivered(
        messageID: String,
        groupID: Data,
        memberFingerprint: String
    ) -> (remainingEntry: Entry?, shouldMarkSent: Bool) {
        guard let idx = entries.firstIndex(where: { $0.groupID == groupID && $0.messageID == messageID }) else {
            return (nil, false)
        }
        var entry = entries[idx]
        guard entry.pendingMemberFingerprints.remove(memberFingerprint) != nil else {
            return (entry, false)
        }
        entry.attemptsByMember.removeValue(forKey: memberFingerprint)
        let wasFirstNostrConfirm = !entry.hadAnyNostrConfirmation
        entry.hadAnyNostrConfirmation = true
        let remaining: Entry?
        if entry.pendingMemberFingerprints.isEmpty {
            entries.remove(at: idx)
            remaining = nil
        } else {
            entries[idx] = entry
            remaining = entry
        }
        persist()
        return (remaining, wasFirstNostrConfirm)
    }

    /// Increments the confirmed-relay failure count for `memberFingerprint`.
    /// Removes that member from `pendingMemberFingerprints` once they reach
    /// `maxSendAttempts`, and drops/returns the whole entry only when no
    /// pending recipients remain so a single transient relay failure never
    /// exhausts the retry budget for a large group.
    @discardableResult
    func recordRelayAttemptFailure(
        messageID: String,
        groupID: Data,
        memberFingerprint: String
    ) -> Entry? {
        guard let idx = entries.firstIndex(where: { $0.groupID == groupID && $0.messageID == messageID }),
              entries[idx].pendingMemberFingerprints.contains(memberFingerprint) else {
            return nil
        }
        let nextAttempts = (entries[idx].attemptsByMember[memberFingerprint] ?? 0) + 1
        if nextAttempts >= Self.maxSendAttempts {
            entries[idx].pendingMemberFingerprints.remove(memberFingerprint)
            entries[idx].attemptsByMember.removeValue(forKey: memberFingerprint)
            if entries[idx].pendingMemberFingerprints.isEmpty {
                let dropped = entries.remove(at: idx)
                persist()
                return dropped
            }
        } else {
            entries[idx].attemptsByMember[memberFingerprint] = nextAttempts
        }
        persist()
        return nil
    }

    /// Prunes entries for removed groups, removed members, or expired TTLs.
    /// Returns expired entries, and entries whose pending members all left the
    /// roster, when they had neither mesh delivery nor any Nostr confirmation.
    /// Entries of a removed group are dropped silently: their chat is removed too.
    @discardableResult
    func prune(
        now: Date,
        validMembersByGroupID: [Data: Set<String>],
        currentEpochs: [Data: UInt32] = [:]
    ) -> [Entry] {
        var failedEntries: [Entry] = []
        var changed = false
        var kept: [Entry] = []
        kept.reserveCapacity(entries.count)

        for var entry in entries {
            guard let validMembers = validMembersByGroupID[entry.groupID] else {
                changed = true
                continue
            }
            let obsoleteEpoch = currentEpochs[entry.groupID].map { epoch in
                entry.epoch != epoch
            } ?? false
            if obsoleteEpoch || now.timeIntervalSince(entry.createdAt) > Self.messageTTLSeconds {
                changed = true
                if !entry.hadMeshDelivery && !entry.hadAnyNostrConfirmation {
                    failedEntries.append(entry)
                }
                continue
            }
            let filteredMembers = entry.pendingMemberFingerprints.intersection(validMembers)
            if filteredMembers.count != entry.pendingMemberFingerprints.count {
                changed = true
                entry.pendingMemberFingerprints = filteredMembers
                entry.attemptsByMember = entry.attemptsByMember.filter { filteredMembers.contains($0.key) }
            }
            if entry.pendingMemberFingerprints.isEmpty {
                changed = true
                if !entry.hadMeshDelivery && !entry.hadAnyNostrConfirmation {
                    failedEntries.append(entry)
                }
                continue
            }
            kept.append(entry)
        }

        if changed {
            entries = kept
            persist()
        }
        return failedEntries
    }

    func removeGroup(withID groupID: Data) {
        if isInitialLoadPending {
            removedGroupIDsDuringLoad.insert(groupID)
            needsPersistAfterLoad = true
        }
        let countBefore = entries.count
        entries.removeAll { $0.groupID == groupID }
        if entries.count != countBefore {
            persist()
        }
    }

    func wipe() {
        lifecycleGeneration &+= 1
        isInitialLoadPending = false
        needsPersistAfterLoad = false
        removedGroupIDsDuringLoad.removeAll()
        loadUnavailable = false
        entries.removeAll()
        cachedKey = nil
        keyScrubPending = !keychain.deleteIdentityKey(forKey: Self.encryptionKeychainKey)
        fileStore.removeIgnoringErrors()
    }

    // MARK: - Encrypted Persistence

    private func handlePrivacyModeChanged() {
        let persistenceEnabled = PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults)
        if !persistenceEnabled {
            if hasActivePersistenceState {
                scrubForRamOnlyMode()
            } else {
                retryKeyScrubIfPending()
            }
            return
        }
        guard persistenceEnabled != lastPersistenceEnabled else { return }
        lastPersistenceEnabled = true
        if keyScrubPending {
            retryKeyScrubIfPending()
        } else if !entries.isEmpty {
            persist()
        }
    }

    private func scrubForRamOnlyMode() {
        lifecycleGeneration &+= 1
        isInitialLoadPending = false
        needsPersistAfterLoad = false
        removedGroupIDsDuringLoad.removeAll()
        loadUnavailable = false
        cachedKey = nil
        lastPersistenceEnabled = false
        scrubDurableKeys()
        fileStore.removeOffMain()
    }

    /// Deletes the outbox encryption key. A failure stays pending for
    /// `retryKeyScrubIfPending()`.
    private func scrubDurableKeys() {
        keyScrubPending = !keychain.deleteIdentityKey(forKey: Self.encryptionKeychainKey)
    }

    /// Finishes a failed RAM-only key scrub once the keychain unlocks. If the
    /// store has returned to Everyday Mode with live entries, `persist()` mints
    /// a fresh key after the stale pre-Stealth key is deleted.
    private func retryKeyScrubIfPending(repersistEverydayState: Bool = true) {
        guard keyScrubPending else { return }
        cachedKey = nil
        scrubDurableKeys()
        guard !keyScrubPending else { return }
        if repersistEverydayState, shouldPersistToDisk, !entries.isEmpty {
            persist()
        }
    }

    private func loadOrCreateEncryptionKey() -> SymmetricKey? {
        guard shouldPersistToDisk else { return nil }
        if let cachedKey {
            return cachedKey
        }
        switch keychain.getIdentityKeyWithResult(forKey: Self.encryptionKeychainKey) {
        case .success(let keyData) where keyData.count == 32:
            let key = SymmetricKey(data: keyData)
            cachedKey = key
            return key
        case .itemNotFound, .success:
            var bytes = Data(count: 32)
            let status = bytes.withUnsafeMutableBytes { buf -> OSStatus in
                guard let base = buf.baseAddress else { return errSecParam }
                return SecRandomCopyBytes(kSecRandomDefault, 32, base)
            }
            guard status == errSecSuccess,
                  case .success = keychain.saveIdentityKeyWithResult(bytes, forKey: Self.encryptionKeychainKey) else {
                return nil
            }
            let key = SymmetricKey(data: bytes)
            cachedKey = key
            return key
        case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
            loadUnavailable = true
            return nil
        }
    }

    private func loadFromDisk() {
        lifecycleGeneration &+= 1
        isInitialLoadPending = false
        AppSupportFileStore.drainPendingWrites()
        guard let fileURL = fileStore.fileURL else {
            loadUnavailable = false
            return
        }
        guard shouldPersistToDisk else {
            loadUnavailable = false
            cachedKey = nil
            lastPersistenceEnabled = false
            scrubDurableKeys()
            fileStore.removeIgnoringErrors()
            return
        }
        let sealedData: Data
        do {
            sealedData = try Data(contentsOf: fileURL)
        } catch where AppSupportFileStore.isMissingFileError(error) {
            loadUnavailable = false
            return
        } catch {
            loadUnavailable = true
            SecureLogger.warning("⚠️ Group outbox disk read unavailable at launch; deferring writes", category: .security)
            return
        }
        switch keychain.getIdentityKeyWithResult(forKey: Self.encryptionKeychainKey) {
        case .success(let keyData) where keyData.count == 32:
            let key = SymmetricKey(data: keyData)
            cachedKey = key
            do {
                let box = try ChaChaPoly.SealedBox(combined: sealedData)
                let plaintext = try ChaChaPoly.open(box, using: key)
                let decoded = try JSONDecoder().decode([Entry].self, from: plaintext)
                loadUnavailable = false
                if entries.isEmpty {
                    entries = decoded
                } else {
                    // Merge without dropping in-session enqueues.
                    let existingKeys = Set(entries.map { "\($0.groupID.hexEncodedString()):\($0.messageID)" })
                    let merged = decoded.filter { !existingKeys.contains("\($0.groupID.hexEncodedString()):\($0.messageID)") } + entries
                    entries = Array(merged.suffix(Self.maxTotalMessages))
                }
            } catch {
                loadUnavailable = false
                SecureLogger.warning("⚠️ Failed to open persisted group outbox; starting clean: \(error)", category: .security)
                fileStore.removeIgnoringErrors()
            }
        case .itemNotFound, .success:
            loadUnavailable = false
            fileStore.removeIgnoringErrors()
        case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
            loadUnavailable = true
            SecureLogger.warning("⚠️ Group outbox key unavailable at launch; deferring writes", category: .security)
        }
    }

    private func handleProtectedDataAvailable() {
        retryKeyScrubIfPending()
        if loadUnavailable && !isInitialLoadPending && shouldPersistToDisk {
            loadFromDiskAsync()
        }
    }

    private func loadFromDiskAsync() {
        guard shouldPersistToDisk else {
            scrubForRamOnlyMode()
            return
        }
        let generation = lifecycleGeneration
        isInitialLoadPending = true
        let keychainRef = keychain
        let store = fileStore
        fileStore.readRawAsync { [weak self] result in
            enum Outcome {
                case loaded([Entry], SymmetricKey)
                case empty
                case corrupt
                case unavailable
            }
            let outcome: Outcome = {
                switch result {
                case .success(nil):
                    return .empty
                case .success(let sealedData?):
                    switch keychainRef.getIdentityKeyWithResult(forKey: Self.encryptionKeychainKey) {
                    case .success(let keyData) where keyData.count == 32:
                        let key = SymmetricKey(data: keyData)
                        do {
                            let box = try ChaChaPoly.SealedBox(combined: sealedData)
                            let plaintext = try ChaChaPoly.open(box, using: key)
                            let decoded = try JSONDecoder().decode([Entry].self, from: plaintext)
                            return .loaded(decoded, key)
                        } catch {
                            return .corrupt
                        }
                    case .itemNotFound, .success:
                        return .corrupt
                    case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
                        return .unavailable
                    }
                case .failure(let error):
                    return AppSupportFileStore.isMissingFileError(error) ? .empty : .unavailable
                }
            }()

            Task { @MainActor [weak self] in
                guard let self, self.lifecycleGeneration == generation else { return }
                self.isInitialLoadPending = false
                let removedGroups = self.removedGroupIDsDuringLoad
                self.removedGroupIDsDuringLoad.removeAll()
                let shouldFlush = self.needsPersistAfterLoad
                self.needsPersistAfterLoad = false
                guard self.shouldPersistToDisk else {
                    self.scrubForRamOnlyMode()
                    return
                }
                let restoredPersistedEntries: Bool
                switch outcome {
                case .loaded(let decoded, let key):
                    self.cachedKey = key
                    self.loadUnavailable = false
                    let filtered = removedGroups.isEmpty ? decoded : decoded.filter { !removedGroups.contains($0.groupID) }
                    if self.entries.isEmpty {
                        self.entries = filtered
                    } else {
                        let existingKeys = Set(self.entries.map { "\($0.groupID.hexEncodedString()):\($0.messageID)" })
                        let merged = filtered.filter { !existingKeys.contains("\($0.groupID.hexEncodedString()):\($0.messageID)") } + self.entries
                        self.entries = Array(merged.suffix(Self.maxTotalMessages))
                    }
                    restoredPersistedEntries = !filtered.isEmpty && !self.entries.isEmpty
                case .empty:
                    self.loadUnavailable = false
                    restoredPersistedEntries = false
                case .corrupt:
                    self.loadUnavailable = false
                    restoredPersistedEntries = false
                    if self.entries.isEmpty {
                        store.removeOffMain()
                    }
                case .unavailable:
                    self.loadUnavailable = true
                    restoredPersistedEntries = false
                }
                if shouldFlush && !self.loadUnavailable {
                    self.persist()
                }
                if restoredPersistedEntries {
                    self.onEntriesRestored?()
                }
            }
        }
    }

    private let writeGate = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    private func persist() {
        guard fileStore.fileURL != nil else { return }
        retryKeyScrubIfPending(repersistEverydayState: false)
        guard shouldPersistToDisk else {
            if hasActivePersistenceState {
                scrubForRamOnlyMode()
            }
            return
        }
        guard !keyScrubPending else { return }
        guard !loadUnavailable else {
            needsPersistAfterLoad = true
            return
        }
        if isInitialLoadPending {
            needsPersistAfterLoad = true
            return
        }
        let expectedWrite = writeGate.withLock { state -> UInt64 in
            state &+= 1
            return state
        }
        let gate = writeGate
        if entries.isEmpty {
            fileStore.removeOffMain(shouldExecute: { gate.withLock { $0 == expectedWrite } })
            return
        }
        guard let key = loadOrCreateEncryptionKey() else { return }
        let snapshot = entries
        let store = fileStore
        AppSupportFileStore.performOffMain {
            guard gate.withLock({ $0 == expectedWrite }) else { return }
            do {
                let plaintext = try JSONEncoder().encode(snapshot)
                guard gate.withLock({ $0 == expectedWrite }) else { return }
                let sealed = try ChaChaPoly.seal(plaintext, using: key).combined
                guard gate.withLock({ $0 == expectedWrite }) else { return }
                try store.writeRaw(sealed)
            } catch {
                SecureLogger.error("Failed to persist group outbox: \(error)", category: .session)
            }
        }
    }
}
