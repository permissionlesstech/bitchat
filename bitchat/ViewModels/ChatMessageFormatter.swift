import BitFoundation
import Foundation
import SwiftUI

@MainActor
final class ChatMessageFormatter {
    typealias Patterns = MessageFormattingEngine.Patterns

    fileprivate enum RichTokenKind {
        case hashtag
        case mention
        case url
        case cashu
        case lightning
        case bolt11
        case lnurl
    }

    fileprivate struct RichToken {
        let range: NSRange
        let swiftRange: Range<String.Index>
        let kind: RichTokenKind
    }

    fileprivate struct BodyFormattingStyle {
        let bodyColor: Color
        let actionFont: Font
        let oversizedFont: Font
        let plainFont: Font
        let mentionFont: Font
        let mentionSelfColor: Color
        let mentionOtherColor: Color
        let mentionSuffixOpacity: Double
        let hashtagFont: Font
        let geohashHashtagFont: Font
        let hashtagColor: Color
        let geohashHashtagColor: Color
        let spacerFont: Font
        let urlColor: Color
        let urlFont: Font
    }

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
        if let cachedText = MessageRenderCache.shared.formattedText(for: message, isDark: isDark, isSelf: isSelf, variant: cacheVariant) {
            return cachedText
        }

        var result = AttributedString()

        if message.sender != "system" {
            let senderFont: Font = .bitchatSystem(size: 14, weight: isSelf ? .bold : .medium, design: design)
            appendFormattedSender(
                to: &result,
                message: message,
                baseColor: baseColor,
                font: senderFont,
                includeBrackets: true,
                isVerifiedSender: isVerifiedSender,
                design: design
            )

            let baseBodyFont: Font = isSelf
                ? .bitchatSystem(size: 14, weight: .bold, design: design)
                : .bitchatSystem(size: 14, design: design)
            let isMentioned = isMentionedByUser(message, viewModel: viewModel)
            let style = BodyFormattingStyle(
                bodyColor: baseColor,
                actionFont: .bitchatSystem(size: 14, design: design).italic(),
                oversizedFont: baseBodyFont,
                plainFont: isMentioned ? baseBodyFont.bold() : baseBodyFont,
                mentionFont: .bitchatSystem(size: 14, weight: isSelf ? .bold : .semibold, design: design),
                mentionSelfColor: selfColor,
                mentionOtherColor: baseColor,
                mentionSuffixOpacity: 0.6,
                hashtagFont: baseBodyFont,
                geohashHashtagFont: baseBodyFont,
                hashtagColor: baseColor,
                geohashHashtagColor: baseColor,
                spacerFont: baseBodyFont,
                urlColor: isSelf ? selfColor : .blue,
                urlFont: .bitchatSystem(size: 14, weight: isSelf ? .bold : .semibold, design: design)
            )
            appendFormattedBody(to: &result, message: message, viewModel: viewModel, style: style)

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
        appendFormattedSender(
            to: &result,
            message: message,
            baseColor: baseColor,
            font: .bitchatSystem(size: 12, weight: .semibold, design: design),
            suffixFont: .bitchatSystem(size: 11, weight: .medium, design: design),
            includeBrackets: false,
            isVerifiedSender: isVerifiedSender,
            design: design
        )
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
        let cacheVariant = Self.bodyCacheNamespace + theme.formatCacheVariant
            + "|\(bodyColor.hashValue)|" + viewModel.nickname
        if let cached = MessageRenderCache.shared.formattedText(for: message, isDark: isDark, isSelf: isSelf, variant: cacheVariant) {
            return cached
        }

        var result = AttributedString()
        let isMentioned = isMentionedByUser(message, viewModel: viewModel)
        let style = BodyFormattingStyle(
            bodyColor: bodyColor,
            actionFont: .bitchatSystem(size: 15, design: design).italic(),
            oversizedFont: .bitchatSystem(size: 15, design: design),
            plainFont: .bitchatSystem(size: 15, weight: isMentioned ? .semibold : .regular, design: design),
            mentionFont: .bitchatSystem(size: 15, weight: .semibold, design: design),
            mentionSelfColor: mentionHighlightColor,
            mentionOtherColor: linkColor,
            mentionSuffixOpacity: 0.65,
            hashtagFont: .bitchatSystem(size: 15, weight: .regular, design: design),
            geohashHashtagFont: .bitchatSystem(size: 15, weight: .medium, design: design),
            hashtagColor: bodyColor,
            geohashHashtagColor: linkColor,
            spacerFont: .bitchatSystem(size: 15, design: design),
            urlColor: linkColor,
            urlFont: .bitchatSystem(size: 15, weight: .medium, design: design)
        )
        appendFormattedBody(to: &result, message: message, viewModel: viewModel, style: style)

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
        appendFormattedSender(
            to: &result,
            message: message,
            baseColor: baseColor,
            font: .bitchatSystem(size: 14, weight: isSelf ? .bold : .medium, design: design),
            includeBrackets: true,
            isVerifiedSender: isVerifiedSender,
            design: design
        )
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
    func appendFormattedSender(
        to result: inout AttributedString,
        message: BitchatMessage,
        baseColor: Color,
        font: Font,
        suffixFont: Font? = nil,
        includeBrackets: Bool,
        isVerifiedSender: Bool,
        design: Font.Design
    ) {
        let (baseName, suffix) = message.sender.splitSuffix()
        let senderLink = message.senderPeerID.flatMap { URL(string: "bitchat://user/\($0.toPercentEncoded())") }
        let senderStyle = AttributeContainer.chatStyle(
            foregroundColor: baseColor,
            font: font,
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
        // Private rows never get the inline ✓: a 1:1 DM shows verification
        // in its header, and a group row shows a seal before the name
        // (`MessageLeadingBadges`).
        if isVerifiedSender, !message.isPrivate {
            appendVerifiedSeal(to: &result, baseColor: baseColor, design: design)
        }
        if includeBrackets {
            result.append(AttributedString("> ").mergingAttributes(senderStyle))
        }
    }

    func appendFormattedBody(
        to result: inout AttributedString,
        message: BitchatMessage,
        viewModel: ChatViewModel,
        style: BodyFormattingStyle
    ) {
        let content = MessageInteractionCodec.parseReply(from: message.content)?.body ?? message.content

        if let action = message.publicActionBody {
            let actionStyle = AttributeContainer.chatStyle(
                foregroundColor: style.bodyColor,
                font: style.actionFont
            )
            result.append(AttributedString(action).mergingAttributes(actionStyle))
            return
        }

        if content.isOversizedForRichFormatting() {
            let oversizedStyle = AttributeContainer.chatStyle(
                foregroundColor: style.bodyColor,
                font: style.oversizedFont
            )
            result.append(AttributedString(content).mergingAttributes(oversizedStyle))
            return
        }

        // Single-pass UTF-8 scanner avoids allocating lowercased copies
        // and skips NSString bridging + all regex passes for plain chat
        // messages (the common case in crowded rooms).
        let hints = MessageFormattingEngine.scanContentHints(in: content)
        let plainStyle = AttributeContainer.chatStyle(
            foregroundColor: style.bodyColor,
            font: style.plainFont
        )

        guard hints.any else {
            result.append(AttributedString(content).mergingAttributes(plainStyle))
            return
        }

        let tokens = extractRichTokens(in: content, hints: hints)
        guard !tokens.isEmpty else {
            result.append(AttributedString(content).mergingAttributes(plainStyle))
            return
        }

        var cachedMySuffix: String??
        let spacerStyle = AttributeContainer.chatStyle(
            foregroundColor: style.bodyColor,
            font: style.spacerFont
        )

        var lastEnd = content.startIndex
        for token in tokens {
            let swiftRange = token.swiftRange
            if lastEnd < swiftRange.lowerBound {
                let beforeSlice = content[lastEnd..<swiftRange.lowerBound]
                if !beforeSlice.isEmpty {
                    result.append(AttributedString(String(beforeSlice)).mergingAttributes(plainStyle))
                }
            }

            let matchSlice = content[swiftRange]
            switch token.kind {
            case .mention:
                let matchText = String(matchSlice)
                let (mentionBase, mentionSuffix) = matchText.splitSuffix()
                let isMentionToMe: Bool
                if mentionBase == viewModel.nickname {
                    if mentionSuffix.isEmpty {
                        isMentionToMe = true
                    } else {
                        let resolvedSuffix: String?
                        if let cached = cachedMySuffix {
                            resolvedSuffix = cached
                        } else {
                            let computed = currentMentionSuffix(for: viewModel)
                            cachedMySuffix = .some(computed)
                            resolvedSuffix = computed
                        }
                        isMentionToMe = resolvedSuffix.map { mentionSuffix == "#\($0)" } ?? false
                    }
                } else {
                    isMentionToMe = false
                }

                let color = isMentionToMe ? style.mentionSelfColor : style.mentionOtherColor
                let mentionStyle = AttributeContainer.chatStyle(
                    foregroundColor: color,
                    font: style.mentionFont
                )
                result.append(AttributedString("@" + mentionBase).mergingAttributes(mentionStyle))
                if !mentionSuffix.isEmpty {
                    var lightStyle = mentionStyle
                    lightStyle[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = color.opacity(style.mentionSuffixOpacity)
                    result.append(AttributedString(mentionSuffix).mergingAttributes(lightStyle))
                }

            case .hashtag:
                let geohashURL = Self.geohashURL(forHashtag: matchSlice)
                let isGeohash = geohashURL != nil
                let tagStyle = AttributeContainer.chatStyle(
                    foregroundColor: isGeohash ? style.geohashHashtagColor : style.hashtagColor,
                    font: isGeohash ? style.geohashHashtagFont : style.hashtagFont,
                    link: geohashURL,
                    underlineStyle: isGeohash ? .single : nil
                )
                result.append(AttributedString(String(matchSlice)).mergingAttributes(tagStyle))

            case .cashu, .lightning, .bolt11, .lnurl:
                result.append(AttributedString(" ").mergingAttributes(spacerStyle))

            case .url:
                let matchText = String(matchSlice)
                let urlStyle = AttributeContainer.chatStyle(
                    foregroundColor: style.urlColor,
                    font: style.urlFont,
                    link: MessageFormattingEngine.linkURL(for: matchText),
                    underlineStyle: .single
                )
                result.append(AttributedString(matchText).mergingAttributes(urlStyle))
            }

            if lastEnd < swiftRange.upperBound {
                lastEnd = swiftRange.upperBound
            }
        }

        if lastEnd < content.endIndex {
            result.append(AttributedString(String(content[lastEnd...])).mergingAttributes(plainStyle))
        }
    }

    func extractRichTokens(in content: String, hints: MessageFormattingEngine.ContentHints) -> [RichToken] {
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

        func overlapsMention(_ range: NSRange) -> Bool {
            for match in mentionMatches where NSIntersectionRange(range, match.range(at: 0)).length > 0 {
                return true
            }
            return false
        }

        func overlapsOccupied(_ range: NSRange) -> Bool {
            for match in urlMatches where NSIntersectionRange(range, match.range).length > 0 {
                return true
            }
            for match in lightningMatches where NSIntersectionRange(range, match.range(at: 0)).length > 0 {
                return true
            }
            return false
        }

        var tokens: [RichToken] = []
        tokens.reserveCapacity(
            hashtagMatches.count
                + mentionMatches.count
                + urlMatches.count
                + cashuMatches.count
                + lightningMatches.count
                + bolt11Matches.count
                + lnurlMatches.count
        )

        func appendIfValid(
            _ matches: [NSTextCheckingResult],
            kind: RichTokenKind,
            requireNonOccupied: Bool = false
        ) {
            for match in matches {
                let range = match.range(at: 0)
                guard !overlapsMention(range),
                      (!requireNonOccupied || !overlapsOccupied(range)),
                      let swiftRange = Range(range, in: content) else {
                    continue
                }
                tokens.append(RichToken(range: range, swiftRange: swiftRange, kind: kind))
            }
        }

        for match in hashtagMatches {
            let range = match.range(at: 0)
            guard !overlapsMention(range),
                  let swiftRange = Range(range, in: content),
                  Self.isStandaloneHashtag(swiftRange, in: content) else {
                continue
            }
            tokens.append(RichToken(range: range, swiftRange: swiftRange, kind: .hashtag))
        }
        for match in mentionMatches {
            let range = match.range(at: 0)
            guard let swiftRange = Range(range, in: content) else { continue }
            tokens.append(RichToken(range: range, swiftRange: swiftRange, kind: .mention))
        }
        appendIfValid(urlMatches, kind: .url)
        appendIfValid(cashuMatches, kind: .cashu)
        appendIfValid(lightningMatches, kind: .lightning)
        appendIfValid(bolt11Matches, kind: .bolt11, requireNonOccupied: true)
        appendIfValid(lnurlMatches, kind: .lnurl, requireNonOccupied: true)

        if tokens.count > 1 {
            tokens.sort { $0.range.location < $1.range.location }
        }
        return tokens
    }

    func isMentionedByUser(_ message: BitchatMessage, viewModel: ChatViewModel) -> Bool {
        guard let mentions = message.mentions, !mentions.isEmpty else { return false }
        let myNickname = viewModel.nickname.normalizedNickname
        return mentions.contains { $0.normalizedNickname == myNickname }
    }

    func currentMentionSuffix(for viewModel: ChatViewModel) -> String? {
        if case .location(let channel) = viewModel.activeChannel,
           let identity = viewModel.geohashIdentity(for: channel.geohash) {
            return String(identity.publicKeyHex.suffix(4))
        }
        return String(viewModel.meshService.myPeerID.id.prefix(4))
    }

    static func isStandaloneHashtag(_ swiftRange: Range<String.Index>, in content: String) -> Bool {
        if swiftRange.lowerBound == content.startIndex { return true }
        let previous = content.index(before: swiftRange.lowerBound)
        return content[previous].isWhitespace || content[previous].isNewline
    }

    static func geohashURL(forHashtag hashtag: Substring) -> URL? {
        let raw = hashtag.dropFirst()
        let utf8 = raw.utf8
        guard (2...12).contains(utf8.count) else { return nil }
        for byte in utf8 where !isGeohashASCIIByte(byte) {
            return nil
        }
        return URL(string: "bitchat://geohash/\(raw.lowercased())")
    }

    static func isGeohashASCIIByte(_ byte: UInt8) -> Bool {
        let lower = byte | 0x20
        return (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
            || (lower >= UInt8(ascii: "b") && lower <= UInt8(ascii: "h"))
            || lower == UInt8(ascii: "j")
            || lower == UInt8(ascii: "k")
            || lower == UInt8(ascii: "m")
            || lower == UInt8(ascii: "n")
            || (lower >= UInt8(ascii: "p") && lower <= UInt8(ascii: "z"))
    }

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
