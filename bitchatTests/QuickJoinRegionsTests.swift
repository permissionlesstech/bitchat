//
// QuickJoinRegionsTests.swift
// bitchatTests
//
// Unit tests for QuickJoinSuggestion timezone + locale selection,
// visibility deduplication, and local-region teleport behavior.
//

@preconcurrency import CoreLocation
import Foundation
import Testing
@testable import bitchat

struct QuickJoinRegionsTests {
    @Test("Multi-timezone countries resolve to their timezone's regional hub")
    func multiTimezoneCountriesRefineByTimeZone() throws {
        let cases: [(localeID: String, timeZoneID: String, expectedRegion: String, expectedGeohash: String)] = [
            // United States
            ("en_US", "America/New_York", "US", "dr"),
            ("en_US", "America/Los_Angeles", "US", "9q"),
            ("en_US", "US/Pacific", "US", "9q"),
            ("en_US", "America/Chicago", "US", "dp"),
            ("en_US", "America/Detroit", "US", "dp"),
            ("en_US", "America/Denver", "US", "9x"),
            ("en_US", "America/Phoenix", "US", "9t"),
            ("en_US", "America/Anchorage", "US", "bd"),
            ("en_US", "Pacific/Honolulu", "US", "87"),
            // Canada
            ("en_CA", "America/Toronto", "CA", "dp"),
            ("en_CA", "America/Vancouver", "CA", "c2"),
            ("en_CA", "America/Edmonton", "CA", "c3"),
            ("en_CA", "America/Winnipeg", "CA", "cb"),
            ("en_CA", "America/Montreal", "CA", "f2"),
            ("en_CA", "America/Halifax", "CA", "dx"),
            ("en_CA", "America/St_Johns", "CA", "fb"),
            // Australia
            ("en_AU", "Australia/Sydney", "AU", "r3"),
            ("en_AU", "Australia/Perth", "AU", "qd"),
            ("en_AU", "Australia/Melbourne", "AU", "r1"),
            ("en_AU", "Australia/Adelaide", "AU", "r1"),
            ("en_AU", "Australia/Brisbane", "AU", "r7"),
            ("en_AU", "Australia/Darwin", "AU", "qv"),
            ("en_AU", "Australia/Hobart", "AU", "r2"),
            // Brazil
            ("pt_BR", "America/Sao_Paulo", "BR", "6g"),
            ("pt_BR", "America/Manaus", "BR", "6x"),
            ("pt_BR", "America/Fortaleza", "BR", "7p"),
            ("pt_BR", "America/Rio_Branco", "BR", "6q"),
            // Russia
            ("ru_RU", "Europe/Moscow", "RU", "uc"),
            ("ru_RU", "Asia/Yekaterinburg", "RU", "v6"),
            ("ru_RU", "Asia/Novosibirsk", "RU", "vc"),
            ("ru_RU", "Asia/Vladivostok", "RU", "wz"),
            // Mexico
            ("es_MX", "America/Mexico_City", "MX", "9g"),
            ("es_MX", "America/Tijuana", "MX", "9m"),
            ("es_MX", "America/Cancun", "MX", "d5"),
            // Indonesia
            ("id_ID", "Asia/Jakarta", "ID", "qq"),
            ("id_ID", "Asia/Makassar", "ID", "qx"),
            ("id_ID", "Asia/Jayapura", "ID", "rp"),
            // China keeps nationwide Asia/Shanghai on default "wx" while refining Urumqi
            ("zh_CN", "Asia/Shanghai", "CN", "wx"),
            ("zh_CN", "Asia/Urumqi", "CN", "tz"),
            // Island/western timezone splits
            ("es_ES", "Europe/Madrid", "ES", "ez"),
            ("es_ES", "Atlantic/Canary", "ES", "es"),
            ("pt_PT", "Europe/Lisbon", "PT", "ey"),
            ("pt_PT", "Atlantic/Azores", "PT", "eq"),
            ("es_CL", "America/Santiago", "CL", "66"),
            ("es_CL", "Pacific/Easter", "CL", "3e"),
            ("es_EC", "America/Guayaquil", "EC", "6p"),
            ("es_EC", "Pacific/Galapagos", "EC", "3z"),
            ("kk_KZ", "Asia/Almaty", "KZ", "tx"),
            ("kk_KZ", "Asia/Aqtobe", "KZ", "v2")
        ]

        for entry in cases {
            let tz = try #require(TimeZone(identifier: entry.timeZoneID), "Missing timezone \(entry.timeZoneID)")
            let suggestion = QuickJoinSuggestion.current(for: Locale(identifier: entry.localeID), timeZone: tz)
            #expect(
                suggestion == QuickJoinSuggestion(regionCode: entry.expectedRegion, geohash: entry.expectedGeohash),
                "Expected \(entry.localeID) + \(entry.timeZoneID) -> #\(entry.expectedGeohash), got \(String(describing: suggestion))"
            )
        }
    }

    @Test("UTC, cross-country timezones, and single-zone countries fall back to the country default")
    func crossCountryAndUTCTimeZonesFallBackToCountryDefault() throws {
        let gmt = try #require(TimeZone(identifier: "GMT"))
        let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo"))
        let vancouver = try #require(TimeZone(identifier: "America/Vancouver"))
        let losAngeles = try #require(TimeZone(identifier: "America/Los_Angeles"))

        #expect(QuickJoinSuggestion.current(for: Locale(identifier: "en_US"), timeZone: gmt)?.geohash == "dr")
        #expect(QuickJoinSuggestion.current(for: Locale(identifier: "en_US"), timeZone: tokyo)?.geohash == "dr")
        #expect(QuickJoinSuggestion.current(for: Locale(identifier: "en_US"), timeZone: vancouver)?.geohash == "dr")
        #expect(QuickJoinSuggestion.current(for: Locale(identifier: "en_GB"), timeZone: losAngeles)?.geohash == "gc")
        #expect(QuickJoinSuggestion.current(for: Locale(identifier: "ja_JP"), timeZone: tokyo)?.geohash == "xn")
        #expect(QuickJoinSuggestion.current(for: Locale(identifier: "fa_IR"), timeZone: gmt)?.geohash == "tn")
        #expect(QuickJoinSuggestion.current(for: Locale(identifier: "tr_TR"), timeZone: gmt)?.geohash == "sx")
    }

    @Test("Unmapped or missing locale region returns nil")
    func unmappedRegionReturnsNil() throws {
        let gmt = try #require(TimeZone(identifier: "GMT"))
        #expect(QuickJoinSuggestion.current(for: Locale(identifier: "en_AQ"), timeZone: gmt) == nil)
        #expect(QuickJoinSuggestion.current(for: Locale(identifier: "en_ZZ"), timeZone: gmt) == nil)
    }

    @Test("Visible suggestion hides duplicates already present in nearby channels or bookmarks")
    func visibleDeduplicatesExistingGeohashes() throws {
        let locale = Locale(identifier: "en_US")
        let pacific = try #require(TimeZone(identifier: "America/Los_Angeles"))

        #expect(QuickJoinSuggestion.visible(for: locale, timeZone: pacific, excluding: [])?.geohash == "9q")
        #expect(QuickJoinSuggestion.visible(for: locale, timeZone: pacific, excluding: ["c2", "dr"])?.geohash == "9q")
        #expect(QuickJoinSuggestion.visible(for: locale, timeZone: pacific, excluding: ["9q"]) == nil)
        #expect(QuickJoinSuggestion.visible(for: locale, timeZone: pacific, excluding: ["9Q"]) == nil)
    }

    @Test("Every mapped region and timezone produces a valid 2-char lowercase geohash")
    func allMappedEntriesAreValidTwoCharGeohashes() throws {
        let gmt = try #require(TimeZone(identifier: "GMT"))
        var checkedRegions = 0

        for region in Locale.Region.isoRegions {
            let locale = Locale(identifier: "en_\(region.identifier)")
            guard let suggestion = QuickJoinSuggestion.current(for: locale, timeZone: gmt) else { continue }
            checkedRegions += 1
            #expect(suggestion.geohash.count == 2)
            #expect(suggestion.geohash == suggestion.geohash.lowercased())
            #expect(Geohash.isValidGeohash(suggestion.geohash))
            #expect(!suggestion.flag.isEmpty)
            #expect(!suggestion.localizedName(in: Locale(identifier: "en_US")).isEmpty)
        }
        #expect(checkedRegions >= 200)

        let multiZoneCodes = ["US", "CA", "AU", "BR", "RU", "MX", "ID", "CN", "KZ", "ES", "PT", "CL", "EC"]
        for code in multiZoneCodes {
            let locale = Locale(identifier: "en_\(code)")
            for tzID in TimeZone.knownTimeZoneIdentifiers {
                guard let tz = TimeZone(identifier: tzID) else { continue }
                let suggestion = try #require(QuickJoinSuggestion.current(for: locale, timeZone: tz))
                #expect(suggestion.geohash.count == 2)
                #expect(suggestion.geohash == suggestion.geohash.lowercased())
                #expect(Geohash.isValidGeohash(suggestion.geohash))
            }
        }
    }

    @Test("LocationChannelsModel.teleport(to:) does not mark an already-local GPS region as teleported")
    @MainActor
    func teleportToLocalRegionalCellDoesNotMarkTeleported() async {
        let suiteName = "QuickJoinRegionsTests.\(UUID().uuidString)"
        let storage = UserDefaults(suiteName: suiteName)!
        storage.removePersistentDomain(forName: suiteName)

        let clManager = QuickJoinStubLocationManager(authorizationStatus: .authorizedAlways)
        let stateManager = LocationStateManager(
            storage: storage,
            locationManager: clManager,
            geocoder: QuickJoinStubGeocoder(),
            shouldInitializeCoreLocation: true
        )
        let model = LocationChannelsModel(manager: stateManager)

        // Every step below reaches the model through main-actor hops. Other
        // main-actor tests can hold those hops for seconds on a loaded runner.
        let authorized = await TestHelpers.waitUntil(
            { model.permissionState == .authorized },
            timeout: TestConstants.settleTimeout
        )
        #expect(authorized)

        // San Francisco sits inside #9q.
        stateManager.locationManager(
            CLLocationManager(),
            didUpdateLocations: [CLLocation(latitude: 37.7749, longitude: -122.4194)]
        )
        let loaded = await TestHelpers.waitUntil(
            { model.availableChannels.contains { $0.geohash == "9q" } },
            timeout: TestConstants.settleTimeout
        )
        #expect(loaded)

        // Joining the remote cell marks teleported == true.
        let remote = model.teleport(to: "dr")
        #expect(remote == GeohashChannel(level: .region, geohash: "dr"))
        let remoteSelected = await TestHelpers.waitUntil(
            { model.selectedChannel == .location(GeohashChannel(level: .region, geohash: "dr")) && model.teleported },
            timeout: TestConstants.settleTimeout
        )
        #expect(remoteSelected)

        // Joining the local GPS region clears teleported instead of flagging it remote.
        let local = model.teleport(to: "9q")
        #expect(local == GeohashChannel(level: .region, geohash: "9q"))
        let localSelected = await TestHelpers.waitUntil(
            { model.selectedChannel == .location(GeohashChannel(level: .region, geohash: "9q")) && !model.teleported },
            timeout: TestConstants.settleTimeout
        )
        #expect(localSelected)
    }
}

private final class QuickJoinStubLocationManager: LocationStateManaging {
    weak var delegate: CLLocationManagerDelegate?
    var desiredAccuracy: CLLocationAccuracy = 0
    var distanceFilter: CLLocationDistance = 0
    var authorizationStatus: CLAuthorizationStatus

    init(authorizationStatus: CLAuthorizationStatus) {
        self.authorizationStatus = authorizationStatus
    }

    func requestWhenInUseAuthorization() {}
    func requestLocation() {}
    func startUpdatingLocation() {}
    func stopUpdatingLocation() {}
}

private final class QuickJoinStubGeocoder: LocationStateGeocoding {
    func cancelGeocode() {}
    func reverseGeocodeLocation(
        _ location: CLLocation,
        completionHandler: @escaping @Sendable ([CLPlacemark]?, Error?) -> Void
    ) {
        completionHandler(nil, nil)
    }
}
