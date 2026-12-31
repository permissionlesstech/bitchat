import BitFoundation
import Foundation
import SwiftUI

@MainActor
final class ChatMessageFormatter {
    typealias Patterns = MessageFormattingEngine.Patterns
    private static let allowedGeohashChars = Set("0123456789bcdefghjkmnpqrstuvwxyz")

    private weak var viewModel: ChatViewModel?
    private let meshPalette = MinimalDistancePalette(config: .mesh)
    private let nostrPalette = MinimalDistancePalette(config: .nostr)
    /// Memoized `PeerID(nostr:)` for the active geohash identity so formatting
    /// hundreds of rows avoids re-allocating a `PeerID` per message.
    private var cachedOwnGeoChatPeerID: (publicKey: Data, peerID: PeerID)?
    /// What the Nostr palette was last built from. Colors are looked up once
    /// per people-sheet row and per formatted geochat message, so the palette
    /// is rebuilt only when the roster's membership (or our own excluded
    /// key) changes rather than recomputing the roster on every lookup.
    private var nostrPaletteKey: NostrPaletteKey?
    /// What the mesh palette was last built from. Guarded by membership and
    /// stable-ID mapping revisions so looking up colors across N rows is O(N)
    /// instead of rebuilding the seed dictionary O(N²) times.
    private var meshPaletteKey: MeshPaletteKey?
    /// Cached normalized-name -> peerID / nostrHex indexes for O(1)
    /// `colorForSenderName` resolution without linear scans on every quote row.
    private var meshNameIndexRevision: UInt64 = .max
    private var meshPeerByExactName: [String: PeerID] = [:]
    private var meshPeerByNormalizedName: [String: PeerID] = [:]
    private var nostrNameIndexRevision: UInt64 = .max
    private var nostrHexByExactName: [String: String] = [:]
    private var nostrHexByNormalizedName: [String: String] = [:]

    private struct MeshMentionKey: Equatable {
        let revision: UInt64
        let nickname: String
        let peerID: PeerID

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.revision == rhs.revision && lhs.nickname == rhs.nickname && lhs.peerID == rhs.peerID
        }
    }

    private var meshMentionKey: MeshMentionKey?
    private var meshMentionContext: (tokens: Set<String>, cacheTag: String) = ([], "")

    private struct NostrPaletteKey: Equatable {
        // periphery:ignore - read only via the synthesized Equatable
        // conformance (the rebuild check), which the indexer cannot
        // attribute.
        let membershipRevision: UInt64
        // periphery:ignore - see `membershipRevision`.
        let excludedHex: String?
    }

    private struct MeshPaletteKey: Equatable {
        // periphery:ignore - read only via the synthesized Equatable
        // conformance (the rebuild check), which the indexer cannot
        // attribute.
        let membershipRevision: UInt64
        // periphery:ignore - see `membershipRevision`.
        let stablePeerRevision: UInt64
        // periphery:ignore - see `membershipRevision`.
        let myPeerID: PeerID
    }

    init(viewModel: ChatViewModel) {
        self.viewModel = viewModel
    }

    /// Panic-wipe hook: clears cached pre-wipe geohash identity and peer-ID
    /// color palettes from memory.
    func resetForPanic() {
        cachedOwnGeoChatPeerID = nil
        nostrPaletteKey = nil
        meshPaletteKey = nil
        meshMentionKey = nil
        meshMentionContext = ([], "")
        meshNameIndexRevision = .max
        meshPeerByExactName.removeAll(keepingCapacity: false)
        meshPeerByNormalizedName.removeAll(keepingCapacity: false)
        nostrNameIndexRevision = .max
        nostrHexByExactName.removeAll(keepingCapacity: false)
        nostrHexByNormalizedName.removeAll(keepingCapacity: false)
        meshPalette.reset()
        nostrPalette.reset()
    }

    func formatMessageAsText(_ message: BitchatMessage, colorScheme: ColorScheme, theme: AppTheme = .matrix) -> AttributedString {
        guard let viewModel else { return AttributedString(message.content) }
        let design = theme.bodyFontDesign
        let isSelf = isSelfMessage(message)

        let isDark = colorScheme == .dark
        let isVerifiedSender = !isSelf && isVerifiedSender(of: message)
        let selfColor = PeerColorContrast.selfColor(isDark: isDark)
        let baseColor: Color = isSelf ? selfColor : peerColor(for: message, isDark: isDark)
        let mayContainMention = (message.mentions?.isEmpty == false)
            || message.content.utf8.contains(UInt8(ascii: "@"))
        let (selfTokens, mentionCacheTag) = mayContainMention
            ? selfMentionContext(for: message)
            : ([], "")
        // The text shows the sender's color and highlights mentions of my
        // nickname. Both can change after the first draw (a geochat sender
        // joins the roster; a rename; a channel/collision suffix shift), so all
        // are part of the key. The cache lives in memory only, so the color's
        // hash can stand for it.
        let cacheVariant = theme.formatCacheVariant + (isVerifiedSender ? "-vf" : "")
            + "|\(baseColor.hashValue)|" + viewModel.nickname + mentionCacheTag
        if let cachedText = MessageRenderCache.shared.formattedText(for: message, isDark: isDark, isSelf: isSelf, variant: cacheVariant) {
            return cachedText
        }

        var result = AttributedString()

        if message.sender != "system" {
            let (baseName, suffix) = message.sender.splitSuffix()
            let fontWeight: Font.Weight = isSelf ? .bold : .medium
            let senderLink = message.senderPeerID.flatMap { URL(string: "bitchat://user/\($0.toPercentEncoded())") }
            let senderStyle = AttributeContainer.chatStyle(
                foregroundColor: baseColor,
                font: .bitchatSystem(size: 14, weight: fontWeight, design: design),
                link: senderLink
            )

            result.append(AttributedString("<@").mergingAttributes(senderStyle))
            result.append(AttributedString(baseName).mergingAttributes(senderStyle))
            if !suffix.isEmpty {
                var suffixStyle = senderStyle
                suffixStyle[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = baseColor.opacity(0.6)
                result.append(AttributedString(suffix).mergingAttributes(suffixStyle))
            }
            // Private rows never get the inline ✓: a 1:1 DM shows verification
            // in its header, and a group row shows a seal before the name
            // (`MessageLeadingBadges`).
            if isVerifiedSender, !message.isPrivate {
                appendVerifiedSeal(to: &result, baseColor: baseColor, design: design)
            }
            result.append(AttributedString("> ").mergingAttributes(senderStyle))

            let content = MessageInteractionCodec.parseReply(from: message.content)?.body ?? message.content

            if let action = message.publicActionBody {
                let actionStyle = AttributeContainer.chatStyle(
                    foregroundColor: baseColor,
                    font: .bitchatSystem(size: 14, design: design).italic()
                )
                result.append(AttributedString(action).mergingAttributes(actionStyle))
            } else if content.isOversizedForRichFormatting() {
                let plainStyle = AttributeContainer.chatStyle(
                    foregroundColor: baseColor,
                    font: isSelf
                        ? .bitchatSystem(size: 14, weight: .bold, design: design)
                        : .bitchatSystem(size: 14, design: design)
                )
                result.append(AttributedString(content).mergingAttributes(plainStyle))
            } else {
                // Single-pass UTF-8 scanner avoids allocating lowercased copies
                // and skips NSString bridging + all regex passes for plain chat
                // messages (the common case in crowded rooms).
                let hints = MessageFormattingEngine.scanContentHints(in: content)
                let isMentioned = isMessageMentioningSelf(message.mentions, selfTokens: selfTokens)

                if !hints.any {
                    var plainFont: Font = isSelf
                        ? .bitchatSystem(size: 14, weight: .bold, design: design)
                        : .bitchatSystem(size: 14, design: design)
                    if isMentioned {
                        plainFont = plainFont.bold()
                    }
                    let plainStyle = AttributeContainer.chatStyle(
                        foregroundColor: baseColor,
                        font: plainFont
                    )
                    result.append(AttributedString(content).mergingAttributes(plainStyle))
                } else {
                    let nsContent = content as NSString
                    let fullRange = NSRange(location: 0, length: nsContent.length)

                    let hashtagMatches = hints.hasHashtags
                        ? Patterns.hashtag.matches(in: content, options: [], range: fullRange)
                        : []
                    let mentionMatches = hints.hasMentions
                        ? Patterns.mention.matches(in: content, options: [], range: fullRange)
                        : []
                    let urlMatches = hints.hasURLs
                        ? (Patterns.linkDetector?.matches(in: content, options: [], range: fullRange) ?? [])
                        : []
                    let cashuMatches = hints.hasCashu
                        ? Patterns.cashu.matches(in: content, options: [], range: fullRange)
                        : []
                    let lightningMatches = hints.hasLightning
                        ? Patterns.lightningScheme.matches(in: content, options: [], range: fullRange)
                        : []
                    let bolt11Matches = hints.hasLightning
                        ? Patterns.bolt11.matches(in: content, options: [], range: fullRange)
                        : []
                    let lnurlMatches = hints.hasLightning
                        ? Patterns.lnurl.matches(in: content, options: [], range: fullRange)
                        : []

                    let mentionRanges = mentionMatches.map { $0.range(at: 0) }
                    func overlapsMention(_ range: NSRange) -> Bool {
                        for mentionRange in mentionRanges where NSIntersectionRange(range, mentionRange).length > 0 {
                            return true
                        }
                        return false
                    }

                    func attachedToMention(_ range: NSRange) -> Bool {
                        if let swiftRange = Range(range, in: content), swiftRange.lowerBound > content.startIndex {
                            var index = content.index(before: swiftRange.lowerBound)
                            while true {
                                let character = content[index]
                                if character.isWhitespace || character.isNewline { break }
                                if character == "@" { return true }
                                if index == content.startIndex { break }
                                index = content.index(before: index)
                            }
                        }
                        return false
                    }

                    func isStandaloneHashtag(_ range: NSRange) -> Bool {
                        guard let swiftRange = Range(range, in: content) else { return false }
                        if swiftRange.lowerBound == content.startIndex { return true }
                        let previous = content.index(before: swiftRange.lowerBound)
                        return content[previous].isWhitespace || content[previous].isNewline
                    }

                    var allMatches: [(range: NSRange, type: String)] = []
                    for match in hashtagMatches
                    where !overlapsMention(match.range(at: 0))
                        && !attachedToMention(match.range(at: 0))
                        && isStandaloneHashtag(match.range(at: 0)) {
                        allMatches.append((match.range(at: 0), "hashtag"))
                    }
                    for match in mentionMatches {
                        allMatches.append((match.range(at: 0), "mention"))
                    }
                    for match in urlMatches where !overlapsMention(match.range) {
                        allMatches.append((match.range, "url"))
                    }
                    for match in cashuMatches where !overlapsMention(match.range(at: 0)) {
                        allMatches.append((match.range(at: 0), "cashu"))
                    }
                    for match in lightningMatches where !overlapsMention(match.range(at: 0)) {
                        allMatches.append((match.range(at: 0), "lightning"))
                    }

                    let occupied = urlMatches.map(\.range) + lightningMatches.map { $0.range(at: 0) }
                    func overlapsOccupied(_ range: NSRange) -> Bool {
                        for occupiedRange in occupied where NSIntersectionRange(range, occupiedRange).length > 0 {
                            return true
                        }
                        return false
                    }

                    for match in bolt11Matches
                    where !overlapsMention(match.range(at: 0)) && !overlapsOccupied(match.range(at: 0)) {
                        allMatches.append((match.range(at: 0), "bolt11"))
                    }
                    for match in lnurlMatches
                    where !overlapsMention(match.range(at: 0)) && !overlapsOccupied(match.range(at: 0)) {
                        allMatches.append((match.range(at: 0), "lnurl"))
                    }
                    allMatches.sort { $0.range.location < $1.range.location }

                    var lastEnd = content.startIndex

                    for (range, type) in allMatches {
                        guard let swiftRange = Range(range, in: content) else { continue }

                        if lastEnd < swiftRange.lowerBound {
                            let beforeText = String(content[lastEnd..<swiftRange.lowerBound])
                            if !beforeText.isEmpty {
                                var beforeFont: Font = isSelf
                                    ? .bitchatSystem(size: 14, weight: .bold, design: design)
                                    : .bitchatSystem(size: 14, design: design)
                                if isMentioned {
                                    beforeFont = beforeFont.bold()
                                }
                                let beforeStyle = AttributeContainer.chatStyle(
                                    foregroundColor: baseColor,
                                    font: beforeFont
                                )
                                result.append(AttributedString(beforeText).mergingAttributes(beforeStyle))
                            }
                        }

                        let matchText = String(content[swiftRange])
                        if type == "mention" {
                            let (mentionBase, mentionSuffix) = matchText.splitSuffix()
                            let isMentionToMe = matchesSelfMentionToken(matchText, selfTokens: selfTokens)

                            let mentionColor: Color = isMentionToMe ? selfColor : baseColor
                            let mentionStyle = AttributeContainer.chatStyle(
                                foregroundColor: mentionColor,
                                font: .bitchatSystem(
                                    size: 14,
                                    weight: isSelf ? .bold : .semibold,
                                    design: design
                                )
                            )
                            let at = "@"
                            result.append(AttributedString("\(at)").mergingAttributes(mentionStyle))
                            result.append(AttributedString(mentionBase).mergingAttributes(mentionStyle))
                            if !mentionSuffix.isEmpty {
                                var lightStyle = mentionStyle
                                lightStyle[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = mentionColor.opacity(0.6)
                                result.append(AttributedString(mentionSuffix).mergingAttributes(lightStyle))
                            }
                        } else if type == "hashtag" {
                            let token = String(matchText.dropFirst()).lowercased()
                            let isGeohash = (2...12).contains(token.count) && token.allSatisfy { Self.allowedGeohashChars.contains($0) }
                            let geohashURL = isGeohash ? URL(string: "bitchat://geohash/\(token)") : nil

                            let tagStyle = AttributeContainer.chatStyle(
                                foregroundColor: baseColor,
                                font: isSelf
                                    ? .bitchatSystem(size: 14, weight: .bold, design: design)
                                    : .bitchatSystem(size: 14, design: design),
                                link: geohashURL,
                                underlineStyle: geohashURL != nil ? .single : nil
                            )
                            result.append(AttributedString(matchText).mergingAttributes(tagStyle))
                        } else if type == "cashu" || type == "lightning" || type == "bolt11" || type == "lnurl" {
                            let spacer = AttributeContainer.chatStyle(
                                foregroundColor: baseColor,
                                font: isSelf
                                    ? .bitchatSystem(size: 14, weight: .bold, design: design)
                                    : .bitchatSystem(size: 14, design: design)
                            )
                            result.append(AttributedString(" ").mergingAttributes(spacer))
                        } else {
                            let isURL = type == "url"
                            let matchStyle = AttributeContainer.chatStyle(
                                foregroundColor: isURL ? (isSelf ? selfColor : .blue) : nil,
                                font: .bitchatSystem(
                                    size: 14,
                                    weight: isSelf ? .bold : .semibold,
                                    design: design
                                ),
                                link: isURL ? MessageFormattingEngine.linkURL(for: matchText) : nil,
                                underlineStyle: isURL ? .single : nil
                            )
                            result.append(AttributedString(matchText).mergingAttributes(matchStyle))
                        }

                        if lastEnd < swiftRange.upperBound {
                            lastEnd = swiftRange.upperBound
                        }
                    }

                    if lastEnd < content.endIndex {
                        let remainingText = String(content[lastEnd...])
                        var remainingFont: Font = isSelf
                            ? .bitchatSystem(size: 14, weight: .bold, design: design)
                            : .bitchatSystem(size: 14, design: design)
                        if isMentioned {
                            remainingFont = remainingFont.bold()
                        }
                        let remainingStyle = AttributeContainer.chatStyle(
                            foregroundColor: baseColor,
                            font: remainingFont
                        )
                        result.append(AttributedString(remainingText).mergingAttributes(remainingStyle))
                    }
                }
            }

            let timestamp = AttributedString(" [\(message.formattedTimestamp)]")
            let timestampStyle = AttributeContainer.chatStyle(
                foregroundColor: Color.gray.opacity(0.7),
                font: .bitchatSystem(size: 10, design: design)
            )
            result.append(timestamp.mergingAttributes(timestampStyle))
        } else {
            let contentStyle = AttributeContainer.chatStyle(
                foregroundColor: Color.gray,
                font: .bitchatSystem(size: 12, design: design).italic()
            )
            let content = AttributedString("* \(message.content) *")
            result.append(content.mergingAttributes(contentStyle))

            let timestamp = AttributedString(" [\(message.formattedTimestamp)]")
            let timestampStyle = AttributeContainer.chatStyle(
                foregroundColor: Color.gray.opacity(0.5),
                font: .bitchatSystem(size: 10, design: design)
            )
            result.append(timestamp.mergingAttributes(timestampStyle))
        }

        MessageRenderCache.shared.setFormattedText(result, for: message, isDark: isDark, isSelf: isSelf, variant: cacheVariant)
        return result
    }

    /// Prefix of the header's formatted-text cache variants. No full-text
    /// variant starts with it, so the two caches can't collide.
    static let headerCacheNamespace = "hdr:"
    /// Prefix for modern Liquid Glass bubble body formatting (no `<@name>` or inline timestamp).
    static let bodyCacheNamespace = "body:"
    /// Prefix for modern Liquid Glass sender labels (no `<@` or `>` brackets).
    static let modernHeaderCacheNamespace = "mhdr:"

    /// Formats a sender label without IRC `<@` / `>` brackets for modern
    /// Liquid Glass chat bubbles (clean display name + muted `#suffix` + verified seal).
    func formatModernSenderName(_ message: BitchatMessage, colorScheme: ColorScheme, theme: AppTheme = .liquidGlass) -> AttributedString {
        let design = theme.bodyFontDesign
        let isSelf = isSelfMessage(message)
        let isDark = colorScheme == .dark
        let isVerifiedSender = !isSelf && isVerifiedSender(of: message)
        let baseColor: Color = isSelf ? PeerColorContrast.selfColor(isDark: isDark) : peerColor(for: message, isDark: isDark)
        let cacheVariant = Self.modernHeaderCacheNamespace + theme.formatCacheVariant + (isVerifiedSender ? "-vf" : "")
            + "|\(baseColor.hashValue)"
        if let cached = MessageRenderCache.shared.formattedText(for: message, isDark: isDark, isSelf: isSelf, variant: cacheVariant) {
            return cached
        }

        var result = AttributedString()
        let (baseName, suffix) = message.sender.splitSuffix()
        let senderLink = message.senderPeerID.flatMap { URL(string: "bitchat://user/\($0.toPercentEncoded())") }
        let senderStyle = AttributeContainer.chatStyle(
            foregroundColor: baseColor,
            font: .bitchatSystem(size: 12, weight: .semibold, design: design),
            link: senderLink
        )

        result.append(AttributedString(baseName).mergingAttributes(senderStyle))
        if !suffix.isEmpty {
            var suffixStyle = senderStyle
            suffixStyle[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = baseColor.opacity(0.6)
            suffixStyle[AttributeScopes.SwiftUIAttributes.FontAttribute.self] = .bitchatSystem(size: 11, weight: .medium, design: design)
            result.append(AttributedString(suffix).mergingAttributes(suffixStyle))
        }
        if isVerifiedSender, !message.isPrivate {
            appendVerifiedSeal(to: &result, baseColor: baseColor, design: design)
        }
        MessageRenderCache.shared.setFormattedText(result, for: message, isDark: isDark, isSelf: isSelf, variant: cacheVariant)
        return result
    }

    /// Formats only the message body (no `<@name>` prefix and no inline `[HH:mm]`
    /// suffix) for modern Liquid Glass chat bubbles while preserving rich
    /// mentions, clickable geohash hashtags, links, and Cashu/Lightning spacing.
    func formatMessageBody(_ message: BitchatMessage, colorScheme: ColorScheme, theme: AppTheme = .liquidGlass) -> AttributedString {
        guard let viewModel else { return AttributedString(message.content) }
        let design = theme.bodyFontDesign
        let isSelf = isSelfMessage(message)
        let isDark = colorScheme == .dark
        let palette = theme.palette(for: colorScheme)
        let bodyColor: Color = isSelf ? palette.accentForeground : palette.primary
        let linkColor: Color = isSelf ? palette.accentForeground : palette.accentBlue
        let mentionHighlightColor: Color = isSelf ? palette.accentForeground : PeerColorContrast.selfColor(isDark: isDark)
        let mayContainMention = (message.mentions?.isEmpty == false)
            || message.content.utf8.contains(UInt8(ascii: "@"))
        let (selfTokens, mentionCacheTag) = mayContainMention
            ? selfMentionContext(for: message)
            : ([], "")
        let cacheVariant = Self.bodyCacheNamespace + theme.formatCacheVariant
            + "|\(bodyColor.hashValue)|" + viewModel.nickname + mentionCacheTag
        if let cached = MessageRenderCache.shared.formattedText(for: message, isDark: isDark, isSelf: isSelf, variant: cacheVariant) {
            return cached
        }

        let content = MessageInteractionCodec.parseReply(from: message.content)?.body ?? message.content
        var result = AttributedString()

        if let action = message.publicActionBody {
            let actionStyle = AttributeContainer.chatStyle(
                foregroundColor: bodyColor,
                font: .bitchatSystem(size: 15, design: design).italic()
            )
            result.append(AttributedString(action).mergingAttributes(actionStyle))
        } else if content.isOversizedForRichFormatting() {
            let plainStyle = AttributeContainer.chatStyle(
                foregroundColor: bodyColor,
                font: .bitchatSystem(size: 15, design: design)
            )
            result.append(AttributedString(content).mergingAttributes(plainStyle))
        } else {
            let hints = MessageFormattingEngine.scanContentHints(in: content)
            let isMentioned = isMessageMentioningSelf(message.mentions, selfTokens: selfTokens)

            if !hints.any {
                let plainStyle = AttributeContainer.chatStyle(
                    foregroundColor: bodyColor,
                    font: .bitchatSystem(size: 15, weight: isMentioned ? .semibold : .regular, design: design)
                )
                result.append(AttributedString(content).mergingAttributes(plainStyle))
            } else {
                let nsContent = content as NSString
                let fullRange = NSRange(location: 0, length: nsContent.length)

                let hashtagMatches = hints.hasHashtags
                    ? Patterns.hashtag.matches(in: content, options: [], range: fullRange)
                    : []
                let mentionMatches = hints.hasMentions
                    ? Patterns.mention.matches(in: content, options: [], range: fullRange)
                    : []
                let urlMatches = hints.hasURLs
                    ? (Patterns.linkDetector?.matches(in: content, options: [], range: fullRange) ?? [])
                    : []
                let cashuMatches = hints.hasCashu
                    ? Patterns.cashu.matches(in: content, options: [], range: fullRange)
                    : []
                let lightningMatches = hints.hasLightning
                    ? Patterns.lightningScheme.matches(in: content, options: [], range: fullRange)
                    : []
                let bolt11Matches = hints.hasLightning
                    ? Patterns.bolt11.matches(in: content, options: [], range: fullRange)
                    : []
                let lnurlMatches = hints.hasLightning
                    ? Patterns.lnurl.matches(in: content, options: [], range: fullRange)
                    : []

                let mentionRanges = mentionMatches.map { $0.range(at: 0) }
                func overlapsMention(_ range: NSRange) -> Bool {
                    for mentionRange in mentionRanges where NSIntersectionRange(range, mentionRange).length > 0 {
                        return true
                    }
                    return false
                }
                func attachedToMention(_ range: NSRange) -> Bool {
                    if let swiftRange = Range(range, in: content), swiftRange.lowerBound > content.startIndex {
                        var index = content.index(before: swiftRange.lowerBound)
                        while true {
                            let character = content[index]
                            if character.isWhitespace || character.isNewline { break }
                            if character == "@" { return true }
                            if index == content.startIndex { break }
                            index = content.index(before: index)
                        }
                    }
                    return false
                }
                func isStandaloneHashtag(_ range: NSRange) -> Bool {
                    guard let swiftRange = Range(range, in: content) else { return false }
                    if swiftRange.lowerBound == content.startIndex { return true }
                    let previous = content.index(before: swiftRange.lowerBound)
                    return content[previous].isWhitespace || content[previous].isNewline
                }

                var allMatches: [(range: NSRange, type: String)] = []
                for match in hashtagMatches
                where !overlapsMention(match.range(at: 0))
                    && !attachedToMention(match.range(at: 0))
                    && isStandaloneHashtag(match.range(at: 0)) {
                    allMatches.append((match.range(at: 0), "hashtag"))
                }
                for match in mentionMatches {
                    allMatches.append((match.range(at: 0), "mention"))
                }
                for match in urlMatches where !overlapsMention(match.range) {
                    allMatches.append((match.range, "url"))
                }
                for match in cashuMatches where !overlapsMention(match.range(at: 0)) {
                    allMatches.append((match.range(at: 0), "cashu"))
                }
                for match in lightningMatches where !overlapsMention(match.range(at: 0)) {
                    allMatches.append((match.range(at: 0), "lightning"))
                }
                let occupied = urlMatches.map(\.range) + lightningMatches.map { $0.range(at: 0) }
                func overlapsOccupied(_ range: NSRange) -> Bool {
                    for occupiedRange in occupied where NSIntersectionRange(range, occupiedRange).length > 0 {
                        return true
                    }
                    return false
                }
                for match in bolt11Matches where !overlapsMention(match.range(at: 0)) && !overlapsOccupied(match.range(at: 0)) {
                    allMatches.append((match.range(at: 0), "bolt11"))
                }
                for match in lnurlMatches where !overlapsMention(match.range(at: 0)) && !overlapsOccupied(match.range(at: 0)) {
                    allMatches.append((match.range(at: 0), "lnurl"))
                }
                allMatches.sort { $0.range.location < $1.range.location }

                var lastEnd = content.startIndex
                for (range, type) in allMatches {
                    guard let swiftRange = Range(range, in: content) else { continue }
                    if lastEnd < swiftRange.lowerBound {
                        let beforeText = String(content[lastEnd..<swiftRange.lowerBound])
                        if !beforeText.isEmpty {
                            let beforeStyle = AttributeContainer.chatStyle(
                                foregroundColor: bodyColor,
                                font: .bitchatSystem(size: 15, weight: isMentioned ? .semibold : .regular, design: design)
                            )
                            result.append(AttributedString(beforeText).mergingAttributes(beforeStyle))
                        }
                    }

                    let matchText = String(content[swiftRange])
                    if type == "mention" {
                        let (mentionBase, mentionSuffix) = matchText.splitSuffix()
                        let isMentionToMe = matchesSelfMentionToken(matchText, selfTokens: selfTokens)

                        let color: Color = isMentionToMe ? mentionHighlightColor : linkColor
                        let mentionStyle = AttributeContainer.chatStyle(
                            foregroundColor: color,
                            font: .bitchatSystem(size: 15, weight: .semibold, design: design)
                        )
                        result.append(AttributedString("@" + mentionBase).mergingAttributes(mentionStyle))
                        if !mentionSuffix.isEmpty {
                            var lightStyle = mentionStyle
                            lightStyle[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = color.opacity(0.65)
                            result.append(AttributedString(mentionSuffix).mergingAttributes(lightStyle))
                        }
                    } else if type == "hashtag" {
                        let token = String(matchText.dropFirst()).lowercased()
                        let isGeohash = (2...12).contains(token.count) && token.allSatisfy { Self.allowedGeohashChars.contains($0) }
                        let geohashURL = isGeohash ? URL(string: "bitchat://geohash/\(token)") : nil
                        let tagStyle = AttributeContainer.chatStyle(
                            foregroundColor: isGeohash ? linkColor : bodyColor,
                            font: .bitchatSystem(size: 15, weight: isGeohash ? .medium : .regular, design: design),
                            link: geohashURL,
                            underlineStyle: geohashURL != nil ? .single : nil
                        )
                        result.append(AttributedString(matchText).mergingAttributes(tagStyle))
                    } else if type == "cashu" || type == "lightning" || type == "bolt11" || type == "lnurl" {
                        let spacer = AttributeContainer.chatStyle(
                            foregroundColor: bodyColor,
                            font: .bitchatSystem(size: 15, design: design)
                        )
                        result.append(AttributedString(" ").mergingAttributes(spacer))
                    } else {
                        let isURL = type == "url"
                        let matchStyle = AttributeContainer.chatStyle(
                            foregroundColor: isURL ? linkColor : bodyColor,
                            font: .bitchatSystem(size: 15, weight: .medium, design: design),
                            link: isURL ? MessageFormattingEngine.linkURL(for: matchText) : nil,
                            underlineStyle: isURL ? .single : nil
                        )
                        result.append(AttributedString(matchText).mergingAttributes(matchStyle))
                    }

                    if lastEnd < swiftRange.upperBound {
                        lastEnd = swiftRange.upperBound
                    }
                }

                if lastEnd < content.endIndex {
                    let remainingText = String(content[lastEnd...])
                    let remainingStyle = AttributeContainer.chatStyle(
                        foregroundColor: bodyColor,
                        font: .bitchatSystem(size: 15, weight: isMentioned ? .semibold : .regular, design: design)
                    )
                    result.append(AttributedString(remainingText).mergingAttributes(remainingStyle))
                }
            }
        }

        MessageRenderCache.shared.setFormattedText(result, for: message, isDark: isDark, isSelf: isSelf, variant: cacheVariant)
        return result
    }

    func formatMessageHeader(_ message: BitchatMessage, colorScheme: ColorScheme, theme: AppTheme = .matrix) -> AttributedString {
        let design = theme.bodyFontDesign
        let isSelf = isSelfMessage(message)

        let isDark = colorScheme == .dark
        let isVerifiedSender = !isSelf && isVerifiedSender(of: message)
        let baseColor: Color = isSelf ? PeerColorContrast.selfColor(isDark: isDark) : peerColor(for: message, isDark: isDark)
        // Same key ingredients as the full-text cache, minus my nickname (a
        // header has no mentions), in a namespace of its own so a header and
        // a full text never answer each other's lookups.
        let cacheVariant = Self.headerCacheNamespace + theme.formatCacheVariant + (isVerifiedSender ? "-vf" : "")
            + "|\(baseColor.hashValue)"
        if let cachedHeader = MessageRenderCache.shared.formattedText(for: message, isDark: isDark, isSelf: isSelf, variant: cacheVariant) {
            return cachedHeader
        }

        if message.sender == "system" {
            let style = AttributeContainer.chatStyle(
                foregroundColor: baseColor,
                font: .bitchatSystem(size: 14, weight: .medium, design: design)
            )
            let header = AttributedString(message.sender).mergingAttributes(style)
            MessageRenderCache.shared.setFormattedText(header, for: message, isDark: isDark, isSelf: isSelf, variant: cacheVariant)
            return header
        }

        var result = AttributedString()
        let (baseName, suffix) = message.sender.splitSuffix()
        let senderLink = message.senderPeerID.flatMap { URL(string: "bitchat://user/\($0.toPercentEncoded())") }
        let senderStyle = AttributeContainer.chatStyle(
            foregroundColor: baseColor,
            font: .bitchatSystem(size: 14, weight: isSelf ? .bold : .medium, design: design),
            link: senderLink
        )

        result.append(AttributedString("<@").mergingAttributes(senderStyle))
        result.append(AttributedString(baseName).mergingAttributes(senderStyle))
        if !suffix.isEmpty {
            var suffixStyle = senderStyle
            suffixStyle[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = baseColor.opacity(0.6)
            result.append(AttributedString(suffix).mergingAttributes(suffixStyle))
        }
        if isVerifiedSender, !message.isPrivate {
            appendVerifiedSeal(to: &result, baseColor: baseColor, design: design)
        }
        result.append(AttributedString("> ").mergingAttributes(senderStyle))
        MessageRenderCache.shared.setFormattedText(result, for: message, isDark: isDark, isSelf: isSelf, variant: cacheVariant)
        return result
    }

    func isSelfMessage(_ message: BitchatMessage) -> Bool {
        guard let viewModel else { return false }
        if let spid = message.senderPeerID {
            if case .location(let channel) = viewModel.activeChannel, spid.isGeoChat {
                if let myGeo = viewModel.geohashIdentity(for: channel.geohash) {
                    let ownPeerID: PeerID
                    if let cached = cachedOwnGeoChatPeerID, cached.publicKey == myGeo.publicKey {
                        ownPeerID = cached.peerID
                    } else {
                        let derived = PeerID(nostr: myGeo.publicKeyHex)
                        cachedOwnGeoChatPeerID = (myGeo.publicKey, derived)
                        ownPeerID = derived
                    }
                    return spid == ownPeerID
                }
            }
            return spid == viewModel.meshService.myPeerID
        }
        if message.sender == viewModel.nickname { return true }
        if message.sender.hasPrefix(viewModel.nickname + "#") { return true }
        return false
    }

    func colorForNostrPubkey(_ pubkeyHexLowercased: String, isDark: Bool) -> Color {
        getNostrPaletteColor(for: pubkeyHexLowercased.lowercased(), isDark: isDark)
    }

    func colorForMeshPeer(id peerID: PeerID, isDark: Bool) -> Color {
        getPeerPaletteColor(for: peerID, isDark: isDark)
    }

    /// Resolves the assigned palette color for any `PeerID` (Nostr GeoDM /
    /// geochat vs Bluetooth mesh) so avatars and chat messages always match.
    func colorForPeer(id peerID: PeerID, isDark: Bool) -> Color {
        if peerID.isGeoDM || peerID.isGeoChat {
            let full = viewModel?.fullNostrHex(forSenderPeerID: peerID)?.lowercased()
                ?? viewModel?.nostrKeyMapping[peerID]?.lowercased()
                ?? peerID.bare.lowercased()
            return getNostrPaletteColor(for: full, isDark: isDark)
        }
        return getPeerPaletteColor(for: peerID, isDark: isDark)
    }

    /// Resolves a quoted sender's color by matching self, active mesh peers,
    /// active geohash participants, or deterministic seed fallback.
    func colorForSenderName(_ senderName: String, isDark: Bool) -> Color {
        let trimmed = senderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let viewModel else {
            return Color(peerSeed: trimmed.lowercased(), isDark: isDark)
        }
        let (baseName, _) = trimmed.splitSuffix()
        let normalizedBase = baseName.normalizedNickname
        let myNormalized = viewModel.nickname.normalizedNickname
        if trimmed == viewModel.nickname || normalizedBase == myNormalized {
            return PeerColorContrast.selfColor(isDark: isDark)
        }

        ensureSenderNameIndexes()

        if let peerID = meshPeerByExactName[trimmed] ?? meshPeerByNormalizedName[normalizedBase] {
            return getPeerPaletteColor(for: peerID, isDark: isDark)
        }
        if let pubkeyHex = nostrHexByExactName[trimmed] ?? nostrHexByNormalizedName[normalizedBase] {
            return getNostrPaletteColor(for: pubkeyHex, isDark: isDark)
        }
        return Color(peerSeed: trimmed.lowercased(), isDark: isDark)
    }

    private func ensureSenderNameIndexes() {
        guard let viewModel else { return }
        let meshRev = viewModel.meshPeerDisplayNameRevision
        if meshNameIndexRevision != meshRev {
            meshNameIndexRevision = meshRev
            meshPeerByExactName.removeAll(keepingCapacity: true)
            meshPeerByNormalizedName.removeAll(keepingCapacity: true)
            for peer in viewModel.allPeers {
                if meshPeerByExactName[peer.nickname] == nil {
                    meshPeerByExactName[peer.nickname] = peer.peerID
                }
                let norm = peer.nickname.normalizedNickname
                if meshPeerByNormalizedName[norm] == nil {
                    meshPeerByNormalizedName[norm] = peer.peerID
                }
            }
        }
        let tracker = viewModel.participantTracker
        let nostrRev = tracker.visibleDisplayNameRevision
        if nostrNameIndexRevision != nostrRev {
            nostrNameIndexRevision = nostrRev
            nostrHexByExactName.removeAll(keepingCapacity: true)
            nostrHexByNormalizedName.removeAll(keepingCapacity: true)
            for person in tracker.visiblePeople {
                let hex = person.id.lowercased()
                if nostrHexByExactName[person.displayName] == nil {
                    nostrHexByExactName[person.displayName] = hex
                }
                let (personBase, _) = person.displayName.splitSuffix()
                let norm = personBase.normalizedNickname
                if nostrHexByNormalizedName[norm] == nil {
                    nostrHexByNormalizedName[norm] = hex
                }
            }
        }
    }
}

private extension ChatMessageFormatter {
    /// Whether the message sender has a fingerprint the user has verified.
    /// Used for the in-chat seal next to `<@name>` so verification is visible
    /// without opening the fingerprint sheet (#1439).
    func isVerifiedSender(of message: BitchatMessage) -> Bool {
        guard let viewModel,
              let peerID = message.senderPeerID,
              let fingerprint = viewModel.getFingerprint(for: peerID) else {
            return false
        }
        return viewModel.peerIdentityStore.isVerified(fingerprint)
    }

    func appendVerifiedSeal(
        to result: inout AttributedString,
        baseColor: Color,
        design: Font.Design
    ) {
        // Match the peer-list verified seal: filled checkmark in the sender tint.
        let sealStyle = AttributeContainer.chatStyle(
            foregroundColor: baseColor,
            font: .bitchatSystem(size: 11, weight: .semibold, design: design)
        )
        result.append(AttributedString(" ✓").mergingAttributes(sealStyle))
    }

    func peerColor(for message: BitchatMessage, isDark: Bool) -> Color {
        if let spid = message.senderPeerID {
            if spid.isGeoChat || spid.isGeoDM {
                let full = viewModel?.nostrKeyMapping[spid]?.lowercased() ?? spid.bare.lowercased()
                return getNostrPaletteColor(for: full, isDark: isDark)
            } else if spid.id.count == 16 {
                return getPeerPaletteColor(for: spid, isDark: isDark)
            } else {
                return getPeerPaletteColor(for: PeerID(str: spid.id.lowercased()), isDark: isDark)
            }
        }
        return Color(peerSeed: message.sender.lowercased(), isDark: isDark)
    }

    func meshSeed(for peerID: PeerID) -> String {
        if let full = viewModel?.cachedStablePeerID(for: peerID)?.id.lowercased() {
            return "noise:" + full
        }
        return peerID.id.lowercased()
    }

    func getPeerPaletteColor(for peerID: PeerID, isDark: Bool) -> Color {
        if let viewModel, peerID == viewModel.meshService.myPeerID {
            return PeerColorContrast.selfColor(isDark: isDark)
        }

        ensureMeshPalette()
        if let color = meshPalette.color(for: peerID.id, isDark: isDark) {
            return color
        }
        return Color(peerSeed: meshSeed(for: peerID), isDark: isDark)
    }

    func ensureMeshPalette() {
        guard let viewModel else { return }
        let myID = viewModel.meshService.myPeerID
        let key = MeshPaletteKey(
            membershipRevision: viewModel.meshPeerMembershipRevision,
            stablePeerRevision: viewModel.peerIdentityStore.stablePeerMappingRevision,
            myPeerID: myID
        )
        guard key != meshPaletteKey else { return }
        meshPaletteKey = key

        var seeds: [String: String] = [:]
        for peer in viewModel.allPeers where peer.peerID != myID {
            seeds[peer.peerID.id] = meshSeed(for: peer.peerID)
        }
        meshPalette.ensurePalette(for: seeds)
    }

    func getNostrPaletteColor(for pubkeyHexLowercased: String, isDark: Bool) -> Color {
        let myHex = currentGeohashIdentityHex()
        if let myHex, pubkeyHexLowercased == myHex {
            return PeerColorContrast.selfColor(isDark: isDark)
        }

        ensureNostrPalette(excluding: myHex)
        if let color = nostrPalette.color(for: pubkeyHexLowercased, isDark: isDark) {
            return color
        }
        return Color(peerSeed: "nostr:" + pubkeyHexLowercased, isDark: isDark)
    }

    /// Seeds the palette from the tracker's published roster, and only when
    /// its membership changed. Rebuilding it from a fresh roster scan per
    /// lookup made every people-sheet render O(N²) in the participant count.
    func ensureNostrPalette(excluding myHex: String?) {
        guard let viewModel else { return }
        let tracker = viewModel.participantTracker
        let key = NostrPaletteKey(
            membershipRevision: tracker.visibleMembershipRevision,
            excludedHex: myHex
        )
        guard key != nostrPaletteKey else { return }
        nostrPaletteKey = key

        var seeds: [String: String] = [:]
        let excluded = myHex ?? ""
        for person in tracker.visiblePeople where person.id != excluded {
            seeds[person.id] = "nostr:" + person.id
        }
        nostrPalette.ensurePalette(for: seeds)
    }

    func currentGeohashIdentityHex() -> String? {
        guard let viewModel else { return nil }
        if case .location(let channel) = viewModel.activeChannel,
           let identity = viewModel.geohashIdentity(for: channel.geohash) {
            return identity.publicKeyHex.lowercased()
        }
        return nil
    }

    func selfMentionContext(for message: BitchatMessage) -> (tokens: Set<String>, cacheTag: String) {
        guard let viewModel else { return ([], "") }
        let myNickname = viewModel.nickname.normalizedNickname.lowercased()
        guard !myNickname.isEmpty else { return ([], "") }

        let useGeohashIdentity: Bool
        if let senderPeerID = message.senderPeerID {
            useGeohashIdentity = senderPeerID.isGeoChat
        } else if case .location = viewModel.activeChannel {
            useGeohashIdentity = true
        } else {
            useGeohashIdentity = false
        }

        if useGeohashIdentity {
            let suffix: String?
            if let hex = currentGeohashIdentityHex() {
                suffix = String(hex.suffix(4))
            } else if let geohash = viewModel.currentGeohash,
                      let identity = viewModel.geohashIdentity(for: geohash) {
                suffix = String(identity.publicKeyHex.suffix(4)).lowercased()
            } else {
                suffix = nil
            }
            var tokens: Set<String> = [myNickname]
            if let suffix, !suffix.isEmpty {
                tokens.insert(myNickname + "#" + suffix)
            }
            return (tokens, "|g:\(suffix ?? "")")
        }

        let key = MeshMentionKey(
            revision: viewModel.meshPeerDisplayNameRevision,
            nickname: myNickname,
            peerID: viewModel.meshService.myPeerID
        )
        guard meshMentionKey != key else { return meshMentionContext }
        let hasCollision = viewModel.meshService.getPeerNicknames().values.contains {
            let normalized = $0.normalizedNickname.lowercased()
            let (base, suffix) = normalized.splitSuffix()
            return normalized == myNickname || (!suffix.isEmpty && base == myNickname)
        }
        let prefix = String(key.peerID.id.prefix(4)).lowercased()
        var tokens: Set<String> = hasCollision ? [] : [myNickname]
        if !prefix.isEmpty {
            tokens.insert(myNickname + "#" + prefix)
        }
        meshMentionKey = key
        meshMentionContext = (tokens, "|m:\(prefix):\(hasCollision ? 1 : 0)")
        return meshMentionContext
    }

    func matchesSelfMentionToken(_ matchText: String, selfTokens: Set<String>) -> Bool {
        guard !selfTokens.isEmpty else { return false }
        let rawToken = matchText.hasPrefix("@") ? String(matchText.dropFirst()) : matchText
        return selfTokens.contains(rawToken.normalizedNickname.lowercased())
    }

    func isMessageMentioningSelf(_ mentions: [String]?, selfTokens: Set<String>) -> Bool {
        guard let mentions, !mentions.isEmpty, !selfTokens.isEmpty else { return false }
        return mentions.contains { selfTokens.contains($0.normalizedNickname.lowercased()) }
    }
}

private extension AttributeContainer {
    static func chatStyle(
        foregroundColor: Color? = nil,
        font: Font,
        link: URL? = nil,
        underlineStyle: Text.LineStyle? = nil
    ) -> AttributeContainer {
        var container = AttributeContainer()
        if let foregroundColor {
            container[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = foregroundColor
        }
        container[AttributeScopes.SwiftUIAttributes.FontAttribute.self] = font
        if let link {
            container[AttributeScopes.FoundationAttributes.LinkAttribute.self] = link
        }
        if let underlineStyle {
            container[AttributeScopes.SwiftUIAttributes.UnderlineStyleAttribute.self] = underlineStyle
        }
        return container
    }
}
