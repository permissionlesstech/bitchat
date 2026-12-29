//
// CrewLocationSharer.swift
// bitchat
//
// Shares this device's live location with every crew it is switched on for: an
// encrypted pin every 10 seconds until the share ends. Runs with the app rather
// than with the radar sheet, so a share goes on when the sheet closes and, with
// iOS showing its location indicator, when the app is in the background.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import CoreLocation
import Foundation
import Observation

/// How sharing the live location goes.
enum CrewShareHealth: Equatable, Sendable {
    /// No crew gets our location.
    case idle
    /// Waiting for the first fix.
    case locating
    /// Pins go out.
    case live
    /// No recent fix, for example indoors.
    case noFix
    /// Location is not allowed for the app, or only as an area.
    case unavailable
    /// There is a fix, but no crew took the pin.
    case notSent
}

/// What became of one pin.
struct CrewPinDispatch: Equatable, Sendable {
    /// The pin was sealed and went out over the mesh.
    var isAccepted = false
    /// Relays were connected and got it as well.
    var sentOverRelays = false
}

@Observable
@MainActor
final class CrewLocationSharer {
    static let shared = CrewLocationSharer(radarStore: .shared, locationManager: .shared)

    /// The app-wide sharer for the app-wide stores, or one of its own for
    /// isolated ones. Two sharers on one store would send every pin twice.
    static func forServices(
        radarStore: CrewRadarStore,
        locationManager: LocationStateManager
    ) -> CrewLocationSharer {
        if radarStore === CrewRadarStore.shared, locationManager === LocationStateManager.shared {
            return shared
        }
        return CrewLocationSharer(radarStore: radarStore, locationManager: locationManager)
    }

    typealias Send = @MainActor (_ beacon: CrewLocationBeacon, _ groupID: Data, _ viaRelays: Bool) -> CrewPinDispatch

    /// How often a new pin goes out.
    nonisolated static let updateInterval: TimeInterval = 10
    /// How often a pin also goes to the relays, per group. Relays limit how much
    /// one key may publish, and every pin is one event for each member.
    nonisolated static let relayInterval: TimeInterval = 30
    /// A pin carries a fix at most this old.
    nonisolated static let maxFixAge: TimeInterval = 30
    /// How long to wait for the first fix before saying that there is none.
    nonisolated static let firstFixTimeout: TimeInterval = 30
    /// How long the crew shows a pin at most, so that it goes away soon after
    /// sharing stops.
    nonisolated static let pinTTLSeconds: TimeInterval = 120

    private(set) var health: CrewShareHealth = .idle

    @ObservationIgnored private let radarStore: CrewRadarStore
    @ObservationIgnored private let locationManager: LocationStateManager
    @ObservationIgnored private let batteryPercent: @MainActor () -> UInt8?
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var send: Send?
    @ObservationIgnored private var onChange: (@MainActor ([Data: CrewShare], CrewShareHealth) -> Void)?
    /// The shares that run, as of the last update.
    @ObservationIgnored private(set) var shares: [Data: CrewShare] = [:]
    @ObservationIgnored private var lastRelayAt: [Data: Date] = [:]
    @ObservationIgnored private var lastSentAt: Date?
    @ObservationIgnored private var locatingSince: Date?
    @ObservationIgnored private nonisolated(unsafe) var tickTask: Task<Void, Never>?
    @ObservationIgnored private var isObserving = false

    init(
        radarStore: CrewRadarStore,
        locationManager: LocationStateManager,
        batteryPercent: @escaping @MainActor () -> UInt8? = DeviceBattery.percent,
        now: @escaping () -> Date = Date.init
    ) {
        self.radarStore = radarStore
        self.locationManager = locationManager
        self.batteryPercent = batteryPercent
        self.now = now
    }

    deinit {
        tickTask?.cancel()
    }

    /// Whether pins go out, or will once there is a fix.
    var needsNetwork: Bool {
        let current = now()
        return health != .unavailable
            && radarStore.sharesByGroupID.values.contains { $0.isActive(at: current) }
    }

    /// Connects the sharer to the app. `send` puts a pin on the mesh and, when
    /// asked to, on the relays. `onChange` hears of every share that starts, ends
    /// or changes, and of how sharing goes.
    func start(
        send: @escaping Send,
        onChange: @escaping @MainActor ([Data: CrewShare], CrewShareHealth) -> Void
    ) {
        self.send = send
        self.onChange = onChange
        guard !isObserving else { return }
        isObserving = true
        observe()
    }

    /// Wakes for every share and every fix. A fix from CoreLocation also wakes
    /// the app in the background, where timers alone could be late.
    private func observe() {
        withObservationTracking {
            _ = radarStore.sharesByGroupID
            _ = locationManager.latestCrewFixTimestamp
            _ = locationManager.permissionState
            _ = locationManager.isPreciseLocationDenied
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
        update()
    }

    /// Sends the pins that are due and plans the next time to look.
    func update() {
        let current = now()
        // The store's own timer can be late.
        radarStore.endExpiredShares()
        let running = radarStore.sharesByGroupID
        if running != shares {
            // A new share gets its first pin at once.
            if running.contains(where: { shares[$0.key] == nil }) { lastSentAt = nil }
            shares = running
            onChange?(shares, health)
        }
        tickTask?.cancel()
        tickTask = nil

        guard !shares.isEmpty else {
            lastRelayAt.removeAll()
            lastSentAt = nil
            locatingSince = nil
            setHealth(.idle)
            locationManager.endCrewTracking(.share)
            return
        }
        lastRelayAt = lastRelayAt.filter { shares[$0.key] != nil }

        guard locationManager.permissionState == .authorized,
              !locationManager.isPreciseLocationDenied else {
            locatingSince = nil
            locationManager.endCrewTracking(.share)
            // Before the user answers the system's question nothing is wrong yet.
            setHealth(locationManager.permissionState == .notDetermined ? .locating : .unavailable)
            planNextUpdate(in: Self.updateInterval)
            return
        }
        locationManager.beginCrewTracking(.share)

        if let lastSentAt, let elapsed = Self.elapsed(since: lastSentAt, at: current),
           elapsed < Self.updateInterval - 0.5 {
            planNextUpdate(in: Self.updateInterval - elapsed)
            return
        }
        if locationManager.freshCrewCoordinate(maxAge: Self.updateInterval, now: current) == nil {
            locationManager.renewCrewFix()
        }
        guard let fix = locationManager.freshCrewCoordinate(maxAge: Self.maxFixAge, now: current) else {
            let since = locatingSince ?? current
            locatingSince = since
            let hasTimedOut = current.timeIntervalSince(since) >= Self.firstFixTimeout
            setHealth(hasTimedOut ? .noFix : .locating)
            planNextUpdate(in: Self.updateInterval)
            return
        }
        locatingSince = nil
        lastSentAt = current
        sendPins(at: fix.coordinate, accuracyMeters: fix.accuracyMeters, to: shares, at: current)
        planNextUpdate(in: Self.updateInterval)
    }

    private func sendPins(
        at coordinate: CLLocationCoordinate2D,
        accuracyMeters: Double,
        to shares: [Data: CrewShare],
        at current: Date
    ) {
        let battery = batteryPercent()
        var isAnyAccepted = false
        for (groupID, share) in shares {
            let isRelayDue = lastRelayAt[groupID]
                .flatMap { Self.elapsed(since: $0, at: current) }
                .map { $0 >= Self.relayInterval - 0.5 } ?? true
            let beacon = CrewLocationBeacon(
                coordinate: coordinate,
                accuracyMeters: accuracyMeters,
                batteryPercent: battery,
                ttlSeconds: Self.pinTTL(for: share, at: current)
            )
            guard let dispatch = send?(beacon, groupID, isRelayDue), dispatch.isAccepted else { continue }
            isAnyAccepted = true
            // Wait only after relays really got a pin: once they reconnect, the
            // next one goes to them right away.
            if isRelayDue, dispatch.sentOverRelays {
                lastRelayAt[groupID] = current
            }
        }
        setHealth(isAnyAccepted ? .live : .notSent)
    }

    /// The time since `date`, or `nil` when the clock was set back past it.
    private static func elapsed(since date: Date, at current: Date) -> TimeInterval? {
        let elapsed = current.timeIntervalSince(date)
        return elapsed >= 0 ? elapsed : nil
    }

    /// A pin does not outlive its share, though the crew keeps it for a minute
    /// at least.
    nonisolated static func pinTTL(for share: CrewShare, at date: Date) -> UInt16 {
        let remaining = share.endsAt.map { $0.timeIntervalSince(date).rounded(.up) } ?? pinTTLSeconds
        let clamped = min(pinTTLSeconds, max(TimeInterval(CrewLocationBeacon.minTTLSeconds), remaining))
        return UInt16(clamped)
    }

    private func setHealth(_ next: CrewShareHealth) {
        guard health != next else { return }
        health = next
        onChange?(shares, next)
    }

    private func planNextUpdate(in delay: TimeInterval) {
        guard isObserving else { return }
        tickTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(0.5, delay)))
            guard !Task.isCancelled else { return }
            self?.update()
        }
    }
}

extension CrewLocationBeacon {
    init(
        coordinate: CLLocationCoordinate2D,
        accuracyMeters: Double,
        batteryPercent: UInt8? = nil,
        ttlSeconds: UInt16
    ) {
        self.init(
            latitude: coordinate.latitude,
            longitude: coordinate.longitude,
            accuracyMeters: UInt16(min(65_535, max(1, accuracyMeters.rounded(.up)))),
            batteryPercent: batteryPercent,
            ttlSeconds: ttlSeconds
        )
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}
