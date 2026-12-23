//
// BitchatMessage+Action.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation

extension BitchatMessage {
    /// Display an action under the original peer header. Routing and storage
    /// keep the original message, including its sender ID and wire text.
    var publicActionBody: String? {
        guard !isPrivate, sender != "system", senderPeerID != nil else { return nil }
        return parsedAction?.body
    }

    /// Private notices render the actor as part of the full action text.
    var privateActionContent: String? {
        guard isPrivate, sender != "system", senderPeerID != nil, let action = parsedAction else {
            return nil
        }
        return String(action.content)
    }

    /// Formats a multi-device NIP-17 self-copy of our own private action from
    /// the local sender's perspective (`"you took a screenshot"`,
    /// `"🫂 you hugged <peer>"`), matching the local echo emitted on the
    /// originating device instead of inverting `"you"` to mean ourselves.
    func privateSelfActionContent(peerNickname: String) -> String? {
        guard isPrivate,
              sender != "system",
              content.hasPrefix("* "),
              content.hasSuffix(" *") else {
            return nil
        }
        // A self-copy is authenticated as ours by the NIP-17 ingress. The
        // sending device can have a different nickname, so validate the wire
        // actor token rather than matching the receiving device's nickname.
        let inner = content.dropFirst(2).dropLast(2)
        let screenshotSuffix = " took a screenshot"
        if inner.hasSuffix(screenshotSuffix),
           Self.isNameToken(String(inner.dropLast(screenshotSuffix.count)), maxLength: 50) {
            return String(
                localized: "system.screenshot.you",
                defaultValue: "you took a screenshot",
                comment: "Local system line after your screenshot notice was sent to the DM peer"
            )
        }
        if let target = Self.selfCopyActionTarget(in: inner, emoji: "🫂", verb: "hugs", suffix: "") {
            return "🫂 you hugged \(target == "you" ? peerNickname : target)"
        }
        let slapSuffix = " around a bit with a large trout"
        if let target = Self.selfCopyActionTarget(in: inner, emoji: "🐟", verb: "slaps", suffix: slapSuffix) {
            return "🐟 you slapped \(target == "you" ? peerNickname : target)\(slapSuffix)"
        }
        return nil
    }

    private static func selfCopyActionTarget(
        in inner: Substring, emoji: String, verb: String, suffix: String
    ) -> String? {
        let prefix = "\(emoji) "
        guard inner.hasPrefix(prefix),
              inner.hasSuffix(suffix) else { return nil }
        let actor = String(inner.dropFirst(prefix.count).prefix(while: { $0 != " " }))
        guard isNameToken(actor, maxLength: 50) else { return nil }
        return actionTarget(in: inner, prefix: "\(emoji) \(actor) \(verb) ", suffix: suffix)
    }

    private var parsedAction: (content: Substring, body: String)? {
        guard content.hasPrefix("* "), content.hasSuffix(" *") else { return nil }

        // Geohash display names carry a disambiguator that the emitter omits.
        let actor = sender.splitSuffix().0
        guard Self.isNameToken(actor, maxLength: 50) else { return nil }

        let inner = content.dropFirst(2).dropLast(2)
        if let target = Self.actionTarget(in: inner, prefix: "🫂 \(actor) hugs ", suffix: "") {
            return (inner, "🫂 hugs \(target)")
        }
        if let target = Self.actionTarget(
            in: inner, prefix: "🐟 \(actor) slaps ", suffix: " around a bit with a large trout"
        ) {
            return (inner, "🐟 slaps \(target) around a bit with a large trout")
        }
        if inner == "\(actor) took a screenshot" {
            return (inner, "took a screenshot")
        }

        // The extra Android forms are part of public action rendering.
        guard !isPrivate else { return nil }
        if let target = Self.actionTarget(in: inner, prefix: "\(actor) gives ", suffix: " a warm hug 🫂") {
            return (inner, "gives \(target) a warm hug 🫂")
        }
        if let target = Self.actionTarget(
            in: inner, prefix: "\(actor) slaps ", suffix: " around a bit with a large trout 🐟"
        ) {
            return (inner, "slaps \(target) around a bit with a large trout 🐟")
        }
        return nil
    }

    private static func actionTarget(in inner: Substring, prefix: String, suffix: String) -> String? {
        guard inner.hasPrefix(prefix), inner.hasSuffix(suffix),
              inner.count >= prefix.count + suffix.count + 1 else { return nil }
        let target = String(inner.dropFirst(prefix.count).dropLast(suffix.count))
        return isNameToken(target) ? target : nil
    }

    private static func isNameToken(_ token: String, maxLength: Int = 32) -> Bool {
        if token == "you" { return true }
        guard !token.isEmpty, token.count <= maxLength else { return false }
        guard hasOrthographicJoinerUseOnly(token) else { return false }
        guard token.unicodeScalars.allSatisfy({ $0 == Self.zeroWidthNonJoiner || !rendersAsBlank($0) })
        else { return false }
        let lower = token.lowercased()
        return !lower.contains("://") && !lower.contains("www.") && !lower.contains("http")
    }

    private static let zeroWidthNonJoiner: Unicode.Scalar = "\u{200C}"
    private static let maxJoinersInName = 2

    private static func hasOrthographicJoinerUseOnly(_ token: String) -> Bool {
        let scalars = Array(token.unicodeScalars)
        var joiners = 0
        for (index, scalar) in scalars.enumerated() where scalar == zeroWidthNonJoiner {
            joiners += 1
            guard joiners <= maxJoinersInName,
                  index > 0, index + 1 < scalars.count,
                  isLetterLike(scalars[index - 1]), isLetterLike(scalars[index + 1])
            else { return false }
        }
        return true
    }

    private static func isLetterLike(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .lowercaseLetter, .uppercaseLetter, .titlecaseLetter,
             .modifierLetter, .otherLetter, .nonspacingMark, .spacingMark:
            return true
        default:
            return false
        }
    }

    private static let blankRenderingScalars: Set<Unicode.Scalar> = [
        "\u{2800}",   // braille pattern blank
        "\u{FFFC}",   // object replacement character
        "\u{FFFD}",   // replacement character
        "\u{1D159}"   // musical symbol null notehead
    ]

    private static func rendersAsBlank(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .spaceSeparator, .lineSeparator, .paragraphSeparator,
             .control, .format, .surrogate, .privateUse, .unassigned:
            return true
        default:
            break
        }
        if scalar.properties.isDefaultIgnorableCodePoint { return true }
        return blankRenderingScalars.contains(scalar)
    }
}
