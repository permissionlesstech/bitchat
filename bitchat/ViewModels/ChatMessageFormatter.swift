import BitFoundation
import Foundation
import SwiftUI

@MainActor
final class ChatMessageFormatter {
    typealias Patterns = MessageFormattingEngine.Patterns
    private static let allowedGeohashChars = Set("0123456789bcdefghjkmnpqrstuvwxyz")

    private unowned let viewModel: ChatViewModel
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

    private enum RichTextTokenKind {
        case hashtag
        case mention
        case url
        case paymentSpacer
    }

    private struct BodyFormatStyle {
        let oversizedStyle: AttributeContainer
        let plainStyle: AttributeContainer
        let spacerStyle: AttributeContainer
        let mentionFont: Font
        let mentionHighlightColor: Color
        let mentionDefaultColor: Color
        let mentionSuffixOpacity: Double
        let hashtagFont: Font
        let hashtagColor: Color
        let geohashFont: Font
        let geohashColor: Color
        let urlStyle: AttributeContainer
    }

    private struct SenderLabelStyle {
        let font: Font
        let suffixFont: Font
        let includeIRCBrackets: Bool
    }

    func formatMessageAsText(_ message: BitchatMessage, colorScheme: ColorScheme, theme: AppTheme = .matrix) -> AttributedString {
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
            let senderFont: Font = .bitchatSystem(
                size: 14,
                weight: isSelf ? .bold : .medium,
                design: design
            )
            appendSenderLabel(
                for: message,
                baseColor: baseColor,
                isVerifiedSender: isVerifiedSender,
                design: design,
                style: SenderLabelStyle(
                    font: senderFont,
                    suffixFont: senderFont,
                    includeIRCBrackets: true
                ),
                to: &result
            )

            let content = MessageInteractionCodec.parseReply(from: message.content)?.body ?? message.content
            let isMentioned = !content.isOversizedForRichFormatting() && isCurrentUserMentioned(in: message)

            let baseFont: Font = isSelf
                ? .bitchatSystem(size: 14, weight: .bold, design: design)
                : .bitchatSystem(size: 14, design: design)
            var oversizedStyle = AttributeContainer()
            oversizedStyle.foregroundColor = baseColor
            oversizedStyle.font = baseFont

            var plainStyle = oversizedStyle
            if isMentioned {
                plainStyle.font = plainStyle.font?.bold()
            }

            let emphasisFont: Font = .bitchatSystem(
                size: 14,
                weight: isSelf ? .bold : .semibold,
                design: design
            )
            var urlStyle = AttributeContainer()
            urlStyle.font = emphasisFont
            urlStyle.foregroundColor = isSelf ? selfColor : .blue
            urlStyle.underlineStyle = .single

            appendFormattedBody(
                content,
                style: BodyFormatStyle(
                    oversizedStyle: oversizedStyle,
                    plainStyle: plainStyle,
                    spacerStyle: oversizedStyle,
                    mentionFont: emphasisFont,
                    mentionHighlightColor: selfColor,
                    mentionDefaultColor: baseColor,
                    mentionSuffixOpacity: 0.6,
                    hashtagFont: baseFont,
                    hashtagColor: baseColor,
                    geohashFont: baseFont,
                    geohashColor: baseColor,
                    urlStyle: urlStyle
                ),
                to: &result
            )

            let timestamp = AttributedString(" [\(message.formattedTimestamp)]")
            var timestampStyle = AttributeContainer()
            timestampStyle.foregroundColor = Color.gray.opacity(0.7)
            timestampStyle.font = .bitchatSystem(size: 10, design: design)
            result.append(timestamp.mergingAttributes(timestampStyle))
        } else {
            var contentStyle = AttributeContainer()
            contentStyle.foregroundColor = Color.gray
            let content = AttributedString("* \(message.content) *")
            contentStyle.font = .bitchatSystem(size: 12, design: design).italic()
            result.append(content.mergingAttributes(contentStyle))

            let timestamp = AttributedString(" [\(message.formattedTimestamp)]")
            var timestampStyle = AttributeContainer()
            timestampStyle.foregroundColor = Color.gray.opacity(0.5)
            timestampStyle.font = .bitchatSystem(size: 10, design: design)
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
            for: message,
            baseColor: baseColor,
            isVerifiedSender: isVerifiedSender,
            design: design,
            style: SenderLabelStyle(
                font: .bitchatSystem(size: 12, weight: .semibold, design: design),
                suffixFont: .bitchatSystem(size: 11, weight: .medium, design: design),
                includeIRCBrackets: false
            ),
            to: &result
        )
        message.setCachedFormattedText(result, isDark: isDark, isSelf: isSelf, variant: cacheVariant)
        return result
    }

    /// Formats only the message body (no `<@name>` prefix and no inline `[HH:mm]`
    /// suffix) for modern Liquid Glass chat bubbles while preserving rich
    /// mentions, clickable geohash hashtags, links, and Cashu/Lightning spacing.
    func formatMessageBody(_ message: BitchatMessage, colorScheme: ColorScheme, theme: AppTheme = .liquidGlass) -> AttributedString {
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

        let content = MessageInteractionCodec.parseReply(from: message.content)?.body ?? message.content
        let isMentioned = !content.isOversizedForRichFormatting() && isCurrentUserMentioned(in: message)

        var oversizedStyle = AttributeContainer()
        oversizedStyle.foregroundColor = bodyColor
        oversizedStyle.font = .bitchatSystem(size: 15, design: design)

        var plainStyle = AttributeContainer()
        plainStyle.foregroundColor = bodyColor
        plainStyle.font = .bitchatSystem(
            size: 15,
            weight: isMentioned ? .semibold : .regular,
            design: design
        )

        var urlStyle = AttributeContainer()
        urlStyle.font = .bitchatSystem(size: 15, weight: .medium, design: design)
        urlStyle.foregroundColor = linkColor
        urlStyle.underlineStyle = .single

        var result = AttributedString()
        appendFormattedBody(
            content,
            style: BodyFormatStyle(
                oversizedStyle: oversizedStyle,
                plainStyle: plainStyle,
                spacerStyle: oversizedStyle,
                mentionFont: .bitchatSystem(size: 15, weight: .semibold, design: design),
                mentionHighlightColor: mentionHighlightColor,
                mentionDefaultColor: linkColor,
                mentionSuffixOpacity: 0.65,
                hashtagFont: .bitchatSystem(size: 15, weight: .regular, design: design),
                hashtagColor: bodyColor,
                geohashFont: .bitchatSystem(size: 15, weight: .medium, design: design),
                geohashColor: linkColor,
                urlStyle: urlStyle
            ),
            to: &result
        )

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
            var style = AttributeContainer()
            style.foregroundColor = baseColor
            style.font = .bitchatSystem(size: 14, weight: .medium, design: design)
            let header = AttributedString(message.sender).mergingAttributes(style)
            message.setCachedFormattedText(header, isDark: isDark, isSelf: isSelf, variant: cacheVariant)
            return header
        }

        var result = AttributedString()
        let senderFont: Font = .bitchatSystem(
            size: 14,
            weight: isSelf ? .bold : .medium,
            design: design
        )
        appendSenderLabel(
            for: message,
            baseColor: baseColor,
            isVerifiedSender: isVerifiedSender,
            design: design,
            style: SenderLabelStyle(
                font: senderFont,
                suffixFont: senderFont,
                includeIRCBrackets: true
            ),
            to: &result
        )
        message.setCachedFormattedText(result, isDark: isDark, isSelf: isSelf, variant: cacheVariant)
        return result
    }

    func isSelfMessage(_ message: BitchatMessage) -> Bool {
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
            let full = viewModel.fullNostrHex(forSenderPeerID: peerID)?.lowercased()
                ?? viewModel.nostrKeyMapping[peerID]?.lowercased()
                ?? peerID.bare.lowercased()
            return getNostrPaletteColor(for: full, isDark: isDark)
        }
        return getPeerPaletteColor(for: peerID, isDark: isDark)
    }

    /// Resolves a quoted sender's color by matching self, active mesh peers,
    /// active geohash participants, or deterministic seed fallback.
    func colorForSenderName(_ senderName: String, isDark: Bool) -> Color {
        let trimmed = senderName.trimmingCharacters(in: .whitespacesAndNewlines)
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
    func isCurrentUserMentioned(in message: BitchatMessage) -> Bool {
        guard let mentions = message.mentions, !mentions.isEmpty else {
            return false
        }
        let myNickname = viewModel.nickname.normalizedNickname
        return mentions.contains { $0.normalizedNickname == myNickname }
    }

    func currentMentionSuffix() -> String {
        if case .location(let channel) = viewModel.activeChannel,
           let identity = viewModel.geohashIdentity(for: channel.geohash) {
            return String(identity.publicKeyHex.suffix(4))
        }
        return String(viewModel.meshService.myPeerID.id.prefix(4))
    }

    private func appendSenderLabel(
        for message: BitchatMessage,
        baseColor: Color,
        isVerifiedSender: Bool,
        design: Font.Design,
        style: SenderLabelStyle,
        to result: inout AttributedString
    ) {
        let (baseName, suffix) = message.sender.splitSuffix()
        var senderStyle = AttributeContainer()
        senderStyle.foregroundColor = baseColor
        senderStyle.font = style.font
        if let spid = message.senderPeerID,
           let url = URL(string: "bitchat://user/\(spid.toPercentEncoded())") {
            senderStyle.link = url
        }

        if style.includeIRCBrackets {
            result.append(AttributedString("<@").mergingAttributes(senderStyle))
        }
        result.append(AttributedString(baseName).mergingAttributes(senderStyle))
        if !suffix.isEmpty {
            var suffixStyle = senderStyle
            suffixStyle.foregroundColor = baseColor.opacity(0.6)
            suffixStyle.font = style.suffixFont
            result.append(AttributedString(suffix).mergingAttributes(suffixStyle))
        }
        // Verification for 1:1 DMs lives in the chat header rather than
        // repeating a seal on every private message row.
        if isVerifiedSender, !message.isPrivate {
            appendVerifiedSeal(to: &result, baseColor: baseColor, design: design)
        }
        if style.includeIRCBrackets {
            result.append(AttributedString("> ").mergingAttributes(senderStyle))
        }
    }

    private func appendFormattedBody(
        _ content: String,
        style: BodyFormatStyle,
        to result: inout AttributedString
    ) {
        if content.isOversizedForRichFormatting() {
            result.append(AttributedString(content).mergingAttributes(style.oversizedStyle))
            return
        }

        // Single-pass UTF-8 scanner avoids allocating lowercased copies
        // and skips NSString bridging + all regex passes for plain chat
        // messages (the common case in crowded rooms).
        let hints = MessageFormattingEngine.scanContentHints(in: content)
        guard hints.any else {
            result.append(AttributedString(content).mergingAttributes(style.plainStyle))
            return
        }

        let allMatches = Self.collectRichTextMatches(in: content, hints: hints)
        var lastEnd = content.startIndex
        var cachedMySuffix: String?

        for (range, kind) in allMatches {
            guard let swiftRange = Range(range, in: content) else { continue }

            if lastEnd < swiftRange.lowerBound {
                let beforeText = String(content[lastEnd..<swiftRange.lowerBound])
                if !beforeText.isEmpty {
                    result.append(AttributedString(beforeText).mergingAttributes(style.plainStyle))
                }
            }

            let matchText = String(content[swiftRange])
            switch kind {
            case .mention:
                let (mentionBase, mentionSuffix) = matchText.splitSuffix()
                let isMentionToMe: Bool = {
                    guard mentionBase == viewModel.nickname else { return false }
                    guard !mentionSuffix.isEmpty else { return true }
                    let mySuffix = cachedMySuffix ?? {
                        let resolved = currentMentionSuffix()
                        cachedMySuffix = resolved
                        return resolved
                    }()
                    return mentionSuffix == "#\(mySuffix)"
                }()

                var mentionStyle = AttributeContainer()
                mentionStyle.font = style.mentionFont
                let color = isMentionToMe ? style.mentionHighlightColor : style.mentionDefaultColor
                mentionStyle.foregroundColor = color
                result.append(AttributedString("@" + mentionBase).mergingAttributes(mentionStyle))
                if !mentionSuffix.isEmpty {
                    var lightStyle = mentionStyle
                    lightStyle.foregroundColor = color.opacity(style.mentionSuffixOpacity)
                    result.append(AttributedString(mentionSuffix).mergingAttributes(lightStyle))
                }
            case .hashtag:
                let token = String(matchText.dropFirst()).lowercased()
                let isGeohash = (2...12).contains(token.count)
                    && token.allSatisfy { Self.allowedGeohashChars.contains($0) }
                var tagStyle = AttributeContainer()
                tagStyle.font = isGeohash ? style.geohashFont : style.hashtagFont
                tagStyle.foregroundColor = isGeohash ? style.geohashColor : style.hashtagColor
                if isGeohash, let url = URL(string: "bitchat://geohash/\(token)") {
                    tagStyle.link = url
                    tagStyle.underlineStyle = .single
                }
                result.append(AttributedString(matchText).mergingAttributes(tagStyle))
            case .paymentSpacer:
                result.append(AttributedString(" ").mergingAttributes(style.spacerStyle))
            case .url:
                var urlStyle = style.urlStyle
                if let url = URL(string: matchText) {
                    urlStyle.link = url
                }
                result.append(AttributedString(matchText).mergingAttributes(urlStyle))
            }

            if lastEnd < swiftRange.upperBound {
                lastEnd = swiftRange.upperBound
            }
        }

        if lastEnd < content.endIndex {
            let remainingText = String(content[lastEnd...])
            result.append(AttributedString(remainingText).mergingAttributes(style.plainStyle))
        }
    }

    private static func collectRichTextMatches(
        in content: String,
        hints: MessageFormattingEngine.ContentHints
    ) -> [(range: NSRange, kind: RichTextTokenKind)] {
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
        let occupied = urlMatches.map(\.range) + lightningMatches.map { $0.range(at: 0) }

        var allMatches: [(range: NSRange, kind: RichTextTokenKind)] = []
        allMatches.reserveCapacity(
            hashtagMatches.count + mentionMatches.count + urlMatches.count
                + cashuMatches.count + lightningMatches.count
                + bolt11Matches.count + lnurlMatches.count
        )

        for match in hashtagMatches {
            let range = match.range(at: 0)
            if !rangesOverlap(range, with: mentionRanges),
               !isAttachedToMention(range, in: content),
               isStandaloneHashtag(range, in: content) {
                allMatches.append((range, .hashtag))
            }
        }
        for match in mentionMatches {
            allMatches.append((match.range(at: 0), .mention))
        }
        for match in urlMatches where !rangesOverlap(match.range, with: mentionRanges) {
            allMatches.append((match.range, .url))
        }
        for match in cashuMatches where !rangesOverlap(match.range(at: 0), with: mentionRanges) {
            allMatches.append((match.range(at: 0), .paymentSpacer))
        }
        for match in lightningMatches where !rangesOverlap(match.range(at: 0), with: mentionRanges) {
            allMatches.append((match.range(at: 0), .paymentSpacer))
        }
        for match in bolt11Matches {
            let range = match.range(at: 0)
            if !rangesOverlap(range, with: mentionRanges),
               !rangesOverlap(range, with: occupied) {
                allMatches.append((range, .paymentSpacer))
            }
        }
        for match in lnurlMatches {
            let range = match.range(at: 0)
            if !rangesOverlap(range, with: mentionRanges),
               !rangesOverlap(range, with: occupied) {
                allMatches.append((range, .paymentSpacer))
            }
        }

        if allMatches.count > 1 {
            allMatches.sort { $0.range.location < $1.range.location }
        }
        return allMatches
    }

    static func rangesOverlap(_ range: NSRange, with candidates: [NSRange]) -> Bool {
        for candidate in candidates where NSIntersectionRange(range, candidate).length > 0 {
            return true
        }
        return false
    }

    static func isAttachedToMention(_ range: NSRange, in content: String) -> Bool {
        guard let swiftRange = Range(range, in: content), swiftRange.lowerBound > content.startIndex else {
            return false
        }
        var index = content.index(before: swiftRange.lowerBound)
        while true {
            let character = content[index]
            if character.isWhitespace || character.isNewline { break }
            if character == "@" { return true }
            if index == content.startIndex { break }
            index = content.index(before: index)
        }
        return false
    }

    static func isStandaloneHashtag(_ range: NSRange, in content: String) -> Bool {
        guard let swiftRange = Range(range, in: content) else { return false }
        if swiftRange.lowerBound == content.startIndex { return true }
        let previous = content.index(before: swiftRange.lowerBound)
        return content[previous].isWhitespace || content[previous].isNewline
    }

    /// Whether the message sender has a fingerprint the user has verified.
    /// Used for the in-chat seal next to `<@name>` so verification is visible
    /// without opening the fingerprint sheet (#1439).
    func isVerifiedSender(of message: BitchatMessage) -> Bool {
        guard let peerID = message.senderPeerID,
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
        var sealStyle = AttributeContainer()
        // Match the peer-list verified seal: filled checkmark in the sender tint.
        sealStyle.foregroundColor = baseColor
        sealStyle.font = .bitchatSystem(size: 11, weight: .semibold, design: design)
        result.append(AttributedString(" ✓").mergingAttributes(sealStyle))
    }

    func peerColor(for message: BitchatMessage, isDark: Bool) -> Color {
        if let spid = message.senderPeerID {
            if spid.isGeoChat || spid.isGeoDM {
                let full = viewModel.nostrKeyMapping[spid]?.lowercased() ?? spid.bare.lowercased()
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
        if let full = viewModel.cachedStablePeerID(for: peerID)?.id.lowercased() {
            return "noise:" + full
        }
        return peerID.id.lowercased()
    }

    func getPeerPaletteColor(for peerID: PeerID, isDark: Bool) -> Color {
        if peerID == viewModel.meshService.myPeerID {
            return PeerColorContrast.selfColor(isDark: isDark)
        }

        ensureMeshPalette()
        if let color = meshPalette.color(for: peerID.id, isDark: isDark) {
            return color
        }
        return Color(peerSeed: meshSeed(for: peerID), isDark: isDark)
    }

    func ensureMeshPalette() {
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
        if case .location(let channel) = viewModel.activeChannel,
           let identity = viewModel.geohashIdentity(for: channel.geohash) {
            return identity.publicKeyHex.lowercased()
        }
        return nil
    }
}
