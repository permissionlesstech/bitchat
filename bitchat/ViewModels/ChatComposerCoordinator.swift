import BitFoundation
import Foundation

/// The narrow surface `ChatComposerCoordinator` needs from its owner.
///
/// Follows the `ChatDeliveryContext` exemplar: the coordinator depends on the
/// minimal context it actually uses instead of holding an `unowned` back-ref
/// to the whole `ChatViewModel`. This keeps the coordinator independently
/// testable (see `ChatComposerCoordinatorContextTests`) and makes its true
/// dependencies explicit.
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
}

@MainActor
final class ChatComposerCoordinator {
    private unowned let context: any ChatComposerContext

    init(context: any ChatComposerContext) {
        self.context = context
    }

    func updateAutocomplete(for text: String, cursorPosition: Int) {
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
        guard let range = context.autocompleteRange else { return text.count }

        text = context.applyAutocompleteSuggestion(nickname, to: text, range: range)

        context.showAutocomplete = false
        context.autocompleteSuggestions = []
        context.autocompleteRange = nil
        context.selectedAutocompleteIndex = 0

        return range.location + nickname.count + (nickname.hasPrefix("@") ? 1 : 2)
    }

    func parseMentions(from content: String) -> [String] {
        // Fast reject: almost no message contains an `@`, so skip NSString
        // bridging, regex matching, and mesh peer dictionary copy on hot paths.
        guard content.contains("@") else { return [] }
        let regex = ChatViewModel.Patterns.mention
        let nsContent = content as NSString
        let matches = regex.matches(
            in: content,
            options: [],
            range: NSRange(location: 0, length: nsContent.length)
        )
        guard !matches.isEmpty else { return [] }

        let peerNicknames = context.meshPeerNicknames()
        var validTokens = Set(peerNicknames.values.map { $0.normalizedNickname.lowercased() })
        let normalizedMyNick = context.nickname.normalizedNickname.lowercased()
        validTokens.insert(normalizedMyNick)
        validTokens.insert(normalizedMyNick + "#" + String(context.myPeerID.id.prefix(4)).lowercased())

        if case .location(let channel) = context.activeChannel {
            if let identity = try? context.deriveNostrIdentity(forGeohash: channel.geohash) {
                validTokens.insert(
                    normalizedMyNick + "#" + String(identity.publicKeyHex.suffix(4)).lowercased()
                )
            }
            for (pubkey, nick) in context.geoNicknames {
                let normalized = nick.normalizedNickname.lowercased()
                if !normalized.isEmpty {
                    validTokens.insert(normalized)
                    validTokens.insert(normalized + "#" + String(pubkey.suffix(4)).lowercased())
                }
            }
        }

        var mentions: [String] = []
        var seen = Set<String>()
        for match in matches {
            guard let range = Range(match.range(at: 1), in: content) else { continue }
            let mentionedName = String(content[range])
            let normalizedMention = mentionedName.normalizedNickname.lowercased()
            if validTokens.contains(normalizedMention), seen.insert(normalizedMention).inserted {
                mentions.append(mentionedName)
            }
        }

        return mentions
    }
}

private extension ChatComposerCoordinator {
    /// Shows `suggestions` (hidden when empty) with the highlight reset to the
    /// first one. Writes only the properties that change: each write
    /// republishes the composer state, which re-renders every message row.
    func setAutocompleteState(suggestions: [String], range: NSRange?) {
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
        switch context.activeChannel {
        case .mesh:
            let values = context.meshPeerNicknames().values
            return Array(values.filter { nick in
                nick != context.meshNickname && !context.isMeshNicknameBlocked(nick)
            })

        case .location(let channel):
            var tokens = Set<String>()
            for (pubkey, nick) in context.geoNicknames {
                if !prefix.isEmpty && !nick.normalizedNickname.lowercased().hasPrefix(prefix) {
                    continue
                }
                guard !context.isNostrBlocked(pubkeyHexLowercased: pubkey) else { continue }
                tokens.insert("\(nick)#\(pubkey.suffix(4))")
            }
            if let identity = try? context.deriveNostrIdentity(forGeohash: channel.geohash) {
                let myToken = context.nickname + "#" + String(identity.publicKeyHex.suffix(4))
                tokens.remove(myToken)
            }
            return Array(tokens)
        }
    }
}
