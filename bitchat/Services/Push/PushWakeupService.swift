//
// PushWakeupService.swift
// bitchat
//
// Privacy-preserving, zero-knowledge background push wake-ups for Everyday Mode:
// - Strictly opt-in and hard-disabled in Stealth Mode (entering Stealth Mode or
//   triggering a panic wipe immediately unregisters and deletes all push tokens).
// - Stores APNs device tokens only in the Keychain (primary service, covered by
//   `deleteAllKeychainData()`).
// - Registers with a user-configured / self-hostable push relay gateway over
//   Tor-routed `TorURLSession`, sending only the APNs token, platform, and a
//   daily-rotating blinded wake tag (or kind-1059 recipient pubkey filter) —
//   never private keys, contacts, or message plaintext.
// - Handles silent APNs pushes (`content-available: 1`) and `BGAppRefreshTask`
//   by briefly waking Nostr DM relays, decrypting incoming envelopes locally,
//   posting redacted/configured local notifications, flushing encrypted history,
//   and returning to dormancy.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitNostrCore
import BitFoundation
import BitLogger
import CryptoKit
@preconcurrency import Foundation
import Observation
import Security
import Tor
#if os(iOS)
import UIKit
#endif


@Observable
@MainActor
final class PushWakeupService {
    static let shared = PushWakeupService()

    private static let apnsTokenKeychainAccount = "apnsDeviceToken"
    private static let submissionKey = "pushRegistrationScope.v1"
    nonisolated private static let maxResponseBytes = 32 * 1024

    struct PanicRevocationPlan: Sendable {
        let request: URLRequest
        let torEnabled: Bool
    }

    struct ExtensionBridgeSyncPayload: Equatable, Sendable {
        let nostrPrivateKey: Data
        let hideMessagePreviews: Bool
        let persistPrivateHistory: Bool
        let peerNames: [String: String]
        let peerIDs: [String: String]
        let blockedPubkeys: [String]
        let mutedPubkeys: [String]
        let ephemeralPubkeys: [String]

        init(
            nostrPrivateKey: Data,
            hideMessagePreviews: Bool,
            persistPrivateHistory: Bool,
            peerNames: [String: String],
            peerIDs: [String: String],
            blockedPubkeys: [String],
            mutedPubkeys: [String],
            ephemeralPubkeys: [String] = []
        ) {
            self.nostrPrivateKey = nostrPrivateKey
            self.hideMessagePreviews = hideMessagePreviews
            self.persistPrivateHistory = persistPrivateHistory
            self.peerNames = peerNames
            self.peerIDs = peerIDs
            self.blockedPubkeys = blockedPubkeys
            self.mutedPubkeys = mutedPubkeys
            self.ephemeralPubkeys = ephemeralPubkeys
        }
    }

    struct Dependencies: Sendable {
        var isNetworkActivationAllowed: @Sendable () async -> Bool
        var isTorEnabled: @Sendable () -> Bool
        var awaitTorReady: @Sendable () async -> Bool
        var awaitTorReadyForPanic: @Sendable () async -> Bool
        var withPanicTorSession: (@Sendable (@escaping @Sendable () async -> Void) async -> Void)?
        var isStealthMode: @Sendable () -> Bool
        var performRequest: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
        var performPanicRevocationRequest: (@Sendable (URLRequest, Bool) async throws -> (Data, HTTPURLResponse))?
        var currentNostrIdentity: @Sendable () -> NostrIdentity?
        var existingNostrIdentity: @Sendable () -> NostrIdentity?
        var requestSystemPushRegistration: @MainActor @Sendable () -> Void
        var unregisterSystemPushRegistration: @MainActor @Sendable () -> Void
        var favorites: @MainActor @Sendable () -> [Data: FavoritesPersistenceService.FavoriteRelationship]
        var blockedNostrPubkeys: @MainActor @Sendable () -> Set<String>
        var syncExtensionBridge: @MainActor @Sendable (ExtensionBridgeSyncPayload) -> Void
        var now: @Sendable () -> Date

        init(
            isNetworkActivationAllowed: @escaping @Sendable () async -> Bool,
            isTorEnabled: @escaping @Sendable () -> Bool,
            awaitTorReady: @escaping @Sendable () async -> Bool,
            awaitTorReadyForPanic: (@Sendable () async -> Bool)? = nil,
            withPanicTorSession: (@Sendable (@escaping @Sendable () async -> Void) async -> Void)? = nil,
            isStealthMode: @escaping @Sendable () -> Bool,
            performRequest: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse),
            performPanicRevocationRequest: (@Sendable (URLRequest, Bool) async throws -> (Data, HTTPURLResponse))? = nil,
            currentNostrIdentity: @escaping @Sendable () -> NostrIdentity?,
            existingNostrIdentity: (@Sendable () -> NostrIdentity?)? = nil,
            requestSystemPushRegistration: @escaping @MainActor @Sendable () -> Void,
            unregisterSystemPushRegistration: @escaping @MainActor @Sendable () -> Void = {},
            favorites: @escaping @MainActor @Sendable () -> [Data: FavoritesPersistenceService.FavoriteRelationship] = {
                FavoritesPersistenceService.shared.favorites
            },
            blockedNostrPubkeys: @escaping @MainActor @Sendable () -> Set<String> = {
                LocalWebOfTrustService.shared.blockedNostrPubkeys()
            },
            syncExtensionBridge: @escaping @MainActor @Sendable (ExtensionBridgeSyncPayload) -> Void = { payload in
                PushNotificationExtensionBridge.sync(
                    nostrPrivateKey: payload.nostrPrivateKey,
                    hideMessagePreviews: payload.hideMessagePreviews,
                    persistPrivateHistory: payload.persistPrivateHistory,
                    peerNames: payload.peerNames,
                    peerIDs: payload.peerIDs,
                    blockedPubkeys: payload.blockedPubkeys,
                    mutedPubkeys: payload.mutedPubkeys,
                    ephemeralPubkeys: payload.ephemeralPubkeys
                )
            },
            now: @escaping @Sendable () -> Date
        ) {
            self.isNetworkActivationAllowed = isNetworkActivationAllowed
            self.isTorEnabled = isTorEnabled
            self.awaitTorReady = awaitTorReady
            self.awaitTorReadyForPanic = awaitTorReadyForPanic ?? awaitTorReady
            self.withPanicTorSession = withPanicTorSession
            self.isStealthMode = isStealthMode
            self.performRequest = performRequest
            self.performPanicRevocationRequest = performPanicRevocationRequest
            self.currentNostrIdentity = currentNostrIdentity
            self.existingNostrIdentity = existingNostrIdentity ?? currentNostrIdentity
            self.requestSystemPushRegistration = requestSystemPushRegistration
            self.unregisterSystemPushRegistration = unregisterSystemPushRegistration
            self.favorites = favorites
            self.blockedNostrPubkeys = blockedNostrPubkeys
            self.syncExtensionBridge = syncExtensionBridge
            self.now = now
        }

        /// Cold bootstrap wait budget for post-panic revocation while a
        /// temporary Tor lease is held. Matches `TorManager.defaultBootstrapTimeout`
        /// so a fresh post-wipe Arti bootstrap can finish before the lease releases.
        static let panicTorBootstrapTimeout: TimeInterval = TorManager.defaultBootstrapTimeout

        static func awaitPanicTorReady(
            timeout: TimeInterval = panicTorBootstrapTimeout,
            isTorBootstrapActive: @Sendable () async -> Bool,
            awaitReady: @Sendable (TimeInterval) async -> Bool
        ) async -> Bool {
            guard await isTorBootstrapActive() else { return false }
            return await awaitReady(timeout)
        }

        static func runWithPanicTorSession(
            beginHold: @Sendable () async -> UUID?,
            endHold: @Sendable (UUID) async -> Void,
            work: @Sendable () async -> Void
        ) async {
            guard let holdID = await beginHold() else { return }
            await work()
            await endHold(holdID)
        }

        static let live = Dependencies(
            isNetworkActivationAllowed: {
                await MainActor.run { NetworkActivationService.shared.activationAllowed }
            },
            isTorEnabled: {
                NetworkActivationService.persistedTorPreference()
            },
            awaitTorReady: {
                await TorManager.shared.awaitReady()
            },
            awaitTorReadyForPanic: {
                // Wait out a real cold Tor bootstrap (~75s) whenever Tor is ready,
                // starting, deferred behind shutdown, or auto-start is allowed under
                // the temporary panic lease. Short-circuit immediately when Tor is
                // stopped and auto-start is disallowed.
                await Self.awaitPanicTorReady(
                    isTorBootstrapActive: {
                        await MainActor.run {
                            TorManager.shared.isReadyOrStarting || TorManager.shared.isAutoStartAllowed()
                        }
                    },
                    awaitReady: { timeout in
                        await TorManager.shared.awaitReady(timeout: timeout)
                    }
                )
            },
            withPanicTorSession: { work in
                await Self.runWithPanicTorSession(
                    beginHold: {
                        await MainActor.run {
                            NetworkActivationService.shared.beginTemporaryTorForPanicRevocation()
                        }
                    },
                    endHold: { holdID in
                        await MainActor.run {
                            NetworkActivationService.shared.endTemporaryTorForPanicRevocation(holdID)
                        }
                    },
                    work: work
                )
            },
            isStealthMode: {
                PrivacyModeSettings.mode == .stealth
            },
            performRequest: { request in
                try await BoundedHTTPDataReader.fetchResponse(
                    request: request,
                    using: TorURLSession.shared,
                    context: .push,
                    maximumBytes: PushWakeupService.maxResponseBytes
                )
            },
            performPanicRevocationRequest: { request, torEnabled in
                // Strictly fail-closed over Tor; never spawn a clearnet URLSession
                // after panic wipe to transmit the wiped pubkey or APNs device token.
                guard torEnabled else {
                    throw URLError(.networkConnectionLost)
                }
                return try await BoundedHTTPDataReader.fetchResponse(
                    request: request,
                    using: TorURLSession.shared,
                    context: .push,
                    maximumBytes: PushWakeupService.maxResponseBytes,
                    requireTorProxy: true
                )
            },
            currentNostrIdentity: {
                try? NostrIdentityBridge.shared.getCurrentNostrIdentity()
            },
            existingNostrIdentity: {
                try? NostrIdentityBridge.shared.getCurrentNostrIdentity(createIfMissing: false)
            },
            requestSystemPushRegistration: {
                #if os(iOS)
                UIApplication.shared.registerForRemoteNotifications()
                #endif
            },
            unregisterSystemPushRegistration: {
                #if os(iOS)
                UIApplication.shared.unregisterForRemoteNotifications()
                #endif
            },
            now: { Date() }
        )

        #if DEBUG
        /// Deterministic offline dependencies for `--ui-testing` launches so
        /// Stealth mode activation and push settings never touch live Keychain,
        /// `.standard`, App Group extension containers, APNs registration, or Tor.
        static let uiTesting = Dependencies(
            isNetworkActivationAllowed: { false },
            isTorEnabled: { NetworkActivationService.persistedTorPreference() },
            awaitTorReady: { false },
            isStealthMode: { PrivacyModeSettings.mode == .stealth },
            performRequest: { _ in throw URLError(.cancelled) },
            currentNostrIdentity: { nil },
            requestSystemPushRegistration: {},
            unregisterSystemPushRegistration: {},
            favorites: { [:] },
            blockedNostrPubkeys: { [] },
            syncExtensionBridge: { _ in },
            now: { Date() }
        )
        #endif
    }

    private(set) var state: PushWakeupRegistrationState = .disabled
    private(set) var hasDeviceToken: Bool = false
    private(set) var lastWakeupAt: Date?

    @ObservationIgnored private let keychain: KeychainManagerProtocol
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let dependencies: Dependencies
    @ObservationIgnored private var wipeGeneration: UInt64 = 0
    // A delayed removal must not clear a newer handoff, even for the same tuple.
    @ObservationIgnored private var submissionGeneration: UInt64 = 0
    // Set while `configure` waits for the old gateway. That call registers the stored token itself afterwards.
    @ObservationIgnored private var switchingGatewayGeneration: UInt64?
    @ObservationIgnored private var inFlightRegistrationGeneration: UInt64?
    @ObservationIgnored nonisolated(unsafe) private var blockedUsersObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var mutedChatsObserver: NSObjectProtocol?
    @ObservationIgnored private var blockedNostrPubkeysProvider: (() -> Set<String>)?
    @ObservationIgnored private var isFingerprintBlockedProvider: ((String) -> Bool)?
    @ObservationIgnored private var nostrKeyMappingProvider: (@MainActor () -> [PeerID: String])?
    @ObservationIgnored private var isPeerEphemeralProvider: (@MainActor (PeerID) -> Bool)?
    @ObservationIgnored private var ephemeralPeerIDsProvider: (@MainActor () -> Set<PeerID>)?

    init(
        keychain: KeychainManagerProtocol = KeychainManager.makeDefault(),
        defaults: UserDefaults = .standard,
        dependencies: Dependencies = .live
    ) {
        self.keychain = keychain
        self.defaults = defaults
        self.dependencies = dependencies
        self.hasDeviceToken = loadStoredDeviceTokenHex() != nil
        if !PushWakeupSettings.isEnabled(in: defaults) {
            self.state = .disabled
        } else {
            syncExtensionBridgeIfAvailable()
            if !hasDeviceToken {
                self.state = .awaitingToken
            }
        }
        if !TestEnvironment.isRunningTests {
            blockedUsersObserver = NotificationCenter.default.addObserver(
                forName: SecureIdentityStateManager.blockedUsersDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncExtensionBridgeIfAvailable()
                }
            }
            mutedChatsObserver = NotificationCenter.default.addObserver(
                forName: InboxMutedChats.didChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncExtensionBridgeIfAvailable()
                }
            }
        }
    }

    deinit {
        if let blockedUsersObserver {
            NotificationCenter.default.removeObserver(blockedUsersObserver)
        }
        if let mutedChatsObserver {
            NotificationCenter.default.removeObserver(mutedChatsObserver)
        }
    }

    // MARK: - Blinded Rotating Wake Tag

    /// Computes a daily-rotating blinded tag from the user's Nostr private key:
    /// `HMAC-SHA256(key: nostrPrivateKey, data: "bitchat-push-wake-v1:" || utcDay)`.
    /// Unlinkable across UTC days and unforgeable without the private key.
    nonisolated static func blindedWakeTag(
        nostrPrivateKey: Data,
        date: Date = Date()
    ) -> String {
        let dayBucket = Int(floor(date.timeIntervalSince1970 / 86_400))
        let msg = Data("bitchat-push-wake-v1:\(dayBucket)".utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: msg, using: SymmetricKey(data: nostrPrivateKey))
        return Data(mac).hexEncodedString()
    }

    /// Creates a NIP-98 HTTP auth header (`Nostr <base64(signed kind 27235 event)>`)
    /// proving ownership of the Nostr pubkey and binding the request URL, method,
    /// and (when non-empty) SHA-256 payload hash.
    nonisolated static func makeNIP98AuthHeader(
        url: URL,
        method: String,
        body: Data? = nil,
        identity: NostrIdentity,
        now: Date = Date()
    ) throws -> String {
        var tags: [[String]] = [
            ["u", url.absoluteString],
            ["method", method.uppercased()]
        ]
        if let body, !body.isEmpty {
            let hashHex = Data(SHA256.hash(data: body)).hexEncodedString()
            tags.append(["payload", hashHex])
        }
        let event = NostrEvent(
            pubkey: identity.publicKeyHex,
            createdAt: now,
            kind: .httpAuth,
            tags: tags,
            content: ""
        )
        let signed = try event.sign(with: identity.schnorrSigningKey())
        let json = try signed.jsonString()
        return "Nostr " + Data(json.utf8).base64EncodedString()
    }

    // One device-only record for the last transport handoff, not proof of delivery.
    // Use the canonical validated URL, preserving case-sensitive paths. Neither
    // identifier is copied into preferences or sent as part of this local MAC.
    private static func submissionScope(_ identity: NostrIdentity, token: String, gateway: URL) -> Data {
        let input = "bitchat-push-submission-v1\0\(identity.publicKeyHex)\0\(token)\0\(gateway.absoluteString)"
        return Data(HMAC<SHA256>.authenticationCode(for: Data(input.utf8), using: SymmetricKey(data: identity.privateKey)))
    }

    private func matchesSubmission(_ identity: NostrIdentity, token: String, gateway: URL) -> Bool {
        switch keychain.getIdentityKeyWithResult(forKey: Self.submissionKey) {
        case .success(let scope):
            return scope == Self.submissionScope(identity, token: token, gateway: gateway)
        case .itemNotFound:
            // Legacy clients recorded a successful gateway and time but not the
            // tuple. Never fall back on a mismatch, a read failure or opt-in alone.
            guard PushWakeupSettings.hasLegacyRegistration(in: defaults) else { return false }
            let url = Self.normalizedGatewayURL(PushWakeupSettings.registeredGatewayURL(in: defaults))
            return CashuMintClient.validatedMintBaseURL(url, allowOnion: true) == gateway
        default:
            return false
        }
    }

    private func forgetRegistration() {
        PushWakeupSettings.setRegisteredGatewayURL("", in: defaults)
        PushWakeupSettings.setLastSyncedAt(nil, in: defaults)
        _ = keychain.deleteIdentityKey(forKey: Self.submissionKey)
    }

    // MARK: - APNs Token Lifecycle

    func updateDeviceToken(_ tokenData: Data) {
        guard !dependencies.isStealthMode() else { return }
        let hex = tokenData.hexEncodedString()
        guard !hex.isEmpty else { return }
        let previousHex: String?
        switch keychain.getIdentityKeyWithResult(forKey: Self.apnsTokenKeychainAccount) {
        case .success(let data):
            previousHex = String(data: data, encoding: .utf8)
        case .itemNotFound:
            previousHex = nil
        default:
            // An unreadable token is not a rotation. Keep the token and its
            // registration evidence together until the next APNs callback.
            return
        }
        let previousGateway = PushWakeupSettings.registeredGatewayURL(in: defaults)
        guard keychain.saveIdentityKey(Data(hex.utf8), forKey: Self.apnsTokenKeychainAccount) else { return }
        hasDeviceToken = true
        let rotated = previousHex != hex
        let isSwitchingGateway = switchingGatewayGeneration == wipeGeneration
        if rotated {
            // A new generation would stop the switch before it saves the new gateway.
            if !isSwitchingGateway { wipeGeneration &+= 1 }
            forgetRegistration()
        }
        guard !isSwitchingGateway, PushWakeupSettings.isEnabled(in: defaults) else { return }
        let gen = wipeGeneration
        Task {
            guard wipeGeneration == gen else { return }
            if rotated, let previousHex {
                await unregisterFromGateway(gatewayURL: previousGateway.isEmpty ? nil : previousGateway, tokenHexOverride: previousHex)
                guard wipeGeneration == gen else { return }
            }
            await syncRegistrationWithGateway()
        }
    }

    #if os(iOS)
    func handleRegistrationFailure(_ error: Error) {
        state = .failed(error.localizedDescription)
    }
    #endif

    func configure(enabled: Bool, gatewayURL: String = PushWakeupSettings.defaultGatewayURL) async {
        let trimmed = gatewayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedURL: String
        if PushWakeupSettings.allowsCustomGatewayURL {
            resolvedURL = trimmed.isEmpty ? PushWakeupSettings.defaultGatewayURL : trimmed
        } else {
            resolvedURL = PushWakeupSettings.defaultGatewayURL
        }
        let normalizedNew = Self.normalizedGatewayURL(resolvedURL)
        let previousRegistered = PushWakeupSettings.registeredGatewayURL(in: defaults)
        let previousConfigured = PushWakeupSettings.gatewayURL(in: defaults)
        let unregisterTarget = !previousRegistered.isEmpty ? previousRegistered : previousConfigured
        // Fence in-flight work even when the previous gateway never acknowledged registration.
        wipeGeneration &+= 1
        let gen = wipeGeneration

        if !enabled || dependencies.isStealthMode() {
            PushWakeupSettings.setEnabled(false, in: defaults)
            PushWakeupSettings.setLastSyncedAt(nil, in: defaults)
            PushNotificationExtensionBridge.clearAll(
                preserveEphemeralPrivacyMode: !PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults)
            )
            dependencies.unregisterSystemPushRegistration()
            if !unregisterTarget.isEmpty {
                await unregisterFromGateway(gatewayURL: unregisterTarget)
                guard wipeGeneration == gen else { return }
            }
            PushWakeupSettings.setRegisteredGatewayURL("", in: defaults)
            PushWakeupSettings.setGatewayURL(resolvedURL, in: defaults)
            state = .disabled
            return
        }

        // If switching away from an already-registered gateway, unregister the old
        // gateway first so it stops sending notifications and cannot duplicate alerts.
        if !previousRegistered.isEmpty,
           Self.normalizedGatewayURL(previousRegistered).lowercased() != normalizedNew.lowercased() {
            switchingGatewayGeneration = gen
            defer {
                // A later switch may hold registration by now. Leave its value alone.
                if switchingGatewayGeneration == gen {
                    switchingGatewayGeneration = nil
                }
            }
            await unregisterFromGateway(gatewayURL: previousRegistered)
            guard wipeGeneration == gen else { return }
            PushWakeupSettings.setRegisteredGatewayURL("", in: defaults)
            PushWakeupSettings.setLastSyncedAt(nil, in: defaults)
        }

        PushWakeupSettings.setGatewayURL(resolvedURL, in: defaults)
        PushWakeupSettings.setEnabled(true, in: defaults)
        syncExtensionBridgeIfAvailable()
        // Always re-request OS-level APNs registration when enabling push so a
        // prior disable/unregister resumes remote delivery even if a cached token exists.
        dependencies.requestSystemPushRegistration()
        if loadStoredDeviceTokenHex() == nil {
            state = .awaitingToken
        } else {
            await syncRegistrationWithGateway()
        }
    }

    /// Synchronously clears all local push state (Keychain APNs token, bridge secrets,
    /// gateway registration URL, OS registration) for Stealth Mode activation and returns
    /// any pre-signed `/v1/unregister` request so network teardown can run asynchronously
    /// without leaving local credentials behind during a Tor bootstrap stall or app exit.
    @discardableResult
    func activateStealthModeSynchronously() -> URLRequest? {
        wipeGeneration &+= 1
        let registered = PushWakeupSettings.registeredGatewayURL(in: defaults)
        let configured = PushWakeupSettings.gatewayURL(in: defaults)
        let target = !registered.isEmpty ? registered : configured
        let presignedRequest: URLRequest? = {
            guard !target.isEmpty,
                  let tokenHex = loadStoredDeviceTokenHex(),
                  let identity = dependencies.currentNostrIdentity(),
                  let baseURL = CashuMintClient.validatedMintBaseURL(target, allowOnion: true) else {
                return nil
            }
            struct UnregisterBody: Encodable {
                let token: String
                let pubkey: String
            }
            let endpointString = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v1/unregister"
            guard let endpointURL = URL(string: endpointString),
                  let bodyData = try? JSONEncoder().encode(UnregisterBody(token: tokenHex, pubkey: identity.publicKeyHex)),
                  let auth = try? Self.makeNIP98AuthHeader(
                      url: endpointURL,
                      method: "POST",
                      body: bodyData,
                      identity: identity,
                      now: dependencies.now()
                  ) else {
                return nil
            }
            var request = URLRequest(url: endpointURL)
            request.httpMethod = "POST"
            request.timeoutInterval = 15
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(auth, forHTTPHeaderField: "Authorization")
            request.httpBody = bodyData
            return request
        }()

        PushWakeupSettings.setEnabled(false, in: defaults)
        forgetRegistration()
        PushNotificationExtensionBridge.clearAll(preserveEphemeralPrivacyMode: true)
        if !TestEnvironment.isRunningTests, let sharedDefaults = BitchatApp.sharedUserDefaults() {
            SharedContentStore(defaults: sharedDefaults).setEphemeralPrivacyMode(true)
        }
        _ = keychain.deleteIdentityKey(forKey: Self.apnsTokenKeychainAccount)
        hasDeviceToken = false
        state = .disabled
        dependencies.unregisterSystemPushRegistration()
        return presignedRequest
    }

    func handleStealthModeActivated() async {
        let presignedRequest = activateStealthModeSynchronously()
        guard let presignedRequest else { return }
        await dispatchPresignedStealthUnregister(presignedRequest)
    }

    func dispatchPresignedStealthUnregister(_ request: URLRequest) async {
        if dependencies.isTorEnabled() {
            let torReady = await dependencies.awaitTorReady()
            guard torReady else { return }
        }
        _ = try? await dependencies.performRequest(request)
    }

    func handleIdentityReplaced(previousIdentity: NostrIdentity?) async {
        wipeGeneration &+= 1
        let gen = wipeGeneration
        let currentIdentity = dependencies.currentNostrIdentity()
        let previousRegistered = PushWakeupSettings.registeredGatewayURL(in: defaults)
        let hadPushRegistration = !previousRegistered.isEmpty || PushWakeupSettings.isEnabled(in: defaults)
        let unregisterTarget = !previousRegistered.isEmpty
            ? previousRegistered
            : PushWakeupSettings.effectiveGatewayURL(in: defaults)

        if previousIdentity == nil || previousIdentity?.publicKeyHex != currentIdentity?.publicKeyHex {
            forgetRegistration()
            if let previousIdentity, hadPushRegistration, !unregisterTarget.isEmpty {
                await unregisterFromGateway(gatewayURL: unregisterTarget, identity: previousIdentity)
            }
        }

        guard wipeGeneration == gen else { return }
        syncExtensionBridgeIfAvailable()
        if PushWakeupSettings.isEnabled(in: defaults) {
            await syncRegistrationWithGateway()
        }
    }

    /// Builds a pre-signed `/v1/unregister` HTTP request BEFORE panic wipe deletes
    /// the Nostr identity and APNs token from Keychain, holding no private key material.
    func preparePanicRevocation() -> PanicRevocationPlan? {
        let torEnabled = dependencies.isTorEnabled()
        let registered = PushWakeupSettings.registeredGatewayURL(in: defaults)
        guard torEnabled, !dependencies.isStealthMode(),
              !registered.isEmpty || PushWakeupSettings.isEnabled(in: defaults),
              let tokenHex = loadStoredDeviceTokenHex() else { return nil }
        let rawGateway = Self.normalizedGatewayURL(PushWakeupSettings.effectiveGatewayURL(in: defaults))
        guard let baseURL = CashuMintClient.validatedMintBaseURL(rawGateway, allowOnion: true),
              let identity = dependencies.existingNostrIdentity(),
              matchesSubmission(identity, token: tokenHex, gateway: baseURL) else { return nil }

        struct UnregisterBody: Encodable {
            let token: String
            let pubkey: String
        }
        let endpointString = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v1/unregister"
        guard let endpointURL = URL(string: endpointString),
              let bodyData = try? JSONEncoder().encode(UnregisterBody(token: tokenHex, pubkey: identity.publicKeyHex)),
              let auth = try? Self.makeNIP98AuthHeader(
                  url: endpointURL,
                  method: "POST",
                  body: bodyData,
                  identity: identity,
                  now: dependencies.now()
              ) else {
            return nil
        }

        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(auth, forHTTPHeaderField: "Authorization")
        request.httpBody = bodyData
        return PanicRevocationPlan(request: request, torEnabled: torEnabled)
    }

    /// Synchronously clears all local push settings, NSE bridge state, stored APNs
    /// device token, and OS push registration without performing any network work.
    func wipeLocalStateForPanic() {
        wipeGeneration &+= 1
        PushWakeupSettings.reset(in: defaults)
        _ = keychain.deleteIdentityKey(forKey: Self.submissionKey)
        PushNotificationExtensionBridge.clearAll(
            preserveEphemeralPrivacyMode: !PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults)
        )
        _ = keychain.deleteIdentityKey(forKey: Self.apnsTokenKeychainAccount)
        hasDeviceToken = false
        lastWakeupAt = nil
        state = .disabled
        // Immediately shut down APNs delivery at the OS level regardless of network state.
        dependencies.unregisterSystemPushRegistration()
    }

    /// Best-effort asynchronous gateway revocation using a pre-signed request so
    /// local panic wipe never blocks on network availability. Call AFTER
    /// `panicNetworkLifecycle.restart()` when Tor is enabled so a freshly-restarted
    /// Tor instance can deliver the revocation over a clean circuit.
    func dispatchPanicRevocation(_ plan: PanicRevocationPlan?) {
        guard let plan, plan.torEnabled else { return }
        let deps = dependencies
        Task.detached(priority: .utility) {
            let runRevocation: @Sendable () async -> Void = {
                guard await deps.awaitTorReadyForPanic() else { return }
                if let performPanic = deps.performPanicRevocationRequest {
                    _ = try? await performPanic(plan.request, true)
                } else {
                    _ = try? await deps.performRequest(plan.request)
                }
            }
            if let withPanicTorSession = deps.withPanicTorSession {
                await withPanicTorSession(runRevocation)
            } else {
                await runRevocation()
            }
        }
    }

    func resetForPanic(revocation explicitRevocation: PanicRevocationPlan? = nil) {
        let plan = explicitRevocation ?? preparePanicRevocation()
        wipeLocalStateForPanic()
        dispatchPanicRevocation(plan)
    }

    func configureExtensionSyncProviders(
        blockedNostrPubkeys: @escaping () -> Set<String>,
        isFingerprintBlocked: @escaping (String) -> Bool,
        nostrKeyMapping: @escaping @MainActor () -> [PeerID: String],
        isPeerEphemeral: (@MainActor (PeerID) -> Bool)? = nil,
        ephemeralPeerIDs: (@MainActor () -> Set<PeerID>)? = nil
    ) {
        self.blockedNostrPubkeysProvider = blockedNostrPubkeys
        self.isFingerprintBlockedProvider = isFingerprintBlocked
        self.nostrKeyMappingProvider = nostrKeyMapping
        if let isPeerEphemeral {
            self.isPeerEphemeralProvider = isPeerEphemeral
        }
        if let ephemeralPeerIDs {
            self.ephemeralPeerIDsProvider = ephemeralPeerIDs
        }
        syncExtensionBridgeIfAvailable()
    }

    func configureEphemeralPeerIDsProvider(_ provider: @escaping @MainActor () -> Set<PeerID>) {
        self.ephemeralPeerIDsProvider = provider
    }

    /// Mirrors the current Nostr private key, display-name map, blocklist, and
    /// conversation mute settings to the shared Keychain / App Group so
    /// `bitchatNotificationServiceExtension` can decrypt and filter push alerts on-device.
    func syncExtensionBridgeIfAvailable() {
        guard !dependencies.isStealthMode(),
              PushWakeupSettings.isEnabled(in: defaults),
              let identity = dependencies.currentNostrIdentity() else {
            return
        }
        var names: [String: String] = [:]
        var peerIDs: [String: String] = [:]
        var blockedPubkeys = Set(
            (blockedNostrPubkeysProvider?() ?? dependencies.blockedNostrPubkeys())
                .map { $0.lowercased() }
        )
        let mutedKeys = InboxMutedChats.mutedKeys(in: defaults)
        var mutedPubkeys = Set<String>()
        var ephemeralPubkeys = Set<String>()

        for fav in dependencies.favorites().values {
            guard let rawNostr = fav.peerNostrPublicKey, !rawNostr.isEmpty else { continue }
            let hex: String?
            if rawNostr.hasPrefix("npub1"),
               let (hrp, data) = try? Bech32.decode(rawNostr),
               hrp == "npub", data.count == 32 {
                hex = data.hexEncodedString().lowercased()
            } else if rawNostr.count == 64 {
                hex = rawNostr.lowercased()
            } else {
                hex = nil
            }
            if let hex {
                let fp = fav.peerNoisePublicKey.sha256Fingerprint()
                let fullID = PeerID(hexData: fav.peerNoisePublicKey).id
                let shortID = PeerID(publicKey: fav.peerNoisePublicKey).id
                if !fav.peerNickname.isEmpty {
                    names[hex] = fav.peerNickname
                }
                peerIDs[hex] = fullID
                if isFingerprintBlockedProvider?(fp) == true {
                    blockedPubkeys.insert(hex)
                }
                if mutedKeys.contains(fp) || mutedKeys.contains(fullID) || mutedKeys.contains(shortID) {
                    mutedPubkeys.insert(hex)
                }
                if isPeerEphemeralProvider?(PeerID(hexData: fav.peerNoisePublicKey)) == true
                    || isPeerEphemeralProvider?(PeerID(publicKey: fav.peerNoisePublicKey)) == true
                    || isPeerEphemeralProvider?(PeerID(nostr_: hex)) == true {
                    ephemeralPubkeys.insert(hex)
                }
            }
        }
        if let mapped = nostrKeyMappingProvider?(), !mapped.isEmpty {
            let ephemeralPeers = ephemeralPeerIDsProvider?()
            // Fast path: when we know the exact set of ephemeral peer IDs (or have no
            // ephemeral provider), skip scanning `nostrKeyMapping` entirely when neither
            // muted keys nor ephemeral peers exist, or resolve direct entries in O(1).
            let canSkipFullScan: Bool
            if let ephemeralPeers {
                if mutedKeys.isEmpty && ephemeralPeers.isEmpty {
                    canSkipFullScan = true
                } else {
                    var unresolvedLookup = false
                    for mutedKey in mutedKeys {
                        let candidatePeer = PeerID(str: mutedKey)
                        if let pubkey = mapped[candidatePeer] {
                            let normalized = pubkey.lowercased()
                            if normalized.count == 64 {
                                mutedPubkeys.insert(normalized)
                            }
                        } else if mutedKey.count == 64 {
                            // A 64-hex mute key may be a SHA-256 Noise-key fingerprint
                            // for a non-favorite contact stored in `nostrKeyMapping`.
                            unresolvedLookup = true
                        }
                    }
                    for ephemeralPeer in ephemeralPeers {
                        if let pubkey = mapped[ephemeralPeer] {
                            let normalized = pubkey.lowercased()
                            if normalized.count == 64 {
                                ephemeralPubkeys.insert(normalized)
                            }
                        } else if ephemeralPeer.isGeoDM {
                            // A `nostr_` ephemeral timer may correspond to a non-`nostr_`
                            // key in `mapped` whose pubkey derives `PeerID(nostr_: hex)`.
                            unresolvedLookup = true
                        }
                    }
                    canSkipFullScan = !unresolvedLookup
                }
            } else {
                canSkipFullScan = mutedKeys.isEmpty && isPeerEphemeralProvider == nil
            }

            if !canSkipFullScan {
                for (peerID, pubkey) in mapped {
                    let normalized = pubkey.lowercased()
                    guard normalized.count == 64 else { continue }
                    // A 64-hex contact's mute is stored under its SHA-256 key.
                    if !mutedKeys.isEmpty,
                       mutedKeys.contains(peerID.id)
                        || peerID.noiseKey.map({ mutedKeys.contains($0.sha256Fingerprint()) }) == true {
                        mutedPubkeys.insert(normalized)
                    }
                    if let ephemeralPeers {
                        if ephemeralPeers.contains(peerID)
                            || ephemeralPeers.contains(PeerID(nostr_: normalized)) {
                            ephemeralPubkeys.insert(normalized)
                        }
                    } else if isPeerEphemeralProvider?(peerID) == true
                        || isPeerEphemeralProvider?(PeerID(nostr_: normalized)) == true {
                        ephemeralPubkeys.insert(normalized)
                    }
                }
            }
        }
        dependencies.syncExtensionBridge(
            ExtensionBridgeSyncPayload(
                nostrPrivateKey: identity.privateKey,
                hideMessagePreviews: NotificationPrivacySettings.hideMessagePreviews,
                persistPrivateHistory: PrivacyModeSettings.shouldPersistPrivateHistory(in: defaults),
                peerNames: names,
                peerIDs: peerIDs,
                blockedPubkeys: Array(blockedPubkeys),
                mutedPubkeys: Array(mutedPubkeys),
                ephemeralPubkeys: Array(ephemeralPubkeys)
            )
        )
    }

    // MARK: - Gateway Registration (Over Tor)

    static func normalizedGatewayURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return PushWakeupSettings.defaultGatewayURL }
        if trimmed.contains("://") {
            return trimmed
        }
        return "https://\(trimmed)"
    }

    private func isRegistrationStillValid(generation: UInt64) -> Bool {
        wipeGeneration == generation
            && !dependencies.isStealthMode()
            && PushWakeupSettings.isEnabled(in: defaults)
    }

    /// Refreshes the gateway registration when push is enabled and either no sync
    /// has succeeded yet or `registrationRefreshInterval` (7 days) has elapsed,
    /// keeping active devices inside the gateway's 30-day inactivity TTL.
    func refreshRegistrationIfNeeded() async {
        guard !dependencies.isStealthMode(),
              PushWakeupSettings.isEnabled(in: defaults) else {
            return
        }
        let gen = wipeGeneration
        if state == .registering || inFlightRegistrationGeneration == gen || switchingGatewayGeneration == gen {
            return
        }
        let now = dependencies.now()
        let expectedGateway = Self.normalizedGatewayURL(PushWakeupSettings.effectiveGatewayURL(in: defaults))
        let registeredGateway = PushWakeupSettings.registeredGatewayURL(in: defaults)
        let gatewayMatches = !registeredGateway.isEmpty
            && Self.normalizedGatewayURL(registeredGateway).caseInsensitiveCompare(expectedGateway) == .orderedSame
        if gatewayMatches,
           let lastSynced = PushWakeupSettings.lastSyncedAt(in: defaults) {
            let elapsed = now.timeIntervalSince(lastSynced)
            if elapsed >= 0 && elapsed < PushWakeupSettings.registrationRefreshInterval {
                return
            }
        }
        inFlightRegistrationGeneration = gen
        defer {
            if inFlightRegistrationGeneration == gen {
                inFlightRegistrationGeneration = nil
            }
        }
        if !registeredGateway.isEmpty && !gatewayMatches {
            await unregisterFromGateway(gatewayURL: registeredGateway)
            guard isRegistrationStillValid(generation: gen) else { return }
        }
        await syncRegistrationWithGateway()
    }

    func syncRegistrationWithGateway() async {
        let gen = wipeGeneration
        guard !dependencies.isStealthMode(),
              PushWakeupSettings.isEnabled(in: defaults) else {
            state = .disabled
            return
        }
        guard let tokenHex = loadStoredDeviceTokenHex() else {
            SecureLogger.info("PushWakeup: awaiting APNs device token from iOS", category: .push)
            state = .awaitingToken
            dependencies.requestSystemPushRegistration()
            return
        }
        let rawGateway = Self.normalizedGatewayURL(PushWakeupSettings.effectiveGatewayURL(in: defaults))
        let torEnabled = dependencies.isTorEnabled()
        guard let baseURL = CashuMintClient.validatedMintBaseURL(rawGateway, allowOnion: torEnabled) else {
            SecureLogger.warning("PushWakeup: invalid gateway URL", category: .push)
            state = .failed("Configure a valid HTTPS push gateway URL.")
            return
        }
        let ownsInFlightRegistration = inFlightRegistrationGeneration != gen
        if ownsInFlightRegistration {
            inFlightRegistrationGeneration = gen
        }
        defer {
            if ownsInFlightRegistration && inFlightRegistrationGeneration == gen {
                inFlightRegistrationGeneration = nil
            }
        }
        let networkAllowed = await dependencies.isNetworkActivationAllowed()
        guard isRegistrationStillValid(generation: gen) else { return }
        guard networkAllowed else {
            SecureLogger.warning("PushWakeup: network activation is disabled", category: .push)
            state = .failed("Network activation is disabled.")
            return
        }
        if torEnabled {
            let ready = await dependencies.awaitTorReady()
            guard isRegistrationStillValid(generation: gen) else { return }
            guard ready else {
                SecureLogger.warning("PushWakeup: Tor not ready for push registration", category: .push)
                state = .failed("Waiting for Tor to connect.")
                return
            }
            let stillAllowed = await dependencies.isNetworkActivationAllowed()
            guard isRegistrationStillValid(generation: gen) else { return }
            guard stillAllowed else {
                SecureLogger.warning("PushWakeup: network activation is disabled", category: .push)
                state = .failed("Network activation is disabled.")
                return
            }
        }
        guard isRegistrationStillValid(generation: gen) else { return }
        guard let identity = dependencies.currentNostrIdentity() else {
            SecureLogger.warning("PushWakeup: missing Nostr identity", category: .push)
            state = .failed("Nostr identity unavailable.")
            return
        }

        syncExtensionBridgeIfAvailable()
        state = .registering
        let endpointString = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v1/register"
        guard let endpointURL = URL(string: endpointString) else {
            state = .failed("Invalid push gateway endpoint.")
            return
        }

        let currentTime = dependencies.now()
        let wakeTag = Self.blindedWakeTag(nostrPrivateKey: identity.privateKey, date: currentTime)

        struct RegisterBody: Encodable {
            let platform: String
            let token: String
            let pubkey: String
            let wake_tag: String
            let bundle_id: String
            let sandbox: Bool
            let silent_only: Bool
        }

        #if DEBUG
        let isSandbox = true
        #else
        let isSandbox = false
        #endif

        let hostLabel = baseURL.host ?? rawGateway
        SecureLogger.info("PushWakeup: registering with \(hostLabel) (tor=\(torEnabled), sandbox=\(isSandbox))", category: .push)

        let scope = Self.submissionScope(identity, token: tokenHex, gateway: baseURL)
        let maxAttempts = torEnabled ? 3 : 1
        var lastErrorDescription = "Registration failed."

        for attempt in 1...maxAttempts {
            guard isRegistrationStillValid(generation: gen) else { return }
            do {
                let attemptTime = dependencies.now()
                let bodyData = try JSONEncoder().encode(RegisterBody(
                    platform: DeviceLinkingService.currentPlatformName.lowercased(),
                    token: tokenHex,
                    pubkey: identity.publicKeyHex,
                    wake_tag: wakeTag,
                    bundle_id: BitchatApp.bundleID,
                    sandbox: isSandbox,
                    silent_only: false
                ))
                var request = URLRequest(url: endpointURL)
                request.httpMethod = "POST"
                request.timeoutInterval = 20
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                let auth = try Self.makeNIP98AuthHeader(
                    url: endpointURL,
                    method: "POST",
                    body: bodyData,
                    identity: identity,
                    now: attemptTime
                )
                request.setValue(auth, forHTTPHeaderField: "Authorization")
                request.httpBody = bodyData

                // Persist before handoff: the gateway may accept a request even if
                // its reply never arrives. Do not send an untrackable registration.
                guard case .success = keychain.saveIdentityKeyWithResult(scope, forKey: Self.submissionKey) else {
                    state = .failed("Registration failed.")
                    return
                }
                submissionGeneration &+= 1
                let (respData, response) = try await dependencies.performRequest(request)
                guard isRegistrationStillValid(generation: gen) else { return }
                if (200..<300).contains(response.statusCode) {
                    SecureLogger.info("PushWakeup: registered on \(hostLabel)", category: .push)
                    PushWakeupSettings.setRegisteredGatewayURL(rawGateway, in: defaults)
                    PushWakeupSettings.setLastSyncedAt(attemptTime, in: defaults)
                    state = .registered(gatewayHost: hostLabel, updatedAt: attemptTime)
                    return
                } else {
                    let detail = String(data: respData, encoding: .utf8) ?? ""
                    SecureLogger.warning("PushWakeup: gateway HTTP \(response.statusCode) \(detail)", category: .push)
                    state = .failed("Gateway returned HTTP \(response.statusCode)")
                    return
                }
            } catch {
                guard isRegistrationStillValid(generation: gen) else { return }
                lastErrorDescription = error.localizedDescription
                SecureLogger.warning("PushWakeup: registration attempt \(attempt)/\(maxAttempts) failed: \(lastErrorDescription)", category: .push)
                if attempt < maxAttempts {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    guard isRegistrationStillValid(generation: gen) else { return }
                }
            }
        }
        guard isRegistrationStillValid(generation: gen) else { return }
        state = .failed(lastErrorDescription)
    }

    func unregisterFromGateway(
        gatewayURL explicitGatewayURL: String? = nil,
        identity explicitIdentity: NostrIdentity? = nil,
        tokenHexOverride: String? = nil
    ) async {
        let gen = wipeGeneration
        let submitted = submissionGeneration
        guard let tokenHex = tokenHexOverride ?? loadStoredDeviceTokenHex(),
              let identity = explicitIdentity ?? dependencies.currentNostrIdentity() else {
            return
        }
        let candidate = explicitGatewayURL ?? {
            let registered = PushWakeupSettings.registeredGatewayURL(in: defaults)
            return registered.isEmpty ? PushWakeupSettings.gatewayURL(in: defaults) : registered
        }()
        let rawGateway = Self.normalizedGatewayURL(candidate)
        let torEnabled = dependencies.isTorEnabled()
        guard let baseURL = CashuMintClient.validatedMintBaseURL(rawGateway, allowOnion: torEnabled),
              await dependencies.isNetworkActivationAllowed(),
              wipeGeneration == gen else {
            return
        }
        if torEnabled {
            guard await dependencies.awaitTorReady() else { return }
            guard wipeGeneration == gen,
                  await dependencies.isNetworkActivationAllowed(),
                  wipeGeneration == gen else {
                return
            }
        }
        let endpointString = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v1/unregister"
        guard let endpointURL = URL(string: endpointString) else { return }

        struct UnregisterBody: Encodable {
            let token: String
            let pubkey: String
        }
        guard let bodyData = try? JSONEncoder().encode(UnregisterBody(token: tokenHex, pubkey: identity.publicKeyHex)) else {
            return
        }
        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let auth = try? Self.makeNIP98AuthHeader(
            url: endpointURL,
            method: "POST",
            body: bodyData,
            identity: identity,
            now: dependencies.now()
        ) {
            request.setValue(auth, forHTTPHeaderField: "Authorization")
        }
        request.httpBody = bodyData
        guard let (_, response) = try? await dependencies.performRequest(request),
              (200..<300).contains(response.statusCode), wipeGeneration == gen, submissionGeneration == submitted,
              matchesSubmission(identity, token: tokenHex, gateway: baseURL) else { return }
        forgetRegistration()
    }

    // MARK: - Background Silent Push & BGAppRefresh Fetch Orchestration

    /// Runs a bounded background sync pass (triggered by a silent APNs wakeup or
    /// `BGAppRefreshTask`): delegates Tor wake/readiness and relay sync to
    /// `fetchAction` inside the overall wake budget, then enforces Stealth /
    /// activation / wipe guards and maps `nil` (timeout or Tor failure) to `.failed`.
    func performBackgroundWakeFetch(
        budgetSeconds: TimeInterval = 18.0,
        fetchAction: @escaping @MainActor @Sendable () async -> Int?
    ) async -> PushWakeupFetchOutcome {
        let gen = wipeGeneration
        guard !dependencies.isStealthMode(),
              PushWakeupSettings.isEnabled(in: defaults) else {
            return .noData
        }
        let activationAllowed = await dependencies.isNetworkActivationAllowed()
        if Task.isCancelled {
            return wipeGeneration == gen ? .failed : .noData
        }
        guard activationAllowed else {
            return .noData
        }
        let receivedCount = await withTaskGroup(of: Int?.self) { group in
            group.addTask {
                let stillValid = await MainActor.run { self.wipeGeneration == gen }
                guard stillValid, !Task.isCancelled else { return nil }
                return await fetchAction()
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(max(1.0, budgetSeconds) * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }

        guard wipeGeneration == gen else { return .noData }
        guard let receivedCount else { return .failed }
        lastWakeupAt = dependencies.now()
        return receivedCount > 0 ? .newData : .noData
    }

    private func loadStoredDeviceTokenHex() -> String? {
        guard let data = keychain.getIdentityKey(forKey: Self.apnsTokenKeychainAccount),
              let hex = String(data: data, encoding: .utf8),
              !hex.isEmpty else {
            return nil
        }
        return hex
    }
}
