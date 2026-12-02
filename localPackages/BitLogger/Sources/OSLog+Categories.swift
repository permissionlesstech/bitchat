//
// OSLog+Categories.swift
// BitLogger
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

#if canImport(os.log)
import os.log
#endif

public extension OSLog {
    private static let subsystem = "chat.bitchat"

    // Core security / crypto categories
    static let noise        = OSLog(subsystem: subsystem, category: "noise")
    static let encryption   = OSLog(subsystem: subsystem, category: "encryption")
    static let keychain     = OSLog(subsystem: subsystem, category: "keychain")
    static let security     = OSLog(subsystem: subsystem, category: "security")

    // Transport / feature categories
    static let ble          = OSLog(subsystem: subsystem, category: "ble")
    static let routing      = OSLog(subsystem: subsystem, category: "routing")
    static let nostr        = OSLog(subsystem: subsystem, category: "nostr")
    static let sync         = OSLog(subsystem: subsystem, category: "sync")
    static let media        = OSLog(subsystem: subsystem, category: "media")
    static let voice        = OSLog(subsystem: subsystem, category: "voice")
    static let courier      = OSLog(subsystem: subsystem, category: "courier")
    static let tor          = OSLog(subsystem: subsystem, category: "tor")
    static let push         = OSLog(subsystem: subsystem, category: "push")

    // General app / session coordination
    static let session      = OSLog(subsystem: subsystem, category: "session")

    /// All built-in category names in display order for debug filtering UIs.
    static let knownCategoryNames: [String] = [
        "ble",
        "routing",
        "noise",
        "nostr",
        "sync",
        "media",
        "voice",
        "courier",
        "tor",
        "push",
        "security",
        "encryption",
        "keychain",
        "session"
    ]

    #if canImport(os.log)
    private static let categoryNamesByID: [ObjectIdentifier: String] = [
        ObjectIdentifier(noise): "noise",
        ObjectIdentifier(encryption): "encryption",
        ObjectIdentifier(keychain): "keychain",
        ObjectIdentifier(security): "security",
        ObjectIdentifier(ble): "ble",
        ObjectIdentifier(routing): "routing",
        ObjectIdentifier(nostr): "nostr",
        ObjectIdentifier(sync): "sync",
        ObjectIdentifier(media): "media",
        ObjectIdentifier(voice): "voice",
        ObjectIdentifier(courier): "courier",
        ObjectIdentifier(tor): "tor",
        ObjectIdentifier(push): "push",
        ObjectIdentifier(session): "session"
    ]
    #endif

    /// Resolves the short category label for a built-in `OSLog` instance.
    static func categoryName(for log: OSLog) -> String {
        #if canImport(os.log)
        return categoryNamesByID[ObjectIdentifier(log)] ?? "custom"
        #else
        return log.category
        #endif
    }
}
