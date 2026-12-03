//
// OutgoingMediaFilename.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation

/// Builds UTC-formatted outgoing media filenames so transmitted `fileName`
/// metadata never discloses the sender's local timezone, calendar, or locale.
enum OutgoingMediaFilename {
    private static let posixLocale = Locale(identifier: "en_US_POSIX")
    static let utcTimeZone = TimeZone(secondsFromGMT: 0) ?? .gmt

    static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utcTimeZone
        calendar.locale = posixLocale
        return calendar
    }()

    /// Formats `date` as `yyyyMMdd_HHmmss` in Gregorian UTC with POSIX digits.
    static func utcTimestampString(from date: Date) -> String {
        let components = utcCalendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: date
        )
        return String(
            format: "%04d%02d%02d_%02d%02d%02d",
            locale: posixLocale,
            components.year ?? 0,
            components.month ?? 0,
            components.day ?? 0,
            components.hour ?? 0,
            components.minute ?? 0,
            components.second ?? 0
        )
    }

    static func imageFileName(date: Date = Date(), uuid: UUID = UUID()) -> String {
        "img_\(utcTimestampString(from: date))_\(uuid.uuidString).jpg"
    }

    static func voiceNoteFileName(date: Date = Date(), uuid: UUID = UUID()) -> String {
        "voice_\(utcTimestampString(from: date))_\(uuid.uuidString).m4a"
    }
}
