import BitNostrCore
import BitLogger
import BitSecp256k1
import Foundation
import CryptoKit
import Security
import Synchronization

// Note: This file depends on Data extension from BinaryEncodingUtils.swift
// Make sure BinaryEncodingUtils.swift is included in the target

/// Nostr private-envelope protocol transported over Nostr relays.
///
/// Supports both:
/// - **BitChat legacy `v2:` envelopes** (XChaCha20-Poly1305) for 100% backward
///   compatibility with deployed BitChat iOS/Android clients.
/// - **Standard NIP-17 / NIP-44 v2 / NIP-59 envelopes** (secp256k1 x-only ECDH,
///   HKDF-SHA256, padded RFC 8439 ChaCha20 + HMAC-SHA256) for interoperability
///   with standard Nostr clients (Damus, Amethyst, Primal, 0xchat, etc.) and
///   multi-device NIP-17 self-copies.
struct NostrProtocol {

    /// Detected or selected cryptographic framing for a kind-1059/kind-13 envelope.
    enum EnvelopeFormat: String, Codable, Equatable, Sendable {
        case legacyV2
        case nip44v2
    }

    /// Detailed result from decrypting an inbound kind-1059 private message.
    struct DecryptedPrivateMessage: Equatable, Sendable {
        let content: String
        let senderPubkey: String
        let timestamp: Int
        let format: EnvelopeFormat
        let rumorID: String
        let rumorTags: [[String]]

        /// For NIP-17 multi-device self-copies (`senderPubkey == localPubkey`),
        /// returns the first `p` tag that points to a remote peer pubkey.
        func firstPeerRecipientPubkey(excluding localPubkey: String) -> String? {
            let normalizedLocal = localPubkey.lowercased()
            for tag in rumorTags where tag.count >= 2 && tag[0] == "p" {
                let candidate = tag[1].lowercased()
                if candidate.count == 64 && candidate != normalizedLocal {
                    return candidate
                }
            }
            return nil
        }

        /// Original BitChat message ID carried on linked-device NIP-17 self-copies
        /// so the originating device deduplicates against its local outgoing echo.
        var originalMessageID: String? {
            for tag in rumorTags where tag.count >= 2 && tag[0] == "bitchat-mid" {
                let candidate = tag[1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty && candidate.count <= 128 {
                    return candidate
                }
            }
            return nil
        }

        /// Remote peer wire mode carried on BitChat linked-device NIP-17 self-copies
        /// so receiving devices preserve whether the peer uses legacy BitChat
        /// envelopes or standard NIP-17 plaintext.
        var selfCopyPeerWireMode: NostrPeerWireMode? {
            for tag in rumorTags where tag.count >= 2 && tag[0] == "bitchat-wire" {
                if let mode = NostrPeerWireMode(rawValue: tag[1]) {
                    return mode
                }
            }
            return nil
        }
    }

    /// Nostr event kinds
    enum EventKind: Int {
        case metadata = 0 // NIP-01 user profile metadata
        case textNote = 1
        case dm = 14 // NIP-17 unsigned inner message (rumor)
        case seal = 13 // NIP-59 sender-signed seal
        case giftWrap = 1059 // NIP-59 public outer envelope (one-time key)
        case dmRelayList = 10050 // NIP-17 user's preferred DM relay list
        case ephemeralEvent = 20000
        case geohashPresence = 20001
        case deletion = 5 // NIP-09 event deletion request
        case reaction = 7 // NIP-25 reaction
        /// NIP-42 relay authentication. Sent only to the challenging relay
        /// via the `AUTH` frame, never published as an event.
        case relayAuth = 22242
        case blossomAuth = 24242 // BUD-01/02 Blossom upload authorization
        case httpAuth = 27235 // NIP-98 HTTP authentication
        /// Sealed courier envelope parked on relays under its rotating
        /// recipient tag (`#x`). Regular (stored) kind so it survives until
        /// its NIP-40 expiration — the whole point is store-and-forward.
        case courierDrop = 1401
    }

    /// Bound work before Base64-decoding either encrypted layer of an inbound
    /// private envelope, and before parsing each decrypted nested JSON layer.
    /// NIP-44 v2 maximum valid base64 ciphertext length is 87,472 bytes (65,535B plaintext).
    static let maximumPrivateEnvelopeCiphertextBytes = 87_472

    /// Create a BitChat private envelope for relay transport (outer kind 1059).
    static func createPrivateMessage(
        content: String,
        recipientPubkey: String,
        senderIdentity: NostrIdentity,
        peerWireMode: NostrPeerWireMode? = nil,
        rumorCreatedAt: Date = Date(),
        sharedKeyCacheGeneration: UInt64? = nil
    ) throws -> NostrEvent {
        if peerWireMode == .bitchatNIP44v2 {
            return try createNIP17PrivateMessage(
                content: content,
                recipientPubkey: recipientPubkey,
                senderIdentity: senderIdentity,
                rumorCreatedAt: rumorCreatedAt,
                sharedKeyCacheGeneration: sharedKeyCacheGeneration
            )
        }
        return try createPrivateMessage(
            content: content,
            recipientPubkey: recipientPubkey,
            senderIdentity: senderIdentity,
            messageTags: [],
            rumorCreatedAt: rumorCreatedAt,
            sharedKeyCacheGeneration: sharedKeyCacheGeneration
        )
    }

    private static func createPrivateMessage(
        content: String,
        recipientPubkey: String,
        senderIdentity: NostrIdentity,
        messageTags: [[String]],
        rumorCreatedAt: Date = Date(),
        sharedKeyCacheGeneration: UInt64? = nil
    ) throws -> NostrEvent {
        let expectedCacheGeneration = sharedKeyCacheGeneration ?? sharedKeyCache.currentGeneration()
        // 1. Create the rumor (unsigned inner event)
        let rumor = NostrEvent(
            pubkey: senderIdentity.publicKeyHex,
            createdAt: rumorCreatedAt,
            kind: .dm,
            tags: messageTags,
            content: content
        )

        // 2. Seal the rumor (encrypt to recipient) and sign it with the SENDER'S
        //    real identity key so the recipient can authenticate who sent the
        //    message; signing with a throwaway key leaves DMs
        //    forgeable/impersonatable.
        let senderKey = try senderIdentity.schnorrSigningKey()
        let sealedEvent = try createSeal(
            rumor: rumor,
            recipientPubkey: recipientPubkey,
            senderKey: senderKey,
            expectedCacheGeneration: expectedCacheGeneration
        )

        // 3. Wrap the sealed event with a throwaway ephemeral key (the wrap
        //    layer hides the sender's identity from relays; createGiftWrap mints
        //    its own ephemeral key internally).
        let giftWrap = try createGiftWrap(
            seal: sealedEvent,
            recipientPubkey: recipientPubkey
        )

        return giftWrap
    }

    /// Create a standard NIP-17 / NIP-44 v2 / NIP-59 private DM (interoperable
    /// with Damus, Amethyst, Primal, 0xchat, and other Nostr clients).
    static func createNIP17PrivateMessage(
        content: String,
        recipientPubkey: String,
        senderIdentity: NostrIdentity,
        extraRumorTags: [[String]] = [],
        wrapRecipientPubkey: String? = nil,
        rumorCreatedAt: Date = Date(),
        sharedKeyCacheGeneration: UInt64? = nil
    ) throws -> NostrEvent {
        let expectedCacheGeneration = sharedKeyCacheGeneration ?? sharedKeyCache.currentGeneration()
        let normalizedRecipient = recipientPubkey.lowercased()
        let normalizedWrapTarget = (wrapRecipientPubkey ?? recipientPubkey).lowercased()
        guard Data(hexString: normalizedRecipient)?.count == 32,
              Data(hexString: normalizedWrapTarget)?.count == 32 else {
            throw NostrError.invalidPublicKey
        }

        var rumorTags: [[String]] = [["p", normalizedRecipient]]
        rumorTags.append(contentsOf: extraRumorTags)

        let rumor = try NostrEvent(
            pubkey: senderIdentity.publicKeyHex,
            createdAt: rumorCreatedAt,
            kind: .dm,
            tags: rumorTags,
            content: content
        ).withComputedEventId()

        let senderKey = try senderIdentity.schnorrSigningKey()
        let seal = try createNIP44Seal(
            rumor: rumor,
            recipientPubkey: normalizedWrapTarget,
            senderKey: senderKey,
            expectedCacheGeneration: expectedCacheGeneration
        )
        return try createNIP44GiftWrap(
            seal: seal,
            recipientPubkey: normalizedWrapTarget
        )
    }

    /// Create a NIP-17 self-copy addressed to the sender's own pubkey so linked
    /// devices (Mac ↔ iPhone) sharing the same Nostr identity stay in sync.
    static func createNIP17SelfCopy(
        content: String,
        peerRecipientPubkey: String,
        senderIdentity: NostrIdentity,
        originalMessageID: String? = nil,
        peerWireMode: NostrPeerWireMode? = nil,
        rumorCreatedAt: Date = Date(),
        sharedKeyCacheGeneration: UInt64? = nil
    ) throws -> NostrEvent {
        var extraTags: [[String]] = []
        if let originalMessageID, !originalMessageID.isEmpty {
            extraTags.append(["bitchat-mid", originalMessageID])
        }
        if let peerWireMode {
            extraTags.append(["bitchat-wire", peerWireMode.rawValue])
        }
        return try createNIP17PrivateMessage(
            content: content,
            recipientPubkey: peerRecipientPubkey,
            senderIdentity: senderIdentity,
            extraRumorTags: extraTags,
            wrapRecipientPubkey: senderIdentity.publicKeyHex,
            rumorCreatedAt: rumorCreatedAt,
            sharedKeyCacheGeneration: sharedKeyCacheGeneration
        )
    }

    /// Create a signed NIP-17 kind-10050 DM relay list event.
    static func createDMRelayListEvent(
        relayURLs: [String],
        senderIdentity: NostrIdentity
    ) throws -> NostrEvent {
        let tags = relayURLs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.hasPrefix("wss://") }
            .prefix(8)
            .map { ["relay", $0] }
        let event = NostrEvent(
            pubkey: senderIdentity.publicKeyHex,
            createdAt: Date(),
            kind: .dmRelayList,
            tags: tags,
            content: ""
        )
        return try event.sign(with: senderIdentity.schnorrSigningKey())
    }

    /// Parses valid `wss://` relay URLs from a verified NIP-17 kind-10050 event.
    static func parseDMRelayList(from event: NostrEvent) -> [String] {
        guard event.kind == EventKind.dmRelayList.rawValue,
              event.isValidSignature() else {
            return []
        }
        var seen = Set<String>()
        var result: [String] = []
        for tag in event.tags where tag.count >= 2 && tag[0] == "relay" {
            guard let url = NostrRelayURL.normalized(tag[1]),
                  url.hasPrefix("wss://"),
                  !seen.contains(url) else { continue }
            seen.insert(url)
            result.append(url)
            if result.count >= 8 { break }
        }
        return result
    }

    /// Decrypt a received private envelope (supports both legacy BitChat `v2:`
    /// and standard NIP-17 / NIP-44 v2 envelopes).
    /// Returns the content, sender pubkey, and the actual message timestamp.
    static func decryptPrivateMessage(
        giftWrap: NostrEvent,
        recipientIdentity: NostrIdentity,
        outerSignatureAlreadyVerified: Bool = false
    ) throws -> (content: String, senderPubkey: String, timestamp: Int) {
        let detailed = try decryptPrivateMessageDetailed(
            giftWrap: giftWrap,
            recipientIdentity: recipientIdentity,
            outerSignatureAlreadyVerified: outerSignatureAlreadyVerified
        )
        return (
            content: detailed.content,
            senderPubkey: detailed.senderPubkey,
            timestamp: detailed.timestamp
        )
    }

    /// Decrypt a received private envelope and return full NIP-17 metadata
    /// (format, rumor ID, and rumor tags) alongside the authenticated sender.
    static func decryptPrivateMessageDetailed(
        giftWrap: NostrEvent,
        recipientIdentity: NostrIdentity,
        outerSignatureAlreadyVerified: Bool = false,
        sharedKeyCacheGeneration: UInt64? = nil
    ) throws -> DecryptedPrivateMessage {
        let expectedCacheGeneration = sharedKeyCacheGeneration ?? sharedKeyCache.currentGeneration()

        // 0. Validate the untrusted outer envelope before any decryption work.
        guard giftWrap.content.utf8.count <= maximumPrivateEnvelopeCiphertextBytes else {
            SecureLogger.error("❌ Rejecting DM: oversized outer envelope ciphertext", category: .nostr)
            throw NostrError.invalidCiphertext
        }
        let outerFormat: EnvelopeFormat = giftWrap.content.hasPrefix("v2:") ? .legacyV2 : .nip44v2
        guard giftWrap.kind == EventKind.giftWrap.rawValue,
              isGiftWrapAddressed(giftWrap, to: recipientIdentity.publicKeyHex),
              (outerSignatureAlreadyVerified || giftWrap.isValidSignature()) else {
            SecureLogger.error("❌ Rejecting DM: malformed or misbound outer envelope", category: .nostr)
            throw NostrError.invalidEvent
        }

        // 1. Unwrap the gift wrap (pass raw privateKey directly — never call
        //    schnorrSigningKey() which runs an unused secp256k1_keypair_create)
        let seal: NostrEvent
        do {
            seal = try unwrapGiftWrap(
                giftWrap: giftWrap,
                recipientPrivateKey: recipientIdentity.privateKey,
                recipientPubkeyHex: recipientIdentity.publicKeyHex,
                format: outerFormat
            )
        } catch {
            SecureLogger.error("❌ Failed to unwrap gift wrap: \(error)", category: .nostr)
            throw error
        }

        // 2. Authenticate the seal. The seal MUST be signed by the sender's real
        //    identity key and carry no tags (NIP-59).
        guard seal.kind == EventKind.seal.rawValue,
              seal.tags.isEmpty,
              seal.isValidSignature() else {
            SecureLogger.error("❌ Rejecting DM: seal is malformed or its signature is missing/invalid", category: .nostr)
            throw NostrError.invalidEvent
        }

        // 3. Open the seal (require consistent format with outer wrap to prevent downgrade/confusion)
        let innerFormat: EnvelopeFormat = seal.content.hasPrefix("v2:") ? .legacyV2 : .nip44v2
        guard innerFormat == outerFormat else {
            throw NostrError.invalidCiphertext
        }
        let rumor: NostrEvent
        do {
            rumor = try openSeal(
                seal: seal,
                recipientPrivateKey: recipientIdentity.privateKey,
                recipientPubkeyHex: recipientIdentity.publicKeyHex,
                format: innerFormat,
                expectedCacheGeneration: expectedCacheGeneration
            )
        } catch {
            SecureLogger.error("❌ Failed to open seal: \(error)", category: .nostr)
            throw error
        }

        // 4. Validate the unsigned inner rumor and bind sender to seal signer.
        let validInnerTags: Bool
        switch innerFormat {
        case .legacyV2:
            validInnerTags = validLegacyInnerMessageTags(rumor.tags, recipientPubkey: recipientIdentity.publicKeyHex)
        case .nip44v2:
            validInnerTags = validNIP17InnerMessageTags(
                rumor.tags,
                recipientPubkey: recipientIdentity.publicKeyHex,
                senderPubkey: seal.pubkey
            )
        }
        guard rumor.kind == EventKind.dm.rawValue,
              validInnerTags,
              rumor.sig == nil,
              seal.pubkey == rumor.pubkey else {
            SecureLogger.error("❌ Rejecting DM: rumor is malformed or does not match seal signer", category: .nostr)
            throw NostrError.invalidEvent
        }

        return DecryptedPrivateMessage(
            content: rumor.content,
            senderPubkey: seal.pubkey,
            timestamp: rumor.created_at,
            format: innerFormat,
            rumorID: rumor.id,
            rumorTags: rumor.tags
        )
    }

    /// Released iOS envelopes use no inner tags, while current Android
    /// envelopes place exactly the authenticated recipient's `p` tag on the
    /// unsigned inner event. Keep strict checks for legacy `v2:` envelopes.
    private static func validLegacyInnerMessageTags(
        _ tags: [[String]],
        recipientPubkey: String
    ) -> Bool {
        tags.isEmpty || tags == [["p", recipientPubkey]]
    }

    /// Whether the outer tags of `giftWrap` address `recipientPubkey` and no
    /// other key. Inbound handling checks this before it records the event
    /// as processed, so a wrap that names another of our identities (or two
    /// of them) never uses up the event for the identity it does address.
    static func isGiftWrapAddressed(_ giftWrap: NostrEvent, to recipientPubkey: String) -> Bool {
        if giftWrap.content.hasPrefix("v2:") {
            return giftWrap.tags == [["p", recipientPubkey]]
        }
        return validNIP59OuterTags(giftWrap.tags, recipientPubkey: recipientPubkey)
    }

    /// Standard NIP-59 outer gift-wrap tags must address `recipientPubkey` via a
    /// `p` tag (allowing an optional relay hint 3rd element) and must not
    /// address any different recipient pubkey.
    private static func validNIP59OuterTags(
        _ tags: [[String]],
        recipientPubkey: String
    ) -> Bool {
        let normalizedRecipient = recipientPubkey.lowercased()
        let pTags = tags.filter { $0.first == "p" }
        guard !pTags.isEmpty else { return false }
        return pTags.allSatisfy { tag in
            tag.count >= 2 && tag[1].lowercased() == normalizedRecipient
        }
    }

    /// Standard NIP-17 kind-14 rumor tags: allows recipient `p` tag (with optional
    /// relay hint), multi-device self-copy `p` tag when `senderPubkey == recipientPubkey`,
    /// and standard NIP-17 metadata tags (`e`, `q`, `subject`, `reply`).
    private static func validNIP17InnerMessageTags(
        _ tags: [[String]],
        recipientPubkey: String,
        senderPubkey: String
    ) -> Bool {
        let normalizedRecipient = recipientPubkey.lowercased()
        let normalizedSender = senderPubkey.lowercased()
        if tags.isEmpty { return true }
        let pTags = tags.filter { $0.first == "p" }
        guard !pTags.isEmpty else { return false }
        let addressesRecipient = pTags.contains { tag in
            tag.count >= 2 && tag[1].lowercased() == normalizedRecipient
        }
        let isSelfCopy = normalizedSender == normalizedRecipient && pTags.contains { tag in
            tag.count >= 2 && tag[1].count == 64
        }
        return addressesRecipient || isSelfCopy
    }

    #if DEBUG
    static func createPrivateMessageWithInvalidSealSignatureForTesting(
        content: String,
        recipientPubkey: String,
        senderIdentity: NostrIdentity
    ) throws -> NostrEvent {
        let rumor = NostrEvent(
            pubkey: senderIdentity.publicKeyHex,
            createdAt: Date(),
            kind: .dm,
            tags: [],
            content: content
        )
        var seal = try createSeal(
            rumor: rumor,
            recipientPubkey: recipientPubkey,
            senderKey: senderIdentity.schnorrSigningKey()
        )
        seal.sig = String(repeating: "0", count: 128)
        return try createGiftWrap(seal: seal, recipientPubkey: recipientPubkey)
    }

    static func createPrivateMessageWithMismatchedSealRumorPubkeyForTesting(
        content: String,
        recipientPubkey: String,
        rumorIdentity: NostrIdentity,
        sealSignerIdentity: NostrIdentity
    ) throws -> NostrEvent {
        let rumor = NostrEvent(
            pubkey: rumorIdentity.publicKeyHex,
            createdAt: Date(),
            kind: .dm,
            tags: [],
            content: content
        )
        let seal = try createSeal(
            rumor: rumor,
            recipientPubkey: recipientPubkey,
            senderKey: sealSignerIdentity.schnorrSigningKey()
        )
        return try createGiftWrap(seal: seal, recipientPubkey: recipientPubkey)
    }

    /// Reproduces historical wire shapes (current Android places exactly one
    /// recipient `p` tag on the unsigned inner event) without making the
    /// production encoder depend on that quirk.
    static func createPrivateMessageWithInnerTagsForTesting(
        content: String,
        recipientPubkey: String,
        senderIdentity: NostrIdentity,
        innerMessageTags: [[String]]
    ) throws -> NostrEvent {
        try createPrivateMessage(
            content: content,
            recipientPubkey: recipientPubkey,
            senderIdentity: senderIdentity,
            messageTags: innerMessageTags
        )
    }
    #endif

    /// Create a geohash-scoped ephemeral public message (kind 20000).
    static func createEphemeralGeohashEvent(
        content: String,
        geohash: String,
        senderIdentity: NostrIdentity,
        nickname: String? = nil,
        teleported: Bool = false
    ) throws -> NostrEvent {
        let event = NostrEvent(
            pubkey: senderIdentity.publicKeyHex,
            createdAt: Date(),
            kind: .ephemeralEvent,
            tags: ephemeralGeohashTags(geohash: geohash, nickname: nickname, teleported: teleported),
            content: content
        )
        let schnorrKey = try senderIdentity.schnorrSigningKey()
        return try event.sign(with: schnorrKey)
    }

    /// Tags for a kind-20000 geohash message.
    private static func ephemeralGeohashTags(
        geohash: String,
        nickname: String?,
        teleported: Bool
    ) -> [[String]] {
        var tags = [["g", geohash]]
        if let nickname = nickname?.trimmedOrNilIfEmpty {
            tags.append(["n", nickname])
        }
        if teleported {
            tags.append(["t", "teleport"])
        }
        return tags
    }

    /// Create a geohash presence heartbeat (kind 20001)
    /// Must contain empty content and NO nickname tag
    static func createGeohashPresenceEvent(
        geohash: String,
        senderIdentity: NostrIdentity
    ) throws -> NostrEvent {
        let tags = [["g", geohash]]
        let event = NostrEvent(
            pubkey: senderIdentity.publicKeyHex,
            createdAt: Date(),
            kind: .geohashPresence,
            tags: tags,
            content: ""
        )
        let schnorrKey = try senderIdentity.schnorrSigningKey()
        return try event.sign(with: schnorrKey)
    }

    /// Create a NIP-42 relay authentication proof (kind 22242): empty
    /// content, the current Unix timestamp, and `relay` and `challenge` tags
    /// bound to the connection the challenge came from. Proofs authenticate
    /// only `#p` inbox subscriptions with the inbox's own identity and are
    /// sent as `["AUTH", <event>]` only to the challenging relay, never
    /// published as an `EVENT`.
    static func createRelayAuthentication(
        relayURL: String,
        challenge: String,
        identity: NostrIdentity,
        createdAt: Date = Date()
    ) throws -> NostrEvent {
        let event = NostrEvent(
            pubkey: identity.publicKeyHex,
            createdAt: createdAt,
            kind: .relayAuth,
            tags: [["relay", relayURL], ["challenge", challenge]],
            content: ""
        )
        let schnorrKey = try identity.schnorrSigningKey()
        return try event.sign(with: schnorrKey)
    }

    // MARK: - Private Methods
    
    private static func createSeal(
        rumor: NostrEvent,
        recipientPubkey: String,
        senderKey: BitSecp256k1.SchnorrPrivateKey,
        expectedCacheGeneration: UInt64? = nil
    ) throws -> NostrEvent {
        
        let rumorJSON = try rumor.jsonString()
        let encrypted = try encrypt(
            plaintext: rumorJSON,
            recipientPubkey: recipientPubkey,
            senderKey: senderKey,
            cacheKey: true,
            expectedCacheGeneration: expectedCacheGeneration
        )
        
        let seal = NostrEvent(
            pubkey: senderKey.xonlyPublicKey.hexEncodedString(),
            createdAt: randomizedTimestamp(),
            kind: .seal,
            tags: [],
            content: encrypted
        )
        
        // Sign the seal with the sender's Schnorr private key
        return try seal.sign(with: senderKey)
    }
    
    private static func createGiftWrap(
        seal: NostrEvent,
        recipientPubkey: String
    ) throws -> NostrEvent {

        let sealJSON = try seal.jsonString()
        
        // Create new ephemeral key for gift wrap
        let wrapKey = try BitSecp256k1.SchnorrPrivateKey()
        // Creating gift wrap with ephemeral key
        
        // Encrypt the seal with the new ephemeral key (not the seal's key)
        let encrypted = try encrypt(
            plaintext: sealJSON,
            recipientPubkey: recipientPubkey,
            senderKey: wrapKey,  // Use the gift wrap ephemeral key
            cacheKey: false
        )
        
        let giftWrap = NostrEvent(
            pubkey: wrapKey.xonlyPublicKey.hexEncodedString(),
            createdAt: randomizedTimestamp(),
            kind: .giftWrap,
            tags: [["p", recipientPubkey]], // Tag recipient
            content: encrypted
        )
        
        // Sign the gift wrap with the wrap Schnorr private key
        return try giftWrap.sign(with: wrapKey)
    }
    
    private static func createNIP44Seal(
        rumor: NostrEvent,
        recipientPubkey: String,
        senderKey: BitSecp256k1.SchnorrPrivateKey,
        expectedCacheGeneration: UInt64? = nil
    ) throws -> NostrEvent {
        let rumorJSON = try rumor.jsonString()
        let encrypted = try encryptNIP44(
            plaintext: rumorJSON,
            recipientPubkey: recipientPubkey,
            senderKey: senderKey,
            cacheKey: true,
            expectedCacheGeneration: expectedCacheGeneration
        )
        let seal = NostrEvent(
            pubkey: senderKey.xonlyPublicKey.hexEncodedString(),
            createdAt: randomizedNIP59Timestamp(),
            kind: .seal,
            tags: [],
            content: encrypted
        )
        return try seal.sign(with: senderKey)
    }

    private static func createNIP44GiftWrap(
        seal: NostrEvent,
        recipientPubkey: String
    ) throws -> NostrEvent {
        let sealJSON = try seal.jsonString()
        let wrapKey = try BitSecp256k1.SchnorrPrivateKey()
        let encrypted = try encryptNIP44(
            plaintext: sealJSON,
            recipientPubkey: recipientPubkey,
            senderKey: wrapKey
        )
        let giftWrap = NostrEvent(
            pubkey: wrapKey.xonlyPublicKey.hexEncodedString(),
            createdAt: randomizedNIP59Timestamp(),
            kind: .giftWrap,
            tags: [["p", recipientPubkey]],
            content: encrypted
        )
        return try giftWrap.sign(with: wrapKey)
    }

    private static func unwrapGiftWrap(
        giftWrap: NostrEvent,
        recipientPrivateKey: Data,
        recipientPubkeyHex: String,
        format: EnvelopeFormat
    ) throws -> NostrEvent {
        var plaintext: Data
        switch format {
        case .legacyV2:
            plaintext = try decryptRawBytes(
                ciphertext: giftWrap.content,
                senderPubkey: giftWrap.pubkey,
                recipientPrivateKey: recipientPrivateKey,
                recipientPubkeyHex: recipientPubkeyHex,
                cacheKey: false // Ephemeral wrap key is single-use
            )
        case .nip44v2:
            let decrypted = try decryptNIP44(
                ciphertext: giftWrap.content,
                senderPubkey: giftWrap.pubkey,
                recipientPrivateKey: recipientPrivateKey,
                recipientPubkeyHex: recipientPubkeyHex,
                cacheKey: false // Ephemeral wrap key is single-use
            )
            plaintext = Data(decrypted.utf8)
        }
        defer { zeroize(&plaintext) }
        return try decodeInnerNostrEvent(from: plaintext)
    }

    private static func openSeal(
        seal: NostrEvent,
        recipientPrivateKey: Data,
        recipientPubkeyHex: String,
        format: EnvelopeFormat,
        expectedCacheGeneration: UInt64
    ) throws -> NostrEvent {
        var plaintext: Data
        switch format {
        case .legacyV2:
            plaintext = try decryptRawBytes(
                ciphertext: seal.content,
                senderPubkey: seal.pubkey,
                recipientPrivateKey: recipientPrivateKey,
                recipientPubkeyHex: recipientPubkeyHex,
                cacheKey: true, // Static-static conversation key: cache across DMs!
                expectedCacheGeneration: expectedCacheGeneration
            )
        case .nip44v2:
            let decrypted = try decryptNIP44(
                ciphertext: seal.content,
                senderPubkey: seal.pubkey,
                recipientPrivateKey: recipientPrivateKey,
                recipientPubkeyHex: recipientPubkeyHex,
                cacheKey: true, // Static-static NIP-44 conversation key: cache across DMs!
                expectedCacheGeneration: expectedCacheGeneration
            )
            plaintext = Data(decrypted.utf8)
        }
        defer { zeroize(&plaintext) }
        return try decodeInnerNostrEvent(from: plaintext)
    }

    private static let innerEventDecoder = JSONDecoder()

    private struct InnerEventDTO: Decodable {
        let id: String?
        let pubkey: String
        let created_at: Int
        let kind: Int
        let tags: [[String]]
        let content: String
        let sig: String?
    }

    private static func decodeInnerNostrEvent(from plaintext: Data) throws -> NostrEvent {
        guard plaintext.count <= maximumPrivateEnvelopeCiphertextBytes else {
            throw NostrError.invalidCiphertext
        }
        // Authenticate UTF-8 validity matching legacy `String(data:encoding:.utf8)` behavior.
        guard String(data: plaintext, encoding: .utf8) != nil else {
            throw NostrError.invalidCiphertext
        }
        guard let dto = try? innerEventDecoder.decode(InnerEventDTO.self, from: plaintext),
              NostrEvent.isWithinInboundTagLimits(dto.tags) else {
            throw NostrError.invalidEvent
        }
        var dict: [String: Any] = [
            "pubkey": dto.pubkey,
            "created_at": dto.created_at,
            "kind": dto.kind,
            "tags": dto.tags,
            "content": dto.content
        ]
        if let id = dto.id { dict["id"] = id }
        if let sig = dto.sig { dict["sig"] = sig }
        var event = try NostrEvent(from: dict)
        // Unsigned inner kind-14 NIP-17 rumors have no Schnorr signature, so always
        // compute the canonical NIP-01 SHA-256 event ID (`[0, pubkey, created_at, kind, tags, content]`).
        // Reject non-empty claimed IDs that do not match the canonical digest, and populate
        // the canonical digest when omitted so re-wrapped/multi-relay copies deduplicate.
        if event.kind == EventKind.dm.rawValue && event.sig == nil {
            let canonical = try event.withComputedEventId()
            if !event.id.isEmpty {
                guard event.id == canonical.id else {
                    throw NostrError.invalidEvent
                }
            }
            event = canonical
        }
        return event
    }

    // MARK: - Standard NIP-44 v2 Encryption

    private static func zeroize(_ data: inout Data) {
        NostrEventCrypto.zeroize(&data)
        data = Data()
    }

    private static func encryptNIP44(
        plaintext: String,
        recipientPubkey: String,
        senderKey: BitSecp256k1.SchnorrPrivateKey,
        cacheKey: Bool = false,
        expectedCacheGeneration: UInt64? = nil
    ) throws -> String {
        guard let recipientData = Data(hexString: recipientPubkey), recipientData.count == 32 else {
            throw NostrError.invalidPublicKey
        }
        do {
            if cacheKey {
                let expectedGen = expectedCacheGeneration ?? sharedKeyCache.currentGeneration()
                let pairKey = SharedKeyCache.PairKey(
                    localPubkeyHex: senderKey.xonlyPublicKey.hexEncodedString(),
                    peerPubkeyHex: recipientPubkey
                )
                let convKey: Data
                if let cached = sharedKeyCache.entry(for: pairKey)?.nip44ConversationKey {
                    convKey = cached
                } else {
                    var senderSecret = senderKey.dataRepresentation
                    defer { zeroize(&senderSecret) }
                    convKey = try NIP44v2.conversationKey(
                        privateKey: senderSecret,
                        peerXOnlyPublicKey: recipientData
                    )
                    sharedKeyCache.update(for: pairKey, expectedGeneration: expectedGen) { entry in
                        entry.nip44ConversationKey = convKey
                    }
                }
                return try NIP44v2.encrypt(plaintext: plaintext, conversationKey: convKey)
            } else {
                var senderSecret = senderKey.dataRepresentation
                defer { zeroize(&senderSecret) }
                var convKey = try NIP44v2.conversationKey(
                    privateKey: senderSecret,
                    peerXOnlyPublicKey: recipientData
                )
                defer { zeroize(&convKey) }
                return try NIP44v2.encrypt(plaintext: plaintext, conversationKey: convKey)
            }
        } catch {
            throw NostrError.cryptographicFailure
        }
    }

    private static func decryptNIP44(
        ciphertext: String,
        senderPubkey: String,
        recipientPrivateKey: Data,
        recipientPubkeyHex: String,
        cacheKey: Bool,
        expectedCacheGeneration: UInt64? = nil
    ) throws -> String {
        guard ciphertext.utf8.count <= maximumPrivateEnvelopeCiphertextBytes,
              NIP44v2.isLikelyNIP44v2Payload(ciphertext),
              let senderData = Data(hexString: senderPubkey),
              senderData.count == 32 else {
            throw NostrError.invalidCiphertext
        }
        do {
            if cacheKey {
                let expectedGen = expectedCacheGeneration ?? sharedKeyCache.currentGeneration()
                let pairKey = SharedKeyCache.PairKey(
                    localPubkeyHex: recipientPubkeyHex,
                    peerPubkeyHex: senderPubkey
                )
                let convKey: Data
                if let cached = sharedKeyCache.entry(for: pairKey)?.nip44ConversationKey {
                    convKey = cached
                } else {
                    convKey = try NIP44v2.conversationKey(
                        privateKey: recipientPrivateKey,
                        peerXOnlyPublicKey: senderData
                    )
                    sharedKeyCache.update(for: pairKey, expectedGeneration: expectedGen) { entry in
                        entry.nip44ConversationKey = convKey
                    }
                }
                return try NIP44v2.decrypt(payload: ciphertext, conversationKey: convKey)
            } else {
                var convKey = try NIP44v2.conversationKey(
                    privateKey: recipientPrivateKey,
                    peerXOnlyPublicKey: senderData
                )
                defer { zeroize(&convKey) }
                return try NIP44v2.decrypt(payload: ciphertext, conversationKey: convKey)
            }
        } catch {
            throw NostrError.invalidCiphertext
        }
    }

    /// NIP-59 randomized timestamp: uniformly distributed up to 2 days in the past.
    private static func randomizedNIP59Timestamp() -> Date {
        let twoDays: TimeInterval = 2 * 24 * 60 * 60
        let offset = -TimeInterval.random(in: 0...twoDays)
        return Date().addingTimeInterval(offset)
    }

    // MARK: - BitChat private-envelope encryption
    //
    // Not NIP-44: the `v2:` prefix, base64url(nonce24 || ciphertext || tag)
    // layout, XChaCha20-Poly1305 cipher, and HKDF parameters are all
    // BitChat-specific.

    /// Bounded, panic-wipeable cache of static-static private-envelope symmetric
    /// keys and winning Y-parity, eliminating repeated secp256k1 ECDH + HKDF
    /// across DMs in active conversations and history syncs.
    private final class SharedKeyCache: Sendable {
        struct PairKey: Hashable, Sendable {
            // periphery:ignore - read only via the synthesized Hashable
            let localPubkeyHex: String
            // periphery:ignore - read only via the synthesized Hashable
            let peerPubkeyHex: String
        }
        struct Entry: Sendable {
            var evenKey: Data?
            var oddKey: Data?
            var preferredParity: UInt8? // 0x02 or 0x03
            var nip44ConversationKey: Data?
        }
        private struct State {
            var cache = BoundedCache<PairKey, Entry>(capacity: 256)
            var generation: UInt64 = 0
        }
        private let state = Mutex(State())

        func currentGeneration() -> UInt64 {
            state.withLock { $0.generation }
        }

        func entry(for pair: PairKey) -> Entry? {
            state.withLock { $0.cache.value(for: pair) }
        }

        func update(for pair: PairKey, expectedGeneration: UInt64, mutate: (inout Entry) -> Void) {
            state.withLock { state in
                guard state.generation == expectedGeneration else { return }
                var entry = state.cache.value(for: pair) ?? Entry()
                mutate(&entry)
                _ = state.cache.set(pair, value: entry, refreshOrder: true)
            }
        }

        func clear() {
            state.withLock { state in
                state.generation &+= 1
                state.cache.mutateAllValues { entry in
                    Self.zeroize(&entry.evenKey)
                    Self.zeroize(&entry.oddKey)
                    Self.zeroize(&entry.nip44ConversationKey)
                }
                state.cache.removeAll(keepingCapacity: false)
            }
        }

        private static func zeroize(_ data: inout Data?) {
            data?.withUnsafeMutableBytes { raw in
                if let base = raw.baseAddress, raw.count > 0 {
                    _ = memset_s(base, raw.count, 0, raw.count)
                }
            }
            data = nil
        }
    }

    private static let sharedKeyCache = SharedKeyCache()

    /// Captures the current shared-key cache generation so off-main DM decrypt
    /// work started before a panic wipe cannot re-populate the cache afterwards.
    static func currentSharedKeyCacheGeneration() -> UInt64 {
        sharedKeyCache.currentGeneration()
    }

    /// Panic-wipe hook: drops all cached ECDH-derived symmetric keys from memory
    /// and advances the cache generation to reject stale in-flight writes.
    static func clearCachedSharedKeys() {
        sharedKeyCache.clear()
    }

    private static func encrypt(
        plaintext: String,
        recipientPubkey: String,
        senderKey: BitSecp256k1.SchnorrPrivateKey,
        cacheKey: Bool = true,
        expectedCacheGeneration: UInt64? = nil
    ) throws -> String {
        guard let recipientPubkeyData = Data(hexString: recipientPubkey) else {
            throw NostrError.invalidPublicKey
        }

        var key: Data
        let shouldWipeKey: Bool
        let expectedGen = expectedCacheGeneration ?? sharedKeyCache.currentGeneration()
        let senderPubkeyHex = senderKey.xonlyPublicKey.hexEncodedString()
        let pairKey = SharedKeyCache.PairKey(localPubkeyHex: senderPubkeyHex, peerPubkeyHex: recipientPubkey)
        if cacheKey,
           recipientPubkeyData.count == 32,
           let cached = sharedKeyCache.entry(for: pairKey)?.evenKey {
            key = cached
            shouldWipeKey = false
        } else {
            var senderSecret = senderKey.dataRepresentation
            defer { zeroize(&senderSecret) }
            var sharedSecret = try deriveSharedSecret(
                privateKey: senderSecret,
                publicKey: recipientPubkeyData
            )
            defer { zeroize(&sharedSecret) }
            key = try derivePrivateEnvelopeKey(from: sharedSecret)
            if cacheKey, recipientPubkeyData.count == 32 {
                sharedKeyCache.update(for: pairKey, expectedGeneration: expectedGen) { entry in
                    entry.evenKey = key
                }
                shouldWipeKey = false
            } else {
                shouldWipeKey = true
            }
        }
        defer {
            if shouldWipeKey {
                zeroize(&key)
            }
        }

        // 24-byte random nonce for XChaCha20-Poly1305
        var nonce24 = Data(count: 24)
        let randomStatus = nonce24.withUnsafeMutableBytes { ptr in
            SecRandomCopyBytes(kSecRandomDefault, 24, ptr.baseAddress!)
        }
        // Never encrypt with an unrandomized nonce: nonce reuse under the same
        // key breaks XChaCha20-Poly1305 confidentiality and authenticity.
        guard randomStatus == errSecSuccess else {
            throw NostrError.cryptographicFailure
        }

        var pt = Data(plaintext.utf8)
        defer { zeroize(&pt) }
        let sealed = try XChaCha20Poly1305Compat.seal(plaintext: pt, key: key, nonce24: nonce24)

        // v2: base64url(nonce24 || ciphertext || tag)
        var combined = Data(capacity: 24 + sealed.ciphertext.count + sealed.tag.count)
        combined.append(nonce24)
        combined.append(sealed.ciphertext)
        combined.append(sealed.tag)
        return "v2:" + Base64URLCoding.encode(combined)
    }

    private static func decryptRawBytes(
        ciphertext: String,
        senderPubkey: String,
        recipientPrivateKey: Data,
        recipientPubkeyHex: String,
        cacheKey: Bool,
        expectedCacheGeneration: UInt64? = nil
    ) throws -> Data {
        // Expect BitChat's historical `v2:` private-envelope framing, and
        // bound work before Base64 decoding attacker-sized input.
        guard ciphertext.utf8.count <= maximumPrivateEnvelopeCiphertextBytes,
              ciphertext.hasPrefix("v2:") else {
            throw NostrError.invalidCiphertext
        }
        let encoded = String(ciphertext.dropFirst(3))
        guard let data = Base64URLCoding.decode(encoded),
              data.count > (24 + 16),
              let senderPubkeyData = Data(hexString: senderPubkey) else {
            throw NostrError.invalidCiphertext
        }

        let nonce24 = Data(data.prefix(24))
        let rest = data.dropFirst(24)
        let tag = Data(rest.suffix(16))
        let ct = Data(rest.dropLast(16))

        func deriveKeyForCompressed(_ compressedPub: Data) throws -> Data {
            var ss = try deriveSharedSecret(privateKey: recipientPrivateKey, publicKey: compressedPub)
            defer { zeroize(&ss) }
            return try derivePrivateEnvelopeKey(from: ss)
        }

        if senderPubkeyData.count == 32 {
            if !cacheKey {
                var compressed = Data(capacity: 33)
                compressed.append(0x02)
                compressed.append(senderPubkeyData)
                if var firstKey = try? deriveKeyForCompressed(compressed) {
                    defer { zeroize(&firstKey) }
                    if let pt = try? XChaCha20Poly1305Compat.open(ciphertext: ct, tag: tag, key: firstKey, nonce24: nonce24) {
                        return pt
                    }
                }
                compressed[0] = 0x03
                var secondKey = try deriveKeyForCompressed(compressed)
                defer { zeroize(&secondKey) }
                return try XChaCha20Poly1305Compat.open(ciphertext: ct, tag: tag, key: secondKey, nonce24: nonce24)
            }

            let expectedGen = expectedCacheGeneration ?? sharedKeyCache.currentGeneration()
            let pairKey = SharedKeyCache.PairKey(localPubkeyHex: recipientPubkeyHex, peerPubkeyHex: senderPubkey)
            var entry = sharedKeyCache.entry(for: pairKey) ?? SharedKeyCache.Entry()
            let tryOddFirst = entry.preferredParity == 0x03
            let firstParity: UInt8 = tryOddFirst ? 0x03 : 0x02
            let secondParity: UInt8 = tryOddFirst ? 0x02 : 0x03

            func keyFor(parity: UInt8) throws -> Data {
                if parity == 0x02, let existing = entry.evenKey { return existing }
                if parity == 0x03, let existing = entry.oddKey { return existing }
                var compressed = Data(capacity: 33)
                compressed.append(parity)
                compressed.append(senderPubkeyData)
                let derived = try deriveKeyForCompressed(compressed)
                if parity == 0x02 { entry.evenKey = derived } else { entry.oddKey = derived }
                return derived
            }

            if let firstKey = try? keyFor(parity: firstParity),
               let pt = try? XChaCha20Poly1305Compat.open(ciphertext: ct, tag: tag, key: firstKey, nonce24: nonce24) {
                if entry.preferredParity != firstParity {
                    let evenKey = entry.evenKey
                    let oddKey = entry.oddKey
                    sharedKeyCache.update(for: pairKey, expectedGeneration: expectedGen) { stored in
                        if let evenKey { stored.evenKey = evenKey }
                        if let oddKey { stored.oddKey = oddKey }
                        stored.preferredParity = firstParity
                    }
                }
                return pt
            }

            let secondKey = try keyFor(parity: secondParity)
            let pt = try XChaCha20Poly1305Compat.open(ciphertext: ct, tag: tag, key: secondKey, nonce24: nonce24)
            let evenKey = entry.evenKey
            let oddKey = entry.oddKey
            sharedKeyCache.update(for: pairKey, expectedGeneration: expectedGen) { stored in
                if let evenKey { stored.evenKey = evenKey }
                if let oddKey { stored.oddKey = oddKey }
                stored.preferredParity = secondParity
            }
            return pt
        } else {
            var key = try deriveKeyForCompressed(senderPubkeyData)
            defer { zeroize(&key) }
            return try XChaCha20Poly1305Compat.open(ciphertext: ct, tag: tag, key: key, nonce24: nonce24)
        }
    }

    private static func deriveSharedSecret(
        privateKey: Data,
        publicKey: Data
    ) throws -> Data {
        if publicKey.count == 32 {
            // For x-only keys, try even Y (0x02) first, then odd Y (0x03).
            var compressed = Data(capacity: 33)
            compressed.append(0x02)
            compressed.append(publicKey)
            if let shared = try? BitSecp256k1.ecdhCompressed(
                privateKey: privateKey,
                compressedPublicKey: compressed
            ) {
                return shared
            }
            compressed[0] = 0x03
            return try BitSecp256k1.ecdhCompressed(
                privateKey: privateKey,
                compressedPublicKey: compressed
            )
        } else {
            return try BitSecp256k1.ecdhCompressed(
                privateKey: privateKey,
                compressedPublicKey: publicKey
            )
        }
    }
    
    private static func randomizedTimestamp() -> Date {
        // Add random offset to current time for privacy.
        // This prevents timing correlation attacks while the actual message timestamp
        // is preserved in the encrypted rumor.
        let offset = TimeInterval.random(in: -900...900) // +/- 15 minutes
        return Date().addingTimeInterval(offset)
    }
}


// MARK: - BitChat private-envelope key derivation

private extension NostrProtocol {
    /// The HKDF info string retains the historical "nip44-v2" label for wire
    /// compatibility with deployed clients, but this is not the NIP-44 key
    /// schedule: NIP-44 derives a conversation key via HKDF-extract with that
    /// label as the *salt* and uses ChaCha20 with per-message expanded keys.
    static func derivePrivateEnvelopeKey(from sharedSecretData: Data) throws -> Data {
        let derivedKey = HKDF<CryptoKit.SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: sharedSecretData),
            salt: Data(),
            info: Data("nip44-v2".utf8),
            outputByteCount: 32
        )
        return derivedKey.withUnsafeBytes { Data($0) }
    }
}
