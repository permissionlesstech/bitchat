//
// GeohashPresenceService.swift
// bitchat
//
// Manages the broadcasting of ephemeral presence heartbeats (Kind 20001)
// to geohash location channels.
//
// This is free and unencumbered software released into the public domain.
//

import Foundation
import Combine
import BitLogger
import Tor

protocol GeohashPresenceTimerProtocol: AnyObject {
    var isValid: Bool { get }
    func invalidate()
}

private final class GeohashPresenceTimerAdapter: GeohashPresenceTimerProtocol {
    private let base: Timer

    init(base: Timer) {
        self.base = base
    }

    var isValid: Bool { base.isValid }

    func invalidate() {
        base.invalidate()
    }
}

/// Service that coordinates the broadcasting of presence heartbeats.
///
/// Behavior:
/// - Monitors location changes via LocationStateManager
/// - Broadcasts Kind 20001 events to low-precision geohash channels
/// - Uses randomized timing (40-80s loop) and decorrelated bursts
/// - Respects privacy by NOT broadcasting to Neighborhood/Block/Building levels
/// - Sends nothing while location access is not authorized, so revoking it
///   mid-session stops presence; the loop keeps running and resumes once
///   access returns
/// - Sends nothing in Stealth Mode, and resumes the same way in Everyday Mode
@MainActor
final class GeohashPresenceService {
    static let shared = GeohashPresenceService()

    private var subscriptions = Set<AnyCancellable>()
    private var heartbeatTimer: GeohashPresenceTimerProtocol?
    private var pendingLocationUpdateScheduled = false
    private var pendingBroadcastTasks: [UUID: Task<Void, Never>] = [:]
    private var heartbeatGeneration: UInt64 = 0
    private var started = false
    private let availableChannelsProvider: () -> [GeohashChannel]
    private let isLocationAuthorized: () -> Bool
    private let isStealthMode: () -> Bool
    private let locationChanges: AnyPublisher<[GeohashChannel], Never>
    private let torReadyPublisher: AnyPublisher<Void, Never>
    private let torIsReady: () -> Bool
    private let torIsForeground: () -> Bool
    private let deriveIdentity: (String) throws -> NostrIdentity
    private let relayLookup: (String, Int) -> [String]
    private let relaySender: (NostrEvent, [String]) -> Void
    private let sleeper: (UInt64) async -> Void
    private let scheduleTimer: (TimeInterval, @escaping @Sendable () -> Void) -> GeohashPresenceTimerProtocol
    
    // MARK: - Constants

    // Loop interval range in seconds
    private let loopMinInterval: TimeInterval
    private let loopMaxInterval: TimeInterval
    
    // Per-broadcast decorrelation delay range in seconds
    private let burstMinDelay: TimeInterval
    private let burstMaxDelay: TimeInterval
    private let clearIdentityCache: () -> Void

    // Privacy: Only broadcast to these levels
    private let allowedPrecisions: Set<Int> = [
        GeohashChannelLevel.region.precision,    // 2
        GeohashChannelLevel.province.precision,  // 4
        GeohashChannelLevel.city.precision       // 5
    ]

    private init() {
        let idBridge = NostrIdentityBridge.shared
        self.availableChannelsProvider = { LocationStateManager.shared.availableChannels }
        self.isLocationAuthorized = { LocationStateManager.shared.permissionState == .authorized }
        self.isStealthMode = { PrivacyModeSettings.currentMode() == .stealth }
        self.locationChanges = ObservationToken.publisher { LocationStateManager.shared.availableChannels }
        self.torReadyPublisher = Publishers.Merge(
            NotificationCenter.default.publisher(for: .TorDidBecomeReady).map { _ in () },
            ObservationToken.publisher { NetworkActivationService.shared.activationAllowed }
                .removeDuplicates()
                .filter { $0 }
                .map { _ in () }
        ).eraseToAnyPublisher()
        self.torIsReady = {
            guard NetworkActivationService.shared.activationAllowed else { return false }
            if NetworkActivationService.shared.userTorEnabled {
                return TorManager.shared.isReady
            }
            return true
        }
        self.torIsForeground = { TorManager.shared.isForeground() }
        self.deriveIdentity = { try idBridge.deriveIdentity(forGeohash: $0) }
        self.clearIdentityCache = { idBridge.clearInMemoryCaches() }
        self.relayLookup = { geohash, count in
            GeoRelayDirectory.shared.closestRelays(toGeohash: geohash, count: count)
        }
        self.relaySender = { event, relays in
            NostrRelayManager.shared.sendEvent(
                event,
                to: relays,
                queueIfDisconnected: false,
                requiresLocationAuthorization: true
            )
        }
        self.sleeper = { nanoseconds in
            try? await Task.sleep(nanoseconds: nanoseconds)
        }
        let loopMinInterval: TimeInterval = 40.0
        let loopMaxInterval: TimeInterval = 80.0
        self.scheduleTimer = { interval, action in
            let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { _ in
                action()
            }
            // Keep scheduled delay + tolerance within the documented [40s, 80s] range.
            let headroom = max(0.0, loopMaxInterval - interval)
            timer.tolerance = min(5.0, min(interval * 0.1, headroom))
            return GeohashPresenceTimerAdapter(base: timer)
        }
        self.loopMinInterval = loopMinInterval
        self.loopMaxInterval = loopMaxInterval
        self.burstMinDelay = 2.0
        self.burstMaxDelay = 5.0
        setupObservers()
    }

    internal init(
        availableChannelsProvider: @escaping () -> [GeohashChannel],
        isLocationAuthorized: @escaping () -> Bool,
        isStealthMode: @escaping () -> Bool,
        locationChanges: AnyPublisher<[GeohashChannel], Never>,
        torReadyPublisher: AnyPublisher<Void, Never>,
        torIsReady: @escaping () -> Bool,
        torIsForeground: @escaping () -> Bool,
        deriveIdentity: @escaping (String) throws -> NostrIdentity,
        clearIdentityCache: @escaping () -> Void = {},
        relayLookup: @escaping (String, Int) -> [String],
        relaySender: @escaping (NostrEvent, [String]) -> Void,
        sleeper: @escaping (UInt64) async -> Void = { nanoseconds in try? await Task.sleep(nanoseconds: nanoseconds) },
        scheduleTimer: @escaping (TimeInterval, @escaping @Sendable () -> Void) -> GeohashPresenceTimerProtocol = { interval, action in
            GeohashPresenceTimerAdapter(
                base: Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { _ in
                    action()
                }
            )
        },
        loopMinInterval: TimeInterval = 40.0,
        loopMaxInterval: TimeInterval = 80.0,
        burstMinDelay: TimeInterval = 2.0,
        burstMaxDelay: TimeInterval = 5.0
    ) {
        self.availableChannelsProvider = availableChannelsProvider
        self.isLocationAuthorized = isLocationAuthorized
        self.isStealthMode = isStealthMode
        self.locationChanges = locationChanges
        self.torReadyPublisher = torReadyPublisher
        self.torIsReady = torIsReady
        self.torIsForeground = torIsForeground
        self.deriveIdentity = deriveIdentity
        self.clearIdentityCache = clearIdentityCache
        self.relayLookup = relayLookup
        self.relaySender = relaySender
        self.sleeper = sleeper
        self.scheduleTimer = scheduleTimer
        self.loopMinInterval = loopMinInterval
        self.loopMaxInterval = loopMaxInterval
        self.burstMinDelay = burstMinDelay
        self.burstMaxDelay = burstMaxDelay
        setupObservers()
    }
    
    /// Start the service (safe to call multiple times)
    func start() {
        guard !started else { return }
        started = true
        heartbeatGeneration &+= 1
        SecureLogger.info("Presence: service starting...", category: .nostr)
        scheduleNextHeartbeat()
    }

    /// Stops the timer and every decorrelation task synchronously at the panic
    /// boundary. Generation checks also protect against custom sleepers that
    /// ignore task cancellation and return later.
    func stopForPanic() {
        started = false
        resetForIdentityChange()
    }

    /// Cancels in-flight decorrelated presence broadcasts signed by the
    /// previous seed, clears the derived identity cache, and re-arms the
    /// heartbeat loop when the service is running.
    func resetForIdentityChange() {
        heartbeatGeneration &+= 1
        pendingLocationUpdateScheduled = false
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        pendingBroadcastTasks.values.forEach { $0.cancel() }
        pendingBroadcastTasks.removeAll(keepingCapacity: false)
        clearIdentityCache()
        if started {
            scheduleNextHeartbeat()
        }
    }

    private func setupObservers() {
        // Monitor location channel changes
        locationChanges
            .dropFirst()
            .sink { [weak self] _ in
                self?.handleLocationChange()
            }
            .store(in: &subscriptions)

        // Monitor Tor readiness to kick off heartbeat if it was stalled
        torReadyPublisher
            .sink { [weak self] _ in
                self?.handleConnectivityChange()
            }
            .store(in: &subscriptions)
    }

    func handleLocationChange() {
        guard started else { return }
        // Coalesce bursty startup/GPS channel updates while a 5-second settle
        // timer is already armed so we don't churn timers or log 4x in 13ms.
        if pendingLocationUpdateScheduled, heartbeatTimer?.isValid == true {
            return
        }
        // When location changes, we trigger an immediate (but slightly delayed) heartbeat
        // to announce presence in the new zone, then reset the loop.
        SecureLogger.debug("Presence: location changed, scheduling update", category: .nostr)
        heartbeatTimer?.invalidate()
        pendingLocationUpdateScheduled = true
        
        // Small delay to allow location state to settle
        let generation = heartbeatGeneration
        heartbeatTimer = scheduleTimer(5.0) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      self.started,
                      self.heartbeatGeneration == generation else { return }
                self.pendingLocationUpdateScheduled = false
                self.performHeartbeat()
            }
        }
    }
    
    func handleConnectivityChange() {
        guard started else { return }
        SecureLogger.debug("Presence: connectivity changed, ensuring timer is active", category: .nostr)
        if heartbeatTimer == nil || heartbeatTimer?.isValid == false {
            scheduleNextHeartbeat()
        }
    }

    func scheduleNextHeartbeat() {
        guard started else { return }
        pendingLocationUpdateScheduled = false
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        let interval = TimeInterval.random(in: loopMinInterval...loopMaxInterval)
        let generation = heartbeatGeneration
        heartbeatTimer = scheduleTimer(interval) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      self.started,
                      self.heartbeatGeneration == generation else { return }
                self.performHeartbeat()
            }
        }
    }

    func performHeartbeat() {
        guard started else { return }
        let generation = heartbeatGeneration
        // Always schedule next loop first ensures continuity even if this one fails/skips
        defer {
            if started, heartbeatGeneration == generation {
                scheduleNextHeartbeat()
            }
        }

        // 1. Check preconditions
        guard torIsReady() else {
            SecureLogger.debug("Presence: skipping heartbeat (Tor not ready)", category: .nostr)
            return
        }
        
        // App must be active (or at least we shouldn't broadcast if in background, usually)
        if !torIsForeground() {
            return
        }

        // 2. Get channels. They say where the device was at its last fix,
        // so they are only announced while location is still authorized.
        // Like geohash sampling, this checks the permission itself instead
        // of trusting the channel list to have been cleared.
        guard isLocationAuthorized(), !isStealthMode() else { return }
        let channels = availableChannelsProvider()
        guard !channels.isEmpty else { return }

        // 3. Filter and broadcast
        // We use Task + sleep for decorrelation to allow the main runloop to proceed
        for channel in channels {
            // Check privacy restriction
            if !self.allowedPrecisions.contains(channel.geohash.count) {
                continue
            }
            
            // Launch independent task for each channel's delay
            let taskID = UUID()
            let sleeper = self.sleeper
            let delay = TimeInterval.random(
                in: burstMinDelay...burstMaxDelay
            )
            let nanoseconds = UInt64(delay * 1_000_000_000)
            let task = Task { @MainActor [weak self] in
                // Random delay for decorrelation
                await sleeper(nanoseconds)

                guard let self else { return }
                // Recheck the current conditions after the decorrelation delay.
                // Skip the broadcast if Stealth Mode is active, location access
                // is revoked, or the app or Tor is no longer available.
                guard !Task.isCancelled,
                      self.started,
                      self.heartbeatGeneration == generation,
                      self.isLocationAuthorized(),
                      !self.isStealthMode(),
                      self.torIsReady(),
                      self.torIsForeground() else {
                    self.pendingBroadcastTasks.removeValue(forKey: taskID)
                    return
                }
                self.pendingBroadcastTasks.removeValue(forKey: taskID)
                self.broadcastPresence(for: channel.geohash)
            }
            pendingBroadcastTasks[taskID] = task
        }
    }

    func broadcastPresence(for geohash: String) {
        do {
            guard let identity = try? deriveIdentity(geohash) else {
                return
            }
            
            let event = try NostrProtocol.createGeohashPresenceEvent(
                geohash: geohash,
                senderIdentity: identity
            )
            
            // Send via RelayManager
            let targetRelays = relayLookup(geohash, TransportConfig.nostrGeoRelayCount)
            
            if !targetRelays.isEmpty {
                relaySender(event, targetRelays)
                SecureLogger.debug("Presence: sent heartbeat for \(geohash) (pub=\(identity.publicKeyHex.prefix(6))...)", category: .nostr)
            }
        } catch {
            SecureLogger.error("Presence: failed to create event for \(geohash): \(error)", category: .nostr)
        }
    }
}
