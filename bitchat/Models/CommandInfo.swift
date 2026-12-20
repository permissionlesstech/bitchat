//
// CommandsInfo.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation

// MARK: - CommandInfo Enum

enum CommandInfo: String, Identifiable {
    // Raw values must match the aliases CommandProcessor actually accepts —
    // the suggestion panel is the app's only command-discovery surface, and
    // suggesting a spelling the processor rejects teaches users dead ends.
    case block
    case clear
    case group
    case help
    case hug
    case message = "msg"
    case slap
    case pay
    case unblock
    case who
    case ping
    case trace

    var id: String { rawValue }

    var alias: String { "/" + rawValue }

    var placeholder: String? {
        switch self {
        case .block, .hug, .message, .slap, .unblock, .ping, .trace:
            return "<" + String(localized: "content.input.nickname_placeholder") + ">"
        case .group:
            return "<" + String(localized: "content.input.group_placeholder") + ">"
        case .pay:
            return "<" + String(localized: "content.input.token_placeholder") + ">"
        case .clear, .help, .who:
            return nil
        }
    }

    var description: String {
        switch self {
        case .block:        String(localized: "content.commands.block")
        case .clear:        String(localized: "content.commands.clear")
        case .group:        String(localized: "content.commands.group")
        case .help:         String(localized: "content.commands.help")
        case .hug:          String(localized: "content.commands.hug")
        case .message:      String(localized: "content.commands.message")
        case .pay:          String(localized: "content.commands.pay")
        case .slap:         String(localized: "content.commands.slap")
        case .unblock:      String(localized: "content.commands.unblock")
        case .who:          String(localized: "content.commands.who")
        case .ping:         String(localized: "content.commands.ping")
        case .trace:        String(localized: "content.commands.trace")
        }
    }

    static func all(isGeoPublic: Bool, isGeoDM: Bool) -> [CommandInfo] {
        var commands: [CommandInfo] = [.block, .unblock, .clear, .help, .hug, .message, .slap, .who]
        // Cashu tokens are bearer instruments: in a public geohash any nearby
        // stranger can redeem one, so don't *suggest* /pay there (the
        // processor still allows it behind an explicit "public" confirm).
        // Payments make sense in every DM and in mesh public.
        if !isGeoPublic {
            commands.append(.pay)
        }
        // The processor rejects groups and mesh diagnostics in geohash
        // contexts, so only suggest them where they work: mesh.
        if isGeoPublic || isGeoDM {
            return commands
        }
        return commands + [.ping, .trace, .group]
    }
}

/// Shared filtering for the slash-command suggestion list and its keyboard
/// navigation. Usage-reminder rows stay visible after the first space, but
/// they are informational: arrows and return must keep typing arguments
/// and sending, not rewrite the command.
enum CommandSuggestionFilter {
    static func typedCommandAlias(in messageText: String) -> String? {
        guard messageText.hasPrefix("/"),
              let spaceIndex = messageText.firstIndex(of: " ")
        else { return nil }
        return String(messageText[..<spaceIndex]).lowercased()
    }

    static func filteredCommands(
        messageText: String,
        isGeoPublic: Bool,
        isGeoDM: Bool
    ) -> [CommandInfo] {
        guard messageText.hasPrefix("/") else { return [] }
        let commands = CommandInfo.all(isGeoPublic: isGeoPublic, isGeoDM: isGeoDM)
        if let typed = typedCommandAlias(in: messageText) {
            return commands.filter { $0.alias == typed && $0.placeholder != nil }
        }
        return commands.filter { command in
            command.alias.starts(with: messageText.lowercased())
        }
    }

    static func isKeyboardNavigable(
        messageText: String,
        isGeoPublic: Bool,
        isGeoDM: Bool
    ) -> Bool {
        typedCommandAlias(in: messageText) == nil
            && !filteredCommands(
                messageText: messageText,
                isGeoPublic: isGeoPublic,
                isGeoDM: isGeoDM
            ).isEmpty
    }
}
