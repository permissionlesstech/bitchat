//
// CommandProcessor.swift
// bitchat
//
// Handles command parsing and execution for BitChat
// This is free and unencumbered software released into the public domain.
//

import Foundation
import BitFoundation
import BitLogger

/// Result of command processing
enum CommandResult {
    case success(message: String?)
    case error(message: String)
    case handled  // Command handled, no message needed
}

/// Simple struct for geo participant info used by CommandProcessor
struct CommandGeoParticipant {
    let id: String        // pubkey hex (lowercased)
    let displayName: String
}

/// The conversation a command was typed into, captured when the command is
/// issued so deferred output (e.g. an async /ping result, which can arrive
/// many seconds later) lands there even if the user switches chats first.
enum CommandOutputDestination: Equatable {
    /// The #mesh public timeline. Commands that defer output (/ping) are
    /// mesh-only, so a non-DM origin is always the mesh timeline.
    case meshTimeline
    /// The private chat that was open when the command was typed.
    case privateChat(PeerID)
}

/// Protocol defining what CommandProcessor needs from its context.
/// This breaks the circular dependency between CommandProcessor and ChatViewModel.
@MainActor
protocol CommandContextProvider: AnyObject {
    // MARK: - State Properties
    var nickname: String { get }
    var activeChannel: ChannelID { get }
    var isTeleported: Bool { get }
    var selectedPrivateChatPeer: PeerID? { get }
    var blockedUsers: Set<String> { get }
    var idBridge: NostrIdentityBridge { get }

    // MARK: - Peer Lookup
    func getPeerIDForNickname(_ nickname: String) -> PeerID?
    func getVisibleGeoParticipants() -> [CommandGeoParticipant]
    func nostrPubkeyForDisplayName(_ displayName: String) -> String?
    /// A /block or /unblock by name changed which geohash participants are
    /// hidden; the roster re-filters instead of waiting for its timer.
    func geohashBlockListDidChange()
    func didUpdateBlockedPeers()
    func resolvePeerFingerprint(for peerID: PeerID) -> String?
    var usesUnifiedBlockTargetResolution: Bool { get }
    func resolvePeerForBlockCommand(nickname: String, includeBlocked: Bool) -> (peerID: PeerID, fingerprint: String)?
    func blockedPeerNicknames() -> [String]
    @discardableResult
    func blockUser(_ peerID: PeerID, nickname: String) -> String?
    @discardableResult
    func unblockUser(_ peerID: PeerID, fingerprint: String) -> Bool
    func isPeerBlocked(_ peerID: PeerID) -> Bool
    func isGeoDMBlocked(_ peerID: PeerID) -> Bool
    func hasGeoDMRecipientKey(_ peerID: PeerID) -> Bool
    func isGroupMember(_ groupPeerID: PeerID) -> Bool

    // MARK: - Chat Actions
    func startPrivateChat(with peerID: PeerID)
    func sendPrivateMessage(_ content: String, to peerID: PeerID)
    func sendPrivateEmote(
        wireContent: String,
        localEcho: String,
        to peerID: PeerID,
        fallbackMeshService: Transport?,
        fallbackNickname: String
    )
    func privateChatMatchesNickname(_ nickname: String, for peerID: PeerID) -> Bool
    func resolveGroupMemberNickname(_ nickname: String, in groupPeerID: PeerID) -> String?
    func clearCurrentPublicTimeline()
    /// Empties the peer's chat (single-writer store intent for `/clear`).
    func clearPrivateChat(_ peerID: PeerID)
    func sendPublicRaw(_ content: String)
    /// Sends a normal public message (with local echo) to the active channel.
    func sendPublicMessage(_ content: String)
    /// Sends a normal public message (with local echo) to a specific captured channel.
    func sendPublicMessage(_ content: String, to channel: ChannelID, teleported: Bool)

    // MARK: - System Messages
    func addLocalPrivateSystemMessage(_ content: String, to peerID: PeerID)
    func addPublicSystemMessage(_ content: String)
    func addPublicSystemMessage(_ content: String, to channel: ChannelID)
    /// The conversation the user is typing into right now. Commands that
    /// finish asynchronously capture this BEFORE starting async work, so a
    /// chat switch cannot misroute their deferred output.
    func currentCommandDestination() -> CommandOutputDestination
    /// Routes deferred command output (e.g. an async /ping result) into the
    /// conversation captured when the command was issued.
    func addCommandOutput(_ content: String, to destination: CommandOutputDestination)

    // MARK: - Groups
    // Group logic lives in `ChatGroupCoordinator`; these forward the parsed
    // /group subcommands.
    func groupCreate(named name: String) -> CommandResult
    func groupInvite(nickname: String) -> CommandResult
    func groupRemove(nickname: String) -> CommandResult
    func groupLeave() -> CommandResult
    func groupList() -> CommandResult
}

extension CommandContextProvider {
    var isTeleported: Bool { false }

    func sendPublicMessage(_ content: String, to _: ChannelID, teleported _: Bool) {
        sendPublicMessage(content)
    }

    func addPublicSystemMessage(_ content: String, to _: ChannelID) {
        addPublicSystemMessage(content)
    }

    func sendPrivateEmote(
        wireContent: String,
        localEcho: String,
        to peerID: PeerID,
        fallbackMeshService: Transport?,
        fallbackNickname: String
    ) {
        if peerID.isGroup {
            sendPrivateMessage(wireContent, to: peerID)
            return
        }
        if let mesh = fallbackMeshService {
            let recipientNickname = mesh.peerNickname(peerID: peerID) ?? fallbackNickname
            mesh.sendPrivateMessage(
                wireContent,
                to: peerID,
                recipientNickname: recipientNickname,
                messageID: UUID().uuidString
            )
            addLocalPrivateSystemMessage(localEcho, to: peerID)
        } else {
            sendPrivateMessage(wireContent, to: peerID)
            addLocalPrivateSystemMessage(localEcho, to: peerID)
        }
    }

    func privateChatMatchesNickname(_ nickname: String, for peerID: PeerID) -> Bool {
        guard let resolved = getPeerIDForNickname(nickname) else { return false }
        return resolved == peerID || resolved.toShort() == peerID.toShort()
    }

    func resolveGroupMemberNickname(_ nickname: String, in _: PeerID) -> String? {
        getPeerIDForNickname(nickname) != nil ? nickname : nil
    }

    func resolvePeerFingerprint(for peerID: PeerID) -> String? {
        guard !peerID.isGeoDM, !peerID.isGeoChat, !peerID.isGroup else { return nil }
        return peerID.noiseKey?.sha256Fingerprint()
    }

    var usesUnifiedBlockTargetResolution: Bool { false }

    func resolvePeerForBlockCommand(nickname _: String, includeBlocked _: Bool) -> (peerID: PeerID, fingerprint: String)? {
        nil
    }

    func blockedPeerNicknames() -> [String] { [] }

    func didUpdateBlockedPeers() {}

    func blockUser(_: PeerID, nickname _: String) -> String? { nil }

    func unblockUser(_: PeerID, fingerprint _: String) -> Bool { false }
}

/// Processes chat commands in a focused, efficient way
@MainActor
final class CommandProcessor {
    weak var contextProvider: CommandContextProvider?
    weak var meshService: Transport?
    /// Mesh-only command surfaces, absent when the transport lacks them.
    private var meshDiagnostics: MeshDiagnosing? { meshService as? MeshDiagnosing }
    private var meshArchive: MeshPublicArchiving? { meshService as? MeshPublicArchiving }
    private let identityManager: SecureIdentityStateManagerProtocol
    /// Remembers peers blocked via `/block` in this session so `/unblock` still
    /// resolves offline contacts whose favorite/route entries were removed on block.
    private var recentlyBlockedPeersByNickname: [String: (peerID: PeerID, fingerprint: String)] = [:]
    private var inFlightPayTasks: [UUID: Task<Void, Never>] = [:]
    private(set) var activePayTaskCount = 0
    private var wipeGeneration: UInt64 = 0
    private var panicGeneration: UInt64 = 0
    var cashuSpendableBalance: (String) -> Int = { unit in
        CashuWalletStore.shared.spendableBalance(unit: unit)
    }
    var prepareCashuSendToken: (Int, String, String?, Bool, Int?) async throws -> String = { amount, unit, memo, allowOnlineSplit, maxEncodedUTF8Bytes in
        try await CashuWalletStore.shared.prepareSendToken(
            amount: amount,
            unit: unit,
            memo: memo,
            allowOnlineSplit: allowOnlineSplit,
            maxEncodedUTF8Bytes: maxEncodedUTF8Bytes
        )
    }
    var cancelPreparedCashuSendToken: (String) -> Void = { rawToken in
        CashuWalletStore.shared.cancelUnsentPreparedToken(rawToken)
    }

    init(contextProvider: CommandContextProvider? = nil, meshService: Transport? = nil, identityManager: SecureIdentityStateManagerProtocol) {
        self.contextProvider = contextProvider
        self.meshService = meshService
        self.identityManager = identityManager
    }

    /// Cancels all in-flight async `/pay` tasks on panic wipe without rolling
    /// back tokens into an already-wiped wallet.
    func resetForPanic() {
        panicGeneration &+= 1
        cancelInFlightPayTasks()
    }

    /// Cancels all in-flight async `/pay` tasks on identity change so prepared
    /// tokens are rolled back and never sent under the restored identity.
    func cancelInFlightPayTasks() {
        wipeGeneration &+= 1
        for task in inFlightPayTasks.values {
            task.cancel()
        }
        inFlightPayTasks.removeAll(keepingCapacity: false)
        recentlyBlockedPeersByNickname.removeAll(keepingCapacity: false)
    }
    
    /// Process a command string
    @MainActor
    func process(_ command: String) -> CommandResult {
        let parts = command.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
        guard let cmd = parts.first else { return .error(message: String(localized: "command.error.invalid", defaultValue: "invalid command", comment: "Error for an empty or unparseable slash command")) }
        let args = parts.count > 1 ? String(parts[1]) : ""
        
        // Geohash context: disable favoriting in public geohash or GeoDM
        let inGeoPublic: Bool = {
            switch contextProvider?.activeChannel ?? .mesh {
            case .mesh: return false
            case .location: return true
            }
        }()
        let inGeoDM = contextProvider?.selectedPrivateChatPeer?.isGeoDM == true

        switch cmd {
        case "/m", "/msg":
            return handleMessage(args)
        case "/w", "/who":
            return handleWho()
        case "/clear":
            return handleClear()
        case "/hug":
            return handleEmote(args, command: "hug", action: "hugs", emoji: "🫂")
        case "/slap":
            return handleEmote(args, command: "slap", action: "slaps", emoji: "🐟", suffix: " around a bit with a large trout")
        case "/block":
            return handleBlock(args)
        case "/unblock":
            return handleUnblock(args)
        case "/group":
            if inGeoPublic || inGeoDM { return .error(message: String(localized: "command.error.groups_mesh_only", defaultValue: "groups are only for mesh peers in #mesh", comment: "Error when a group command is used outside the mesh channel")) }
            return handleGroup(args)
        case "/ping":
            if inGeoPublic || inGeoDM { return .error(message: String(localized: "command.error.ping_mesh_only", defaultValue: "ping only works for mesh peers in #mesh", comment: "Error when /ping is used outside the mesh channel")) }
            return handlePing(args)
        case "/trace":
            if inGeoPublic || inGeoDM { return .error(message: String(localized: "command.error.trace_mesh_only", defaultValue: "trace only works for mesh peers in #mesh", comment: "Error when /trace is used outside the mesh channel")) }
            return handleTrace(args)
        case "/pay":
            return handlePay(args)
        case "/help":
            return .success(message: Self.helpText)
        default:
            return .error(message: String(format: String(localized: "command.error.unknown", defaultValue: "unknown command: %@ — type /help for commands", comment: "Error for an unrecognized slash command; placeholder is the typed command"), locale: .current, String(cmd)))
        }
    }

    /// Local-only command reference, printed as a system message. The
    /// suggestion panel hides once arguments are typed, and typos used to
    /// dead-end in a bare "unknown command" — this is the way out.
    static var helpText: String {
        String(localized: "command.help.text", defaultValue: "commands:\n/msg @name [message] — start a private chat\n/who — list who's here\n/clear — clear this chat\n/hug @name — send a hug\n/slap @name — slap with a large trout\n/block @name · /unblock @name\n/group create <name> — start an encrypted group\n/group invite @name · /group remove @name — manage members (creator)\n/group leave · /group list — leave or list your groups\n/ping @name — measure round-trip time (mesh only)\n/trace @name — estimated mesh path (mesh only)\n/pay <token> — send a cashu ecash token in this chat\n/help — this list", comment: "The /help reference list; command syntax stays verbatim, only the descriptions after each dash are translated")
    }

    // MARK: - Command Handlers
    
    private func handleMessage(_ args: String) -> CommandResult {
        let parts = args.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
        // split(omittingEmptySubsequences: false) always returns at least one
        // element, so check the nickname itself for emptiness.
        let targetName = String(parts[0])
        let nickname = targetName.hasPrefix("@") ? String(targetName.dropFirst()) : targetName
        
        guard !nickname.isEmpty else {
            return .error(message: String(localized: "command.msg.usage", defaultValue: "usage: /msg @nickname [message]", comment: "Usage hint for /msg"))
        }
        
        guard let peerID = contextProvider?.getPeerIDForNickname(nickname) else {
            return .error(message: String(format: String(localized: "command.msg.not_found", defaultValue: "'%@' not found", comment: "Error when /msg can't resolve the nickname"), locale: .current, nickname))
        }

        contextProvider?.startPrivateChat(with: peerID)

        if parts.count > 1 {
            let message = String(parts[1])
            contextProvider?.sendPrivateMessage(message, to: peerID)
        }
        
        return .success(message: String(format: String(localized: "command.msg.started", defaultValue: "started private chat with %@", comment: "Confirmation after /msg opens a private chat"), locale: .current, nickname))
    }
    
    private func handleWho() -> CommandResult {
        // Show geohash participants when in a geohash channel; otherwise mesh peers
        switch contextProvider?.activeChannel ?? .mesh {
        case .location(let ch):
            // Geohash context: show visible geohash participants (exclude self)
            guard let vm = contextProvider else { return .success(message: String(localized: "command.who.nobody", defaultValue: "nobody around", comment: "Reply to /who when no context is available")) }
            let myHex = (try? vm.idBridge.deriveIdentity(forGeohash: ch.geohash))?.publicKeyHex.lowercased()
            let people = vm.getVisibleGeoParticipants().filter { person in
                if let me = myHex { return person.id.lowercased() != me }
                return true
            }
            let names = people.map { $0.displayName }
            if names.isEmpty { return .success(message: String(localized: "command.who.none_online", defaultValue: "no one else is online right now", comment: "Reply to /who when nobody else is online")) }
            return .success(message: String(format: String(localized: "command.who.online", defaultValue: "online: %@", comment: "Reply to /who; placeholder is the list of names"), locale: .current, names.sorted().joined(separator: ", ")))
        case .mesh:
            // Mesh context: show connected peer nicknames
            guard let peers = meshService?.getPeerNicknames(), !peers.isEmpty else {
                return .success(message: String(localized: "command.who.none_online", defaultValue: "no one else is online right now", comment: "Reply to /who when nobody else is online"))
            }
            let onlineList = peers.values.sorted().joined(separator: ", ")
            return .success(message: String(format: String(localized: "command.who.online", defaultValue: "online: %@", comment: "Reply to /who; placeholder is the list of names"), locale: .current, onlineList))
        }
    }
    
    private func handleClear() -> CommandResult {
        if let peerID = contextProvider?.selectedPrivateChatPeer {
            contextProvider?.clearPrivateChat(peerID)
        } else {
            contextProvider?.clearCurrentPublicTimeline()
        }
        return .handled
    }
    
    private func handleEmote(_ args: String, command: String, action: String, emoji: String, suffix: String = "") -> CommandResult {
        let targetName = args.trimmed
        guard !targetName.isEmpty else {
            return .error(message: String(format: String(localized: "command.action.usage", defaultValue: "usage: /%@ <nickname>", comment: "Usage hint for a command that takes a nickname; placeholder is the command name"), locale: .current, command))
        }

        let nickname = targetName.hasPrefix("@") ? String(targetName.dropFirst()) : targetName
        guard let myNickname = contextProvider?.nickname else {
            return .error(message: String(format: String(localized: "command.action.not_found", defaultValue: "cannot %1$@ %2$@: not found", comment: "Error when an action command can't resolve its target; placeholders are the command and the nickname"), locale: .current, command, nickname))
        }

        if let selectedPeer = contextProvider?.selectedPrivateChatPeer {
            if selectedPeer.isGroup {
                let resolvedMemberName = contextProvider?.resolveGroupMemberNickname(nickname, in: selectedPeer)
                    ?? (contextProvider?.getPeerIDForNickname(nickname) != nil ? nickname : nil)
                guard let groupTarget = resolvedMemberName else {
                    return .error(message: String(format: String(localized: "command.action.not_found", defaultValue: "cannot %1$@ %2$@: not found", comment: "Error when an action command can't resolve its target; placeholders are the command and the nickname"), locale: .current, command, nickname))
                }
                let groupEmote = "* \(emoji) \(myNickname) \(action) \(groupTarget)\(suffix) *"
                contextProvider?.sendPrivateEmote(
                    wireContent: groupEmote,
                    localEcho: "",
                    to: selectedPeer,
                    fallbackMeshService: meshService,
                    fallbackNickname: groupTarget
                )
                return .handled
            }

            let matchesSelectedPeer = contextProvider?.privateChatMatchesNickname(nickname, for: selectedPeer) == true
            let resolvedOtherPeer = contextProvider?.getPeerIDForNickname(nickname)
            guard matchesSelectedPeer || resolvedOtherPeer != nil else {
                return .error(message: String(format: String(localized: "command.action.not_found", defaultValue: "cannot %1$@ %2$@: not found", comment: "Error when an action command can't resolve its target; placeholders are the command and the nickname"), locale: .current, command, nickname))
            }

            let isAddressingSelectedPeer = matchesSelectedPeer || {
                guard let resolvedOtherPeer else { return false }
                return resolvedOtherPeer == selectedPeer || (!selectedPeer.isGeoDM && !resolvedOtherPeer.isGeoDM && resolvedOtherPeer.toShort() == selectedPeer.toShort())
            }()

            let wireMessage = isAddressingSelectedPeer
                ? "* \(emoji) \(myNickname) \(action) you\(suffix) *"
                : "* \(emoji) \(myNickname) \(action) \(nickname)\(suffix) *"
            let pastAction: String = {
                switch action {
                case "hugs": return "hugged"
                case "slaps": return "slapped"
                default: return action.hasSuffix("e") ? action + "d" : action + "ed"
                }
            }()
            let localText = "\(emoji) you \(pastAction) \(nickname)\(suffix)"
            contextProvider?.sendPrivateEmote(
                wireContent: wireMessage,
                localEcho: localText,
                to: selectedPeer,
                fallbackMeshService: meshService,
                fallbackNickname: nickname
            )
            return .handled
        }

        guard contextProvider?.getPeerIDForNickname(nickname) != nil else {
            return .error(message: String(format: String(localized: "command.action.not_found", defaultValue: "cannot %1$@ %2$@: not found", comment: "Error when an action command can't resolve its target; placeholders are the command and the nickname"), locale: .current, command, nickname))
        }

        let emoteContent = "* \(emoji) \(myNickname) \(action) \(nickname)\(suffix) *"
        // In public chat: send to active public channel (mesh or geohash)
        contextProvider?.sendPublicRaw(emoteContent)
        let publicEcho = "\(emoji) \(myNickname) \(action) \(nickname)\(suffix)"
        contextProvider?.addPublicSystemMessage(publicEcho)

        return .handled
    }

    private func resolveBlockTarget(nickname: String, includeBlocked: Bool) -> (peerID: PeerID, fingerprint: String)? {
        if let resolved = contextProvider?.resolvePeerForBlockCommand(nickname: nickname, includeBlocked: includeBlocked) {
            return resolved
        }
        if contextProvider?.usesUnifiedBlockTargetResolution != true,
           let peerID = contextProvider?.getPeerIDForNickname(nickname),
           !peerID.isGeoDM, !peerID.isGeoChat, !peerID.isGroup,
           let fingerprint = contextProvider?.resolvePeerFingerprint(for: peerID)
            ?? meshService?.getFingerprint(for: peerID)
            ?? peerID.noiseKey?.sha256Fingerprint() {
            return (peerID, fingerprint)
        }
        if includeBlocked, let remembered = recentlyBlockedPeersByNickname[nickname.normalizedNickname.lowercased()] {
            return remembered
        }
        return nil
    }

    private func handleBlock(_ args: String) -> CommandResult {
        let targetName = args.trimmed

        if targetName.isEmpty {
            // List blocked users (mesh/Noise contacts) and geohash (Nostr) blocks
            let meshBlocked = contextProvider?.blockedUsers ?? []
            var blockedNicknames = Set<String>(contextProvider?.blockedPeerNicknames() ?? [])
            if let peers = meshService?.getPeerNicknames() {
                for (peerID, nickname) in peers {
                    if let fingerprint = meshService?.getFingerprint(for: peerID) ?? peerID.noiseKey?.sha256Fingerprint(),
                       meshBlocked.contains(fingerprint) || identityManager.isBlocked(fingerprint: fingerprint) {
                        blockedNicknames.insert(nickname)
                    }
                }
            }

            // Geohash blocked names (prefer visible display names; fallback to #suffix)
            let geoBlocked = Array(identityManager.getBlockedNostrPubkeys())
            var geoNames: [String] = []
            if let vm = contextProvider {
                let visible = vm.getVisibleGeoParticipants()
                let visibleIndex = Dictionary(uniqueKeysWithValues: visible.map { ($0.id.lowercased(), $0.displayName) })
                for pk in geoBlocked {
                    if let name = visibleIndex[pk.lowercased()] {
                        geoNames.append(name)
                    } else {
                        geoNames.append(Self.listedAnonName(forNostrPubkey: pk))
                    }
                }
            }

            let meshList = blockedNicknames.isEmpty ? "none" : blockedNicknames.sorted().joined(separator: ", ")
            let geoList = geoNames.isEmpty ? "none" : geoNames.sorted().joined(separator: ", ")
            return .success(message: String(format: String(localized: "command.block.list", defaultValue: "blocked peers: %1$@ | geohash blocks: %2$@", comment: "Reply to /block with no argument; placeholders are the mesh and geohash block lists"), locale: .current, meshList, geoList))
        }

        let nickname = targetName.hasPrefix("@") ? String(targetName.dropFirst()) : targetName

        if let (peerID, fingerprint) = resolveBlockTarget(nickname: nickname, includeBlocked: false)
            ?? resolveBlockTarget(nickname: nickname, includeBlocked: true) {
            recentlyBlockedPeersByNickname[nickname.normalizedNickname.lowercased()] = (peerID, fingerprint)
            if identityManager.isBlocked(fingerprint: fingerprint) {
                let fallbackNoiseKey = Self.fallbackNoiseKey(
                    for: peerID,
                    fingerprint: fingerprint,
                    identityManager: identityManager
                )
                Self.clearFavorites(
                    forFingerprint: fingerprint,
                    fallbackNoiseKey: fallbackNoiseKey,
                    identityManager: identityManager
                )
                contextProvider?.didUpdateBlockedPeers()
                return .success(message: String(format: String(localized: "command.block.already", defaultValue: "%@ is already blocked", comment: "Reply when /block targets an already-blocked nickname"), locale: .current, nickname))
            }
            if contextProvider?.blockUser(peerID, nickname: nickname) == nil {
                // Fallback for lightweight test contexts without UnifiedPeerService.
                let fallbackNoiseKey = Self.fallbackNoiseKey(
                    for: peerID,
                    fingerprint: fingerprint,
                    identityManager: identityManager
                )
                Self.markIdentityBlockedAndClearFavorites(
                    fingerprint: fingerprint,
                    nickname: nickname,
                    fallbackNoiseKey: fallbackNoiseKey,
                    identityManager: identityManager
                )
                meshArchive?.purgeArchivedPublicMessages(from: peerID)
                contextProvider?.didUpdateBlockedPeers()
            }
            return .success(message: String(format: String(localized: "command.block.done", defaultValue: "blocked %@. you will no longer see their messages", comment: "Confirmation after blocking a mesh peer"), locale: .current, nickname))
        }
        // Mesh lookup failed; try geohash (Nostr) participant by display name
        if let pub = contextProvider?.nostrPubkeyForDisplayName(nickname) {
            if identityManager.isNostrBlocked(pubkeyHexLowercased: pub) {
                return .success(message: String(format: String(localized: "command.block.already", defaultValue: "%@ is already blocked", comment: "Reply when /block targets an already-blocked nickname"), locale: .current, nickname))
            }
            identityManager.setNostrBlocked(pub, isBlocked: true)
            contextProvider?.geohashBlockListDidChange()
            return .success(message: String(format: String(localized: "command.block.done_geo", defaultValue: "blocked %@ in geohash chats", comment: "Confirmation after blocking a geohash participant"), locale: .current, nickname))
        }

        return .error(message: String(format: String(localized: "command.block.failed", defaultValue: "cannot block %@: not found or unable to verify identity", comment: "Error when /block can't resolve or verify the target"), locale: .current, nickname))
    }

    private func handleUnblock(_ args: String) -> CommandResult {
        let targetName = args.trimmed
        guard !targetName.isEmpty else {
            return .error(message: String(localized: "command.unblock.usage", defaultValue: "usage: /unblock <nickname>", comment: "Usage hint for /unblock"))
        }

        let nickname = targetName.hasPrefix("@") ? String(targetName.dropFirst()) : targetName

        // A key blocked from Place Feed, Home Feed or a thread is usually not
        // a visible geohash participant, so `/block` lists it as `anon#…`.
        // A mesh peer or a geohash participant can show the same name, so
        // check the listed key first. The next `/unblock` reaches the other.
        if let pub = blockedNostrPubkey(forListedName: nickname) {
            identityManager.setNostrBlocked(pub, isBlocked: false)
            contextProvider?.geohashBlockListDidChange()
            return .success(message: String(format: String(localized: "command.unblock.done", defaultValue: "unblocked %@", comment: "Confirmation after unblocking a mesh peer"), locale: .current, nickname))
        }
        if let (peerID, fingerprint) = resolveBlockTarget(nickname: nickname, includeBlocked: true) {
            if !identityManager.isBlocked(fingerprint: fingerprint) {
                return .success(message: String(format: String(localized: "command.unblock.not_blocked", defaultValue: "%@ is not blocked", comment: "Reply when /unblock targets a nickname that isn't blocked"), locale: .current, nickname))
            }
            recentlyBlockedPeersByNickname.removeValue(forKey: nickname.normalizedNickname.lowercased())
            if contextProvider?.unblockUser(peerID, fingerprint: fingerprint) != true {
                Self.unblockIdentityAndAssociatedNostr(
                    fingerprint: fingerprint,
                    identityManager: identityManager
                ) {
                    identityManager.setBlocked(fingerprint, isBlocked: false)
                }
            }
            return .success(message: String(format: String(localized: "command.unblock.done", defaultValue: "unblocked %@", comment: "Confirmation after unblocking a mesh peer"), locale: .current, nickname))
        }
        // Try geohash unblock
        if let pub = contextProvider?.nostrPubkeyForDisplayName(nickname) {
            if !identityManager.isNostrBlocked(pubkeyHexLowercased: pub) {
                return .success(message: String(format: String(localized: "command.unblock.not_blocked", defaultValue: "%@ is not blocked", comment: "Reply when /unblock targets a nickname that isn't blocked"), locale: .current, nickname))
            }
            identityManager.setNostrBlocked(pub, isBlocked: false)
            contextProvider?.geohashBlockListDidChange()
            return .success(message: String(format: String(localized: "command.unblock.done_geo", defaultValue: "unblocked %@ in geohash chats", comment: "Confirmation after unblocking a geohash participant"), locale: .current, nickname))
        }
        return .error(message: String(format: String(localized: "command.unblock.failed", defaultValue: "cannot unblock %@: not found", comment: "Error when /unblock can't resolve the target"), locale: .current, nickname))
    }

    /// The name `/block` lists for a blocked Nostr key that is not a visible
    /// geohash participant: `anon#` and the key's last 4 hex digits, the
    /// same suffix the feeds show next to an author.
    private static func listedAnonName(forNostrPubkey pubkey: String) -> String {
        "anon#\(pubkey.lowercased().suffix(4))"
    }

    /// The one blocked Nostr key that `/block` lists as `name`. Nil when no
    /// key or more than one key has that name, so a shared suffix never
    /// unblocks the wrong person.
    private func blockedNostrPubkey(forListedName name: String) -> String? {
        let listedName = name.lowercased()
        let matches = identityManager.getBlockedNostrPubkeys().filter {
            Self.listedAnonName(forNostrPubkey: $0) == listedName
        }
        return matches.count == 1 ? matches.first : nil
    }
    
    private static var groupUsage: String { String(localized: "command.group.usage", defaultValue: "usage: /group create <name> · invite @name · remove @name · leave · list", comment: "Usage hint for /group subcommands") }

    private func handleGroup(_ args: String) -> CommandResult {
        let parts = args.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard let subcommand = parts.first else {
            return .error(message: Self.groupUsage)
        }
        let rest = parts.count > 1 ? String(parts[1]) : ""
        guard let provider = contextProvider else { return .handled }

        switch subcommand {
        case "create":
            return provider.groupCreate(named: rest)
        case "invite":
            return provider.groupInvite(nickname: rest)
        case "remove":
            return provider.groupRemove(nickname: rest)
        case "leave":
            return provider.groupLeave()
        case "list":
            return provider.groupList()
        default:
            return .error(message: Self.groupUsage)
        }
    }

    // MARK: - Mesh Diagnostics

    private enum MeshPeerResolution {
        case resolved(peerID: PeerID, nickname: String)
        case failed(CommandResult)
    }

    /// Resolves a mesh peer for /ping and /trace. Geohash identities are
    /// rejected — diagnostics measure the BLE mesh, not Nostr.
    private func resolveMeshPeer(_ args: String, command: String) -> MeshPeerResolution {
        let targetName = args.trimmed
        guard !targetName.isEmpty else {
            return .failed(.error(message: String(format: String(localized: "command.action.usage", defaultValue: "usage: /%@ <nickname>", comment: "Usage hint for a command that takes a nickname; placeholder is the command name"), locale: .current, command)))
        }
        let nickname = targetName.hasPrefix("@") ? String(targetName.dropFirst()) : targetName
        guard let peerID = contextProvider?.getPeerIDForNickname(nickname),
              !peerID.isGeoDM, !peerID.isGeoChat else {
            return .failed(.error(message: String(format: String(localized: "command.action.not_found_mesh", defaultValue: "cannot %1$@ %2$@: not found on mesh", comment: "Error when a mesh-only command can't resolve its target; placeholders are the command and the nickname"), locale: .current, command, nickname)))
        }
        return .resolved(peerID: peerID, nickname: nickname)
    }

    private func handlePing(_ args: String) -> CommandResult {
        let target: (peerID: PeerID, nickname: String)
        switch resolveMeshPeer(args, command: "ping") {
        case .resolved(let peerID, let nickname): target = (peerID, nickname)
        case .failed(let result): return result
        }

        let nickname = target.nickname
        let currentProvider = contextProvider
        // Capture the origin conversation now: the pong can arrive up to
        // meshPingTimeoutSeconds later, and reading the selected chat at
        // callback time would misroute the result after a chat switch.
        let destination = contextProvider?.currentCommandDestination() ?? .meshTimeline
        meshDiagnostics?.sendMeshPing(to: target.peerID) { [weak currentProvider] result in
            let provider = currentProvider
            guard let result else {
                provider?.addCommandOutput("no reply from \(nickname)", to: destination)
                return
            }
            let hopText: String = result.hops.map { hops in
                hops == 1 ? " · direct (1 hop)" : " · \(hops) hops"
            } ?? ""
            provider?.addCommandOutput("pong from \(nickname): \(result.rttMs) ms\(hopText)", to: destination)
        }
        return .success(message: String(format: String(localized: "command.ping.started", defaultValue: "pinging %@…", comment: "Confirmation that /ping sent a probe"), locale: .current, nickname))
    }

    private func handleTrace(_ args: String) -> CommandResult {
        let target: (peerID: PeerID, nickname: String)
        switch resolveMeshPeer(args, command: "trace") {
        case .resolved(let peerID, let nickname): target = (peerID, nickname)
        case .failed(let result): return result
        }

        guard let mesh = meshService,
              let intermediates = meshDiagnostics?.computeMeshPath(to: target.peerID) else {
            return .success(message: String(format: String(localized: "command.trace.no_path", defaultValue: "no known path to %@", comment: "Reply when /trace has no mesh path to the target"), locale: .current, target.nickname))
        }
        // Graph-derived from gossiped neighbor claims, not route-recorded —
        // present it as an estimate.
        let hopNames = intermediates.map { hop in
            mesh.peerNickname(peerID: hop) ?? "\(hop.id.prefix(8))…"
        }
        let you = String(localized: "command.trace.you", defaultValue: "you", comment: "Label for the local device at the start of a /trace path")
        let chain = ([you] + hopNames + [target.nickname]).joined(separator: " → ")
        let hops = intermediates.count + 1
        let pathMessage = hops == 1
            ? String(format: String(localized: "command.trace.path_one", defaultValue: "estimated path: %@ (1 hop)", comment: "Reply to /trace for a single-hop path; placeholder is the node chain"), locale: .current, chain)
            : String(format: String(localized: "command.trace.path_many", defaultValue: "estimated path: %1$@ (%2$lld hops)", comment: "Reply to /trace; placeholders are the node chain and hop count"), locale: .current, chain, hops)
        return .success(message: pathMessage)
    }

    /// `/pay <cashu-token>` — validates the token decodes, then sends it as
    /// the message body in the current chat. Cashu tokens are bearer
    /// instruments (whoever redeems first gets the funds), so posting one to
    /// a public channel requires an explicit `/pay <token> public` confirm.
    /// The app never contacts a mint; it only relays the string.
    private func handlePay(_ args: String) -> CommandResult {
        var parts = args.trimmed.split(separator: " ").map(String.init)
        guard !parts.isEmpty else {
            return .success(message: String(localized: "command.pay.usage", defaultValue: "usage: /pay <token> — paste a cashu token: /pay cashuA…", comment: "Usage hint for /pay"))
        }

        let confirmedPublic = parts.count > 1 && parts.last?.lowercased() == "public"
        if confirmedPublic { parts.removeLast() }

        // Support `/pay <amount> [memo]` using the built-in offline Cashu pocket wallet.
        if let amount = Int(parts[0]), amount > 0 {
            let memo = parts.count > 1 ? parts.dropFirst().joined(separator: " ") : nil
            let targetPeerID = contextProvider?.selectedPrivateChatPeer
            // Snapshot the origin channel and teleport flag synchronously BEFORE
            // awaiting the pocket wallet (which may perform an online mint split
            // over Tor), so switching chats mid-flight never misroutes the bearer token.
            let originChannel = contextProvider?.activeChannel ?? .mesh
            let originTeleported = contextProvider?.isTeleported ?? false
            if targetPeerID == nil && !confirmedPublic {
                return .error(message: String(localized: "command.pay.public_confirm", defaultValue: "this is a public channel — anyone reading it can redeem the token. send anyway: /pay <token> public", comment: "Confirmation gate before sending a cashu token to a public channel"))
            }
            if let targetPeerID,
               let provider = contextProvider,
               let refusal = privatePayRefusalMessage(for: targetPeerID, provider: provider) {
                return .error(message: refusal)
            }
            let available = cashuSpendableBalance("sat")
            guard available >= amount else {
                return .error(message: CashuWalletError.insufficientBalance(available: available, requested: amount).localizedDescription)
            }
            let maxWireBytes: Int? = (targetPeerID != nil && targetPeerID?.isGroup != true)
                ? PrivateMessagePacket.maxContentUTF8Bytes
                : nil
            let currentProvider = contextProvider
            let prepareToken = prepareCashuSendToken
            let cancelPreparedToken = cancelPreparedCashuSendToken
            let generation = wipeGeneration
            let panicGen = panicGeneration
            let taskID = UUID()
            activePayTaskCount += 1
            let task = Task { @MainActor [weak self, weak currentProvider] in
                defer {
                    if let self {
                        self.inFlightPayTasks.removeValue(forKey: taskID)
                        self.activePayTaskCount = max(0, self.activePayTaskCount - 1)
                    }
                }
                guard !Task.isCancelled,
                      let self,
                      self.wipeGeneration == generation,
                      let initialProvider = currentProvider,
                      self.canDeliverPay(to: targetPeerID, provider: initialProvider) else {
                    return
                }
                do {
                    let encodedToken = try await prepareToken(
                        amount,
                        "sat",
                        memo,
                        true,
                        maxWireBytes
                    )
                    guard !Task.isCancelled,
                          self.wipeGeneration == generation,
                          let provider = currentProvider,
                          self.canDeliverPay(to: targetPeerID, provider: provider) else {
                        if self.panicGeneration == panicGen {
                            cancelPreparedToken(encodedToken)
                        }
                        return
                    }
                    if let targetPeerID {
                        provider.sendPrivateMessage(encodedToken, to: targetPeerID)
                    } else {
                        provider.sendPublicMessage(encodedToken, to: originChannel, teleported: originTeleported)
                    }
                } catch {
                    guard !Task.isCancelled,
                          self.wipeGeneration == generation,
                          let provider = currentProvider,
                          self.canDeliverPay(to: targetPeerID, provider: provider) else {
                        return
                    }
                    if let targetPeerID {
                        provider.addLocalPrivateSystemMessage(error.localizedDescription, to: targetPeerID)
                    } else {
                        provider.addPublicSystemMessage(error.localizedDescription, to: originChannel)
                    }
                }
            }
            inFlightPayTasks[taskID] = task
            return .success(message: String(
                format: String(localized: "cashu.command.sending", defaultValue: "preparing %lld sat from pocket wallet…", comment: "Status message when sending Cashu from the built-in wallet via /pay"),
                locale: .current,
                amount
            ))
        }

        guard parts.count == 1, let token = CashuTokenDecoder.bareToken(from: parts[0]) else {
            return .error(message: String(localized: "command.pay.not_token", defaultValue: "that doesn't look like a cashu token — expected cashuA… or cashuB…", comment: "Error when /pay input has no cashu prefix"))
        }
        guard let info = CashuTokenDecoder.decode(token, strict: true) else {
            return .error(message: String(localized: "command.pay.invalid", defaultValue: "invalid cashu token — it doesn't decode to a known token with an amount, not sending it", comment: "Error when /pay input fails to decode"))
        }

        let summary = info.displayAmount ?? "a cashu token"

        if let peerID = contextProvider?.selectedPrivateChatPeer {
            if let provider = contextProvider,
               let refusal = privatePayRefusalMessage(for: peerID, provider: provider) {
                return .error(message: refusal)
            }
            guard PrivateMessagePacket.contentFitsOnWire(token) else {
                return .error(message: String(localized: "content.delivery.reason.too_long", defaultValue: "message too long", comment: "Failure reason when a private message exceeds the wire size limit"))
            }
            contextProvider?.sendPrivateMessage(token, to: peerID)
            return .success(message: String(format: String(localized: "command.pay.sent_private", defaultValue: "sent %@ — cashu is a bearer token; whoever redeems it first gets the funds", comment: "Confirmation after sending a cashu token in a private chat; placeholder is the amount summary"), locale: .current, summary))
        }

        guard confirmedPublic else {
            return .error(message: String(localized: "command.pay.public_confirm", defaultValue: "this is a public channel — anyone reading it can redeem the token. send anyway: /pay <token> public", comment: "Confirmation gate before sending a cashu token to a public channel"))
        }

        contextProvider?.sendPublicMessage(token)
        return .success(message: String(format: String(localized: "command.pay.sent_public", defaultValue: "sent %@ to the public channel — anyone here can redeem it", comment: "Confirmation after sending a cashu token to a public channel; placeholder is the amount summary"), locale: .current, summary))
    }

    private func privatePayRefusalMessage(for targetPeerID: PeerID, provider: CommandContextProvider) -> String? {
        if targetPeerID.isGroup {
            guard provider.isGroupMember(targetPeerID) else {
                return String(localized: "system.group.unknown", comment: "System message when sending into an unknown group")
            }
            return nil
        }
        if isPrivatePayPeerBlocked(targetPeerID, provider: provider) {
            return String(localized: "system.dm.blocked_generic", comment: "System message when sending fails because the person is blocked")
        }
        if targetPeerID.isGeoDM && !provider.hasGeoDMRecipientKey(targetPeerID) {
            return String(localized: "content.delivery.reason.unknown_recipient", comment: "Failure reason when the recipient is unknown")
        }
        return nil
    }

    private func canDeliverPay(to targetPeerID: PeerID?, provider: CommandContextProvider) -> Bool {
        guard let targetPeerID else { return true }
        return privatePayRefusalMessage(for: targetPeerID, provider: provider) == nil
    }

    private func isPrivatePayPeerBlocked(_ peerID: PeerID, provider: CommandContextProvider) -> Bool {
        if peerID.isGeoDM || peerID.isGeoChat {
            return provider.isGeoDMBlocked(peerID) || provider.isPeerBlocked(peerID)
        }
        if provider.isPeerBlocked(peerID) {
            return true
        }
        if let fingerprint = provider.resolvePeerFingerprint(for: peerID)
            ?? meshService?.getFingerprint(for: peerID)
            ?? peerID.noiseKey?.sha256Fingerprint(),
           identityManager.isBlocked(fingerprint: fingerprint) {
            return true
        }
        return false
    }

    static func fallbackNoiseKey(
        for peerID: PeerID,
        fingerprint: String,
        identityManager: SecureIdentityStateManagerProtocol
    ) -> Data? {
        peerID.noiseKey
            ?? identityManager.getCryptoIdentitiesByPeerIDPrefix(peerID)
                .first(where: { $0.fingerprint == fingerprint })?.publicKey
    }

    /// Links any associated Nostr key so later unblocking clears both, and
    /// clears the full favorite relationship (including `theyFavoritedUs` / mutual state).
    fileprivate static func clearFavorites(
        forFingerprint fingerprint: String,
        fallbackNoiseKey: Data? = nil,
        identityManager: SecureIdentityStateManagerProtocol,
        beforeClearingFavorite: ((Data) -> Void)? = nil
    ) {
        var clearedKeys = Set<Data>()
        for (noiseKey, rel) in FavoritesPersistenceService.shared.favorites
        where noiseKey.sha256Fingerprint() == fingerprint {
            beforeClearingFavorite?(noiseKey)
            if let nostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: rel.peerNostrPublicKey) {
                identityManager.setAssociatedNostrBlock(forFingerprint: fingerprint, nostrPubkeyHex: nostrHex)
            }
            FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: noiseKey)
            clearedKeys.insert(noiseKey)
        }
        if let fallbackNoiseKey,
           fallbackNoiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength,
           fallbackNoiseKey.sha256Fingerprint() == fingerprint,
           !clearedKeys.contains(fallbackNoiseKey) {
            beforeClearingFavorite?(fallbackNoiseKey)
            FavoritesPersistenceService.shared.clearFavoriteRelationship(peerNoisePublicKey: fallbackNoiseKey)
        }
    }

    /// Marks the peer's social identity as blocked and clears any associated
    /// favorite relationship (including `theyFavoritedUs` / mutual state).
    static func markIdentityBlockedAndClearFavorites(
        fingerprint: String,
        nickname: String,
        fallbackNoiseKey: Data?,
        identityManager: SecureIdentityStateManagerProtocol,
        beforeClearingFavorite: ((Data) -> Void)? = nil
    ) {
        if var identity = identityManager.getSocialIdentity(for: fingerprint) {
            if (identity.claimedNickname.trimmedOrNilIfEmpty == nil || identity.claimedNickname == "Unknown") && !nickname.isEmpty {
                identity.claimedNickname = nickname
            }
            identity.isBlocked = true
            identity.isFavorite = false
            identityManager.updateSocialIdentity(identity)
        } else {
            let blockedIdentity = SocialIdentity(
                fingerprint: fingerprint,
                localPetname: nil,
                claimedNickname: nickname,
                trustLevel: .unknown,
                isFavorite: false,
                isBlocked: true,
                notes: nil
            )
            identityManager.updateSocialIdentity(blockedIdentity)
        }
        if let fallbackNoiseKey,
           fallbackNoiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength,
           fallbackNoiseKey.sha256Fingerprint() == fingerprint,
           !identityManager.getCryptoIdentitiesByPeerIDPrefix(PeerID(publicKey: fallbackNoiseKey)).contains(where: { $0.fingerprint == fingerprint }) {
            identityManager.upsertCryptographicIdentity(
                fingerprint: fingerprint,
                noisePublicKey: fallbackNoiseKey,
                signingPublicKey: nil,
                claimedNickname: nil
            )
        }
        clearFavorites(
            forFingerprint: fingerprint,
            fallbackNoiseKey: fallbackNoiseKey,
            identityManager: identityManager,
            beforeClearingFavorite: beforeClearingFavorite
        )
    }

    /// Unblocks the Noise identity, clears any remaining favorite-linked Nostr
    /// block, and notifies observers when `setBlocked(false)` removed an
    /// associated Nostr key directly.
    static func unblockIdentityAndAssociatedNostr(
        fingerprint: String,
        identityManager: SecureIdentityStateManagerProtocol,
        performUnblock: () -> Void
    ) {
        let blockedNostrBefore = identityManager.getBlockedNostrPubkeys()
        performUnblock()
        if identityManager.getBlockedNostrPubkeys() != blockedNostrBefore {
            NotificationCenter.default.post(
                name: SecureIdentityStateManager.blockedUsersDidChangeNotification,
                object: nil,
                userInfo: [
                    SecureIdentityStateManager.managerIDUserInfoKey: ObjectIdentifier(identityManager as AnyObject)
                ]
            )
        }
        for (noiseKey, rel) in FavoritesPersistenceService.shared.favorites
        where noiseKey.sha256Fingerprint() == fingerprint {
            if let nostrHex = FavoritesPersistenceService.nostrPubkeyHex(from: rel.peerNostrPublicKey) {
                identityManager.setNostrBlocked(nostrHex, isBlocked: false)
            }
        }
    }
}

@MainActor
extension ChatViewModel {
    func sendPublicMessage(_ content: String, to channel: ChannelID, teleported: Bool) {
        guard !isPanicResetting, let trimmed = content.trimmedOrNilIfEmpty else { return }
        let mentions = parseMentions(from: content)
        switch channel {
        case .mesh:
            let timestamp = Date()
            let messageID: String
            if MessageInteractionCodec.parseReaction(from: trimmed) == nil {
                messageID = MeshMessageIdentity.stableID(
                    senderIDHex: myPeerID.toShort().id,
                    timestampMs: MeshMessageIdentity.millisecondTimestamp(timestamp),
                    content: trimmed
                )
            } else {
                messageID = UUID().uuidString
            }
            let message = BitchatMessage(
                id: messageID,
                sender: nickname,
                content: trimmed,
                timestamp: timestamp,
                isRelay: false,
                senderPeerID: myPeerID,
                mentions: mentions.isEmpty ? nil : mentions
            )
            appendPublicMessage(message, to: .mesh)
            let contentKey = normalizedContentKey(message.content)
            recordContentKey(contentKey, timestamp: message.timestamp)
            sendMeshMessage(content, mentions: mentions, messageID: message.id, timestamp: message.timestamp)
            bridgeOutgoingPublicMessage(trimmed, senderPeerID: myPeerID, timestamp: message.timestamp)

        case .location(let geoChannel):
            do {
                let identity = try deriveNostrIdentity(forGeohash: geoChannel.geohash)
                let event = try NostrProtocol.createEphemeralGeohashEvent(
                    content: trimmed,
                    geohash: geoChannel.geohash,
                    senderIdentity: identity,
                    nickname: nickname,
                    teleported: teleported
                )
                let displaySender = nickname + "#" + String(identity.publicKeyHex.suffix(4))
                let senderPeerID = PeerID(nostr: identity.publicKeyHex)
                let message = BitchatMessage(
                    id: event.id,
                    sender: displaySender,
                    content: trimmed,
                    timestamp: Date(timeIntervalSince1970: TimeInterval(event.created_at)),
                    isRelay: false,
                    senderPeerID: senderPeerID,
                    mentions: mentions.isEmpty ? nil : mentions
                )
                appendPublicMessage(message, to: ConversationID(channelID: .location(geoChannel)))
                let contentKey = normalizedContentKey(message.content)
                recordContentKey(contentKey, timestamp: message.timestamp)
                sendGeohash(context: (
                    channel: geoChannel,
                    event: event,
                    identity: identity,
                    teleported: teleported
                ))
            } catch {
                SecureLogger.error("❌ Failed to prepare geohash message: \(error)", category: .session)
                addPublicSystemMessage(
                    String(localized: "system.location.send_failed", comment: "System message when a location channel send fails"),
                    to: .location(geoChannel)
                )
            }
        }
    }

    func addPublicSystemMessage(_ content: String, to channel: ChannelID) {
        guard !isPanicResetting else { return }
        let conversationID = ConversationID(channelID: channel)
        publicConversationCoordinator.addSystemMessage(content, to: conversationID)
        let contentKey = normalizedContentKey(content)
        recordContentKey(contentKey, timestamp: Date())
    }

    func isGeoDMBlocked(_ peerID: PeerID) -> Bool {
        guard peerID.isGeoDM || peerID.isGeoChat,
              let hex = fullNostrHex(forSenderPeerID: peerID) else {
            return false
        }
        return isGeohashUserBlocked(pubkeyHexLowercased: hex.lowercased())
    }

    func hasGeoDMRecipientKey(_ peerID: PeerID) -> Bool {
        guard peerID.isGeoDM else { return true }
        return fullNostrHex(forSenderPeerID: peerID) != nil
    }

    func isGroupMember(_ groupPeerID: PeerID) -> Bool {
        guard let group = groupStore.group(for: groupPeerID),
              groupStore.key(forGroupID: group.groupID) != nil else {
            return false
        }
        return group.isMember(fingerprint: myNoiseFingerprint())
    }

    func sendPrivateEmote(
        wireContent: String,
        localEcho: String,
        to peerID: PeerID,
        fallbackMeshService _: Transport?,
        fallbackNickname _: String
    ) {
        if peerID.isGroup {
            groupCoordinator.sendGroupMessage(wireContent, to: peerID)
            return
        }
        privateConversationCoordinator.sendPrivateEmote(wireContent, localEcho: localEcho, to: peerID)
    }

    func privateChatMatchesNickname(_ nickname: String, for peerID: PeerID) -> Bool {
        let query = nickname.normalizedNickname
        guard !query.isEmpty else { return false }
        let queryLower = query.lowercased()
        let hasExplicitSuffix = queryLower.contains("#")

        if let resolved = getPeerIDForNickname(nickname) {
            if resolved == peerID {
                return true
            }
            if !peerID.isGeoDM, !resolved.isGeoDM, resolved.toShort() == peerID.toShort() {
                return true
            }
        }

        var candidates: [String] = []
        let resolvedName = nicknameForPeer(peerID)
        if !resolvedName.isEmpty {
            candidates.append(resolvedName)
        }
        if let peer = unifiedPeerService.getPeer(by: peerID) {
            candidates.append(peer.nickname)
            candidates.append(peer.displayName)
        }
        if let noiseKey = peerID.noiseKey ?? noisePublicKey(for: peerID),
           let favNick = FavoritesPersistenceService.shared.getFavoriteStatus(for: noiseKey)?.peerNickname,
           !favNick.isEmpty {
            candidates.append(favNick)
        }
        if let mappedHex = nostrKeyMapping[peerID] {
            candidates.append(displayNameForNostrPubkey(mappedHex))
        }
        for message in privateMessages(for: peerID) where message.senderPeerID != myPeerID && message.sender != "system" {
            candidates.append(message.sender)
        }

        for raw in candidates where !raw.isEmpty {
            let normalized = raw.normalizedNickname.lowercased()
            if normalized == queryLower {
                return true
            }
            if !hasExplicitSuffix {
                let base = normalized.split(separator: "#", maxSplits: 1).first.map(String.init) ?? normalized
                if base == queryLower {
                    return true
                }
            }
        }
        return false
    }

    func resolveGroupMemberNickname(_ nickname: String, in groupPeerID: PeerID) -> String? {
        guard let group = groupStore.group(for: groupPeerID) else { return nil }
        let entries: [(id: String, nickname: String, displayName: String)] = group.members.map { member in
            let petname = identityManager.getSocialIdentity(for: member.fingerprint)?.localPetname
            let display = (petname?.isEmpty == false) ? petname! : member.nickname
            return (id: member.fingerprint, nickname: member.nickname, displayName: display)
        }
        guard let matchedFP = NicknameLookup.uniquePeerIDString(for: nickname, peers: entries),
              let matched = group.members.first(where: { $0.fingerprint == matchedFP }) else {
            return nil
        }
        return matched.nickname
    }

    func resolvePeerFingerprint(for peerID: PeerID) -> String? {
        guard !peerID.isGeoDM, !peerID.isGeoChat, !peerID.isGroup else { return nil }
        if let direct = unifiedPeerService.getFingerprint(for: peerID)
            ?? getFingerprint(for: peerID)
            ?? peerID.noiseKey?.sha256Fingerprint() {
            return direct
        }
        if peerID.isShort {
            let prefix = peerID.bare.lowercased()
            var matches = Set(
                identityManager.getCryptoIdentitiesByPeerIDPrefix(peerID).map(\.fingerprint)
            )
            let myFP = myNoiseFingerprint()
            for group in groupStore.groups {
                let originatorFP = groupStore.unsolicitedInviterFingerprint(forGroupID: group.groupID)
                    ?? group.creatorFingerprint
                if originatorFP != myFP, originatorFP.lowercased().hasPrefix(prefix) {
                    matches.insert(originatorFP)
                }
            }
            if matches.count == 1 {
                return matches.first
            }
        }
        return nil
    }

    var usesUnifiedBlockTargetResolution: Bool { true }

    func resolvePeerForBlockCommand(nickname: String, includeBlocked: Bool) -> (peerID: PeerID, fingerprint: String)? {
        // Include live peers, offline favorites, Nostr route contacts, Noise-keyed
        // direct conversations, and persisted blocked social identities.
        var candidatesByFingerprint: [String: (peerID: PeerID, nickname: String, displayName: String)] = [:]

        func recordCandidate(peerID: PeerID, fingerprint: String, rawNickname: String) {
            guard !fingerprint.isEmpty,
                  includeBlocked || !identityManager.isBlocked(fingerprint: fingerprint) else {
                return
            }
            let social = identityManager.getSocialIdentity(for: fingerprint)
            let petname = social?.localPetname?.trimmedOrNilIfEmpty
            let claimed = social?.claimedNickname.trimmedOrNilIfEmpty
            let effectiveNick = rawNickname.trimmedOrNilIfEmpty
                ?? (claimed != "Unknown" ? claimed : nil)
                ?? ""
            guard !effectiveNick.isEmpty || petname != nil else { return }
            let display = petname ?? effectiveNick
            let nick = effectiveNick.isEmpty ? display : effectiveNick
            if let existing = candidatesByFingerprint[fingerprint] {
                // Prefer a connected/short mesh ID when available, otherwise keep 64-hex stable ID.
                if meshService.isPeerConnected(peerID) && !meshService.isPeerConnected(existing.peerID) {
                    candidatesByFingerprint[fingerprint] = (peerID, nick, display)
                }
            } else {
                candidatesByFingerprint[fingerprint] = (peerID, nick, display)
            }
        }

        for peer in unifiedPeerService.peers {
            if let fp = resolvePeerFingerprint(for: peer.peerID) {
                recordCandidate(peerID: peer.peerID, fingerprint: fp, rawNickname: peer.nickname)
            }
        }
        for (noiseKey, rel) in FavoritesPersistenceService.shared.favorites
        where noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            recordCandidate(
                peerID: PeerID(hexData: noiseKey),
                fingerprint: noiseKey.sha256Fingerprint(),
                rawNickname: rel.peerNickname
            )
        }
        for (noiseKey, route) in nostrPeerRouteStore.routes
        where noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            recordCandidate(
                peerID: PeerID(hexData: noiseKey),
                fingerprint: noiseKey.sha256Fingerprint(),
                rawNickname: route.peerNickname
            )
        }
        for (convID, conversation) in conversations.conversationsByID {
            guard case .direct(let handle) = convID else { continue }
            let peerID = handle.routingPeerID
            guard !peerID.isGeoDM, !peerID.isGeoChat, !peerID.isGroup,
                  let fp = resolvePeerFingerprint(for: peerID) else { continue }
            let rawSender = conversation.messages.last(where: {
                $0.senderPeerID != myPeerID && $0.sender != "system"
            })?.sender.trimmedOrNilIfEmpty
                ?? unifiedPeerService.getPeer(by: peerID)?.nickname.trimmedOrNilIfEmpty
                ?? meshService.peerNickname(peerID: peerID)?.trimmedOrNilIfEmpty
            let candidateNick = (rawSender == "Unknown") ? "" : (rawSender ?? "")
            recordCandidate(peerID: peerID, fingerprint: fp, rawNickname: candidateNick)
        }
        let myFingerprint = myNoiseFingerprint()
        for group in groupStore.groups {
            let originatorFP = groupStore.unsolicitedInviterFingerprint(forGroupID: group.groupID)
                ?? group.creatorFingerprint
            for member in group.members where member.fingerprint != myFingerprint {
                let shortPeerID = PeerID(str: String(member.fingerprint.prefix(16)))
                let cryptoNoiseKey = identityManager.getCryptoIdentitiesByPeerIDPrefix(shortPeerID)
                    .first(where: { $0.fingerprint == member.fingerprint })?.publicKey
                guard cryptoNoiseKey != nil || member.fingerprint == originatorFP else { continue }
                let candidatePeerID = cryptoNoiseKey.flatMap {
                    $0.count == FavoritesPersistenceService.expectedNoiseKeyLength ? PeerID(hexData: $0) : nil
                } ?? shortPeerID
                recordCandidate(peerID: candidatePeerID, fingerprint: member.fingerprint, rawNickname: member.nickname)
            }
        }
        if includeBlocked {
            for social in identityManager.getBlockedSocialIdentities() where social.isBlocked {
                let fp = social.fingerprint
                guard !fp.isEmpty else { continue }
                let shortPeerID = PeerID(str: String(fp.prefix(16)))
                let cryptoNoiseKey = identityManager.getCryptoIdentitiesByPeerIDPrefix(shortPeerID)
                    .first(where: { $0.fingerprint == fp })?.publicKey
                let peerID = cryptoNoiseKey.flatMap {
                    $0.count == FavoritesPersistenceService.expectedNoiseKeyLength ? PeerID(hexData: $0) : nil
                } ?? shortPeerID
                recordCandidate(peerID: peerID, fingerprint: fp, rawNickname: "")
            }
        }

        let lookupRows: [(id: String, nickname: String, displayName: String)] = candidatesByFingerprint.map { _, entry in
            (id: entry.peerID.id, nickname: entry.nickname, displayName: entry.displayName)
        }
        guard let matchedID = NicknameLookup.uniquePeerIDString(for: nickname, peers: lookupRows),
              let match = candidatesByFingerprint.first(where: { $0.value.peerID.id == matchedID }) else {
            return nil
        }
        return (match.value.peerID, match.key)
    }

    func blockedPeerNicknames() -> [String] {
        var names = Set<String>()
        for peer in unifiedPeerService.peers {
            if let fp = resolvePeerFingerprint(for: peer.peerID), identityManager.isBlocked(fingerprint: fp) {
                names.insert(peer.displayName)
            }
        }
        for (noiseKey, rel) in FavoritesPersistenceService.shared.favorites
        where noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            let fp = noiseKey.sha256Fingerprint()
            if identityManager.isBlocked(fingerprint: fp), !rel.peerNickname.isEmpty {
                names.insert(rel.peerNickname)
            }
        }
        for (noiseKey, route) in nostrPeerRouteStore.routes
        where noiseKey.count == FavoritesPersistenceService.expectedNoiseKeyLength {
            let fp = noiseKey.sha256Fingerprint()
            if identityManager.isBlocked(fingerprint: fp), !route.peerNickname.isEmpty {
                names.insert(route.peerNickname)
            }
        }
        for social in identityManager.getBlockedSocialIdentities() where social.isBlocked {
            let petname = social.localPetname?.trimmedOrNilIfEmpty
            let claimed = social.claimedNickname.trimmedOrNilIfEmpty
            if let display = petname ?? (claimed != "Unknown" ? claimed : nil) {
                names.insert(display)
            }
        }
        return Array(names)
    }

    @discardableResult
    func blockUser(_ peerID: PeerID, nickname: String) -> String? {
        guard let fingerprint = resolvePeerFingerprint(for: peerID) else { return nil }
        messageRouter.cancelPendingFavoriteNotification(for: peerID)
        let shortPeerID = peerID.toShort()
        if shortPeerID != peerID {
            messageRouter.cancelPendingFavoriteNotification(for: shortPeerID)
        }
        let unifiedPeer = unifiedPeerService.getPeer(by: peerID)
        let unifiedNoiseKey = unifiedPeer.flatMap { peer in
            peer.noisePublicKey.count == FavoritesPersistenceService.expectedNoiseKeyLength
                ? peer.noisePublicKey
                : nil
        }
        let matchingFavorite = FavoritesPersistenceService.shared.favorite(forFingerprint: fingerprint)
        let matchingRoute = nostrPeerRouteStore.route(forFingerprint: fingerprint)
        let fallbackNoiseKey = CommandProcessor.fallbackNoiseKey(
            for: peerID,
            fingerprint: fingerprint,
            identityManager: identityManager
        )
            ?? unifiedNoiseKey
            ?? matchingFavorite?.noiseKey
            ?? matchingRoute?.peerNoisePublicKey
        let resolvedNickname = [
            unifiedPeer?.nickname,
            matchingFavorite?.relationship.peerNickname,
            matchingRoute?.peerNickname
        ].compactMap { candidate -> String? in
            guard let trimmed = candidate?.trimmedOrNilIfEmpty, trimmed != "Unknown" else {
                return nil
            }
            return trimmed
        }.first ?? nickname
        CommandProcessor.markIdentityBlockedAndClearFavorites(
            fingerprint: fingerprint,
            nickname: resolvedNickname,
            fallbackNoiseKey: fallbackNoiseKey,
            identityManager: identityManager
        ) { [messageRouter] noiseKey in
            messageRouter.cancelPendingFavoriteNotification(for: PeerID(hexData: noiseKey))
            messageRouter.cancelPendingFavoriteNotification(for: PeerID(publicKey: noiseKey))
        }
        _ = unifiedPeerService.setBlocked(peerID, blocked: true)
        (meshService as? MeshPublicArchiving)?.purgeArchivedPublicMessages(from: peerID)
        nostrPeerRouteStore.removeRoute(forFingerprint: fingerprint)
        _ = groupCoordinator.leaveUnsolicitedGroupsFromBlockedPeers()
        syncDirectNostrRoutes()
        unifiedPeerService.refreshPeers()
        handleTriBandPeerBlocked(peerID)
        return fingerprint
    }

    func didUpdateBlockedPeers() {
        pruneUnsolicitedGroupsFromBlockedPeers()
    }

    @discardableResult
    func unblockUser(_ peerID: PeerID, fingerprint: String) -> Bool {
        _ = unifiedPeerService.setBlocked(peerID, blocked: false)
        CommandProcessor.unblockIdentityAndAssociatedNostr(
            fingerprint: fingerprint,
            identityManager: identityManager
        ) {
            identityManager.setBlocked(fingerprint, isBlocked: false)
        }
        syncDirectNostrRoutes()
        unifiedPeerService.refreshPeers()
        return true
    }
}
