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
        meshNameIndexRevision = .max
        meshPeerByExactName.removeAll(keepingCapacity: false)
        meshPeerByNormalizedName.removeAll(keepingCapacity: false)
        nostrNameIndexRevision = .max
        nostrHexByExactName.removeAll(keepingCapacity: false)
        nostrHexByNormalizedName.removeAll(keepingCapacity: false)
        meshPalette.reset()
        nostrPalette.reset()
    }

    private enum RichTokenKind {
        case hashtag
        case mention
        case url
        case paymentSpacer
    }

    private struct RichToken {
        let location: Int
        let range: Range<String.Index>
        let kind: RichTokenKind
    }

    private struct BodyAppearance {
        let isSelf: Bool
        let design: Font.Design
        let fontSize: CGFloat
        let plainColor: Color
        let plainWeight: Font.Weight
        let mentionBodyUsesBoldMethod: Bool
        let actionFont: Font
        let oversizedFont: Font
        let hashtagGeohashColor: Color
        let hashtagGeohashWeight: Font.Weight
        let hashtagPlainWeight: Font.Weight
        let mentionSelfColor: Color
        let mentionPeerColor: Color
        let mentionWeight: Font.Weight
        let mentionSuffixOpacity: Double
        let urlColor: Color
        let urlWeight: Font.Weight
    }

    func formatMessageAsText(_ message: BitchatMessage, colorScheme: ColorScheme, theme: AppTheme = .matrix) -> AttributedString {
        guard let viewModel else { return AttributedString(message.content) }
        let design = theme.bodyFontDesign
        let isSelf = isSelfMessage(message)

        let isDark = colorScheme == .dark
        let isVerifiedSender = !isSelf && isVerifiedSender(of: message)
        let selfColor = PeerColorContrast.selfColor(isDark: isDark)
        let baseColor: Color = isSelf ? selfColor : peerColor(for: message, isDark: isDark)
        // The text shows the sender's color and highlights mentions of my
        // nickname. Both can change after the first draw (a geochat sender
        // joins the roster; a rename), so both are part of the key. The
        // cache lives in memory only, so the color's hash can stand for it.
        let cacheVariant = theme.formatCacheVariant + (isVerifiedSender ? "-vf" : "")
            + "|\(baseColor.hashValue)|" + viewModel.nickname
        if let cachedText = message.getCachedFormattedText(isDark: isDark, isSelf: isSelf, variant: cacheVariant) {
            return cachedText
        }

        var result = AttributedString()

        if message.sender != "system" {
            appendSenderLabel(
                to: &result,
                for: message,
                baseColor: baseColor,
                fontSize: 14,
                weight: isSelf ? .bold : .medium,
                includeBrackets: true,
                isVerifiedSender: isVerifiedSender,
                design: design
            )

            let appearance = BodyAppearance(
                isSelf: isSelf,
                design: design,
                fontSize: 14,
                plainColor: baseColor,
                plainWeight: isSelf ? .bold : .regular,
                mentionBodyUsesBoldMethod: true,
                actionFont: .bitchatSystem(size: 14, design: design).italic(),
                oversizedFont: isSelf
                    ? .bitchatSystem(size: 14, weight: .bold, design: design)
                    : .bitchatSystem(size: 14, design: design),
                hashtagGeohashColor: baseColor,
                hashtagGeohashWeight: isSelf ? .bold : .regular,
                hashtagPlainWeight: isSelf ? .bold : .regular,
                mentionSelfColor: selfColor,
                mentionPeerColor: baseColor,
                mentionWeight: isSelf ? .bold : .semibold,
                mentionSuffixOpacity: 0.6,
                urlColor: isSelf ? selfColor : .blue,
                urlWeight: isSelf ? .bold : .semibold
            )
            appendFormattedBody(to: &result, for: message, appearance: appearance)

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

        message.setCachedFormattedText(result, isDark: isDark, isSelf: isSelf, variant: cacheVariant)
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
        if let cached = message.getCachedFormattedText(isDark: isDark, isSelf: isSelf, variant: cacheVariant) {
            return cached
        }

        var result = AttributedString()
        appendSenderLabel(
            to: &result,
            for: message,
            baseColor: baseColor,
            fontSize: 12,
            weight: .semibold,
            suffixFont: .bitchatSystem(size: 11, weight: .medium, design: design),
            includeBrackets: false,
            isVerifiedSender: isVerifiedSender,
            design: design
        )
        message.setCachedFormattedText(result, isDark: isDark, isSelf: isSelf, variant: cacheVariant)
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
        let cacheVariant = Self.bodyCacheNamespace + theme.formatCacheVariant
            + "|\(bodyColor.hashValue)|" + viewModel.nickname
        if let cached = message.getCachedFormattedText(isDark: isDark, isSelf: isSelf, variant: cacheVariant) {
            return cached
        }

        var result = AttributedString()
        let appearance = BodyAppearance(
            isSelf: isSelf,
            design: design,
            fontSize: 15,
            plainColor: bodyColor,
            plainWeight: .regular,
            mentionBodyUsesBoldMethod: false,
            actionFont: .bitchatSystem(size: 15, design: design).italic(),
            oversizedFont: .bitchatSystem(size: 15, design: design),
            hashtagGeohashColor: linkColor,
            hashtagGeohashWeight: .medium,
            hashtagPlainWeight: .regular,
            mentionSelfColor: mentionHighlightColor,
            mentionPeerColor: linkColor,
            mentionWeight: .semibold,
            mentionSuffixOpacity: 0.65,
            urlColor: linkColor,
            urlWeight: .medium
        )
        appendFormattedBody(to: &result, for: message, appearance: appearance)

        message.setCachedFormattedText(result, isDark: isDark, isSelf: isSelf, variant: cacheVariant)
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
        if let cachedHeader = message.getCachedFormattedText(isDark: isDark, isSelf: isSelf, variant: cacheVariant) {
            return cachedHeader
        }

        if message.sender == "system" {
            let style = AttributeContainer.chatStyle(
                foregroundColor: baseColor,
                font: .bitchatSystem(size: 14, weight: .medium, design: design)
            )
            let header = AttributedString(message.sender).mergingAttributes(style)
            message.setCachedFormattedText(header, isDark: isDark, isSelf: isSelf, variant: cacheVariant)
            return header
        }

        var result = AttributedString()
        appendSenderLabel(
            to: &result,
            for: message,
            baseColor: baseColor,
            fontSize: 14,
            weight: isSelf ? .bold : .medium,
            includeBrackets: true,
            isVerifiedSender: isVerifiedSender,
            design: design
        )
        message.setCachedFormattedText(result, isDark: isDark, isSelf: isSelf, variant: cacheVariant)
        return result
    }

    private func appendSenderLabel(
        to result: inout AttributedString,
        for message: BitchatMessage,
        baseColor: Color,
        fontSize: CGFloat,
        weight: Font.Weight,
        suffixFont: Font? = nil,
        includeBrackets: Bool,
        isVerifiedSender: Bool,
        design: Font.Design
    ) {
        let (baseName, suffix) = message.sender.splitSuffix()
        let senderLink = message.senderPeerID.flatMap { URL(string: "bitchat://user/\($0.toPercentEncoded())") }
        let senderStyle = AttributeContainer.chatStyle(
            foregroundColor: baseColor,
            font: .bitchatSystem(size: fontSize, weight: weight, design: design),
            link: senderLink
        )

        if includeBrackets {
            result.append(AttributedString("<@").mergingAttributes(senderStyle))
        }
        result.append(AttributedString(baseName).mergingAttributes(senderStyle))
        if !suffix.isEmpty {
            var suffixStyle = senderStyle
            suffixStyle[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = baseColor.opacity(0.6)
            if let suffixFont {
                suffixStyle[AttributeScopes.SwiftUIAttributes.FontAttribute.self] = suffixFont
            }
            result.append(AttributedString(suffix).mergingAttributes(suffixStyle))
        }
        if isVerifiedSender, !message.isPrivate {
            appendVerifiedSeal(to: &result, baseColor: baseColor, design: design)
        }
        if includeBrackets {
            result.append(AttributedString("> ").mergingAttributes(senderStyle))
        }
    }

    private func appendFormattedBody(
        to result: inout AttributedString,
        for message: BitchatMessage,
        appearance: BodyAppearance
    ) {
        let content = MessageInteractionCodec.parseReply(from: message.content)?.body ?? message.content

        if let action = message.publicActionBody {
            let actionStyle = AttributeContainer.chatStyle(
                foregroundColor: appearance.plainColor,
                font: appearance.actionFont
            )
            result.append(AttributedString(action).mergingAttributes(actionStyle))
            return
        }

        if content.isOversizedForRichFormatting() {
            let plainStyle = AttributeContainer.chatStyle(
                foregroundColor: appearance.plainColor,
                font: appearance.oversizedFont
            )
            result.append(AttributedString(content).mergingAttributes(plainStyle))
            return
        }

        // Single-pass UTF-8 scanner avoids allocating lowercased copies and skips
        // NSString bridging + all regex passes for plain chat messages.
        let hints = MessageFormattingEngine.scanContentHints(in: content)
        let isMentioned: Bool
        if let mentions = message.mentions, !mentions.isEmpty {
            let myNickname = viewModel.nickname.normalizedNickname
            isMentioned = mentions.contains { $0.normalizedNickname == myNickname }
        } else {
            isMentioned = false
        }

        let plainFont: Font
        if appearance.mentionBodyUsesBoldMethod {
            var font = Font.bitchatSystem(size: appearance.fontSize, weight: appearance.plainWeight, design: appearance.design)
            if isMentioned {
                font = font.bold()
            }
            plainFont = font
        } else {
            plainFont = Font.bitchatSystem(
                size: appearance.fontSize,
                weight: isMentioned ? .semibold : appearance.plainWeight,
                design: appearance.design
            )
        }
        let plainStyle = AttributeContainer.chatStyle(
            foregroundColor: appearance.plainColor,
            font: plainFont
        )

        guard hints.any else {
            result.append(AttributedString(content).mergingAttributes(plainStyle))
            return
        }

        let fullRange = NSRange(location: 0, length: (content as NSString).length)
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

        var tokens: [RichToken] = []
        let estimatedCapacity = hashtagMatches.count + mentionMatches.count + urlMatches.count
            + cashuMatches.count + lightningMatches.count + bolt11Matches.count + lnurlMatches.count
        if estimatedCapacity > 0 {
            tokens.reserveCapacity(estimatedCapacity)
        }

        for match in hashtagMatches {
            let nsRange = match.range(at: 0)
            guard !Self.overlapsAny(nsRange, inSortedMatches: mentionMatches),
                  let swiftRange = Range(nsRange, in: content),
                  Self.isStandaloneHashtag(at: swiftRange.lowerBound, in: content) else {
                continue
            }
            tokens.append(RichToken(location: nsRange.location, range: swiftRange, kind: .hashtag))
        }
        for match in mentionMatches {
            let nsRange = match.range(at: 0)
            if let swiftRange = Range(nsRange, in: content) {
                tokens.append(RichToken(location: nsRange.location, range: swiftRange, kind: .mention))
            }
        }
        for match in urlMatches where !Self.overlapsAny(match.range, inSortedMatches: mentionMatches) {
            if let swiftRange = Range(match.range, in: content) {
                tokens.append(RichToken(location: match.range.location, range: swiftRange, kind: .url))
            }
        }
        for match in cashuMatches {
            let nsRange = match.range(at: 0)
            if !Self.overlapsAny(nsRange, inSortedMatches: mentionMatches),
               let swiftRange = Range(nsRange, in: content) {
                tokens.append(RichToken(location: nsRange.location, range: swiftRange, kind: .paymentSpacer))
            }
        }
        for match in lightningMatches {
            let nsRange = match.range(at: 0)
            if !Self.overlapsAny(nsRange, inSortedMatches: mentionMatches),
               let swiftRange = Range(nsRange, in: content) {
                tokens.append(RichToken(location: nsRange.location, range: swiftRange, kind: .paymentSpacer))
            }
        }
        for match in bolt11Matches {
            let nsRange = match.range(at: 0)
            if !Self.overlapsAny(nsRange, inSortedMatches: mentionMatches),
               !Self.overlapsAny(nsRange, inSortedMatches: urlMatches),
               !Self.overlapsAny(nsRange, inSortedMatches: lightningMatches),
               let swiftRange = Range(nsRange, in: content) {
                tokens.append(RichToken(location: nsRange.location, range: swiftRange, kind: .paymentSpacer))
            }
        }
        for match in lnurlMatches {
            let nsRange = match.range(at: 0)
            if !Self.overlapsAny(nsRange, inSortedMatches: mentionMatches),
               !Self.overlapsAny(nsRange, inSortedMatches: urlMatches),
               !Self.overlapsAny(nsRange, inSortedMatches: lightningMatches),
               let swiftRange = Range(nsRange, in: content) {
                tokens.append(RichToken(location: nsRange.location, range: swiftRange, kind: .paymentSpacer))
            }
        }

        guard !tokens.isEmpty else {
            result.append(AttributedString(content).mergingAttributes(plainStyle))
            return
        }

        if tokens.count > 1 {
            tokens.sort { $0.location < $1.location }
        }

        var cachedMySuffix: String??
        func ownMentionSuffix() -> String? {
            if let cached = cachedMySuffix {
                return cached
            }
            let resolved: String?
            if case .location(let channel) = viewModel.activeChannel,
               let identity = viewModel.geohashIdentity(for: channel.geohash) {
                resolved = String(identity.publicKeyHex.suffix(4))
            } else {
                resolved = String(viewModel.meshService.myPeerID.id.prefix(4))
            }
            cachedMySuffix = .some(resolved)
            return resolved
        }

        var spacerStyle: AttributeContainer?
        var lastEnd = content.startIndex

        for token in tokens {
            if lastEnd < token.range.lowerBound {
                result.append(AttributedString(content[lastEnd..<token.range.lowerBound]).mergingAttributes(plainStyle))
            }

            switch token.kind {
            case .mention:
                let matchText = String(content[token.range])
                let (mentionBase, mentionSuffix) = matchText.splitSuffix()
                let isMentionToMe: Bool = {
                    guard mentionBase == viewModel.nickname else { return false }
                    if let mySuffix = ownMentionSuffix(), !mentionSuffix.isEmpty {
                        return mentionSuffix == "#\(mySuffix)"
                    }
                    return mentionSuffix.isEmpty
                }()

                let mentionColor = isMentionToMe ? appearance.mentionSelfColor : appearance.mentionPeerColor
                let mentionStyle = AttributeContainer.chatStyle(
                    foregroundColor: mentionColor,
                    font: .bitchatSystem(
                        size: appearance.fontSize,
                        weight: appearance.mentionWeight,
                        design: appearance.design
                    )
                )
                result.append(AttributedString("@" + mentionBase).mergingAttributes(mentionStyle))
                if !mentionSuffix.isEmpty {
                    var lightStyle = mentionStyle
                    lightStyle[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] =
                        mentionColor.opacity(appearance.mentionSuffixOpacity)
                    result.append(AttributedString(mentionSuffix).mergingAttributes(lightStyle))
                }

            case .hashtag:
                let matchText = String(content[token.range])
                let tokenLower = content[token.range].dropFirst().lowercased()
                let isGeohash = (2...12).contains(tokenLower.count)
                    && tokenLower.allSatisfy { Self.allowedGeohashChars.contains($0) }
                let geohashURL = isGeohash ? URL(string: "bitchat://geohash/\(tokenLower)") : nil
                let tagStyle = AttributeContainer.chatStyle(
                    foregroundColor: isGeohash ? appearance.hashtagGeohashColor : appearance.plainColor,
                    font: .bitchatSystem(
                        size: appearance.fontSize,
                        weight: isGeohash ? appearance.hashtagGeohashWeight : appearance.hashtagPlainWeight,
                        design: appearance.design
                    ),
                    link: geohashURL,
                    underlineStyle: geohashURL != nil ? .single : nil
                )
                result.append(AttributedString(matchText).mergingAttributes(tagStyle))

            case .paymentSpacer:
                let style = spacerStyle ?? {
                    let created = AttributeContainer.chatStyle(
                        foregroundColor: appearance.plainColor,
                        font: appearance.oversizedFont
                    )
                    spacerStyle = created
                    return created
                }()
                result.append(AttributedString(" ").mergingAttributes(style))

            case .url:
                let matchText = String(content[token.range])
                let urlStyle = AttributeContainer.chatStyle(
                    foregroundColor: appearance.urlColor,
                    font: .bitchatSystem(
                        size: appearance.fontSize,
                        weight: appearance.urlWeight,
                        design: appearance.design
                    ),
                    link: URL(string: matchText),
                    underlineStyle: .single
                )
                result.append(AttributedString(matchText).mergingAttributes(urlStyle))
            }

            if lastEnd < token.range.upperBound {
                lastEnd = token.range.upperBound
            }
        }

        if lastEnd < content.endIndex {
            result.append(AttributedString(content[lastEnd...]).mergingAttributes(plainStyle))
        }
    }

    private static func overlapsAny(_ range: NSRange, inSortedMatches matches: [NSTextCheckingResult]) -> Bool {
        guard !matches.isEmpty else { return false }
        var lo = 0
        var hi = matches.count - 1
        let rangeEnd = range.location + range.length
        while lo <= hi {
            let mid = (lo &+ hi) &>> 1
            let candidate = matches[mid].range
            let candidateEnd = candidate.location + candidate.length
            if candidateEnd <= range.location {
                lo = mid &+ 1
            } else if rangeEnd <= candidate.location {
                hi = mid &- 1
            } else {
                return true
            }
        }
        return false
    }

    private static func isStandaloneHashtag(at lowerBound: String.Index, in content: String) -> Bool {
        guard lowerBound > content.startIndex else { return true }
        let previous = content[content.index(before: lowerBound)]
        return previous.isWhitespace || previous.isNewline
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
