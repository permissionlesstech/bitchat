//
// CrewRadarText.swift
// bitchat
//
// Every text of the crew radar, and of its Live Activity.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation

enum CrewRadarText {
    static var title: String {
        String(localized: "crew.radar.title", defaultValue: "Crew Radar", comment: "Title of the Offline Crew Mode radar sheet")
    }

    #if os(iOS)
    static var stop: String {
        String(localized: "crew.share.stop", defaultValue: "Stop", comment: "Button in the Live Activity that stops sharing the live location")
    }
    #endif

    // MARK: - Sharing

    static var shareTitle: String {
        String(localized: "crew.share.title", defaultValue: "Share live location", comment: "Switch that shares the live location with the crew")
    }

    static var shareInterval: String {
        let interval = Duration.seconds(CrewLocationSharer.updateInterval)
            .formatted(.units(allowed: [.seconds], width: .wide))
        return String(
            format: String(localized: "crew.share.interval", defaultValue: "Updates every %@", comment: "Below the switch that shares the live location; %@ is a duration such as 10 seconds"),
            locale: .current,
            interval
        )
    }

    static var shareNote: String {
        let fades = Duration.seconds(CrewLocationSharer.pinTTLSeconds)
            .formatted(.units(allowed: [.minutes], width: .abbreviated))
        return String(
            format: String(localized: "crew.share.note", defaultValue: "Group only. Gone %@ after you stop.", comment: "Who gets the shared location, and how long the crew still sees it after sharing stops; %@ is a duration such as 2 min"),
            locale: .current,
            fades
        )
    }

    static func durationLabel(_ duration: CrewShareDuration) -> String {
        guard let seconds = duration.seconds else {
            return String(localized: "crew.share.until_stopped", defaultValue: "Until I stop", comment: "Shares the live location until the user stops it, next to 1 h, 3 h and 8 h")
        }
        return Duration.seconds(seconds).formatted(.units(allowed: [.hours], width: .narrow))
    }

    static func timeLeft(of share: CrewShare, at date: Date) -> String {
        guard let endsAt = share.endsAt else { return durationLabel(.untilStopped) }
        let left = max(60, endsAt.timeIntervalSince(date))
        let isLong = left >= 2 * 3600
        let unit: TimeInterval = isLong ? 3600 : 60
        // Hours are rounded, minutes count down to 1.
        let shown = (left / unit).rounded(isLong ? .toNearestOrAwayFromZero : .up) * unit
        let units: Set<Duration.UnitsFormatStyle.Unit> = isLong ? [.hours] : [.minutes]
        return String(
            format: String(localized: "crew.share.time_left", defaultValue: "%@ left", comment: "How long the live location is still shared; %@ is a duration such as 52 min"),
            locale: .current,
            Duration.seconds(shown).formatted(.units(allowed: units, width: .abbreviated))
        )
    }

    static func shareStatus(_ health: CrewShareHealth) -> String {
        switch health {
        case .idle, .locating:
            return locating
        case .live:
            return String(localized: "crew.share.live", defaultValue: "Sharing live", comment: "The live location goes out to the crew")
        case .noFix:
            return String(localized: "crew.share.no_fix", defaultValue: "No fix. Try outdoors.", comment: "The phone cannot find its position, for example indoors")
        case .unavailable:
            return String(localized: "crew.share.unavailable", defaultValue: "Location unavailable", comment: "The app may not read the location, so nothing is shared")
        case .notSent:
            return String(localized: "crew.share.not_sent", defaultValue: "Location not sent", comment: "The last live location did not go out")
        }
    }

    static func isProblem(_ health: CrewShareHealth) -> Bool {
        switch health {
        case .idle, .locating, .live: return false
        case .noFix, .unavailable, .notSent: return true
        }
    }

    static var locating: String {
        String(localized: "crew.share.locating", defaultValue: "Finding your location…", comment: "Waiting for the first position")
    }

    static var stealthDisabled: String {
        String(localized: "crew.radar.stealth_disabled", defaultValue: "Disabled in Stealth Mode", comment: "Notice that crew location sharing is disabled in Stealth Mode")
    }

    // MARK: - Radar

    static var compass: String {
        String(localized: "crew.radar.compass", defaultValue: "Compass", comment: "Button that turns the radar with the phone")
    }

    static var noPins: String {
        String(localized: "crew.radar.no_pins", defaultValue: "No one else is sharing yet.", comment: "Below the radar while no other member shares a location")
    }

    static var walkieTalkie: String {
        String(localized: "crew.radar.walkie_talkie", defaultValue: "Walkie-Talkie", comment: "Button to jump from Crew Radar straight into group push-to-talk")
    }

    static var footer: String {
        String(localized: "crew.radar.footer", defaultValue: "Encrypted · memory only", comment: "Below the crew radar: pins are encrypted and never saved")
    }

    /// What the radar is centered on, when that is not our shared position.
    static func centerNote(_ center: CrewRadarCenter) -> String? {
        switch center {
        case .own(_, _, let isShared):
            guard !isShared else { return nil }
            return String(localized: "crew.radar.center.local", defaultValue: "Centered on you · not shared", comment: "The radar shows the user's position, which the crew does not get")
        case .phone:
            return nil
        case .member(let pin, _):
            return String(
                format: String(localized: "crew.radar.center.member", defaultValue: "Distances from %@", comment: "The radar is centered on another member, because the user's own position is not known; %@ is the member's name"),
                locale: .current,
                pin.nickname
            )
        case .middle:
            return String(localized: "crew.radar.center.middle", defaultValue: "Centered on the crew", comment: "The radar shows the middle of all members, because the user's own position is not known")
        }
    }

    static func distance(_ meters: Double, isPrecise: Bool = false) -> String {
        let isKilometers = meters >= 999.5
        let value = isKilometers ? meters / 1000 : meters
        let digits = isKilometers ? (value < 9.95 ? 1 : 0) : (isPrecise && value < 9.95 ? 1 : 0)
        return Measurement(value: value, unit: isKilometers ? UnitLength.kilometers : .meters)
            .formatted(.measurement(
                width: .abbreviated,
                usage: .asProvided,
                numberFormatStyle: .number.precision(.fractionLength(digits))
            ))
    }

    /// A round distance beside a ring.
    static func ringDistance(_ meters: Double) -> String {
        let isKilometers = meters >= 1000
        return Measurement(value: isKilometers ? meters / 1000 : meters, unit: isKilometers ? UnitLength.kilometers : .meters)
            .formatted(.measurement(
                width: .abbreviated,
                usage: .asProvided,
                numberFormatStyle: .number.precision(.fractionLength(0...1))
            ))
    }

    static func accuracy(_ meters: UInt16) -> String {
        "±\(distance(Double(meters)))"
    }

    static func battery(_ percent: UInt8) -> String {
        (Double(percent) / 100).formatted(.percent.precision(.fractionLength(0)))
    }

    static func batteryAccessibilityLabel(_ percent: UInt8) -> String {
        String(
            format: String(localized: "crew.member.battery", defaultValue: "Battery %@", comment: "VoiceOver label for a member's battery level; %@ is a percentage"),
            locale: .current,
            battery(percent)
        )
    }

    /// The letters around the dial: north, east, south, west.
    static var compassLetters: [String] {
        [
            String(localized: "crew.compass.n", defaultValue: "N", comment: "Compass letter for north"),
            String(localized: "crew.compass.e", defaultValue: "E", comment: "Compass letter for east"),
            String(localized: "crew.compass.s", defaultValue: "S", comment: "Compass letter for south"),
            String(localized: "crew.compass.w", defaultValue: "W", comment: "Compass letter for west")
        ]
    }

    /// The spelled out direction, such as southeast.
    static func direction(_ bearing: Double) -> String {
        switch Int((CrewHeading.normalize(bearing) + 22.5) / 45) % 8 {
        case 0: return String(localized: "crew.direction.n", defaultValue: "north", comment: "Direction to a member, after the distance: 180 m north")
        case 1: return String(localized: "crew.direction.ne", defaultValue: "northeast", comment: "Direction to a member, after the distance: 180 m northeast")
        case 2: return String(localized: "crew.direction.e", defaultValue: "east", comment: "Direction to a member, after the distance: 180 m east")
        case 3: return String(localized: "crew.direction.se", defaultValue: "southeast", comment: "Direction to a member, after the distance: 180 m southeast")
        case 4: return String(localized: "crew.direction.s", defaultValue: "south", comment: "Direction to a member, after the distance: 180 m south")
        case 5: return String(localized: "crew.direction.sw", defaultValue: "southwest", comment: "Direction to a member, after the distance: 180 m southwest")
        case 6: return String(localized: "crew.direction.w", defaultValue: "west", comment: "Direction to a member, after the distance: 180 m west")
        default: return String(localized: "crew.direction.nw", defaultValue: "northwest", comment: "Direction to a member, after the distance: 180 m northwest")
        }
    }

    // MARK: - Crew

    static var crew: String {
        String(localized: "crew.members.title", defaultValue: "Crew", comment: "Header above the list of crew members")
    }

    static var you: String {
        String(localized: "geohash_people.state.you")
    }

    static var notCheckedIn: String {
        String(localized: "crew.member.not_checked_in", defaultValue: "Not checked in", comment: "A member has not sent a status")
    }

    static var isCenter: String {
        String(localized: "crew.member.center", defaultValue: "Center", comment: "The radar is centered on this member, so there is no distance to show")
    }

    static var isSharing: String {
        String(localized: "crew.member.sharing", defaultValue: "Sharing", comment: "This member shares a location, but the distance is not known")
    }

    static var noPin: String {
        String(localized: "crew.member.no_pin", defaultValue: "No location", comment: "This member shares no location")
    }

    static func status(_ status: CrewCheckInStatus) -> String {
        switch status {
        case .safe:
            return String(localized: "crew.status.safe", defaultValue: "Safe", comment: "Crew check-in: the member is safe. Button and status, one short word")
        case .moving:
            return String(localized: "crew.status.moving", defaultValue: "Moving", comment: "Crew check-in: the member is on the move. Button and status, one short word")
        case .atMeetup:
            return String(localized: "crew.status.meetup", defaultValue: "Meetup", comment: "Crew check-in: the member is at the meeting point. Button and status, one short word")
        case .needHelp:
            return String(localized: "crew.status.need_help", defaultValue: "Need help", comment: "Crew check-in: the member needs help. Button and status, short")
        case .sos:
            return "SOS"
        }
    }

    static func icon(_ status: CrewCheckInStatus) -> String {
        switch status {
        case .safe: return "checkmark.circle"
        case .moving: return "figure.walk"
        case .atMeetup: return "flag"
        case .needHelp: return "lifepreserver"
        case .sos: return "light.beacon.max"
        }
    }

    static func alert(_ status: CrewCheckInStatus, nickname: String) -> String {
        let format = status == .sos
            ? String(localized: "crew.alert.sos", defaultValue: "%@ sent SOS", comment: "Alert in the crew radar and the group chat; %@ is a member's name")
            : String(localized: "crew.alert.need_help", defaultValue: "%@ needs help", comment: "Alert in the crew radar and the group chat; %@ is a member's name")
        return String(format: format, locale: .current, nickname)
    }

    static func timeAgo(_ date: Date, at now: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        formatter.dateTimeStyle = .named
        // Whole minutes, and "now" for the first one: seconds would change all the time.
        let minutes = (max(0, now.timeIntervalSince(date)) / 60).rounded(.down)
        return formatter.localizedString(fromTimeInterval: -minutes * 60)
    }

    // MARK: - Check-in

    static func checkInHint(withLocation: Bool) -> String {
        withLocation
            ? String(localized: "crew.checkin.hint_location", defaultValue: "Check-ins are sent with your location.", comment: "Below the check-in buttons while the live location is shared")
            : String(localized: "crew.checkin.hint", defaultValue: "Check-ins are sent as a message.", comment: "Below the check-in buttons while no location is shared")
    }

    static var checkInFailed: String {
        String(localized: "crew.checkin.failed", defaultValue: "Check-in not sent.", comment: "The check-in could not be sent")
    }

    static var holdForSOS: String {
        String(localized: "crew.sos.hold", defaultValue: "Hold for SOS", comment: "Button that sends SOS to the crew once it is held for 1.5 seconds")
    }

    static func confirmTitle(_ status: CrewCheckInStatus) -> String {
        status == .sos
            ? String(localized: "crew.sos.confirm_title", defaultValue: "Send SOS?", comment: "Title of the question before an SOS goes to the crew")
            : String(localized: "crew.help.confirm_title", defaultValue: "Ask for help?", comment: "Title of the question before a call for help goes to the crew")
    }

    static func confirmAction(_ status: CrewCheckInStatus) -> String {
        status == .sos
            ? String(localized: "crew.sos.confirm", defaultValue: "Send SOS", comment: "Button that sends SOS to the crew")
            : String(localized: "crew.help.confirm", defaultValue: "Ask for help", comment: "Button that sends a call for help to the crew")
    }

    static func confirmMessage(crew: String, withLocation: Bool) -> String {
        let format = withLocation
            ? String(localized: "crew.confirm.message_location", defaultValue: "Alerts everyone in #%@ now, with your location.", comment: "What sending SOS or asking for help does; %@ is the group name")
            : String(localized: "crew.confirm.message", defaultValue: "Alerts everyone in #%@ now.", comment: "What sending SOS or asking for help does; %@ is the group name")
        return String(format: format, locale: .current, crew)
    }

    static var offerShareTitle: String {
        String(localized: "crew.offer_share.title", defaultValue: "Share your location?", comment: "Offered after asking the crew for help without sharing a location")
    }

    static func offerShareMessage(crew: String) -> String {
        String(
            format: String(localized: "crew.offer_share.message", defaultValue: "So #%@ can find you. You can stop at any time.", comment: "Why to share the location after asking for help; %@ is the group name"),
            locale: .current,
            crew
        )
    }

    static var offerShareAction: String { String(localized: "common.share") }
}

/// Why the radar cannot read our position, and what to do about it.
enum CrewLocationBlocker: Equatable {
    case notAsked
    case denied
    case imprecise

    @MainActor
    init?(_ locationManager: LocationStateManager) {
        switch locationManager.permissionState {
        case .notDetermined: self = .notAsked
        case .denied, .restricted: self = .denied
        case .authorized:
            guard locationManager.isPreciseLocationDenied else { return nil }
            self = .imprecise
        }
    }

    var message: String {
        switch self {
        case .notAsked, .denied:
            return String(localized: "crew.location.needed", defaultValue: "Needs location permission.", comment: "The crew radar cannot read the position without the location permission")
        case .imprecise:
            return String(localized: "crew.location.needs_precise", defaultValue: "Needs precise location.", comment: "The user allowed only an approximate location, which is too coarse for the crew radar")
        }
    }

    var action: String {
        self == .notAsked
            ? String(localized: "crew.location.allow", defaultValue: "Allow", comment: "Button that asks for the location permission")
            : String(localized: "location_channels.action.open_settings")
    }
}
