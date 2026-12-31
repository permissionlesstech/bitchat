//
// NoiseEncryptionService.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

///
/// # NoiseEncryptionService
///
/// High-level encryption service that manages Noise Protocol sessions for secure
/// peer-to-peer communication in BitChat. Acts as the bridge between the transport
/// layer (BLEService) and the cryptographic layer (NoiseProtocol).
///
/// ## Overview
/// This service provides a simplified API for establishing and managing encrypted
/// channels between peers. It handles:
/// - Static identity key management
/// - Session lifecycle (creation, maintenance, teardown)
/// - Message encryption/decryption
/// - Peer authentication and fingerprint tracking
/// - Automatic rekeying for forward secrecy
///
/// ## Architecture
/// The service operates at multiple levels:
/// 1. **Identity Management**: Persistent Curve25519 keys stored in Keychain
/// 2. **Session Management**: Per-peer Noise sessions with state tracking
/// 3. **Message Processing**: Encryption/decryption with proper framing
/// 4. **Security Features**: Rate limiting, fingerprint verification
///
/// ## Key Features
///
/// ### Identity Keys
/// - Static Curve25519 key pair for Noise XX pattern
/// - Ed25519 signing key pair for additional authentication
/// - Keys persisted securely in iOS/macOS Keychain
/// - Fingerprints derived from SHA256 of public keys
///
/// ### Session Management
/// - Lazy session creation (on-demand when sending messages)
/// - Automatic session recovery after disconnections
/// - Configurable rekey intervals for forward secrecy
/// - Graceful handling of simultaneous handshakes
///
/// ### Security Properties
/// - Forward secrecy via ephemeral keys in handshakes
/// - Mutual authentication via static key exchange
/// - Protection against replay attacks
/// - Rate limiting to prevent DoS attacks
///
/// ## Encryption Flow
/// ```
/// 1. Message arrives for encryption
/// 2. Check if session exists for peer
/// 3. If not, initiate Noise handshake
/// 4. Once established, encrypt message
/// 5. Add message type header for protocol handling
/// 6. Return encrypted payload for transmission
/// ```
///
/// ## Integration Points
/// - **BLEService**: Calls this service for all private messages
/// - **ChatViewModel**: Monitors encryption status for UI indicators
/// - **KeychainManager**: Secure storage for identity keys
///
/// ## Thread Safety
/// - Concurrent read access via reader-writer queue
/// - Session operations protected by per-peer queues
/// - Atomic updates for critical state changes
///
/// ## Error Handling
/// - Graceful fallback for encryption failures
/// - Clear error messages for debugging
/// - Automatic retry with exponential backoff
/// - User notification for critical failures
///
/// ## Performance Considerations
/// - Sessions cached in memory for fast access
/// - Minimal allocations in hot paths
/// - Efficient binary message format
/// - Background queue for CPU-intensive operations
///

import BitLogger
import BitFoundation
import Foundation
import CryptoKit
import Synchronization

// MARK: - Noise Encryption Service

/// Manages end-to-end encryption for BitChat using the Noise Protocol Framework.
/// Provides a high-level API for establishing secure channels between peers,
/// handling all cryptographic operations transparently.
/// - Important: This service maintains the device's cryptographic identity
final class NoiseEncryptionService: @unchecked Sendable {
    // Static identity key (persistent across sessions)
    private let staticIdentityKey: Curve25519.KeyAgreement.PrivateKey
    let staticIdentityPublicKey: Curve25519.KeyAgreement.PublicKey
    let usesEphemeralStaticIdentityKey: Bool

    // Ed25519 signing key (persistent across sessions)
    private let signingKey: Curve25519.Signing.PrivateKey
    let signingPublicKey: Curve25519.Signing.PublicKey
    let usesEphemeralSigningKey: Bool
    
    // Session manager
    private let sessionManager: NoiseSessionManager
    
    // Peer fingerprints (SHA256 hash of static public key)
    private var peerFingerprints: [PeerID: String] = [:]
    // Thread safety
    private let serviceQueue = DispatchQueue(label: "chat.bitchat.noise.service", attributes: .concurrent)
    
    // Security components
    private let rateLimiter = NoiseRateLimiter()
    private let keychain: KeychainManagerProtocol

    // One-time prekeys for forward-secret courier sealing (lazy generation
    // inside the store; the batch is minted on first bundle build).
    private let localPrekeys: LocalPrekeyStore
    
    // Session maintenance (DispatchSourceTimer works regardless of constructing thread)
    private var rekeyTimer: DispatchSourceTimer?
    private let rekeyTimerQueue = DispatchQueue(label: "chat.bitchat.noise.rekey-timer", qos: .utility)
    private let rekeyCheckInterval: TimeInterval = 60.0 // Check every minute
    
    // Callbacks
    private struct UncheckedBox<Value>: @unchecked Sendable {
        let value: Value
    }

    private struct Callbacks: @unchecked Sendable {
        var onHandshakeRequired: ((PeerID) -> Void)?
        var onRekeyHandshakeReady:
            ((_ peerID: PeerID, _ initiation: NoiseHandshakeInitiation) -> Void)?
        var onHandshakeRecoveryRequired:
            ((_ request: NoiseHandshakeRecoveryRequest) -> Void)?
        var onSessionRestoredWithGeneration:
            ((_ peerID: PeerID, _ generation: UUID, _ reason: NoiseSessionRestoreReason) -> Void)?
    }

    private let callbacks = Mutex(Callbacks())
    private var onPeerAuthenticatedHandlers: [((PeerID, String) -> Void)] = [] // Array of handlers for peer authentication
    private var onPeerAuthenticatedWithGenerationHandlers: [((PeerID, String, UUID) -> Void)] = []

    var onHandshakeRequired: ((PeerID) -> Void)? { // peerID needs handshake
        get { callbacks.withLock { UncheckedBox(value: $0.onHandshakeRequired) }.value }
        set { setCallback(\.onHandshakeRequired, to: newValue) }
    }
    /// Automatic rekey prepared XX message 1. The transport must claim the
    /// exact attempt at its actual BLE handoff; a crossed inbound initiation
    /// can invalidate the token before that point.
    var onRekeyHandshakeReady:
        ((_ peerID: PeerID, _ initiation: NoiseHandshakeInitiation) -> Void)? {
        get { callbacks.withLock { UncheckedBox(value: $0.onRekeyHandshakeReady) }.value }
        set { setCallback(\.onRekeyHandshakeReady, to: newValue) }
    }
    var onHandshakeRecoveryRequired:
        ((_ request: NoiseHandshakeRecoveryRequest) -> Void)? {
        get { callbacks.withLock { UncheckedBox(value: $0.onHandshakeRecoveryRequired) }.value }
        set { setCallback(\.onHandshakeRecoveryRequired, to: newValue) }
    }
    /// An unauthenticated reconnect attempt failed or timed out and the
    /// receive-only rollback session became the active transport again.
    /// Transport queues may only be drained for this exact restored
    /// generation when the reason is terminal; a restore that owns a pending
    /// convergence retry must keep them parked until the retry concludes.
    var onSessionRestoredWithGeneration:
        ((_ peerID: PeerID, _ generation: UUID, _ reason: NoiseSessionRestoreReason) -> Void)? {
        get { callbacks.withLock { UncheckedBox(value: $0.onSessionRestoredWithGeneration) }.value }
        set { setCallback(\.onSessionRestoredWithGeneration, to: newValue) }
    }

    private func setCallback<T>(
        _ keyPath: WritableKeyPath<Callbacks, T>,
        to newValue: T
    ) {
        let boxedNew = UncheckedBox(value: newValue)
        let previous = callbacks.withLock { state -> UncheckedBox<T> in
            let old = state[keyPath: keyPath]
            state[keyPath: keyPath] = boxedNew.value
            return UncheckedBox(value: old)
        }
        withExtendedLifetime(previous) {}
    }
    
    // Add a handler for peer authentication
    func addOnPeerAuthenticatedHandler(_ handler: @escaping (PeerID, String) -> Void) {
        serviceQueue.sync(flags: .barrier) {
            onPeerAuthenticatedHandlers.append(handler)
        }
    }
    
    // Legacy support - setting this will add to the handlers array
    var onPeerAuthenticated: ((PeerID, String) -> Void)? {
        get { nil } // Always return nil for backward compatibility
        set {
            if let handler = newValue {
                addOnPeerAuthenticatedHandler(handler)
            }
        }
    }

    /// Generation-aware authentication notifications are used by protocols
    /// whose state must be bound to one exact Noise transport session.
    var onPeerAuthenticatedWithGeneration: ((PeerID, String, UUID) -> Void)? {
        get { nil }
        set {
            guard let handler = newValue else { return }
            serviceQueue.sync(flags: .barrier) {
                onPeerAuthenticatedWithGenerationHandlers.append(handler)
            }
        }
    }
    
    init(
        keychain: KeychainManagerProtocol,
        ordinaryHandshakeTimeout: TimeInterval =
            NoiseSecurityConstants.ordinaryHandshakeTimeout,
        ordinaryResponderHandshakeTimeout: TimeInterval =
            NoiseSecurityConstants.ordinaryResponderHandshakeTimeout,
        recentInitiatorCompletionGracePeriod: TimeInterval =
            NoiseSecurityConstants.recentInitiatorCompletionGracePeriod,
        ordinaryReconnectRollbackCooldown: TimeInterval =
            NoiseSecurityConstants.ordinaryReconnectRollbackCooldown
    ) {
        self.keychain = keychain
        self.localPrekeys = LocalPrekeyStore(keychain: keychain)

        // BCH-01-009: Load or create static identity and Ed25519 signing keys
        // with proper keychain error classification.
        let loadedStatic = Self.loadOrCreateIdentityKey(
            keychain: keychain,
            keyName: "noiseStaticKey",
            label: "identity",
            decode: { try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: $0) },
            generate: { Curve25519.KeyAgreement.PrivateKey() },
            rawBytes: { $0.rawRepresentation }
        )
        self.staticIdentityKey = loadedStatic.key
        self.staticIdentityPublicKey = staticIdentityKey.publicKey
        self.usesEphemeralStaticIdentityKey = loadedStatic.isEphemeral

        let loadedSigning = Self.loadOrCreateIdentityKey(
            keychain: keychain,
            keyName: "ed25519SigningKey",
            label: "signing key",
            decode: { try Curve25519.Signing.PrivateKey(rawRepresentation: $0) },
            generate: { Curve25519.Signing.PrivateKey() },
            rawBytes: { $0.rawRepresentation }
        )
        self.signingKey = loadedSigning.key
        self.signingPublicKey = signingKey.publicKey
        self.usesEphemeralSigningKey = loadedSigning.isEphemeral

        // Initialize session manager
        self.sessionManager = NoiseSessionManager(
            localStaticKey: staticIdentityKey,
            keychain: keychain,
            ordinaryHandshakeTimeout: ordinaryHandshakeTimeout,
            ordinaryResponderHandshakeTimeout:
                ordinaryResponderHandshakeTimeout,
            recentInitiatorCompletionGracePeriod:
                recentInitiatorCompletionGracePeriod,
            ordinaryReconnectRollbackCooldown:
                ordinaryReconnectRollbackCooldown
        )

        // Set up session callbacks
        sessionManager.onSessionEstablished = { [weak self] peerID, remoteStaticKey, generation in
            self?.handleSessionEstablished(
                peerID: peerID,
                remoteStaticKey: remoteStaticKey,
                sessionGeneration: generation
            )
        }
        sessionManager.onSessionRestored = { [weak self] peerID, generation, reason in
            self?.onSessionRestoredWithGeneration?(peerID, generation, reason)
        }
        sessionManager.onHandshakeRecoveryRequired = { [weak self] request in
            self?.onHandshakeRecoveryRequired?(request)
        }

        // Start session maintenance timer
        startRekeyTimer()
    }

    // MARK: - BCH-01-009: Key Generation Helpers with Save Verification

    enum KeychainIdentityReloadDisposition: Equatable {
        case unreadable
        case unchanged
        case changed
        case missingInKeychain
    }

    func evaluateKeychainIdentityReloadDisposition() -> KeychainIdentityReloadDisposition {
        let staticRead = keychain.getIdentityKeyWithResult(forKey: "noiseStaticKey")
        let signingRead = keychain.getIdentityKeyWithResult(forKey: "ed25519SigningKey")

        func singleKeyDisposition(
            _ read: KeychainReadResult,
            currentPublicKey: Data,
            isEphemeral: Bool,
            derivePublicKey: (Data) throws -> Data
        ) -> KeychainIdentityReloadDisposition {
            switch read {
            case .deviceLocked, .authenticationFailed, .accessDenied, .otherError:
                return .unreadable
            case .itemNotFound:
                return .missingInKeychain
            case .success(let rawPrivateKey):
                guard let storedPublicKey = try? derivePublicKey(rawPrivateKey) else {
                    return .missingInKeychain
                }
                if storedPublicKey != currentPublicKey {
                    return .changed
                }
                return isEphemeral ? .missingInKeychain : .unchanged
            }
        }

        let staticDisp = singleKeyDisposition(
            staticRead,
            currentPublicKey: staticIdentityPublicKey.rawRepresentation,
            isEphemeral: usesEphemeralStaticIdentityKey,
            derivePublicKey: { try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: $0).publicKey.rawRepresentation }
        )
        let signingDisp = singleKeyDisposition(
            signingRead,
            currentPublicKey: signingPublicKey.rawRepresentation,
            isEphemeral: usesEphemeralSigningKey,
            derivePublicKey: { try Curve25519.Signing.PrivateKey(rawRepresentation: $0).publicKey.rawRepresentation }
        )

        if staticDisp == .unreadable || signingDisp == .unreadable {
            return .unreadable
        }
        if staticDisp == .changed || signingDisp == .changed {
            return .changed
        }
        if staticDisp == .missingInKeychain || signingDisp == .missingInKeychain {
            return .missingInKeychain
        }
        return .unchanged
    }

    /// Whether Keychain holds a different persisted key than an active durable
    /// (non-ephemeral) identity key. Locked-boot ephemeral fallback keys do not
    /// count as a persona change, and an unreadable Keychain fails closed to `false`.
    func hasPendingPersistedIdentityKeyChange() -> Bool {
        func publicKeyChanged(
            currentPublicKey: Data,
            isEphemeralCurrentKey: Bool,
            keychainAccount: String,
            derivePublicKey: (Data) throws -> Data
        ) -> Bool {
            guard !isEphemeralCurrentKey,
                  !currentPublicKey.isEmpty,
                  case .success(let rawPrivateKey) = keychain.getIdentityKeyWithResult(forKey: keychainAccount),
                  let restoredPublicKey = try? derivePublicKey(rawPrivateKey) else {
                return false
            }
            return restoredPublicKey != currentPublicKey
        }

        return publicKeyChanged(
            currentPublicKey: staticIdentityPublicKey.rawRepresentation,
            isEphemeralCurrentKey: usesEphemeralStaticIdentityKey,
            keychainAccount: "noiseStaticKey",
            derivePublicKey: { try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: $0).publicKey.rawRepresentation }
        ) || publicKeyChanged(
            currentPublicKey: signingPublicKey.rawRepresentation,
            isEphemeralCurrentKey: usesEphemeralSigningKey,
            keychainAccount: "ed25519SigningKey",
            derivePublicKey: { try Curve25519.Signing.PrivateKey(rawRepresentation: $0).publicKey.rawRepresentation }
        )
    }

    private static func loadOrCreateIdentityKey<Key>(
        keychain: KeychainManagerProtocol,
        keyName: String,
        label: String,
        decode: (Data) throws -> Key,
        generate: () -> Key,
        rawBytes: (Key) -> Data
    ) -> (key: Key, isEphemeral: Bool) {
        switch keychain.getIdentityKeyWithResult(forKey: keyName) {
        case .success(let data):
            if let key = try? decode(data) {
                SecureLogger.logKeyOperation(.load, keyType: keyName, success: true)
                return (key, false)
            }
            SecureLogger.warning("\(keyName) data corrupted, regenerating", category: .keychain)
            return generateAndSaveKey(
                keychain: keychain,
                keyName: keyName,
                label: label,
                decode: decode,
                generate: generate,
                rawBytes: rawBytes
            )

        case .itemNotFound:
            return generateAndSaveKey(
                keychain: keychain,
                keyName: keyName,
                label: label,
                decode: decode,
                generate: generate,
                rawBytes: rawBytes
            )

        case .accessDenied:
            SecureLogger.error(
                NSError(domain: "Keychain", code: -1),
                context: "Keychain access denied - using ephemeral \(label)",
                category: .keychain
            )
            return (generate(), true)

        case .deviceLocked, .authenticationFailed:
            SecureLogger.warning(
                "Device locked or auth failed - using ephemeral \(label) until unlocked",
                category: .keychain
            )
            return (generate(), true)

        case .otherError(let status):
            SecureLogger.error(
                NSError(domain: "Keychain", code: Int(status)),
                context: "Unexpected keychain error - using ephemeral \(label)",
                category: .keychain
            )
            return (generate(), true)
        }
    }

    private static func generateAndSaveKey<Key>(
        keychain: KeychainManagerProtocol,
        keyName: String,
        label: String,
        decode: (Data) throws -> Key,
        generate: () -> Key,
        rawBytes: (Key) -> Data
    ) -> (key: Key, isEphemeral: Bool) {
        let newKey = generate()
        switch keychain.saveIdentityKeyWithResult(rawBytes(newKey), forKey: keyName) {
        case .success:
            SecureLogger.logKeyOperation(.create, keyType: keyName, success: true)
            return (newKey, false)
        case .duplicateItem:
            SecureLogger.warning("\(keyName) already exists (race condition?)", category: .keychain)
            if case .success(let existingData) = keychain.getIdentityKeyWithResult(forKey: keyName),
               let existingKey = try? decode(existingData) {
                return (existingKey, false)
            }
            return (newKey, true)
        default:
            SecureLogger.error(
                NSError(domain: "Keychain", code: -1),
                context: "Failed to persist \(label) - identity will be lost on restart",
                category: .keychain
            )
            return (newKey, true)
        }
    }
    
    // MARK: - Public Interface
    
    /// Get our static public key for sharing
    func getStaticPublicKeyData() -> Data {
        return staticIdentityPublicKey.rawRepresentation
    }
    
    /// Get our signing public key for sharing
    func getSigningPublicKeyData() -> Data {
        return signingPublicKey.rawRepresentation
    }
    
    /// Get our identity fingerprint
    func getIdentityFingerprint() -> String {
        staticIdentityPublicKey.rawRepresentation.sha256Fingerprint()
    }
    
    /// Get peer's public key data
    func getPeerPublicKeyData(_ peerID: PeerID) -> Data? {
        return sessionManager.getRemoteStaticKey(for: peerID.toShort())?.rawRepresentation
    }

    // MARK: - Courier Envelopes (one-way Noise X)

    /// Domain separation for courier envelopes so X-pattern transcripts can
    /// never be confused with interactive XX handshakes.
    private static let courierPrologue = Data("bitchat-courier-v1".utf8)

    /// Encrypt a payload to a peer's known static key without an interactive
    /// handshake (Noise X pattern). Used for store-and-forward envelopes
    /// carried by couriers while the recipient is offline.
    /// - Warning: One-way messages have no forward secrecy: a later compromise
    ///   of the recipient's static key exposes envelopes captured in transit.
    ///   Use established sessions whenever the peer is reachable.
    func sealCourierPayload(_ payload: Data, recipientStaticKey: Data) throws -> Data {
        let remoteKey = try NoiseHandshakeState.validatePublicKey(recipientStaticKey)
        let handshake = NoiseHandshakeState(
            role: .initiator,
            pattern: .X,
            keychain: keychain,
            localStaticKey: staticIdentityKey,
            remoteStaticKey: remoteKey,
            prologue: Self.courierPrologue
        )
        return try handshake.writeMessage(payload: payload)
    }

    /// Decrypt a courier envelope addressed to our static key. Returns the
    /// payload and the sender's authenticated static public key (the `ss`
    /// DH in the X pattern binds the sender's identity to the ciphertext).
    func openCourierPayload(_ envelopeCiphertext: Data) throws -> (payload: Data, senderStaticKey: Data) {
        let handshake = NoiseHandshakeState(
            role: .responder,
            pattern: .X,
            keychain: keychain,
            localStaticKey: staticIdentityKey,
            prologue: Self.courierPrologue
        )
        let payload = try handshake.readMessage(envelopeCiphertext)
        guard let senderKey = handshake.getRemoteStaticPublicKey() else {
            throw NoiseError.missingKeys
        }
        return (payload: payload, senderStaticKey: senderKey.rawRepresentation)
    }

    // MARK: - One-Time Prekey Envelopes (forward-secret Noise X)

    /// Domain separation for prekey-sealed envelopes: distinct from both the
    /// interactive XX transcripts and static-sealed courier envelopes, bound
    /// to both the specific prekey ID and the intended recipient's 32-byte
    /// Noise static identity public key so a ciphertext cannot be replayed
    /// against a different prekey or reflected to a different recipient (UKS).
    private static let prekeyProloguePrefix = Data("bitchat-prekey-v2".utf8)

    private static func prekeyPrologue(for prekeyID: UInt32, recipientStaticKey: Data) -> Data {
        var prologue = prekeyProloguePrefix
        var big = prekeyID.bigEndian
        withUnsafeBytes(of: &big) { prologue.append(contentsOf: $0) }
        prologue.append(recipientStaticKey)
        return prologue
    }

    /// Encrypt a payload to one of the recipient's gossiped one-time prekeys
    /// (Noise X where the responder static is the prekey, not the identity
    /// key). Unlike `sealCourierPayload`, this is forward secret: once the
    /// recipient consumes the prekey and its grace window lapses, the private
    /// key is deleted and captured ciphertext becomes undecryptable even if
    /// the recipient's identity key is later compromised. The initiator's
    /// static still rides inside (encrypted), and `recipientStaticKey` is mixed
    /// into the Noise prologue to bind intended-recipient identity and prevent
    /// cross-recipient reflection (UKS).
    func sealPrekeyPayload(
        _ payload: Data,
        recipientPrekey: PrekeyBundle.Prekey,
        recipientStaticKey: Data
    ) throws -> Data {
        let remoteKey = try NoiseHandshakeState.validatePublicKey(recipientPrekey.publicKey)
        _ = try NoiseHandshakeState.validatePublicKey(recipientStaticKey)
        let handshake = NoiseHandshakeState(
            role: .initiator,
            pattern: .X,
            keychain: keychain,
            localStaticKey: staticIdentityKey,
            remoteStaticKey: remoteKey,
            prologue: Self.prekeyPrologue(for: recipientPrekey.id, recipientStaticKey: recipientStaticKey)
        )
        return try handshake.writeMessage(payload: payload)
    }

    /// Decrypt an envelope sealed to one of our one-time prekeys. When
    /// `shouldConsume` returns true for the sender's authenticated static key,
    /// the prekey is marked consumed (its private key survives a 48h grace
    /// window for spray-and-wait redeliveries, then is deleted for good).
    /// Returns the payload, the sender's authenticated static key (same
    /// contract as `openCourierPayload`), and whether this open actually
    /// retired the prekey — false for a redelivery of already-consumed mail
    /// or when consumption is skipped — so the caller can re-gossip the
    /// shrunken bundle only when it changed.
    func openPrekeyPayload(
        _ envelopeCiphertext: Data,
        prekeyID: UInt32,
        shouldConsume: (Data) -> Bool = { _ in true }
    ) throws -> (payload: Data, senderStaticKey: Data, consumedPrekey: Bool) {
        guard let prekeyPrivate = localPrekeys.privateKey(for: prekeyID) else {
            throw NoiseEncryptionError.unknownPrekey
        }
        let handshake = NoiseHandshakeState(
            role: .responder,
            pattern: .X,
            keychain: keychain,
            localStaticKey: prekeyPrivate,
            prologue: Self.prekeyPrologue(
                for: prekeyID,
                recipientStaticKey: staticIdentityPublicKey.rawRepresentation
            )
        )
        let payload = try handshake.readMessage(envelopeCiphertext)
        guard let senderKey = handshake.getRemoteStaticPublicKey() else {
            throw NoiseError.missingKeys
        }
        let senderStaticKey = senderKey.rawRepresentation
        let consumedPrekey = shouldConsume(senderStaticKey)
            ? localPrekeys.markConsumed(prekeyID)
            : false
        return (payload: payload, senderStaticKey: senderStaticKey, consumedPrekey: consumedPrekey)
    }

    /// Current signed prekey bundle for gossip, minting the initial batch on
    /// first use. Nil only when signing fails.
    func currentPrekeyBundle() -> PrekeyBundle? {
        let (prekeys, generatedAt) = localPrekeys.currentBundlePrekeys()
        guard !prekeys.isEmpty else { return nil }
        let unsigned = PrekeyBundle(
            noiseStaticPublicKey: getStaticPublicKeyData(),
            prekeys: prekeys,
            generatedAt: generatedAt,
            signature: Data(count: PrekeyBundle.signatureLength)
        )
        guard let signature = signData(unsigned.signableBytes()) else { return nil }
        return PrekeyBundle(
            noiseStaticPublicKey: unsigned.noiseStaticPublicKey,
            prekeys: prekeys,
            generatedAt: generatedAt,
            signature: signature
        )
    }

    /// Verify a peer's bundle signature against their Noise-authenticated
    /// Ed25519 signing key.
    func verifyPrekeyBundleSignature(_ bundle: PrekeyBundle, signingPublicKey: Data) -> Bool {
        verifySignature(bundle.signature, for: bundle.signableBytes(), publicKey: signingPublicKey)
    }

    /// Prune dead prekeys and top the batch back up when consumption runs it
    /// low. Returns true when the published bundle changed and should be
    /// re-gossiped.
    @discardableResult
    func replenishPrekeysIfNeeded() -> Bool {
        localPrekeys.replenishIfNeeded()
    }

    /// Refreshes the in-memory `LocalPrekeyStore` cache from Keychain after a
    /// same-identity restore or re-link without disturbing established Noise sessions.
    @discardableResult
    func reloadPrekeysFromKeychain() -> Bool {
        localPrekeys.reloadFromKeychain()
    }

    /// Clear persistent identity (for panic mode)
    func clearPersistentIdentity() {
        // Clear from keychain
        let deletedStatic = keychain.deleteIdentityKey(forKey: "noiseStaticKey")
        let deletedSigning = keychain.deleteIdentityKey(forKey: "ed25519SigningKey")
        SecureLogger.logKeyOperation(.delete, keyType: "identity keys", success: deletedStatic && deletedSigning)
        // One-time prekey privates go with the identity they were bound to.
        localPrekeys.wipe()
        SecureLogger.warning("Panic mode activated - identity cleared", category: .security)
        // Stop rekey timer
        stopRekeyTimer()
    }
    
    /// Sign data with our Ed25519 signing key
    func signData(_ data: Data) -> Data? {
        do {
            let signature = try signingKey.signature(for: data)
            return signature
        } catch {
            SecureLogger.error(error, context: "Failed to sign data")
            return nil
        }
    }
    
    /// Verify signature with a peer's Ed25519 public key
    func verifySignature(_ signature: Data, for data: Data, publicKey: Data) -> Bool {
        do {
            let signingPublicKey = try Curve25519.Signing.PublicKey(rawRepresentation: publicKey)
            return signingPublicKey.isValidSignature(signature, for: data)
        } catch {
            SecureLogger.error(error, context: "Failed to verify signature")
            return false
        }
    }

    // MARK: - Packet Signing/Verification
    
    /// Sign a BitchatPacket using the noise private key
    func signPacket(_ packet: BitchatPacket) -> BitchatPacket? {
        // Create canonical packet bytes for signing
        guard let packetData = packet.toBinaryDataForSigning() else {
            return nil
        }

        // Sign with the noise private key (converted to Ed25519 for signing)
        guard let signature = signData(packetData) else {
            return nil
        }
        
        // Return new packet with signature
        var signedPacket = packet
        signedPacket.signature = signature
        return signedPacket
    }
    
    /// Verify a BitchatPacket signature using the provided public key
    func verifyPacketSignature(_ packet: BitchatPacket, publicKey: Data) -> Bool {
        guard let signature = packet.signature else {
            return false
        }
        
        // Create canonical packet bytes for verification (without signature)
        // For noise public keys, we need to derive the Ed25519 key for verification
        // This assumes the noise key can be used for Ed25519 signing
        return packet.signingPreimagesForVerification().contains {
            verifySignature(signature, for: $0, publicKey: publicKey)
        }
    }

    
    // MARK: - Handshake Management

    private func validatePeerID(_ peerID: PeerID) throws {
        guard peerID.isValid else {
            SecureLogger.warning(.authenticationFailed(peerID: peerID.id))
            throw NoiseSecurityError.invalidPeerID
        }
    }

    /// Admits a handshake this device starts with `peerID`.
    private func authorizeLocalHandshake(with peerID: PeerID) throws {
        guard rateLimiter.allowLocalHandshake(with: peerID) else {
            SecureLogger.warning(.authenticationFailed(peerID: "Rate limited: \(peerID)"))
            throw NoiseSecurityError.rateLimitExceeded
        }
    }

    /// Admits a handshake that a packet arriving at `ingress` starts, or the
    /// ending of one in flight by a packet that did not authenticate. The
    /// sender the packet claims is logged and never charged.
    private func authorizeInboundHandshake(
        via ingress: NoiseHandshakeIngress,
        claimedPeerID: PeerID
    ) throws {
        guard rateLimiter.allowInboundHandshake(via: ingress) else {
            SecureLogger.warning(.authenticationFailed(peerID: "Rate limited: \(claimedPeerID)"))
            throw NoiseSecurityError.rateLimitExceeded
        }
    }

    /// Initiate a Noise handshake with a peer
    func initiateHandshake(with peerID: PeerID) throws -> Data {
        try validatePeerID(peerID)
        let normalizedPeerID = peerID.toShort()
        try authorizeLocalHandshake(with: normalizedPeerID)
        SecureLogger.info(.handshakeStarted(peerID: normalizedPeerID.id))
        return try sessionManager.initiateHandshake(with: normalizedPeerID)
    }

    /// Atomically admits and prepares one initial ordinary handshake. Returns
    /// nil when another discovery callback already created a session.
    ///
    /// Pass `inReactionTo` when an unauthenticated inbound packet is the
    /// reason for the handshake (ciphertext with no session to read it, or a
    /// handshake packet that failed). The attempt is then charged to where
    /// that packet arrived, so such packets cannot spend the budget for
    /// handshakes this device starts on its own.
    func initiateHandshakeIfNeeded(
        with peerID: PeerID,
        retryOnTimeout: Bool = false,
        inReactionTo ingress: NoiseHandshakeIngress? = nil
    ) throws -> NoiseHandshakeInitiation? {
        try validatePeerID(peerID)
        let normalizedPeerID = peerID.toShort()

        guard let initiation = try sessionManager.initiateHandshakeIfAbsent(
            with: normalizedPeerID,
            notifyOnTimeout: retryOnTimeout,
            authorize: { [self] in
                if let ingress {
                    try authorizeInboundHandshake(
                        via: ingress,
                        claimedPeerID: normalizedPeerID
                    )
                } else {
                    try authorizeLocalHandshake(with: normalizedPeerID)
                }
            }
        ) else {
            return nil
        }
        SecureLogger.info(.handshakeStarted(peerID: normalizedPeerID.id))
        return initiation
    }

    /// Atomically prepares an ordinary reconnect for a peer whose cached
    /// transport belongs to an earlier physical link. Failed authorization or
    /// handshake setup preserves the established session.
    func initiateReconnectHandshake(
        with peerID: PeerID,
        retryOnTimeout: Bool = false
    ) throws -> NoiseHandshakeInitiation {
        try validatePeerID(peerID)
        let normalizedPeerID = peerID.toShort()

        return try sessionManager.initiateReconnectHandshake(
            with: normalizedPeerID,
            notifyOnTimeout: retryOnTimeout,
            authorize: { [self] in try authorizeLocalHandshake(with: normalizedPeerID) }
        )
    }

    func prepareHandshakeRecovery(
        _ request: NoiseHandshakeRecoveryRequest
    ) throws -> NoiseHandshakeRecoveryPreparation? {
        let normalizedPeerID = request.peerID.toShort()
        return try sessionManager.prepareHandshakeRecovery(
            request,
            authorizeAttempt: { [rateLimiter] in
                guard rateLimiter.allowRecoveryHandshake(with: normalizedPeerID) else {
                    SecureLogger.warning(.authenticationFailed(peerID: "Rate limited: \(normalizedPeerID)"))
                    throw NoiseSecurityError.rateLimitExceeded
                }
            }
        )
    }

    func cancelHandshakeRecovery(_ request: NoiseHandshakeRecoveryRequest) {
        sessionManager.cancelHandshakeRecovery(request)
    }

    func claimHandshakeInitiation(
        _ initiation: NoiseHandshakeInitiation,
        for peerID: PeerID
    ) -> Data? {
        sessionManager.claimHandshakeInitiation(initiation, for: peerID.toShort())
    }
    
    /// Process an incoming handshake message
    func processHandshakeMessage(
        from peerID: PeerID,
        message: Data,
        ingress: NoiseHandshakeIngress = .unattributed
    ) throws -> Data? {
        try processHandshakeMessageWithResult(
            from: peerID,
            message: message,
            ingress: ingress
        ).response
    }

    /// Process an incoming handshake message and report whether the exact
    /// session that consumed it completed authenticated establishment.
    ///
    /// `ingress` says where the transport received the packet. A packet that
    /// makes this device answer as a responder, or plan a handshake of its
    /// own, is charged there. So is a packet that does not authenticate when
    /// it ends a handshake already in flight or starts a retry. When
    /// `ingress` has no budget left it can do neither: the handshake is put
    /// back as the packet found it and keeps waiting. A packet that is
    /// ignored, or that completes a handshake in flight, is not charged at
    /// all: a count on it would be a budget that the next forged packet
    /// could use up before the genuine one arrives.
    func processHandshakeMessageWithResult(
        from peerID: PeerID,
        message: Data,
        ingress: NoiseHandshakeIngress = .unattributed
    ) throws -> NoiseHandshakeProcessingResult {
        try validatePeerID(peerID)
        
        guard NoiseSecurityValidator.validateHandshakeMessageSize(message) else {
            SecureLogger.warning(.handshakeFailed(peerID: peerID.id, error: "Message too large"))
            throw NoiseSecurityError.messageTooLarge
        }
        
        return try sessionManager.handleIncomingHandshakeWithResult(
            from: peerID,
            message: message,
            authorizeResponder: { [self] in
                try authorizeInboundHandshake(
                    via: ingress,
                    claimedPeerID: peerID.toShort()
                )
            },
            authorizeEndingHandshakeInFlight: { [self] in
                try authorizeInboundHandshake(
                    via: ingress,
                    claimedPeerID: peerID.toShort()
                )
            }
        )
    }
    
    /// Check if we have an established session with a peer
    func hasEstablishedSession(with peerID: PeerID) -> Bool {
        return sessionManager.getSession(for: peerID.toShort())?.isEstablished() ?? false
    }
    
    /// Check if we have a session (established or handshaking) with a peer
    func hasSession(with peerID: PeerID) -> Bool {
        return sessionManager.getSession(for: peerID.toShort()) != nil
    }

    /// True while an inbound ordinary XX responder is waiting for message 3.
    /// A small amount of immediately-following ciphertext may arrive first
    /// over BLE and must be retried only after responder promotion.
    func isAwaitingResponderHandshakeCompletion(with peerID: PeerID) -> Bool {
        sessionManager.isAwaitingResponderHandshakeCompletion(for: peerID.toShort())
    }
    
    // MARK: - Encryption/Decryption
    
    /// Encrypt data for a specific peer
    func encrypt(_ data: Data, for peerID: PeerID) throws -> Data {
        let normalizedPeerID = peerID.toShort()
        // Validate message size
        guard NoiseSecurityValidator.validateMessageSize(data) else {
            throw NoiseSecurityError.messageTooLarge
        }
        
        // Check rate limit
        guard rateLimiter.allowMessage(from: normalizedPeerID) else {
            throw NoiseSecurityError.rateLimitExceeded
        }
        
        // Check if we have an established session
        guard hasEstablishedSession(with: normalizedPeerID) else {
            // Signal that handshake is needed
            onHandshakeRequired?(normalizedPeerID)
            throw NoiseEncryptionError.handshakeRequired
        }
        
        return try sessionManager.encrypt(data, for: normalizedPeerID)
    }

    /// Encrypts a finalized private-media packet. Ordinary Noise application
    /// messages retain the 64 KiB ceiling; this purpose-specific path permits
    /// the bounded `BitchatFilePacket` envelope and refuses every other typed
    /// payload so the larger allocation budget cannot become a generic bypass.
    func encryptPrivateFilePayload(
        _ data: Data,
        for peerID: PeerID,
        sessionGeneration: UUID? = nil
    ) throws -> Data {
        let normalizedPeerID = peerID.toShort()
        guard NoisePayloadType.isPrivateFile(rawValue: data.first),
              NoiseSecurityValidator.validatePrivateFileMessageSize(data) else {
            throw NoiseSecurityError.messageTooLarge
        }

        guard rateLimiter.allowMessage(from: normalizedPeerID) else {
            throw NoiseSecurityError.rateLimitExceeded
        }

        guard hasEstablishedSession(with: normalizedPeerID) else {
            onHandshakeRequired?(normalizedPeerID)
            throw NoiseEncryptionError.handshakeRequired
        }

        // `maxPrivateFilePlaintextSize` already subtracts the cipher's fixed
        // nonce/tag overhead, so the result is bounded without a second copy.
        if let sessionGeneration {
            return try sessionManager.encrypt(
                data,
                for: normalizedPeerID,
                expectedSessionGeneration: sessionGeneration
            )
        }
        return try sessionManager.encrypt(data, for: normalizedPeerID)
    }

    /// Decrypt data from a specific peer
    func decrypt(_ data: Data, from peerID: PeerID) throws -> Data {
        try decryptWithSessionGeneration(data, from: peerID).plaintext
    }

    func decryptWithSessionGeneration(
        _ data: Data,
        from peerID: PeerID,
        establishedGenerationIsReady: (UUID) -> Bool = { _ in true }
    ) throws -> (plaintext: Data, sessionGeneration: UUID) {
        let normalizedPeerID = peerID.toShort()
        // Standard transport ciphertext has 20 bytes of nonce/tag overhead.
        // A larger ciphertext is admitted only up to the framed-file ceiling;
        // after authenticated decryption it must prove it is `.privateFile`.
        let isStandardCiphertext = NoiseSecurityValidator.validateCiphertextSize(data)
        let isAdmittedCiphertext = isStandardCiphertext
            || NoiseSecurityValidator.validatePrivateFileCiphertextSize(data)

        // A quarantined transport is deliberately unavailable for outbound
        // state, but remains receive-only until the responder proves identity
        // or the bounded rollback restores it.
        guard sessionManager.hasReceiveSession(for: normalizedPeerID) else {
            throw NoiseEncryptionError.sessionNotEstablished
        }
        
        let result = try sessionManager.decryptWithSessionGeneration(
            data,
            from: normalizedPeerID,
            establishedGenerationIsReady:
                establishedGenerationIsReady,
            authorizeDecrypt: { [rateLimiter] in
                guard isAdmittedCiphertext else {
                    throw NoiseSecurityError.messageTooLarge
                }
                guard rateLimiter.allowMessage(from: normalizedPeerID) else {
                    throw NoiseSecurityError.rateLimitExceeded
                }
            }
        )
        if !isStandardCiphertext {
            guard NoisePayloadType.isPrivateFile(rawValue: result.plaintext.first),
                  NoiseSecurityValidator.validatePrivateFileMessageSize(result.plaintext) else {
                throw NoiseSecurityError.messageTooLarge
            }
        }
        return result
    }
    
    // MARK: - Peer Management
    
    /// Get fingerprint for a peer
    func getPeerFingerprint(_ peerID: PeerID) -> String? {
        let normalizedPeerID = peerID.toShort()
        return serviceQueue.sync {
            return peerFingerprints[normalizedPeerID]
        }
    }

    func sessionGeneration(for peerID: PeerID) -> UUID? {
        sessionManager.sessionGeneration(for: peerID.toShort())
    }

    /// Runs `body` while holding a read lease on the exact session generation.
    /// Session insertion, replacement, and removal use the same manager
    /// barrier, so they cannot interleave with an authenticated-state commit.
    func withCurrentSessionGeneration<Result>(
        for peerID: PeerID,
        expected: UUID,
        _ body: () -> Result
    ) -> Result? {
        sessionManager.withCurrentSessionGeneration(
            for: peerID.toShort(),
            expected: expected,
            body
        )
    }

    func clearEphemeralStateForPanic() {
        sessionManager.removeAllSessions()
        serviceQueue.sync(flags: .barrier) {
            peerFingerprints.removeAll()
        }
        rateLimiter.resetAll()
    }

    /// Clear session for a specific peer (e.g., on decryption failure to allow re-handshake)
    func clearSession(for peerID: PeerID) {
        let normalizedPeerID = peerID.toShort()
        sessionManager.removeSession(for: normalizedPeerID)
        serviceQueue.sync(flags: .barrier) {
            _ = peerFingerprints.removeValue(forKey: normalizedPeerID)
        }
        SecureLogger.debug("🔓 Cleared Noise session for \(normalizedPeerID)", category: .session)
    }
    
    // MARK: - Private Helpers
    
    private func handleSessionEstablished(
        peerID: PeerID,
        remoteStaticKey: Curve25519.KeyAgreement.PublicKey,
        sessionGeneration: UUID
    ) {
        let normalizedPeerID = peerID.toShort()
        // Calculate fingerprint
        let fingerprint = remoteStaticKey.rawRepresentation.sha256Fingerprint()
        
        // Registering handlers is synchronous, and this barrier snapshots them
        // with the fingerprint update. Invoke the snapshot outside the queue:
        // parallel Swift Testing workers must not block behind queued callback
        // registration or allow a handler to re-enter serviceQueue.
        let handlers: (
            generationAware: [(PeerID, String, UUID) -> Void],
            legacy: [(PeerID, String) -> Void]
        ) = serviceQueue.sync(flags: .barrier) {
            peerFingerprints[normalizedPeerID] = fingerprint
            return (onPeerAuthenticatedWithGenerationHandlers, onPeerAuthenticatedHandlers)
        }
        
        // Log security event
        SecureLogger.info(.handshakeCompleted(peerID: normalizedPeerID.id))
        
        // Notify all handlers about authentication.
        handlers.generationAware.forEach { handler in
            handler(normalizedPeerID, fingerprint, sessionGeneration)
        }
        handlers.legacy.forEach { handler in
            handler(normalizedPeerID, fingerprint)
        }
    }
        
    // MARK: - Session Maintenance
    
    private func startRekeyTimer() {
        serviceQueue.sync(flags: .barrier) {
            rekeyTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: rekeyTimerQueue)
            let leeway = DispatchTimeInterval.milliseconds(Int(min(15.0, rekeyCheckInterval * 0.25) * 1000))
            timer.schedule(deadline: .now() + rekeyCheckInterval, repeating: rekeyCheckInterval, leeway: leeway)
            timer.setEventHandler { [weak self] in
                self?.checkSessionsForRekey()
            }
            rekeyTimer = timer
            timer.resume()
        }
    }
    
    private func stopRekeyTimer() {
        serviceQueue.sync(flags: .barrier) {
            rekeyTimer?.cancel()
            rekeyTimer = nil
        }
    }
    
    private func checkSessionsForRekey() {
        let sessionsNeedingRekey = sessionManager.getSessionsNeedingRekey()
        
        for (peerID, needsRekey) in sessionsNeedingRekey where needsRekey {
            do {
                try initiateAutomaticRekey(for: peerID)
            } catch {
                SecureLogger.error(error, context: "Failed to initiate rekey for peer: \(peerID)", category: .session)
            }
        }
    }

    private func initiateAutomaticRekey(for peerID: PeerID) throws {
        let initiation = try sessionManager.initiateRekey(for: peerID)
        SecureLogger.debug("Key rotation initiated for peer: \(peerID)", category: .security)
        onRekeyHandshakeReady?(peerID, initiation)
        onHandshakeRequired?(peerID)
    }

    #if DEBUG
    func _test_initiateAutomaticRekey(for peerID: PeerID) throws {
        try initiateAutomaticRekey(for: peerID)
    }

    func _test_fireSuppressedInitiationRecovery(for peerID: PeerID) {
        sessionManager._test_fireSuppressedInitiationRecovery(for: peerID)
    }

    func _test_fireOrdinaryInitiatorTimeout(for peerID: PeerID) -> Bool {
        sessionManager._test_fireOrdinaryInitiatorTimeout(for: peerID)
    }

    func _test_fireOrdinaryResponderTimeout(for peerID: PeerID) -> Bool {
        sessionManager._test_fireOrdinaryResponderTimeout(for: peerID)
    }

    func _test_ordinaryResponderDeadline(for peerID: PeerID) -> DispatchTime? {
        sessionManager._test_ordinaryResponderDeadline(for: peerID)
    }

    func _test_hasPendingHandshakeRecovery(for peerID: PeerID) -> Bool {
        sessionManager._test_hasPendingHandshakeRecovery(for: peerID)
    }

    func _test_fireDelayedHandshakeRecovery(for peerID: PeerID) -> Bool {
        sessionManager._test_fireDelayedHandshakeRecovery(for: peerID)
    }
    #endif
    
    deinit {
        stopRekeyTimer()
    }
}

// MARK: - Errors

enum NoiseEncryptionError: Error {
    case handshakeRequired
    case sessionNotEstablished
    /// Manager keys are established or restored, but BLE has not installed
    /// generation-bound transport state. No receive nonce was consumed.
    case transportGenerationNotReady
    /// Envelope references a prekey ID we don't hold (never ours, already
    /// deleted after its grace window, or wiped in a panic).
    case unknownPrekey
}
