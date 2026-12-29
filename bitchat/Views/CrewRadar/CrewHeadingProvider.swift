//
// CrewHeadingProvider.swift
// bitchat
//
// Where the phone points, for a radar that turns with it. Read only while the
// radar is on screen, and used on this device only.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

@preconcurrency import CoreLocation
import Foundation
import Observation

@Observable
@MainActor
final class CrewHeadingProvider: NSObject {
    /// Degrees clockwise from north, calmed. `nil` without a compass, or until
    /// its first reading.
    private(set) var heading: Double?

    @ObservationIgnored private var smoothed: Double?

    /// Takes one reading. Tiny changes stay unseen, so a phone at rest does not
    /// redraw the radar.
    func take(_ reading: Double) {
        let next = CrewHeading.smooth(previous: smoothed, reading: reading)
        smoothed = next
        if let heading, abs(CrewHeading.shortestTurn(from: heading, to: next)) < CrewHeading.minimumChange {
            return
        }
        heading = next
    }

    #if os(iOS)
    @ObservationIgnored private var manager: CLLocationManager?

    func start() {
        guard !TestEnvironment.isRunningTests, manager == nil, CLLocationManager.headingAvailable() else { return }
        // Readings count from the top of the phone. The app is portrait only.
        let manager = CLLocationManager()
        manager.delegate = self
        manager.headingFilter = 1
        self.manager = manager
        manager.startUpdatingHeading()
    }

    func stop() {
        manager?.stopUpdatingHeading()
        manager = nil
        heading = nil
        smoothed = nil
    }
    #else
    func start() {}
    func stop() {}
    #endif
}

#if os(iOS)
extension CrewHeadingProvider: CLLocationManagerDelegate {
    nonisolated func locationManager(_: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        guard newHeading.headingAccuracy >= 0 else { return }
        // True north needs a position. Magnetic north is close enough until then.
        let reading = newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading
        Task { @MainActor [weak self] in
            guard let self, self.manager != nil else { return }
            self.take(reading)
        }
    }
}
#endif
