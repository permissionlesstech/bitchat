//
// PanicWipeRegistry.swift
// bitchat
//
// Deterministic, phase-ordered registry of singleton caches, persistent stores,
// and runtime services cleared synchronously during an emergency panic wipe.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitLogger
import Foundation
import Synchronization

/// Ordered execution phases drained synchronously during a panic wipe.
enum PanicWipePhase: Int, Comparable, Sendable {
    /// Ephemeral/decoded caches (media, thumbnails, waveforms, lookup caches).
    case caches = 0
    /// Durable on-disk and Keychain-backed stores.
    case persistentStores = 1
    /// Live runtime coordinators, subscriptions, and in-memory identity state.
    case runtimeState = 2

    static func < (lhs: PanicWipePhase, rhs: PanicWipePhase) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Participant that clears its state synchronously on `@MainActor` during panic wipe.
protocol PanicWipeable: AnyObject {
    /// Stable identifier used for idempotent registration and deterministic ordering.
    nonisolated var panicWipeID: String { get }
    /// Execution phase in which this participant runs during `PanicWipeRegistry.wipeAll()`.
    nonisolated var panicWipePhase: PanicWipePhase { get }
    /// Synchronously wipes in-memory and/or persisted state owned by this participant.
    @MainActor
    func wipeForPanic()
    /// Synchronously wipes state and reports whether durable on-disk removal
    /// was confirmed. Participants with verified disk-removal paths override
    /// this so panic recovery refuses to commit when cleanup fails.
    @MainActor
    func wipeForPanicVerified() -> Bool
}

extension PanicWipeable {
    @MainActor
    func wipeForPanicVerified() -> Bool {
        wipeForPanic()
        return true
    }
}

/// Thread-safe registry of `PanicWipeable` participants drained deterministically by phase.
final class PanicWipeRegistry: @unchecked Sendable {
    static let shared = PanicWipeRegistry(
        defaultParticipantsProvider: PanicWipeRegistry.builtInParticipants
    )

    private struct ParticipantBox: @unchecked Sendable {
        let participant: any PanicWipeable
    }

    private struct WeakEntry: @unchecked Sendable {
        let id: String
        let phase: PanicWipePhase
        let order: UInt64
        weak var participant: (any PanicWipeable)?
    }

    private struct State: Sendable {
        var entriesByID: [String: WeakEntry] = [:]
        var nextOrder: UInt64 = 0
    }

    private let state = Mutex(State())
    private let defaultParticipantsProvider: (@MainActor () -> [any PanicWipeable])?

    init(defaultParticipantsProvider: (@MainActor () -> [any PanicWipeable])? = nil) {
        self.defaultParticipantsProvider = defaultParticipantsProvider
    }

    /// Registers a participant idempotently by `panicWipeID`.
    /// Safe to call from any thread; duplicate IDs keep their existing live slot
    /// while deallocated weak references are lazily pruned.
    func register(_ participant: any PanicWipeable) {
        let id = participant.panicWipeID
        let phase = participant.panicWipePhase
        let box = ParticipantBox(participant: participant)
        state.withLock { state in
            state.entriesByID = state.entriesByID.filter { $0.value.participant != nil }
            if let existing = state.entriesByID[id], existing.participant != nil {
                return
            }
            let order = state.nextOrder
            state.nextOrder &+= 1
            state.entriesByID[id] = WeakEntry(
                id: id,
                phase: phase,
                order: order,
                participant: box.participant
            )
        }
    }

    /// Drains all registered participants deterministically by `PanicWipePhase`
    /// (`.caches` -> `.persistentStores` -> `.runtimeState`), preserving
    /// registration order within each phase. Returns `true` only when every
    /// participant reports verified cleanup completion.
    @discardableResult
    @MainActor
    func wipeAll() -> Bool {
        if let defaultParticipantsProvider {
            for participant in defaultParticipantsProvider() {
                register(participant)
            }
        }
        let orderedParticipants: [ParticipantBox] = state.withLock { state in
            var live: [WeakEntry] = []
            live.reserveCapacity(state.entriesByID.count)
            for (id, entry) in state.entriesByID {
                if entry.participant != nil {
                    live.append(entry)
                } else {
                    state.entriesByID.removeValue(forKey: id)
                }
            }
            live.sort { lhs, rhs in
                if lhs.phase != rhs.phase {
                    return lhs.phase < rhs.phase
                }
                if lhs.order != rhs.order {
                    return lhs.order < rhs.order
                }
                return lhs.id < rhs.id
            }
            return live.compactMap { $0.participant.map(ParticipantBox.init(participant:)) }
        }
        var allSucceeded = true
        for entry in orderedParticipants {
            let participant = entry.participant
            if !participant.wipeForPanicVerified() {
                allSucceeded = false
                SecureLogger.error(
                    "Panic wipe participant \(participant.panicWipeID) cleanup incomplete; recovery remains pending",
                    category: .security
                )
            }
        }
        return allSucceeded
    }

    @MainActor
    private static func builtInParticipants() -> [any PanicWipeable] {
        var participants: [any PanicWipeable] = [
            // Phase 0: Ephemeral and decoded caches
            BlossomMediaService.shared,
            ImageDownsampler.shared,
            WaveformCache.shared,
            NostrPeerInteropStore.shared,
            LocalWebOfTrustService.shared,
            CashuMintClient.shared,
            GeohashChatActivityTracker.shared,
            LocationNotesPool.shared,

            // Phase 1: Persistent stores
            FavoritesPersistenceService.shared,
            CourierStore.shared,
            BridgeCourierService.shared,
            NostrFollowsStore.shared,
            NostrProfileStore.shared,
            CashuWalletStore.shared,
            CrewRadarStore.shared,
            PrekeyBundleStore.shared,
            BoardStore.shared,

            // Phase 2: Runtime state & services
            TransferProgressManager.shared,
            VoiceNotePlaybackCoordinator.shared,
            BridgeService.shared,
            GatewayService.shared,
            HomeFeedManager.shared,
            TriBandRadioCoordinator.shared,
            DeviceLinkingService.shared,
            PushWakeupService.shared,
            VerificationService.shared,
            DMRelayListResolver.shared,
            NostrIdentityBridge.shared
        ]
        // Keep unit tests away from the host user's Application Support tree.
        if !TestEnvironment.isRunningTests {
            participants.append(GeoRelayDirectory.shared)
        }
        return participants
    }
}

// MARK: - Built-in Singleton Conformances

extension BlossomMediaService: PanicWipeable {
    nonisolated var panicWipeID: String { "BlossomMediaService" }
    nonisolated var panicWipePhase: PanicWipePhase { .caches }
    func wipeForPanic() { _ = resetForPanic() }
    func wipeForPanicVerified() -> Bool { resetForPanic() }
}

extension ImageDownsampler.DownsampledCache: PanicWipeable {
    nonisolated var panicWipeID: String { "ImageDownsampler" }
    nonisolated var panicWipePhase: PanicWipePhase { .caches }
    @MainActor func wipeForPanic() {
        if self === ImageDownsampler.shared {
            ImageDownsampler.resetForPanic()
        } else {
            reset()
        }
    }
}

extension WaveformCache: PanicWipeable {
    nonisolated var panicWipeID: String { "WaveformCache" }
    nonisolated var panicWipePhase: PanicWipePhase { .caches }
    @MainActor func wipeForPanic() { resetForPanic() }
}

extension NostrPeerInteropStore: PanicWipeable {
    nonisolated var panicWipeID: String { "NostrPeerInteropStore" }
    nonisolated var panicWipePhase: PanicWipePhase { .caches }
    @MainActor func wipeForPanic() { resetForPanic() }
}

extension LocalWebOfTrustService: PanicWipeable {
    nonisolated var panicWipeID: String { "LocalWebOfTrustService" }
    nonisolated var panicWipePhase: PanicWipePhase { .caches }
    func wipeForPanic() { resetForPanic() }
}

extension CashuMintClient: PanicWipeable {
    nonisolated var panicWipeID: String { "CashuMintClient" }
    nonisolated var panicWipePhase: PanicWipePhase { .caches }
    @MainActor func wipeForPanic() { resetForPanic() }
}

extension GeohashChatActivityTracker: PanicWipeable {
    nonisolated var panicWipeID: String { "GeohashChatActivityTracker" }
    nonisolated var panicWipePhase: PanicWipePhase { .caches }
    func wipeForPanic() { clear() }
}

extension LocationNotesPool: PanicWipeable {
    nonisolated var panicWipeID: String { "LocationNotesPool" }
    nonisolated var panicWipePhase: PanicWipePhase { .caches }
    func wipeForPanic() { resetForPanic() }
}

extension FavoritesPersistenceService: PanicWipeable {
    nonisolated var panicWipeID: String { "FavoritesPersistenceService" }
    nonisolated var panicWipePhase: PanicWipePhase { .persistentStores }
    func wipeForPanic() { clearAllFavorites() }
}

extension CourierStore: PanicWipeable {
    nonisolated var panicWipeID: String { "CourierStore" }
    nonisolated var panicWipePhase: PanicWipePhase { .persistentStores }
    @MainActor func wipeForPanic() { _ = wipe() }
    @MainActor func wipeForPanicVerified() -> Bool { wipe() }
}

extension BridgeCourierService: PanicWipeable {
    nonisolated var panicWipeID: String { "BridgeCourierService" }
    nonisolated var panicWipePhase: PanicWipePhase { .persistentStores }
    func wipeForPanic() { wipe() }
}

extension NostrFollowsStore: PanicWipeable {
    nonisolated var panicWipeID: String { "NostrFollowsStore" }
    nonisolated var panicWipePhase: PanicWipePhase { .persistentStores }
    func wipeForPanic() { resetForPanic() }
}

extension NostrProfileStore: PanicWipeable {
    nonisolated var panicWipeID: String { "NostrProfileStore" }
    nonisolated var panicWipePhase: PanicWipePhase { .persistentStores }
    func wipeForPanic() { resetForPanic() }
}

extension CashuWalletStore: PanicWipeable {
    nonisolated var panicWipeID: String { "CashuWalletStore" }
    nonisolated var panicWipePhase: PanicWipePhase { .persistentStores }
    func wipeForPanic() { wipe() }
}

extension CrewRadarStore: PanicWipeable {
    nonisolated var panicWipeID: String { "CrewRadarStore" }
    nonisolated var panicWipePhase: PanicWipePhase { .persistentStores }
    func wipeForPanic() { wipe() }
}

extension PrekeyBundleStore: PanicWipeable {
    nonisolated var panicWipeID: String { "PrekeyBundleStore" }
    nonisolated var panicWipePhase: PanicWipePhase { .persistentStores }
    @MainActor func wipeForPanic() { _ = wipe() }
    @MainActor func wipeForPanicVerified() -> Bool { wipe() }
}

extension BoardStore: PanicWipeable {
    nonisolated var panicWipeID: String { "BoardStore" }
    nonisolated var panicWipePhase: PanicWipePhase { .persistentStores }
    @MainActor func wipeForPanic() { _ = wipe() }
    @MainActor func wipeForPanicVerified() -> Bool { wipe() }
}

extension GeoRelayDirectory: PanicWipeable {
    nonisolated var panicWipeID: String { "GeoRelayDirectory" }
    nonisolated var panicWipePhase: PanicWipePhase { .persistentStores }
    func wipeForPanic() { resetForPanic() }
}

extension TransferProgressManager: PanicWipeable {
    nonisolated var panicWipeID: String { "TransferProgressManager" }
    nonisolated var panicWipePhase: PanicWipePhase { .runtimeState }
    @MainActor func wipeForPanic() { resetForPanic() }
}

extension VoiceNotePlaybackCoordinator: PanicWipeable {
    nonisolated var panicWipeID: String { "VoiceNotePlaybackCoordinator" }
    nonisolated var panicWipePhase: PanicWipePhase { .runtimeState }
    func wipeForPanic() { stopAllForPanic() }
}

extension BridgeService: PanicWipeable {
    nonisolated var panicWipeID: String { "BridgeService" }
    nonisolated var panicWipePhase: PanicWipePhase { .runtimeState }
    func wipeForPanic() { resetForPanic() }
}

extension GatewayService: PanicWipeable {
    nonisolated var panicWipeID: String { "GatewayService" }
    nonisolated var panicWipePhase: PanicWipePhase { .runtimeState }
    func wipeForPanic() { resetForPanic() }
}

extension HomeFeedManager: PanicWipeable {
    nonisolated var panicWipeID: String { "HomeFeedManager" }
    nonisolated var panicWipePhase: PanicWipePhase { .runtimeState }
    func wipeForPanic() { resetForPanic() }
}

extension TriBandRadioCoordinator: PanicWipeable {
    nonisolated var panicWipeID: String { "TriBandRadioCoordinator" }
    nonisolated var panicWipePhase: PanicWipePhase { .runtimeState }
    func wipeForPanic() { resetForPanic() }
}

extension DeviceLinkingService: PanicWipeable {
    nonisolated var panicWipeID: String { "DeviceLinkingService" }
    nonisolated var panicWipePhase: PanicWipePhase { .runtimeState }
    func wipeForPanic() { resetForPanic() }
}

extension PushWakeupService: PanicWipeable {
    nonisolated var panicWipeID: String { "PushWakeupService" }
    nonisolated var panicWipePhase: PanicWipePhase { .runtimeState }
    func wipeForPanic() { wipeLocalStateForPanic() }
}

extension VerificationService: PanicWipeable {
    nonisolated var panicWipeID: String { "VerificationService" }
    nonisolated var panicWipePhase: PanicWipePhase { .runtimeState }
    @MainActor func wipeForPanic() { resetForPanic() }
}

extension DMRelayListResolver: PanicWipeable {
    nonisolated var panicWipeID: String { "DMRelayListResolver" }
    nonisolated var panicWipePhase: PanicWipePhase { .runtimeState }
    func wipeForPanic() { resetForPanic() }
}

extension NostrIdentityBridge: PanicWipeable {
    nonisolated var panicWipeID: String { "NostrIdentityBridge" }
    nonisolated var panicWipePhase: PanicWipePhase { .runtimeState }
    @MainActor func wipeForPanic() { clearAllAssociations() }
}
