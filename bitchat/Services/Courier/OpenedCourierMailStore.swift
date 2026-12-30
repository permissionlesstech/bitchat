//
// OpenedCourierMailStore.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import BitLogger
import CryptoKit
import Foundation

/// Remembers which couriered messages this device has opened, so that one
/// sealed message is delivered once, also after a relaunch.
///
/// Only the receiver can tell a second copy from a first. A courier seal
/// carries no time, and the envelope's recipient tag and expiry sit outside
/// the seal: the tag is keyed by the recipient's public key and the expiry is
/// a plain field, so whoever holds one copy can send it again later under a
/// new header. Message history cannot be the record, because Stealth Mode, a
/// disappearing timer or a cleared chat removes it.
///
/// The record is one keychain item of fixed size, next to the prekey store.
/// Each opened message overwrites the oldest of `Policy.capacity` slots with
/// a truncated HMAC-SHA256 of the sender's static key and the message ID,
/// under a key derived from this device's identity key. Slots not used yet
/// hold random bytes. So the item has the same size and looks the same after
/// one message or a thousand, and it names no sender and no message to
/// someone who does not already know both. That is why it is kept in every
/// privacy mode. It goes with the identity on a panic wipe.
///
/// The record is bounded: `Policy.capacity` newer messages push out the
/// oldest one, and a copy of that one would then be delivered again.
///
/// What was opened while the record could not be saved, or could not be read,
/// is in memory only and a relaunch would lose it. The store tries again on a
/// timer, with a growing wait, until the keychain has it, so the record does
/// not wait for more mail to arrive. Only a process that ends before a retry
/// succeeds still loses it.
///
/// `@unchecked Sendable`: all mutable state is confined to `queue`.
final class OpenedCourierMailStore: @unchecked Sendable {
    enum Policy {
        /// Opened messages remembered. Part of the stored format: a record of
        /// another size is replaced by a new one.
        static let capacity = 1024
        static let digestLength = 16
        /// A two-byte cursor, then the slots.
        static let serializedBytes = 2 + capacity * digestLength
        /// How long after a save failed, or the record could not be read,
        /// the store tries again. Each further failure doubles the wait, up
        /// to `maxRetryDelay`.
        static let firstRetryDelay: TimeInterval = 1
        static let maxRetryDelay: TimeInterval = 60
    }

    /// Runs the action after the delay, on any thread, never inside the call.
    typealias Scheduler = @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void

    static let keychainKey = "courierOpenedV1"

    private let keychain: KeychainManagerProtocol
    private let digestKey: SymmetricKey
    private let scheduleAfter: Scheduler
    private let queue = DispatchQueue(label: "chat.bitchat.courier.opened")

    // Guarded by `queue`.
    /// `Policy.capacity` slots of `Policy.digestLength` bytes each.
    private var slots = Data()
    /// The slot the next opened message overwrites, which is the oldest one.
    private var cursor = 0
    private var loaded = false
    /// Opened while the keychain could not be read. Stored on the next load.
    private var unsaved: [Data] = []
    /// The last save failed, so the keychain holds an older record or none.
    private var needsSave = false
    /// One retry is scheduled and has not run yet.
    private var retryScheduled = false
    /// The wait before the next retry.
    private var retryDelay = Policy.firstRetryDelay
    /// Changes when the scheduled retry is cancelled. A retry that was
    /// scheduled under an earlier value does nothing when it runs.
    private var retryGeneration: UInt64 = 0

    init(
        keychain: KeychainManagerProtocol,
        digestKey: SymmetricKey,
        scheduleAfter: @escaping Scheduler = { delay, action in
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: action)
        }
    ) {
        self.keychain = keychain
        self.digestKey = digestKey
        self.scheduleAfter = scheduleAfter
    }

    /// Records that the message was opened. Returns false when the record
    /// already holds it, in which case the caller has a second copy.
    func recordFirstOpen(senderStaticKey: Data, messageID: String) -> Bool {
        var mac = HMAC<SHA256>(key: digestKey)
        mac.update(data: senderStaticKey)
        mac.update(data: Data(messageID.utf8))
        let digest = Data(mac.finalize()).prefix(Policy.digestLength)
        return queue.sync {
            defer { scheduleRetryLocked() }
            let readable = loadLocked()
            guard !containsLocked(digest) else {
                if needsSave { persistLocked() }
                return false
            }
            if readable {
                appendLocked(digest)
                persistLocked()
            } else {
                // Dedup in memory for now and leave the stored record alone.
                if unsaved.count == Policy.capacity {
                    unsaved.removeFirst()
                }
                unsaved.append(digest)
            }
            return true
        }
    }

    /// Panic wipe: drop the record from memory and the keychain.
    func wipe() {
        queue.sync {
            slots = Data()
            cursor = 0
            unsaved.removeAll()
            loaded = false
            needsSave = false
            cancelRetryLocked()
            _ = keychain.deleteIdentityKey(forKey: Self.keychainKey)
        }
    }

    // MARK: - Internals (call only on `queue`)

    private func containsLocked(_ digest: Data) -> Bool {
        if unsaved.contains(digest) {
            return true
        }
        return stride(from: 0, to: slots.count, by: Policy.digestLength).contains { offset in
            slots[offset..<offset + Policy.digestLength] == digest
        }
    }

    private func appendLocked(_ digest: Data) {
        let offset = cursor * Policy.digestLength
        slots.replaceSubrange(offset..<offset + Policy.digestLength, with: digest)
        cursor = (cursor + 1) % Policy.capacity
    }

    private func loadLocked() -> Bool {
        guard !loaded else { return true }
        switch keychain.getIdentityKeyWithResult(forKey: Self.keychainKey) {
        case .success(let data) where data.count == Policy.serializedBytes:
            let bytes = [UInt8](data)
            cursor = (Int(bytes[0]) << 8 | Int(bytes[1])) % Policy.capacity
            slots = Data(bytes[2...])
        case .success, .itemNotFound:
            // No record yet, or one of another size. Random bytes in the
            // unused slots and a random first slot keep the item from showing
            // how many messages were opened.
            slots = Data((0..<Policy.capacity * Policy.digestLength).map { _ in UInt8.random(in: .min ... .max) })
            cursor = Int.random(in: 0..<Policy.capacity)
        case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
            // Leave `loaded` false so a later call reads again, and never
            // replace a record that could not be read.
            SecureLogger.warning(
                "Opened courier mail record unavailable from keychain; refusing to overwrite",
                category: .keychain
            )
            return false
        }
        loaded = true
        if !unsaved.isEmpty {
            let pending = unsaved
            unsaved.removeAll()
            for digest in pending where !containsLocked(digest) {
                appendLocked(digest)
            }
            persistLocked()
        }
        return true
    }

    private func persistLocked() {
        var data = Data([UInt8(cursor >> 8), UInt8(cursor & 0xFF)])
        data.append(slots)
        needsSave = !keychain.saveIdentityKey(data, forKey: Self.keychainKey)
        if needsSave {
            SecureLogger.error("Failed to persist opened courier mail record", category: .keychain)
        }
    }

    /// Keeps one retry scheduled for as long as the keychain lacks something
    /// that was opened. Call after every change to `needsSave` or `unsaved`.
    private func scheduleRetryLocked() {
        guard needsSave || !unsaved.isEmpty else {
            cancelRetryLocked()
            return
        }
        guard !retryScheduled else { return }
        retryScheduled = true
        let generation = retryGeneration
        let delay = retryDelay
        retryDelay = min(delay * 2, Policy.maxRetryDelay)
        scheduleAfter(delay) { [weak self] in
            self?.retry(generation)
        }
    }

    /// A retry that is still scheduled does nothing when it runs, and the
    /// next failure starts with the short wait again.
    private func cancelRetryLocked() {
        retryGeneration &+= 1
        retryScheduled = false
        retryDelay = Policy.firstRetryDelay
    }

    private func retry(_ generation: UInt64) {
        queue.sync {
            guard generation == retryGeneration else { return }
            retryScheduled = false
            // A load that succeeds now has already saved what waited in
            // `unsaved`. A load that fails writes nothing, as always.
            let wasLoaded = loaded
            if loadLocked(), wasLoaded, needsSave {
                persistLocked()
            }
            scheduleRetryLocked()
        }
    }
}
