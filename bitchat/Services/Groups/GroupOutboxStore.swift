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
import Security

@MainActor
final class GroupOutboxStore {
    struct Entry: Codable, Equatable {
        let groupID: Data
        let messageID: String
        /// Already ChaCha20-Poly1305 sealed group message envelope (`MessageType.groupMessage`).
        let payload: Data
        /// Fingerprints of roster members still awaiting a confirmed Nostr relay `OK`.
        var pendingMemberFingerprints: Set<String>
        /// True when at least one group member was connected on BLE mesh at send time.
        let hadMeshDeliveryAtSend: Bool
        /// True once at least one Nostr relay confirmed `OK` for any member.
        var hadAnyNostrConfirmation: Bool
        let createdAt: Date
        /// Delivery attempts made while a DM relay was connected.
        var sendAttempts: Int

        init(
            groupID: Data,
            messageID: String,
            payload: Data,
            pendingMemberFingerprints: Set<String>,
            hadMeshDeliveryAtSend: Bool,
            hadAnyNostrConfirmation: Bool = false,
            createdAt: Date,
            sendAttempts: Int = 0
        ) {
            self.groupID = groupID
            self.messageID = messageID
            self.payload = payload
            self.pendingMemberFingerprints = pendingMemberFingerprints
            self.hadMeshDeliveryAtSend = hadMeshDeliveryAtSend
            self.hadAnyNostrConfirmation = hadAnyNostrConfirmation
            self.createdAt = createdAt
            self.sendAttempts = sendAttempts
        }
    }

    static let maxMessagesPerGroup = 100
    static let maxTotalMessages = 400
    static let messageTTLSeconds: TimeInterval = 24 * 60 * 60
    static let maxSendAttempts = 8

    private static let encryptionKeychainKey = "groupOutboxEncryptionKey"

    private let keychain: KeychainManagerProtocol
    private let fileStore: AppSupportFileStore
    private var cachedKey: SymmetricKey?
    private var loadUnavailable = false
    private(set) var entries: [Entry] = []

    init(
        keychain: KeychainManagerProtocol,
        persistsToDisk: Bool = true,
        fileURL: URL? = nil
    ) {
        self.keychain = keychain
        self.fileStore = AppSupportFileStore(
            persistsToDisk: persistsToDisk,
            fileURL: fileURL,
            subdirectory: "groups",
            fileName: "group_outbox.sealed",
            protection: .untilFirstUserAuthentication
        )
        if persistsToDisk {
            loadFromDisk()
        }
    }

    @discardableResult
    func enqueue(_ entry: Entry) -> [Entry] {
        guard !entry.pendingMemberFingerprints.isEmpty else { return [] }
        if loadUnavailable {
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

    /// Increments `sendAttempts` for a confirmed-relay attempt. Drops and
    /// returns the entry if it reached `maxSendAttempts`.
    @discardableResult
    func recordRelayAttemptFailure(messageID: String, groupID: Data) -> Entry? {
        guard let idx = entries.firstIndex(where: { $0.groupID == groupID && $0.messageID == messageID }) else {
            return nil
        }
        entries[idx].sendAttempts += 1
        if entries[idx].sendAttempts >= Self.maxSendAttempts {
            let dropped = entries.remove(at: idx)
            persist()
            return dropped
        }
        persist()
        return nil
    }

    /// Prunes entries for removed groups, removed members, or expired TTLs.
    /// Returns dropped entries that had neither mesh delivery nor any Nostr confirmation.
    @discardableResult
    func prune(now: Date, validMembersByGroupID: [Data: Set<String>]) -> [Entry] {
        var failedEntries: [Entry] = []
        var changed = false
        var kept: [Entry] = []
        kept.reserveCapacity(entries.count)

        for var entry in entries {
            guard let validMembers = validMembersByGroupID[entry.groupID] else {
                changed = true
                continue
            }
            if now.timeIntervalSince(entry.createdAt) > Self.messageTTLSeconds {
                changed = true
                if !entry.hadMeshDeliveryAtSend && !entry.hadAnyNostrConfirmation {
                    failedEntries.append(entry)
                }
                continue
            }
            let filteredMembers = entry.pendingMemberFingerprints.intersection(validMembers)
            if filteredMembers.count != entry.pendingMemberFingerprints.count {
                changed = true
                entry.pendingMemberFingerprints = filteredMembers
            }
            if entry.pendingMemberFingerprints.isEmpty {
                changed = true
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
        let countBefore = entries.count
        entries.removeAll { $0.groupID == groupID }
        if entries.count != countBefore {
            persist()
        }
    }

    func wipe() {
        loadUnavailable = false
        entries.removeAll()
        cachedKey = nil
        _ = keychain.deleteIdentityKey(forKey: Self.encryptionKeychainKey)
        fileStore.removeIgnoringErrors()
    }

    // MARK: - Encrypted Persistence

    private func loadOrCreateEncryptionKey() -> SymmetricKey? {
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
                  keychain.saveIdentityKey(bytes, forKey: Self.encryptionKeychainKey) else {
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
        AppSupportFileStore.drainPendingWrites()
        guard let fileURL = fileStore.fileURL,
              FileManager.default.fileExists(atPath: fileURL.path) else {
            loadUnavailable = false
            return
        }
        let sealedData: Data
        do {
            sealedData = try Data(contentsOf: fileURL)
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

    private func persist() {
        guard fileStore.fileURL != nil else { return }
        guard !loadUnavailable else { return }
        if entries.isEmpty {
            fileStore.removeIgnoringErrors()
            return
        }
        guard let key = loadOrCreateEncryptionKey() else { return }
        do {
            let plaintext = try JSONEncoder().encode(entries)
            let sealed = try ChaChaPoly.seal(plaintext, using: key).combined
            try fileStore.writeRawOffMain(sealed)
        } catch {
            SecureLogger.error("Failed to persist group outbox: \(error)", category: .session)
        }
    }
}
