import BitFoundation
import Foundation

/// The narrow surface `ChatComposerCoordinator` needs from its owner.
///
/// Follows the `ChatDeliveryContext` / `ChatMediaTransferContext` exemplar:
/// the coordinator depends on the minimal context it actually uses instead of
/// holding an `unowned` back-ref to the whole `ChatViewModel`. Held `weak` so
/// owner teardown can never trap (see `ChatComposerCoordinatorContextTests`).
@MainActor
protocol ChatComposerContext: ChatIdentityContext, ChatGeohashIdentityContext {
    // MARK: Autocomplete UI state
    var autocompleteSuggestions: [String] { get set }
    var autocompleteRange: NSRange? { get set }
    var showAutocomplete: Bool { get set }
    var selectedAutocompleteIndex: Int { get set }
    /// Computes mention suggestions for the text up to the cursor.
    func autocompleteQuery(
        for text: String,
        peers: [String],
        cursorPosition: Int
    ) -> (suggestions: [String], range: NSRange?)
    /// Replaces the matched range in `text` with the chosen suggestion.
    func applyAutocompleteSuggestion(_ suggestion: String, to text: String, range: NSRange) -> String

    // MARK: Peer lookups
    /// The transport's own nickname (excluded from autocomplete candidates).
    var meshNickname: String { get }
    func meshPeerNicknames() -> [PeerID: String]
    /// True when this mesh nickname belongs to a blocked peer.
    func isMeshNicknameBlocked(_ nickname: String) -> Bool
    /// Single-pass filtered mesh peer nicknames excluding `ownNickname` and blocked peers.
    func unblockedMeshNicknames(excluding ownNickname: String) -> [String]
    /// Monotonic revision of `geoNicknames` for O(1) mention-index / autocomplete cache validation.
    var geoNicknamesRevision: UInt64? { get }
    /// O(1) bare-nickname lookup when backed by `LocationPresenceStore`.
    func containsGeoBaseNickname(_ normalizedLower: String) -> Bool?
    /// O(1) `name#suffix` lookup when backed by `LocationPresenceStore`.
    func containsGeoMentionToken(_ normalizedTokenLower: String) -> Bool?
    /// One-shot blocked Nostr pubkey snapshot to avoid per-participant lock acquisition.
    func blockedNostrPubkeysSnapshot() -> Set<String>?
}

extension ChatComposerContext {
    func unblockedMeshNicknames(excluding ownNickname: String) -> [String] {
        Array(meshPeerNicknames().values.filter { nick in
            nick != ownNickname && !isMeshNicknameBlocked(nick)
        })
    }
    var geoNicknamesRevision: UInt64? { nil }
    func containsGeoBaseNickname(_ normalizedLower: String) -> Bool? { nil }
    func containsGeoMentionToken(_ normalizedTokenLower: String) -> Bool? { nil }
    func blockedNostrPubkeysSnapshot() -> Set<String>? { nil }
}

extension ChatViewModel: ChatComposerContext {
    // `autocompleteSuggestions`, `autocompleteRange`, `showAutocomplete`,
    // `selectedAutocompleteIndex`, `nickname`, `myPeerID`, `activeChannel`,
    // `geoNicknames`, `meshPeerNicknames()`, `isNostrBlocked(pubkeyHexLowercased:)`,
    // and `deriveNostrIdentity(forGeohash:)` are shared requirements with the
    // other contexts or satisfied by existing `ChatViewModel` members. The
    // members below flatten nested service accesses into intent-named calls.

    func autocompleteQuery(
        for text: String,
        peers: [String],
        cursorPosition: Int
    ) -> (suggestions: [String], range: NSRange?) {
        autocompleteService.getSuggestions(for: text, peers: peers, cursorPosition: cursorPosition)
    }

    func applyAutocompleteSuggestion(_ suggestion: String, to text: String, range: NSRange) -> String {
        autocompleteService.applySuggestion(suggestion, to: text, range: range)
    }

    var meshNickname: String {
        meshService.myNickname
    }

    func isMeshNicknameBlocked(_ nickname: String) -> Bool {
        for (peerID, nick) in meshService.getPeerNicknames() where nick == nickname {
            if isPeerBlocked(peerID) { return true }
        }
        return false
    }

    func unblockedMeshNicknames(excluding ownNickname: String) -> [String] {
        let peers = meshService.getPeerNicknames()
        guard !peers.isEmpty else { return [] }
        var blockedNicks = Set<String>()
        for (peerID, nick) in peers where nick != ownNickname {
            if isPeerBlocked(peerID) {
                blockedNicks.insert(nick)
            }
        }
        var result: [String] = []
        result.reserveCapacity(peers.count)
        for (_, nick) in peers where nick != ownNickname && !blockedNicks.contains(nick) {
            result.append(nick)
        }
        return result
    }

    var geoNicknamesRevision: UInt64? {
        locationPresenceStore.geoNicknamesRevision
    }

    func containsGeoBaseNickname(_ normalizedLower: String) -> Bool? {
        locationPresenceStore.containsNormalizedGeoNickname(normalizedLower)
    }

    func containsGeoMentionToken(_ normalizedTokenLower: String) -> Bool? {
        locationPresenceStore.containsNormalizedGeoMentionToken(normalizedTokenLower)
    }

    func blockedNostrPubkeysSnapshot() -> Set<String>? {
        identityManager.getBlockedNostrPubkeys()
    }
}

@MainActor
final class ChatComposerCoordinator {
    /// Maximum `@mention` matches inspected in a single message so a crafted
    /// 256 KiB payload of `@a @a ...` cannot trigger tens of thousands of
    /// `NSTextCheckingResult` / `String` allocations on `@MainActor`.
    private static let maxScannedMentionMatches = 64
    /// Maximum UTF-8 byte length of a candidate mention's nickname, excluding any
    /// `#abcd` suffix (the inbound Nostr `"n"` tag ceiling; also covers `3×` NFD
    /// expansion of 255-byte BLE names).
    private static let maxCandidateMentionNameUTF8Bytes = TransportConfig.nostrMaxEventTagValueBytes
    /// UTF-8 length of the `#abcd` discriminator that autocomplete appends to a
    /// nickname; it does not count against the nickname ceiling.
    private static let mentionSuffixUTF8Bytes = 5
    /// Cumulative non-ASCII UTF-8 bytes normalized via ICU NFC across one message,
    /// bounding worst-case UAX #15 combining-mark reordering to ~1–2 ms on `@MainActor`.
    private static let maxCumulativeNonASCIIMentionUTF8Bytes = 4096

    private weak var context: (any ChatComposerContext)?
    private struct GeoAutocompleteEntry {
        let normalizedLower: String
        let token: String
        let pubkey: String
    }
    private var cachedGeoAutocompleteRevision: UInt64?
    private var cachedGeoEntriesByNormalized: [GeoAutocompleteEntry] = []
    private var cachedGeoEntriesByToken: [GeoAutocompleteEntry] = []

    init(context: any ChatComposerContext) {
        self.context = context
    }

    func updateAutocomplete(for text: String, cursorPosition: Int) {
        guard let context else { return }
        // The query can only suggest for an @-token ending at the cursor, so
        // skip assembling the candidates (a pass over every mesh peer or
        // geohash participant) after each typing pause in plain text.
        guard let prefix = AutocompleteService.mentionPrefix(in: text, cursorPosition: cursorPosition) else {
            setAutocompleteState(suggestions: [], range: nil)
            return
        }

        let peerCandidates = autocompleteCandidates(matchingPrefix: prefix)
        let (suggestions, range) = context.autocompleteQuery(
            for: text,
            peers: peerCandidates,
            cursorPosition: cursorPosition
        )

        setAutocompleteState(suggestions: suggestions, range: suggestions.isEmpty ? nil : range)
    }

    func completeNickname(_ nickname: String, in text: inout String) -> Int {
        guard let context, let range = context.autocompleteRange else { return text.count }

        let replacementStart = Range(range, in: text).map { text.distance(from: text.startIndex, to: $0.lowerBound) }
        text = context.applyAutocompleteSuggestion(nickname, to: text, range: range)

        context.showAutocomplete = false
        context.autocompleteSuggestions = []
        context.autocompleteRange = nil
        context.selectedAutocompleteIndex = 0

        return replacementStart.map { $0 + nickname.count } ?? text.count
    }

    func parseMentions(from content: String) -> [String] {
        // Fast reject: almost no message contains an `@`, so skip NSString
        // bridging, regex matching, and mesh peer dictionary copy on hot paths.
        guard let context, content.utf8.contains(UInt8(ascii: "@")) else { return [] }
        let regex = ChatViewModel.Patterns.mention
        let nsContent = content as NSString
        let fullRange = NSRange(location: 0, length: nsContent.length)

        // Extract unique normalized candidate tokens from the message first
        // (usually 1-3) so we can match against peers/geoNicknames without
        // normalizing and inserting thousands of unrelated participants.
        var candidates: [(raw: String, normalized: String)] = []
        var needed = Set<String>()
        var neededBaseNames = Set<String>()
        var neededSuffixes = Set<String>()
        var seenNonASCIISlices = Set<Data>()
        var nonASCIIBytesNormalized = 0
        var scannedMatches = 0

        regex.enumerateMatches(in: content, options: [], range: fullRange) { match, _, stop in
            guard let match else { return }
            scannedMatches += 1
            if scannedMatches >= Self.maxScannedMentionMatches {
                stop.pointee = true
            }
            guard let range = Range(match.range(at: 1), in: content) else { return }
            let slice = content[range]
            let utf8 = slice.utf8
            // `#` can only appear in the optional suffix (see `Patterns.mention`).
            let suffixBytes = utf8.contains(UInt8(ascii: "#")) ? Self.mentionSuffixUTF8Bytes : 0
            guard utf8.count - suffixBytes <= Self.maxCandidateMentionNameUTF8Bytes else { return }

            let canonical: String
            if utf8.allSatisfy({ $0 < 0x80 }) {
                canonical = String(slice)
            } else {
                let rawBytes = Data(utf8)
                guard seenNonASCIISlices.insert(rawBytes).inserted else { return }
                guard nonASCIIBytesNormalized + rawBytes.count <= Self.maxCumulativeNonASCIIMentionUTF8Bytes else {
                    return
                }
                nonASCIIBytesNormalized += rawBytes.count
                canonical = String(slice).normalizedNickname
            }

            let normalized = canonical.lowercased()
            if needed.insert(normalized).inserted {
                candidates.append((canonical, normalized))
                if let hashIdx = normalized.lastIndex(of: "#") {
                    let suffix = String(normalized[normalized.index(after: hashIdx)...])
                    neededSuffixes.insert(suffix)
                } else {
                    neededBaseNames.insert(normalized)
                }
            }
        }
        guard !candidates.isEmpty else { return [] }

        var matched = Set<String>()
        let normalizedMyNick = context.nickname.normalizedNickname.lowercased()
        if needed.remove(normalizedMyNick) != nil {
            matched.insert(normalizedMyNick)
        }
        let myMeshToken = normalizedMyNick + "#" + String(context.myPeerID.id.prefix(4)).lowercased()
        if needed.remove(myMeshToken) != nil {
            matched.insert(myMeshToken)
        }

        if !needed.isEmpty {
            for nick in context.meshPeerNicknames().values {
                let normalized = nick.normalizedNickname.lowercased()
                if needed.remove(normalized) != nil {
                    matched.insert(normalized)
                    if needed.isEmpty { break }
                }
            }
        }

        if !needed.isEmpty, case .location(let channel) = context.activeChannel {
            if !neededSuffixes.isEmpty,
               let identity = try? context.deriveNostrIdentity(forGeohash: channel.geohash) {
                let myGeoToken = normalizedMyNick + "#" + String(identity.publicKeyHex.suffix(4)).lowercased()
                if needed.remove(myGeoToken) != nil {
                    matched.insert(myGeoToken)
                }
            }

            if !needed.isEmpty {
                // O(1) per-token lookup when backed by `LocationPresenceStore`'s
                // incrementally maintained mention index.
                if context.geoNicknamesRevision != nil {
                    for candidate in Array(needed) {
                        if candidate.contains("#") {
                            if context.containsGeoMentionToken(candidate) == true {
                                matched.insert(candidate)
                                needed.remove(candidate)
                            }
                        } else {
                            if context.containsGeoBaseNickname(candidate) == true {
                                matched.insert(candidate)
                                needed.remove(candidate)
                            }
                        }
                    }
                } else {
                    let needsBase = !neededBaseNames.isEmpty && !needed.isDisjoint(with: neededBaseNames)
                    for (pubkey, nick) in context.geoNicknames {
                        let suffix = String(pubkey.suffix(4)).lowercased()
                        let suffixRelevant = neededSuffixes.contains(suffix)
                        if !needsBase && !suffixRelevant {
                            continue
                        }
                        let normalized = nick.normalizedNickname.lowercased()
                        guard !normalized.isEmpty else { continue }
                        if needsBase, needed.remove(normalized) != nil {
                            matched.insert(normalized)
                        }
                        if suffixRelevant {
                            let suffixed = normalized + "#" + suffix
                            if needed.remove(suffixed) != nil {
                                matched.insert(suffixed)
                            }
                        }
                        if needed.isEmpty { break }
                    }
                }
            }
        }

        guard !matched.isEmpty else { return [] }
        return candidates.compactMap { matched.contains($0.normalized) ? $0.raw : nil }
    }
}

private extension ChatComposerCoordinator {
    /// Shows `suggestions` (hidden when empty) with the highlight reset to the
    /// first one. Writes only the properties that change: each write
    /// republishes the composer state, which re-renders every message row.
    func setAutocompleteState(suggestions: [String], range: NSRange?) {
        guard let context else { return }
        let isShown = !suggestions.isEmpty
        if context.autocompleteSuggestions != suggestions {
            context.autocompleteSuggestions = suggestions
        }
        if context.autocompleteRange != range {
            context.autocompleteRange = range
        }
        if context.showAutocomplete != isShown {
            context.showAutocomplete = isShown
        }
        if context.selectedAutocompleteIndex != 0 {
            context.selectedAutocompleteIndex = 0
        }
    }

    func autocompleteCandidates(matchingPrefix prefix: String) -> [String] {
        guard let context else { return [] }
        switch context.activeChannel {
        case .mesh:
            return context.unblockedMeshNicknames(excluding: context.meshNickname)

        case .location(let channel):
            let myToken: String? = (try? context.deriveNostrIdentity(forGeohash: channel.geohash))
                .map { context.nickname + "#" + String($0.publicKeyHex.suffix(4)) }
            let blockedSnapshot = context.blockedNostrPubkeysSnapshot()
            let isBlocked: (String) -> Bool = { pubkey in
                if let blockedSnapshot {
                    return blockedSnapshot.contains(pubkey)
                }
                return context.isNostrBlocked(pubkeyHexLowercased: pubkey)
            }

            if let revision = context.geoNicknamesRevision {
                refreshGeoAutocompleteCacheIfNeeded(revision: revision, geoNicknames: context.geoNicknames)
                if prefix.isEmpty {
                    // `cachedGeoEntriesByToken` is sorted by `token`: stop after
                    // collecting the first 5 unique unblocked tokens.
                    var top: [String] = []
                    top.reserveCapacity(5)
                    for entry in cachedGeoEntriesByToken {
                        guard entry.token != myToken, !isBlocked(entry.pubkey) else { continue }
                        if top.last == entry.token { continue }
                        top.append(entry.token)
                        if top.count == 5 { break }
                    }
                    return top
                }
                // Binary-search lower bound on `normalizedLower` for O(log N + K) prefix lookup.
                let prefixHasHash = prefix.contains("#")
                let searchPrefix: String
                if prefixHasHash, let hashIdx = prefix.firstIndex(of: "#") {
                    searchPrefix = String(prefix[..<hashIdx])
                } else {
                    searchPrefix = prefix
                }
                var lo = 0
                var hi = cachedGeoEntriesByNormalized.count
                while lo < hi {
                    let mid = lo + (hi - lo) / 2
                    if cachedGeoEntriesByNormalized[mid].normalizedLower < searchPrefix {
                        lo = mid + 1
                    } else {
                        hi = mid
                    }
                }
                var top: [String] = []
                top.reserveCapacity(6)
                var seenTokens = Set<String>()
                for idx in lo..<cachedGeoEntriesByNormalized.count {
                    let entry = cachedGeoEntriesByNormalized[idx]
                    if !entry.normalizedLower.hasPrefix(searchPrefix) {
                        break
                    }
                    if prefixHasHash && !entry.token.lowercased().hasPrefix(prefix) {
                        continue
                    }
                    guard entry.token != myToken else { continue }
                    if top.count == 5, let last = top.last, entry.token >= last {
                        continue
                    }
                    guard !isBlocked(entry.pubkey), seenTokens.insert(entry.token).inserted else {
                        continue
                    }
                    let insertIdx = top.firstIndex { entry.token < $0 } ?? top.endIndex
                    top.insert(entry.token, at: insertIdx)
                    if top.count > 5 {
                        top.removeLast()
                    }
                }
                return top
            }

            var top: [String] = []
            top.reserveCapacity(6)
            var seenTokens = Set<String>()
            for (pubkey, nick) in context.geoNicknames {
                if !prefix.isEmpty && !nick.normalizedNickname.lowercased().hasPrefix(prefix) {
                    continue
                }
                let token = "\(nick)#\(pubkey.suffix(4))"
                guard token != myToken else { continue }
                if top.count == 5, let last = top.last, token >= last {
                    continue
                }
                guard !isBlocked(pubkey), seenTokens.insert(token).inserted else { continue }
                let insertIdx = top.firstIndex { token < $0 } ?? top.endIndex
                top.insert(token, at: insertIdx)
                if top.count > 5 {
                    top.removeLast()
                }
            }
            return top
        }
    }

    func refreshGeoAutocompleteCacheIfNeeded(revision: UInt64, geoNicknames: [String: String]) {
        guard cachedGeoAutocompleteRevision != revision else { return }
        var entries: [GeoAutocompleteEntry] = []
        entries.reserveCapacity(geoNicknames.count)
        for (pubkey, nick) in geoNicknames {
            let normalizedLower = nick.normalizedNickname.lowercased()
            let token = "\(nick)#\(pubkey.suffix(4))"
            entries.append(GeoAutocompleteEntry(normalizedLower: normalizedLower, token: token, pubkey: pubkey))
        }
        cachedGeoEntriesByNormalized = entries.sorted { lhs, rhs in
            if lhs.normalizedLower != rhs.normalizedLower {
                return lhs.normalizedLower < rhs.normalizedLower
            }
            return lhs.token < rhs.token
        }
        cachedGeoEntriesByToken = entries.sorted { $0.token < $1.token }
        cachedGeoAutocompleteRevision = revision
    }
}
