//
// MeshEchoSettings.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation

/// Watermark for "heard here earlier" echoes: clearing the mesh timeline
/// (triple-tap or /clear) records the moment, and the next launch only
/// re-seeds archived messages heard after it.
///
/// Clearing also erases the archive itself, so cleared history is gone from
/// disk rather than merely hidden from the timeline. The watermark still
/// matters afterwards: it keeps messages this device hears again from peers,
/// which predate the clear, from reappearing as echoes.
enum MeshEchoSettings {
    private static let clearedThroughKey = "meshEchoes.clearedThrough"

    static var clearedThrough: Date? {
        get { clearedThrough(in: .standard) }
        set { setClearedThrough(newValue, in: .standard) }
    }

    static func clearedThrough(in defaults: UserDefaults = .standard) -> Date? {
        defaults.object(forKey: clearedThroughKey) as? Date
    }

    static func setClearedThrough(_ date: Date?, in defaults: UserDefaults = .standard) {
        defaults.set(date, forKey: clearedThroughKey)
    }

    static func reset(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: clearedThroughKey)
    }
}
