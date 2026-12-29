import BitLogger
import Foundation
import Observation
import Synchronization

#if os(iOS) || os(macOS)
@preconcurrency import CoreLocation

protocol LocationStateManaging: AnyObject {
    var delegate: CLLocationManagerDelegate? { get set }
    var desiredAccuracy: CLLocationAccuracy { get set }
    var distanceFilter: CLLocationDistance { get set }
    var authorizationStatus: CLAuthorizationStatus { get }
    func requestWhenInUseAuthorization()
    func requestLocation()
    func startUpdatingLocation()
    func stopUpdatingLocation()
    /// Whether iOS gives the exact position or only an area of some kilometers.
    var accuracyAuthorization: CLAccuracyAuthorization { get }
    /// Keeps updates coming while the app is in the background.
    func setBackgroundUpdatesEnabled(_ enabled: Bool)
}

extension LocationStateManaging {
    var accuracyAuthorization: CLAccuracyAuthorization { .fullAccuracy }
    func setBackgroundUpdatesEnabled(_: Bool) {}
}

protocol LocationStateGeocoding: AnyObject {
    func cancelGeocode()
    func reverseGeocodeLocation(
        _ location: CLLocation,
        completionHandler: @escaping @Sendable ([CLPlacemark]?, Error?) -> Void
    )
}

extension CLLocationManager: LocationStateManaging {
    func setBackgroundUpdatesEnabled(_ enabled: Bool) {
        #if os(iOS)
        // Works with When In Use access: iOS shows the location indicator for
        // as long as updates that started in the foreground keep running.
        guard allowsBackgroundLocationUpdates != enabled else { return }
        allowsBackgroundLocationUpdates = enabled
        pausesLocationUpdatesAutomatically = !enabled
        showsBackgroundLocationIndicator = enabled
        #endif
    }
}

private final class CLGeocoderAdapter: LocationStateGeocoding {
    private let base = CLGeocoder()
    func cancelGeocode() { base.cancelGeocode() }
    func reverseGeocodeLocation(
        _ location: CLLocation,
        completionHandler: @escaping @Sendable ([CLPlacemark]?, Error?) -> Void
    ) {
        base.reverseGeocodeLocation(location, completionHandler: completionHandler)
    }
}

/// Gets single fixes from a location manager of its own. `requestLocation()` does
/// nothing on one that already sends updates.
@MainActor
private final class CrewFixRequester: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private let onFix: @MainActor ([CLLocation]) -> Void
    private var isPending = false

    init(onFix: @escaping @MainActor ([CLLocation]) -> Void) {
        self.onFix = onFix
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
    }

    func request() {
        guard !isPending else { return }
        isPending = true
        manager.requestLocation()
    }

    // Created on the main thread, so CoreLocation calls back there.
    nonisolated func locationManager(_: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        MainActor.assumeIsolated {
            isPending = false
            onFix(locations)
        }
    }

    nonisolated func locationManager(_: CLLocationManager, didFailWithError _: Error) {
        MainActor.assumeIsolated { isPending = false }
    }
}

/// Unified manager for location-based channel state including:
/// - CoreLocation permissions and one-shot location retrieval
/// - Geohash channel computation from coordinates
/// - Channel selection and teleport state
/// - Bookmark persistence and friendly name resolution
///
/// Consolidates LocationChannelManager + GeohashBookmarksStore into a single source of truth.
@Observable
@MainActor
final class LocationStateManager: NSObject, CLLocationManagerDelegate {
    static let shared = LocationStateManager()

    // MARK: - Permission State

    enum PermissionState: Equatable, Sendable {
        case notDetermined
        case denied
        case restricted
        case authorized
    }

    /// Who reads our position for the crew radar.
    enum CrewTracker: String, CaseIterable, Sendable {
        /// A live share, which goes on in the background.
        case share = "crewShare"
        /// The open radar, which centers on us. Never sent, foreground only.
        case radar = "crewRadar"
    }

    // MARK: - Private Properties (CoreLocation)

    @ObservationIgnored private let cl: LocationStateManaging
    @ObservationIgnored private let geocoder: LocationStateGeocoding
    /// Dedicated geocoder for bookmark names so live GPS reverse-geocoding
    /// (`geocoder.cancelGeocode()`) never cancels in-flight bookmark lookups.
    @ObservationIgnored private let bookmarkGeocoder: LocationStateGeocoding
    /// Active owner tokens holding `beginLiveRefresh(owner:)` leases so
    /// repeated calls from the same owner (e.g., Crew Radar "Update Pin")
    /// remain idempotent while independent surfaces (`PlacesTabView`,
    /// `CrewRadarSheetView`) cannot stop each other's GPS.
    @ObservationIgnored private var liveRefreshOwners: Set<String> = []
    /// The part of `liveRefreshOwners` that reads our position for the crew
    /// radar. While one is active, fixes keep coming on a phone that lies still.
    @ObservationIgnored private var crewTrackers: Set<CrewTracker> = []
    @ObservationIgnored private lazy var crewFixRequester = CrewFixRequester { [weak self] in
        self?.handleCrewFix($0)
    }
    @ObservationIgnored lazy var requestCrewFix: @MainActor () -> Void = { [weak self] in
        guard !TestEnvironment.isRunningTests else { return }
        self?.crewFixRequester.request()
    }
    /// A surface asked for one fix, for the geohash channels.
    @ObservationIgnored private var isOneShotPending = false
    /// The crew radar asked for location access, and nothing else has since.
    @ObservationIgnored private var isAccessForCrew = false
    /// Tracking for the crew ended, and nothing asked for our location since. A
    /// fix that still comes was meant for the crew.
    @ObservationIgnored private var dropsLateCrewFix = false
    /// The last fix the geohash channels were computed from.
    @ObservationIgnored private var lastChannelFix: CLLocation?

    // MARK: - Persistence Keys

    @ObservationIgnored private let selectedChannelKey = "locationChannel.selected"
    @ObservationIgnored private let teleportedStoreKey = "locationChannel.teleportedSet"
    @ObservationIgnored private let bookmarksKey = "locationChannel.bookmarks"
    @ObservationIgnored private let bookmarkNamesKey = "locationChannel.bookmarkNames"
    @ObservationIgnored private let bookmarkNamesSchemaVersionKey = "locationChannel.bookmarkNamesSchemaVersion"
    @ObservationIgnored private let bookmarkNamesCurrentSchemaVersion = 1

    // MARK: - Observable State (Channel)

    private(set) var permissionState: PermissionState = .notDetermined
    private(set) var locationLookupFailed: Bool = false
    /// Coordinate, accuracy, and fix timestamp published ONLY while we share our
    /// location with a crew, or while the crew radar is open. The open radar uses
    /// them on this device only; just a share sends them. Always nil by default and
    /// cleared on stop, revocation, Stealth Mode, or panic wipe.
    nonisolated static let maxCrewFixAgeSeconds: TimeInterval = 120
    private(set) var latestCrewCoordinate: CLLocationCoordinate2D?
    private(set) var latestCrewAccuracyMeters: Double?
    private(set) var latestCrewFixTimestamp: Date?

    /// Whether a live share currently captures coordinates, which may be sent.
    var isCrewCoordinateCaptureEnabled: Bool {
        crewCoordinateCaptureEnabled
    }

    private var keepsCrewCoordinate: Bool {
        crewCoordinateCaptureEnabled || crewTrackers.contains(.radar)
    }

    /// iOS only gives an area of some kilometers, which is no use on a radar.
    /// The crew then gets no location at all.
    private(set) var isPreciseLocationDenied = false

    func setCrewCoordinateCaptureEnabled(_ enabled: Bool) {
        let allowCapture = enabled && PrivacyModeSettings.currentMode(in: storage) != .stealth
        let wasEnabled = crewCoordinateCaptureEnabled
        crewCoordinateCaptureEnabled = allowCapture
        if !allowCapture || !wasEnabled {
            delegateFenceLock.withLock { $0.crewCaptureGeneration &+= 1 }
        }
        if !keepsCrewCoordinate {
            clearCrewCoordinate()
        }
    }

    private func clearCrewCoordinate() {
        latestCrewCoordinate = nil
        latestCrewAccuracyMeters = nil
        latestCrewFixTimestamp = nil
    }

    /// Reads our position until `endCrewTracking`. Does nothing when `tracker`
    /// already runs, the exact location is not allowed, or in Stealth Mode.
    func beginCrewTracking(_ tracker: CrewTracker) {
        guard permissionState == .authorized,
              !isPreciseLocationDenied,
              PrivacyModeSettings.currentMode(in: storage) != .stealth,
              !crewTrackers.contains(tracker) else { return }
        crewTrackers.insert(tracker)
        liveRefreshOwners.insert(tracker.rawValue)
        // A new configuration and a stop before the start: CoreLocation then
        // sends a first fix right away.
        configureLiveUpdates()
        cl.stopUpdatingLocation()
        cl.startUpdatingLocation()
    }

    func endCrewTracking(_ tracker: CrewTracker) {
        guard crewTrackers.remove(tracker) != nil else { return }
        if crewTrackers.isEmpty { dropsLateCrewFix = true }
        if !keepsCrewCoordinate {
            delegateFenceLock.withLock { $0.crewCaptureGeneration &+= 1 }
            clearCrewCoordinate()
        }
        endLiveRefresh(owner: tracker.rawValue)
    }

    /// Asks for one new fix while tracking runs, as a phone at rest can stop
    /// getting them. The running updates stay untouched: once stopped, iOS might
    /// not let them start again in the background.
    func renewCrewFix() {
        guard !crewTrackers.isEmpty else { return }
        requestCrewFix()
    }

    func isCrewTracking(_ tracker: CrewTracker) -> Bool {
        crewTrackers.contains(tracker)
    }

    private func configureLiveUpdates() {
        cl.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        // With a distance filter a phone at rest gets no fixes, so its pin
        // would expire for the crew although it still shares.
        cl.distanceFilter = crewTrackers.isEmpty
            ? TransportConfig.locationDistanceFilterLiveMeters
            : kCLDistanceFilterNone
        cl.setBackgroundUpdatesEnabled(crewTrackers.contains(.share))
    }

    /// Returns the latest Crew GPS coordinate only when its fix timestamp is within
    /// `maxAge`, preventing stale coordinates from being re-broadcast as fresh.
    func freshCrewCoordinate(
        maxAge: TimeInterval = maxCrewFixAgeSeconds,
        now: Date = Date()
    ) -> (coordinate: CLLocationCoordinate2D, accuracyMeters: Double)? {
        guard keepsCrewCoordinate,
              !isPreciseLocationDenied,
              PrivacyModeSettings.currentMode(in: storage) != .stealth,
              let coord = latestCrewCoordinate,
              let fixTime = latestCrewFixTimestamp,
              now.timeIntervalSince(fixTime) <= maxAge else {
            return nil
        }
        return (coord, latestCrewAccuracyMeters ?? 15)
    }
    private(set) var availableChannels: [GeohashChannel] = []
    private(set) var selectedChannel: ChannelID = .mesh
    var teleported: Bool = false
    private(set) var locationNames: [GeohashChannelLevel: String] = [:]

    // MARK: - Observable State (Bookmarks)

    private(set) var bookmarks: [String] = []
    private(set) var bookmarkNames: [String: String] = [:]

    // MARK: - Private State

    @ObservationIgnored private var teleportedSet: Set<String> = []
    @ObservationIgnored private var bookmarkMembership: Set<String> = []
    @ObservationIgnored private var resolvingNames: Set<String> = []
    /// Geohashes whose resolved names were populated in-memory for an active,
    /// unbookmarked remote destination (teleport/invite) and must not be
    /// persisted to `bookmarkNamesKey` unless explicitly bookmarked.
    @ObservationIgnored private var transientDestinationGeohashes: Set<String> = []
    /// Tracks the latest channel requested via `select(_:)` synchronously so
    /// fast geocoder completions before the main-actor selection Task finishes
    /// still recognize the active destination.
    @ObservationIgnored private var pendingSelectedChannel: ChannelID?
    @ObservationIgnored private var bookmarkGeocodeQueue: [(geohash: String, generation: UInt64)] = []
    @ObservationIgnored private var isBookmarkGeocodeRunning = false
    @ObservationIgnored private let storage: UserDefaults

    /// Monotonic counters fencing async fix, reverse-geocode, and Crew capture
    /// commits across permission revocations, sharing stops, panic wipes, and
    /// overlapping lookups. `delegateFenceLock` allows `nonisolated`
    /// `CLLocationManagerDelegate` trampolines to capture the current epochs
    /// synchronously before hopping onto the main actor.
    private struct DelegateFence: Sendable {
        var authorizationEpoch: UInt64 = 0
        var crewCaptureGeneration: UInt64 = 0
    }

    private struct LocationFixSnapshot: Sendable {
        let latitude: Double
        let longitude: Double
        let altitude: Double
        let horizontalAccuracy: Double
        let verticalAccuracy: Double
        let timestamp: Date

        init(location: CLLocation) {
            self.latitude = location.coordinate.latitude
            self.longitude = location.coordinate.longitude
            self.altitude = location.altitude
            self.horizontalAccuracy = location.horizontalAccuracy
            self.verticalAccuracy = location.verticalAccuracy
            self.timestamp = location.timestamp
        }

        func makeLocation() -> CLLocation {
            CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
                altitude: altitude,
                horizontalAccuracy: horizontalAccuracy,
                verticalAccuracy: verticalAccuracy,
                timestamp: timestamp
            )
        }
    }

    private struct CoordinatePoint: Sendable {
        let latitude: Double
        let longitude: Double
    }

    @ObservationIgnored private let delegateFenceLock = Mutex(DelegateFence())
    @ObservationIgnored private var geocodeGeneration: UInt64 = 0
    @ObservationIgnored private var panicGeneration: UInt64 = 0
    private var crewCoordinateCaptureEnabled = false

    private var currentAuthorizationEpoch: UInt64 {
        delegateFenceLock.withLock { $0.authorizationEpoch }
    }

    // MARK: - Initialization

    private override init() {
        self.storage = .standard
        self.cl = CLLocationManager()
        self.geocoder = CLGeocoderAdapter()
        self.bookmarkGeocoder = CLGeocoderAdapter()
        super.init()

        // Skip CoreLocation setup in test environments
        guard !TestEnvironment.isRunningTests else {
            loadPersistedState()
            return
        }

        cl.delegate = self
        cl.desiredAccuracy = kCLLocationAccuracyHundredMeters
        cl.distanceFilter = TransportConfig.locationDistanceFilterMeters

        loadPersistedState()
        initializePermissionState()
    }

    /// Internal initializer for testing with custom storage
    init(storage: UserDefaults) {
        self.storage = storage
        self.cl = CLLocationManager()
        self.geocoder = CLGeocoderAdapter()
        self.bookmarkGeocoder = CLGeocoderAdapter()
        super.init()
        loadPersistedState()
    }

    internal init(
        storage: UserDefaults,
        locationManager: LocationStateManaging,
        geocoder: LocationStateGeocoding,
        bookmarkGeocoder: LocationStateGeocoding? = nil,
        shouldInitializeCoreLocation: Bool
    ) {
        self.storage = storage
        self.cl = locationManager
        self.geocoder = geocoder
        self.bookmarkGeocoder = bookmarkGeocoder ?? geocoder
        super.init()
        loadPersistedState()
        guard shouldInitializeCoreLocation else { return }
        cl.delegate = self
        cl.desiredAccuracy = kCLLocationAccuracyHundredMeters
        cl.distanceFilter = TransportConfig.locationDistanceFilterMeters
        initializePermissionState()
    }

    private func loadPersistedState() {
        // Load selected channel
        if let data = storage.data(forKey: selectedChannelKey),
           let channel = try? JSONDecoder().decode(ChannelID.self, from: data) {
            selectedChannel = channel
        }

        // Load teleported set
        if let data = storage.data(forKey: teleportedStoreKey),
           let arr = try? JSONDecoder().decode([String].self, from: data) {
            teleportedSet = Set(arr)
        }

        // Load bookmarks
        if let data = storage.data(forKey: bookmarksKey),
           let arr = try? JSONDecoder().decode([String].self, from: data) {
            var seen = Set<String>()
            var list: [String] = []
            for raw in arr {
                let gh = Self.normalizeGeohash(raw)
                guard !gh.isEmpty, !seen.contains(gh) else { continue }
                seen.insert(gh)
                list.append(gh)
            }
            bookmarks = list
            bookmarkMembership = seen
        }

        // Load bookmark names
        if let data = storage.data(forKey: bookmarkNamesKey),
           let dict = try? JSONDecoder().decode([String: String].self, from: data) {
            bookmarkNames = dict
        }

        migrateBookmarkNamesIfNeeded()
    }

    /// Drops names cached before low-precision geohashes became country-first.
    /// Correctly resolved names written after this migration must survive
    /// subsequent launches, so the migration is explicitly versioned.
    private func migrateBookmarkNamesIfNeeded() {
        guard storage.integer(forKey: bookmarkNamesSchemaVersionKey) < bookmarkNamesCurrentSchemaVersion else {
            return
        }

        let retainedNames = bookmarkNames.filter {
            Self.normalizeGeohash($0.key).count > 2
        }
        if retainedNames.count != bookmarkNames.count {
            bookmarkNames = retainedNames
            persistBookmarkNames()
        }
        storage.set(bookmarkNamesCurrentSchemaVersion, forKey: bookmarkNamesSchemaVersionKey)
    }

    private func initializePermissionState() {
        let state = updatePermissionState(from: cl.authorizationStatus)

        // Fall back to persisted teleport state if no location authorization
        if state != .authorized, case .location(let ch) = selectedChannel {
            teleported = teleportedSet.contains(ch.geohash)
        }
    }

    // MARK: - Public API (Permissions & Location)

    /// Asks for location access for the crew radar only: granting it must not
    /// start geohash work or send our position to the geocoder.
    func requestCrewAccess() {
        isAccessForCrew = true
        let status = cl.authorizationStatus
        if status == .notDetermined {
            cl.requestWhenInUseAuthorization()
        } else {
            updatePermissionState(from: status)
        }
    }

    func enableLocationChannels() {
        isAccessForCrew = false
        let status = cl.authorizationStatus
        if status == .notDetermined {
            cl.requestWhenInUseAuthorization()
            return
        }
        let newState = updatePermissionState(from: status)
        if newState == .authorized {
            requestOneShotLocation()
        }
    }

    func refreshChannels() {
        if permissionState == .authorized {
            requestOneShotLocation()
        }
    }

    func beginLiveRefresh(owner: String = "default") {
        guard permissionState == .authorized else { return }
        let wasEmpty = liveRefreshOwners.isEmpty
        liveRefreshOwners.insert(owner)
        if wasEmpty {
            configureLiveUpdates()
            cl.startUpdatingLocation()
        } else {
            // requestLocation() does nothing while updates run, and the
            // distance filter holds back fixes on a still device. A stop
            // before the start makes CoreLocation send a new first fix, so
            // Crew Radar "Update Pin" does not wait for a 10 m move.
            cl.stopUpdatingLocation()
            cl.startUpdatingLocation()
        }
        requestOneShotLocation()
    }

    func endLiveRefresh(owner: String = "default", force: Bool = false) {
        if force {
            if !crewTrackers.isEmpty { dropsLateCrewFix = true }
            liveRefreshOwners.removeAll()
            crewTrackers.removeAll()
        } else {
            liveRefreshOwners.remove(owner)
            guard liveRefreshOwners.isEmpty else {
                configureLiveUpdates()
                return
            }
        }
        // This also cancels a pending request for one fix.
        cl.stopUpdatingLocation()
        isOneShotPending = false
        cl.setBackgroundUpdatesEnabled(false)
        cl.desiredAccuracy = kCLLocationAccuracyHundredMeters
        cl.distanceFilter = TransportConfig.locationDistanceFilterMeters
    }

    /// Stops every live refresh when the app goes to the background, except a
    /// live crew share: that one the user asked to go on.
    func endLiveRefreshForBackground() {
        guard crewTrackers.contains(.share) else {
            endLiveRefresh(force: true)
            if !keepsCrewCoordinate { clearCrewCoordinate() }
            return
        }
        crewTrackers = [.share]
        liveRefreshOwners = [CrewTracker.share.rawValue]
        configureLiveUpdates()
    }

    // MARK: - Public API (Channel Selection)

    func select(_ channel: ChannelID) {
        let generation = panicGeneration
        pendingSelectedChannel = channel
        Task { @MainActor in
            guard self.panicGeneration == generation else { return }
            self.selectedChannel = channel
            if self.pendingSelectedChannel == channel {
                self.pendingSelectedChannel = nil
            }
            self.pruneStaleTransientDestinationNames()
            if let data = try? JSONEncoder().encode(channel) {
                self.storage.set(data, forKey: self.selectedChannelKey)
            }

            switch channel {
            case .mesh:
                self.teleported = false
            case .location(let ch):
                let inRegional = self.availableChannels.contains { $0.geohash == ch.geohash }
                if inRegional {
                    self.teleported = false
                    if self.teleportedSet.contains(ch.geohash) {
                        self.teleportedSet.remove(ch.geohash)
                        self.persistTeleportedSet()
                    }
                } else {
                    self.teleported = self.teleportedSet.contains(ch.geohash)
                }
            }
        }
    }

    func markTeleported(for geohash: String, _ flag: Bool) {
        if flag {
            teleportedSet.insert(geohash)
        } else {
            teleportedSet.remove(geohash)
        }
        persistTeleportedSet()
        if case .location(let ch) = selectedChannel, ch.geohash == geohash {
            teleported = flag
        }
    }

    // MARK: - Public API (Bookmarks)

    func isBookmarked(_ geohash: String) -> Bool {
        bookmarkMembership.contains(Self.normalizeGeohash(geohash))
    }

    func toggleBookmark(_ geohash: String) {
        let gh = Self.normalizeGeohash(geohash)
        if bookmarkMembership.contains(gh) {
            removeBookmark(gh)
        } else {
            addBookmark(gh)
        }
    }

    func addBookmark(_ geohash: String) {
        let gh = Self.normalizeGeohash(geohash)
        guard !gh.isEmpty, !bookmarkMembership.contains(gh) else { return }
        bookmarks.insert(gh, at: 0)
        bookmarkMembership.insert(gh)
        persistBookmarks()
        if transientDestinationGeohashes.remove(gh) != nil, bookmarkNames[gh] != nil {
            persistBookmarkNames()
        }
        resolveBookmarkNameIfNeeded(for: gh)
    }

    func removeBookmark(_ geohash: String) {
        let gh = Self.normalizeGeohash(geohash)
        guard bookmarkMembership.contains(gh) else { return }
        if let idx = bookmarks.firstIndex(of: gh) {
            bookmarks.remove(at: idx)
        }
        bookmarkMembership.remove(gh)
        transientDestinationGeohashes.remove(gh)
        if bookmarkNames.removeValue(forKey: gh) != nil {
            persistBookmarkNames()
        }
        persistBookmarks()
    }

    // MARK: - CLLocationManagerDelegate

    private func requestOneShotLocation() {
        locationLookupFailed = false
        isAccessForCrew = false
        dropsLateCrewFix = false
        isOneShotPending = true
        cl.requestLocation()
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didChangeAuthorization status: CLAuthorizationStatus) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.handleAuthorizationChange(status)
            }
        } else {
            Task { @MainActor in
                self.handleAuthorizationChange(status)
            }
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.handleAuthorizationChange(status)
            }
        } else {
            Task { @MainActor in
                self.handleAuthorizationChange(status)
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.handleUpdatedLocations(locations)
            }
        } else {
            let capturedFence = delegateFenceLock.withLock { $0 }
            guard let snapshot = locations.last.map(LocationFixSnapshot.init) else { return }
            Task { @MainActor in
                self.handleUpdatedLocations([snapshot.makeLocation()], expectedFence: capturedFence)
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let description = error.localizedDescription
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.handleLocationError(description)
            }
        } else {
            Task { @MainActor in
                self.handleLocationError(description)
            }
        }
    }

    private func handleLocationError(_ description: String) {
        SecureLogger.error("LocationStateManager: location error: \(description)", category: .session)
        // The request is over. A later fix for the crew must not answer it.
        isOneShotPending = false
        if permissionState == .authorized && availableChannels.isEmpty {
            locationLookupFailed = true
        }
    }

    private func handleAuthorizationChange(_ status: CLAuthorizationStatus) {
        let newState = updatePermissionState(from: status)
        if newState == .authorized, !isLocationOnlyForCrew {
            requestOneShotLocation()
        }
    }

    /// Whether just the crew radar wants our location.
    private var isLocationOnlyForCrew: Bool {
        guard liveRefreshOwners.count == crewTrackers.count else { return false }
        return isAccessForCrew || crewCoordinateCaptureEnabled || !crewTrackers.isEmpty
    }

    /// A fix that only the crew radar asked for. It can come after tracking
    /// ended, and then nobody may use it.
    func handleCrewFix(_ locations: [CLLocation]) {
        guard isAuthorizedNow, permissionState == .authorized, !crewTrackers.isEmpty,
              let location = locations.last else { return }
        keepForCrew(location)
    }

    private func keepForCrew(_ location: CLLocation) {
        guard keepsCrewCoordinate,
              !isPreciseLocationDenied,
              PrivacyModeSettings.currentMode(in: storage) != .stealth else { return }
        latestCrewCoordinate = location.coordinate
        latestCrewAccuracyMeters = location.horizontalAccuracy > 0 ? location.horizontalAccuracy : 15
        latestCrewFixTimestamp = location.timestamp
    }

    private func handleUpdatedLocations(
        _ locations: [CLLocation],
        expectedFence: DelegateFence? = nil
    ) {
        // A fix CoreLocation queued before a revocation can still arrive
        // after it. It must not refill the channels the revocation cleared,
        // nor go out for geocoding.
        let currentFence = delegateFenceLock.withLock { $0 }
        if let expectedFence, currentFence.authorizationEpoch != expectedFence.authorizationEpoch {
            return
        }
        guard isAuthorizedNow, permissionState == .authorized, let loc = locations.last else { return }
        locationLookupFailed = false
        let crewFenceMatches = expectedFence.map {
            $0.crewCaptureGeneration == currentFence.crewCaptureGeneration
        } ?? true
        if crewFenceMatches { keepForCrew(loc) }
        guard feedsChannels(loc) else { return }
        isOneShotPending = false
        lastChannelFix = loc
        computeChannels(from: loc.coordinate)
        reverseGeocodeLocation(loc, authorizationEpoch: currentFence.authorizationEpoch)
    }

    /// The crew radar gets a fix every second, also in the background. Those are
    /// for the crew alone: they must not start geohash work or send our position
    /// to the geocoder, unless another surface reads the location as well.
    private func feedsChannels(_ location: CLLocation) -> Bool {
        if isOneShotPending { return true }
        guard !crewTrackers.isEmpty else { return !dropsLateCrewFix }
        guard liveRefreshOwners.count > crewTrackers.count else { return false }
        guard let lastChannelFix else { return true }
        return location.distance(from: lastChannelFix) >= TransportConfig.locationDistanceFilterLiveMeters
    }

    // MARK: - Private Helpers (Permission)

    private static func permissionState(for status: CLAuthorizationStatus) -> PermissionState {
        switch status {
        case .notDetermined: return .notDetermined
        case .restricted: return .restricted
        case .denied: return .denied
        case .authorizedAlways, .authorizedWhenInUse, .authorized: return .authorized
        @unknown default: return .restricted
        }
    }

    /// CoreLocation's current answer.
    private var isAuthorizedNow: Bool {
        Self.permissionState(for: cl.authorizationStatus) == .authorized
    }

    @discardableResult
    private func updatePermissionState(from status: CLAuthorizationStatus) -> PermissionState {
        let newState = Self.permissionState(for: status)
        // Do not rely on a mounted SwiftUI consumer to stop high-accuracy
        // updates. Authorization can change while the app is backgrounded.
        if newState != .authorized {
            delegateFenceLock.withLock { $0.authorizationEpoch &+= 1 }
            geocodeGeneration &+= 1
            endLiveRefresh(force: true)
            // Fail closed: the last fix says where this device was, and
            // presence, the bridge and the channel list all read it. Forget
            // it here rather than rely on every reader checking permission,
            // and before the new state publishes so no observer sees the
            // revocation beside stale cells. Bookmarks and teleports are
            // explicit choices and stay.
            if !availableChannels.isEmpty { availableChannels = [] }
            if !locationNames.isEmpty { locationNames = [:] }
            locationLookupFailed = false
            lastChannelFix = nil
            clearCrewCoordinate()
            // Do not cancel `geocoder` here: when tests inject a single shared
            // mock geocoder, bookmark name lookups do not depend on location
            // access. The epoch bump already drops any in-flight device lookup.
        }
        let isReduced = newState == .authorized && cl.accuracyAuthorization == .reducedAccuracy
        if isPreciseLocationDenied != isReduced { isPreciseLocationDenied = isReduced }
        if isReduced {
            // An area is no use to the crew, so stop reading it.
            CrewTracker.allCases.forEach(endCrewTracking)
            clearCrewCoordinate()
        }
        permissionState = newState
        return newState
    }

    // MARK: - Private Helpers (Channel Computation)

    private func computeChannels(from coord: CLLocationCoordinate2D) {
        let levels = GeohashChannelLevel.allCases
        var result: [GeohashChannel] = []
        for level in levels {
            let gh = Geohash.encode(latitude: coord.latitude, longitude: coord.longitude, precision: level.precision)
            result.append(GeohashChannel(level: level, geohash: gh))
        }
        availableChannels = result
        switch selectedChannel {
        case .mesh:
            teleported = false
        case .location(let ch):
            let inRegional = result.contains { $0.geohash == ch.geohash }
            if inRegional {
                teleported = false
                if teleportedSet.contains(ch.geohash) {
                    teleportedSet.remove(ch.geohash)
                    persistTeleportedSet()
                }
            } else {
                teleported = true
            }
        }
    }

    // MARK: - Private Helpers (Geocoding)

    private func reverseGeocodeLocation(_ location: CLLocation, authorizationEpoch: UInt64) {
        // Stealth Mode never sends device coordinates to Apple's clearnet
        // CLGeocoder service (which bypasses Tor by OS design).
        guard PrivacyModeSettings.currentMode(in: storage) != .stealth else {
            // Names from an earlier fix may describe another place, and they
            // show where the device was. Drop them, and stop a lookup that is
            // still out from before Stealth so it cannot land after this fix.
            geocodeGeneration &+= 1
            geocoder.cancelGeocode()
            if !locationNames.isEmpty { locationNames = [:] }
            return
        }
        let generation = panicGeneration
        geocodeGeneration &+= 1
        let expectedGeocodeGeneration = geocodeGeneration
        geocoder.cancelGeocode()
        geocoder.reverseGeocodeLocation(location) { [weak self] placemarks, _ in
            guard let self, let pm = placemarks?.first else { return }
            let names = Self.locationNamesByLevel(from: pm)
            Task { @MainActor in
                // Drop any lookup from before a revocation (even if access
                // was later re-granted), superseded by a newer fix, or
                // invalidated by a panic wipe or Stealth Mode.
                guard self.permissionState == .authorized,
                      PrivacyModeSettings.currentMode(in: self.storage) != .stealth,
                      self.currentAuthorizationEpoch == authorizationEpoch,
                      self.geocodeGeneration == expectedGeocodeGeneration,
                      self.panicGeneration == generation else { return }
                self.locationNames = names
            }
        }
    }

    private nonisolated static func locationNamesByLevel(from pm: CLPlacemark) -> [GeohashChannelLevel: String] {
        var dict: [GeohashChannelLevel: String] = [:]
        if let country = pm.country, !country.isEmpty {
            dict[.region] = country
        }
        if let admin = pm.administrativeArea, !admin.isEmpty {
            dict[.province] = admin
        } else if let subAdmin = pm.subAdministrativeArea, !subAdmin.isEmpty {
            dict[.province] = subAdmin
        }
        if let locality = pm.locality, !locality.isEmpty {
            dict[.city] = locality
        } else if let subAdmin = pm.subAdministrativeArea, !subAdmin.isEmpty {
            dict[.city] = subAdmin
        } else if let admin = pm.administrativeArea, !admin.isEmpty {
            dict[.city] = admin
        }
        if let subLocality = pm.subLocality, !subLocality.isEmpty {
            dict[.neighborhood] = subLocality
        } else if let locality = pm.locality, !locality.isEmpty {
            dict[.neighborhood] = locality
        }
        if let subLocality = pm.subLocality, !subLocality.isEmpty {
            dict[.block] = subLocality
        } else if let locality = pm.locality, !locality.isEmpty {
            dict[.block] = locality
        }
        if let name = pm.name, !name.isEmpty {
            dict[.building] = name
        } else if let thoroughfare = pm.thoroughfare, !thoroughfare.isEmpty {
            dict[.building] = thoroughfare
        }
        return dict
    }

    func resolveBookmarkNameIfNeeded(for geohash: String) {
        // Stealth Mode avoids clearnet Apple Maps reverse geocoding for
        // bookmarked coordinates as well.
        guard PrivacyModeSettings.currentMode(in: storage) != .stealth else { return }
        let gh = Self.normalizeGeohash(geohash)
        guard !gh.isEmpty, bookmarkNames[gh] == nil, !resolvingNames.contains(gh) else { return }
        resolvingNames.insert(gh)
        let generation = panicGeneration
        bookmarkGeocodeQueue.append((geohash: gh, generation: generation))
        drainNextBookmarkGeocodeIfIdle()
    }

    private func drainNextBookmarkGeocodeIfIdle() {
        guard !isBookmarkGeocodeRunning else { return }
        while !bookmarkGeocodeQueue.isEmpty {
            let next = bookmarkGeocodeQueue.removeFirst()
            guard panicGeneration == next.generation,
                  PrivacyModeSettings.currentMode(in: storage) != .stealth else {
                resolvingNames.remove(next.geohash)
                continue
            }
            guard bookmarkNames[next.geohash] == nil else {
                resolvingNames.remove(next.geohash)
                continue
            }
            isBookmarkGeocodeRunning = true
            startBookmarkGeocode(geohash: next.geohash, generation: next.generation)
            return
        }
    }

    private func startBookmarkGeocode(geohash gh: String, generation: UInt64) {
        if gh.count <= 2 {
            let b = Geohash.decodeBounds(gh)
            let pts: [CoordinatePoint] = [
                CoordinatePoint(latitude: (b.latMin + b.latMax) / 2, longitude: (b.lonMin + b.lonMax) / 2),
                CoordinatePoint(latitude: b.latMin, longitude: b.lonMin),
                CoordinatePoint(latitude: b.latMin, longitude: b.lonMax),
                CoordinatePoint(latitude: b.latMax, longitude: b.lonMin),
                CoordinatePoint(latitude: b.latMax, longitude: b.lonMax)
            ]
            resolveCompositeAdminName(geohash: gh, points: pts, generation: generation)
        } else {
            let center = Geohash.decodeCenter(gh)
            let loc = CLLocation(latitude: center.lat, longitude: center.lon)
            bookmarkGeocoder.reverseGeocodeLocation(loc) { [weak self] placemarks, _ in
                let resolvedName = placemarks?.first.flatMap { Self.nameForGeohashLength(gh.count, from: $0) }
                Task { @MainActor [weak self] in
                    self?.finishBookmarkGeocode(resolvedName, for: gh, generation: generation)
                }
            }
        }
    }

    private func finishBookmarkGeocode(_ name: String?, for geohash: String, generation: UInt64) {
        applyResolvedBookmarkName(name, for: geohash, generation: generation)
        isBookmarkGeocodeRunning = false
        drainNextBookmarkGeocodeIfIdle()
    }

    private func resolveCompositeAdminName(geohash gh: String, points: [CoordinatePoint], generation: UInt64) {
        resolveCompositeAdminNameStep(
            geohash: gh,
            points: points,
            index: 0,
            uniqueRegions: [],
            seenRegions: [],
            generation: generation
        )
    }

    private func resolveCompositeAdminNameStep(
        geohash gh: String,
        points: [CoordinatePoint],
        index: Int,
        uniqueRegions: [String],
        seenRegions: Set<String>,
        generation: UInt64
    ) {
        guard panicGeneration == generation,
              PrivacyModeSettings.currentMode(in: storage) != .stealth else {
            finishBookmarkGeocode(nil, for: gh, generation: generation)
            return
        }
        if index >= points.count {
            let finalName: String? = {
                if uniqueRegions.count >= 2 { return uniqueRegions[0] + " and " + uniqueRegions[1] }
                return uniqueRegions.first
            }()
            finishBookmarkGeocode(finalName, for: gh, generation: generation)
            return
        }
        let pt = points[index]
        let loc = CLLocation(latitude: pt.latitude, longitude: pt.longitude)
        bookmarkGeocoder.reverseGeocodeLocation(loc) { [weak self] placemarks, error in
            let isCanceled = (error as? CLError)?.code == .geocodeCanceled
            let regionName: String? = {
                guard let pm = placemarks?.first else { return nil }
                if let country = pm.country, !country.isEmpty {
                    return country
                }
                if let admin = pm.administrativeArea, !admin.isEmpty {
                    return admin
                }
                return nil
            }()
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.panicGeneration == generation,
                      PrivacyModeSettings.currentMode(in: self.storage) != .stealth,
                      !isCanceled else {
                    self.finishBookmarkGeocode(nil, for: gh, generation: generation)
                    return
                }
                var nextUnique = uniqueRegions
                var nextSeen = seenRegions
                if let regionName, nextSeen.insert(regionName).inserted {
                    nextUnique.append(regionName)
                }
                self.resolveCompositeAdminNameStep(
                    geohash: gh,
                    points: points,
                    index: index + 1,
                    uniqueRegions: nextUnique,
                    seenRegions: nextSeen,
                    generation: generation
                )
            }
        }
    }

    private nonisolated static func nameForGeohashLength(_ len: Int, from pm: CLPlacemark) -> String? {
        switch len {
        case 0...2:
            return pm.country ?? pm.administrativeArea
        case 3...4:
            return pm.administrativeArea ?? pm.subAdministrativeArea ?? pm.country
        case 5:
            return pm.locality ?? pm.subAdministrativeArea ?? pm.administrativeArea
        case 6...7:
            return pm.subLocality ?? pm.locality ?? pm.administrativeArea
        default:
            return pm.subLocality ?? pm.locality ?? pm.administrativeArea ?? pm.country
        }
    }

    // MARK: - Private Helpers (Persistence)

    private func persistTeleportedSet() {
        if let data = try? JSONEncoder().encode(Array(teleportedSet)) {
            storage.set(data, forKey: teleportedStoreKey)
        }
    }

    private func applyResolvedBookmarkName(_ name: String?, for geohash: String, generation: UInt64) {
        resolvingNames.remove(geohash)
        guard panicGeneration == generation,
              PrivacyModeSettings.currentMode(in: storage) != .stealth,
              let name, !name.isEmpty else { return }
        let isBookmarked = bookmarkMembership.contains(geohash)
        guard isBookmarked || isSelectedOrPendingLocationGeohash(geohash) else { return }
        bookmarkNames[geohash] = name
        if isBookmarked {
            transientDestinationGeohashes.remove(geohash)
            persistBookmarkNames()
        } else {
            transientDestinationGeohashes.insert(geohash)
        }
    }

    private func isSelectedOrPendingLocationGeohash(_ geohash: String) -> Bool {
        if case .location(let pending) = pendingSelectedChannel,
           Self.normalizeGeohash(pending.geohash) == geohash {
            return true
        }
        if case .location(let current) = selectedChannel,
           Self.normalizeGeohash(current.geohash) == geohash {
            return true
        }
        return false
    }

    private func pruneStaleTransientDestinationNames() {
        guard !transientDestinationGeohashes.isEmpty else { return }
        var removedAny = false
        for gh in Array(transientDestinationGeohashes) {
            if bookmarkMembership.contains(gh) {
                transientDestinationGeohashes.remove(gh)
            } else if !isSelectedOrPendingLocationGeohash(gh) {
                transientDestinationGeohashes.remove(gh)
                if bookmarkNames.removeValue(forKey: gh) != nil {
                    removedAny = true
                }
            }
        }
        if removedAny {
            persistBookmarkNames()
        }
    }

    private func persistBookmarks() {
        if let data = try? JSONEncoder().encode(bookmarks) {
            storage.set(data, forKey: bookmarksKey)
        }
    }

    private func persistBookmarkNames() {
        let persisted = bookmarkNames.filter { !transientDestinationGeohashes.contains($0.key) }
        if let data = try? JSONEncoder().encode(persisted) {
            storage.set(data, forKey: bookmarkNamesKey)
        }
    }

    /// Cancels in-flight clearnet Apple Maps reverse geocodes and clears live
    /// friendly place labels immediately when Stealth Mode activates.
    func handleStealthModeActivated() {
        geocodeGeneration &+= 1
        panicGeneration &+= 1
        geocoder.cancelGeocode()
        bookmarkGeocoder.cancelGeocode()
        CrewTracker.allCases.forEach(endCrewTracking)
        setCrewCoordinateCaptureEnabled(false)
        bookmarkGeocodeQueue.removeAll()
        isBookmarkGeocodeRunning = false
        resolvingNames.removeAll()
        locationNames = [:]
    }

    /// Removes all persisted location state and resets the in-memory view.
    /// Used by the panic wipe — selected channel, teleport set, live GPS fixes,
    /// and bookmarks (which reveal where the user has been) must not survive.
    func panicWipe() {
        delegateFenceLock.withLock { fence in
            fence.authorizationEpoch &+= 1
            fence.crewCaptureGeneration &+= 1
        }
        geocodeGeneration &+= 1
        panicGeneration &+= 1
        crewCoordinateCaptureEnabled = false
        endLiveRefresh(force: true)
        geocoder.cancelGeocode()
        bookmarkGeocoder.cancelGeocode()
        bookmarkGeocodeQueue.removeAll()
        isBookmarkGeocodeRunning = false
        storage.removeObject(forKey: selectedChannelKey)
        storage.removeObject(forKey: teleportedStoreKey)
        storage.removeObject(forKey: bookmarksKey)
        storage.removeObject(forKey: bookmarkNamesKey)
        teleportedSet.removeAll()
        bookmarkMembership.removeAll()
        resolvingNames.removeAll()
        transientDestinationGeohashes.removeAll()
        pendingSelectedChannel = nil
        availableChannels = []
        locationNames = [:]
        locationLookupFailed = false
        isOneShotPending = false
        lastChannelFix = nil
        clearCrewCoordinate()
        bookmarks = []
        bookmarkNames = [:]
        teleported = false
        selectedChannel = .mesh
    }

    private static let allowedGeohashCharacters = Set("0123456789bcdefghjkmnpqrstuvwxyz")

    private static func normalizeGeohash(_ s: String) -> String {
        return s
            .trimmed
            .lowercased()
            .replacingOccurrences(of: "#", with: "")
            .filter { allowedGeohashCharacters.contains($0) }
    }
}

// MARK: - Backward Compatibility Typealiases

typealias LocationChannelManager = LocationStateManager
typealias GeohashBookmarksStore = LocationStateManager
#endif
