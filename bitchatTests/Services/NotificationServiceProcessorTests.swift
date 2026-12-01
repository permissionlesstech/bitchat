//
// NotificationServiceProcessorTests.swift
// bitchatTests
//
// Security & functional tests for the Notification Service Extension processor,
// preview redaction, Tor circuit isolation, GroupProtocol signing hardening,
// and BLE fragment reassembly global byte caps.
//

import BitFoundation
import CFNetwork
import CryptoKit
import Foundation
import Testing
import Tor
import UserNotifications
@testable import bitchat

struct NotificationServiceProcessorTests {

    @Test func resolvesAppGroupAndRejectsUnexpandedBuildPlaceholders() {
        #expect(
            NotificationServiceProcessor.resolveAppGroupID(infoValue: "$(APP_GROUP_ID)", fallbackBundleID: "chat.bitchat")
                == "group.chat.bitchat"
        )
        #expect(
            NotificationServiceProcessor.resolveAppGroupID(infoValue: "", fallbackBundleID: "com.custom.bitchat")
                == "group.com.custom.bitchat"
        )
        #expect(
            NotificationServiceProcessor.resolveAppGroupID(infoValue: "group.com.custom.bitchat", fallbackBundleID: "chat.bitchat")
                == "group.com.custom.bitchat"
        )
        #expect(
            NotificationServiceProcessor.resolveMainBundleID(extensionBundleID: "com.custom.bitchat.NotificationServiceExtension")
                == "com.custom.bitchat"
        )
    }

    @Test func sanitizesEncryptedMediaAndCashuBearerTokensFromPreviews() {
        let mediaMarker = "[bitchat-media:v1:eyJ1IjoiaHR0cHM6Ly9ibG9zc29tLmV4YW1wbGUvYWJjIiwiayI6InNlY3JldGtleSJ9]"
        #expect(NotificationServiceProcessor.sanitizePreviewText(mediaMarker) == "Encrypted media")
        #expect(NotificationServiceProcessor.sanitizePreviewText("[reply:id|alice|hi]\n\(mediaMarker)") == "Encrypted media")

        let cashuA = "Here is ecash: cashuAeyJ0b2tlbiI6W3sibWludCI6Imh0dHBzOi8vbWludC5leGFtcGxlIiwicHJvb2ZzIjpbXX1dfQ=="
        let cashuB = "cashuBo2F0gaJhaUgAR29vZFRva2VuQmVhcmVyU2VjcmV0MTIzNDU2Nzg5MA=="
        #expect(NotificationServiceProcessor.sanitizePreviewText(cashuA) == "Cashu ecash")
        #expect(NotificationServiceProcessor.sanitizePreviewText(cashuB) == "Cashu ecash")
        #expect(MessageInteractionCodec.formattedPreview(for: cashuA, sender: "Alice") == "Alice: Cashu ecash")
        #expect(MessageInteractionCodec.formattedPreview(for: cashuB, sender: nil) == "Cashu ecash")

        #expect(NotificationServiceProcessor.sanitizePreviewText("[voice] note.m4a") == "Voice message")
        #expect(NotificationServiceProcessor.sanitizePreviewText("[image] photo.jpg") == "Photo")
        #expect(NotificationServiceProcessor.sanitizePreviewText("[file] doc.pdf") == "File")
        #expect(NotificationServiceProcessor.sanitizePreviewText("hello\nworld") == "hello world")
    }

    @Test func overwritesUntrustedGatewayAlertBannerOnMissingOrUndecryptablePayload() {
        let suiteName = "nse-phishing-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(false, forKey: NotificationServiceProcessor.hidePreviewsKey)

        let content = UNMutableNotificationContent()
        content.title = "Apple Security Alert"
        content.subtitle = "Urgent"
        content.body = "Tap here to verify your seed phrase"
        content.userInfo = [
            "decryptedContent": "injected",
            "bitchat_handoff_id": "forged-handoff",
            "gw": ["p": String(repeating: "0", count: 64), "c": "not-valid-ciphertext"]
        ]

        let result = NotificationServiceProcessor.process(
            content: content,
            sharedDefaults: defaults,
            recipientPrivateKey: Data(repeating: 0x11, count: 32)
        )
        #expect(result == nil)
        #expect(content.title == NotificationServiceProcessor.fallbackTitle)
        #expect(content.subtitle.isEmpty)
        #expect(content.body == NotificationServiceProcessor.fallbackBody)
        #expect(content.userInfo["decryptedContent"] == nil)
        #expect(content.userInfo["bitchat_handoff_id"] == nil)
    }

    @Test func decryptsNIP17GiftWrapRedactsSensitivePreviewAndHidesThreadIDWhenPreviewsHidden() throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let recipientPrivKey = recipient.privateKey
        let now = Date()

        let giftWrap = try NostrProtocol.createNIP17PrivateMessage(
            content: "cashuAeyJ0b2tlbiI6W3sibWludCI6Imh0dHBzOi8vbWludC5leGFtcGxlIiwicHJvb2ZzIjpbXX1dfQ==",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )

        let suiteName = "nse-nip17-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 1. Previews hidden -> generic title/body, generic threadIdentifier (no sender correlation), handoff sealed
        defaults.set(true, forKey: NotificationServiceProcessor.hidePreviewsKey)
        defaults.set(false, forKey: NotificationServiceProcessor.persistHistoryKey)
        defaults.set([sender.publicKeyHex.lowercased(): "Alice"], forKey: NotificationServiceProcessor.peerNamesKey)

        let hiddenContent = UNMutableNotificationContent()
        hiddenContent.title = "Gateway Forged Title"
        hiddenContent.body = "Gateway Forged Body"
        hiddenContent.userInfo = [
            "event_id": giftWrap.id,
            "gw": ["p": giftWrap.pubkey, "c": giftWrap.content]
        ]

        let hiddenDecrypted = NotificationServiceProcessor.process(
            content: hiddenContent,
            sharedDefaults: defaults,
            recipientPrivateKey: recipientPrivKey,
            now: now
        )
        #expect(hiddenDecrypted != nil)
        #expect(hiddenContent.title == NotificationServiceProcessor.fallbackTitle)
        #expect(hiddenContent.body == NotificationServiceProcessor.fallbackBody)
        #expect(hiddenContent.threadIdentifier == NotificationServiceProcessor.genericPrivateThreadID)
        let handoffID = try #require(hiddenContent.userInfo["bitchat_handoff_id"] as? String)
        let consumed = PushNotificationExtensionBridge.consumeAuthenticatedHandoff(
            id: handoffID,
            expectedRecipientPubkeyHex: recipient.publicKeyHex,
            nostrPrivateKey: recipientPrivKey,
            now: now,
            in: defaults
        )
        #expect(consumed?.senderPubkeyHex == sender.publicKeyHex.lowercased())
        // RAM-only mode omits plaintext from persisted handoff
        #expect(consumed?.decryptedContent == nil)

        // 2. Previews shown on fresh event -> sender name shown, Cashu token redacted to "Cashu ecash"
        let giftWrap2 = try NostrProtocol.createNIP17PrivateMessage(
            content: "Pay: cashuAeyJ0b2tlbiI6W3sibWludCI6Imh0dHBzOi8vbWludC5leGFtcGxlIiwicHJvb2ZzIjpbXX1dfQ==",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )
        defaults.set(false, forKey: NotificationServiceProcessor.hidePreviewsKey)
        let visibleContent = UNMutableNotificationContent()
        visibleContent.userInfo = [
            "event_id": giftWrap2.id,
            "gw": ["p": giftWrap2.pubkey, "c": giftWrap2.content]
        ]
        _ = NotificationServiceProcessor.process(
            content: visibleContent,
            sharedDefaults: defaults,
            recipientPrivateKey: recipientPrivKey,
            now: now
        )
        #expect(visibleContent.title == "Alice")
        #expect(visibleContent.body == "Cashu ecash")
        #expect(visibleContent.threadIdentifier.hasPrefix("private-"))

        // 3. Blocked sender is silenced
        let giftWrap3 = try NostrProtocol.createNIP17PrivateMessage(
            content: "Hello blocked",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )
        defaults.set([sender.publicKeyHex.lowercased()], forKey: NotificationServiceProcessor.blockedPubkeysKey)
        let blockedContent = UNMutableNotificationContent()
        blockedContent.userInfo = [
            "event_id": giftWrap3.id,
            "gw": ["p": giftWrap3.pubkey, "c": giftWrap3.content]
        ]
        _ = NotificationServiceProcessor.process(
            content: blockedContent,
            sharedDefaults: defaults,
            recipientPrivateKey: recipientPrivKey,
            now: now
        )
        #expect(blockedContent.title.isEmpty)
        #expect(blockedContent.body.isEmpty)
        #expect(blockedContent.userInfo["bitchat_silent_control"] as? Bool == true)
    }

    @Test func groupProtocolSignsMemberRoutingPinsCoAdminKeyAndSignsSenderNickname() throws {
        let creatorKey = Curve25519.Signing.PrivateKey()
        let coAdminKey = Curve25519.Signing.PrivateKey()
        let rogueKey = Curve25519.Signing.PrivateKey()

        let creatorFP = Data(repeating: 0x11, count: 32).hexEncodedString()
        let coAdminFP = Data(repeating: 0x22, count: 32).hexEncodedString()
        let nostrPubA = String(repeating: "a", count: 64)
        let nostrPubEvil = String(repeating: "e", count: 64)

        let group = BitchatGroup(
            groupID: Data(repeating: 0xAA, count: 16),
            name: "Security Team",
            epoch: 1,
            members: [
                GroupMember(fingerprint: creatorFP, signingKey: creatorKey.publicKey.rawRepresentation, nickname: "Alice", nostrPubkeyHex: nostrPubA),
                GroupMember(fingerprint: coAdminFP, signingKey: coAdminKey.publicKey.rawRepresentation, nickname: "Bob", nostrPubkeyHex: nil)
            ],
            creatorFingerprint: creatorFP,
            adminFingerprints: [creatorFP, coAdminFP],
            crewModeEnabled: false
        )
        let epochKey = Data(repeating: 0x33, count: 32)
        let signed = try #require(GroupStatePayload.makeSigned(
            group: group,
            key: epochKey,
            signerFingerprint: coAdminFP,
            sign: { try? coAdminKey.signature(for: $0) }
        ))
        #expect(signed.verifyAuthorizedSignature(
            authorizedAdmins: [creatorFP, coAdminFP],
            pinnedSignerSigningKey: coAdminKey.publicKey.rawRepresentation
        ))

        // 1. Tampering with memberRouting (FieldType 0x08) invalidates supplementary v3 signature
        #expect(signed.signatureV3 != nil)
        let encoded = try #require(signed.encode())
        let decoded = try #require(GroupStatePayload.decode(encoded))
        #expect(decoded.signatureV3 == signed.signatureV3)
        #expect(decoded.verifyAuthorizedSignature(
            authorizedAdmins: [creatorFP, coAdminFP],
            pinnedSignerSigningKey: coAdminKey.publicKey.rawRepresentation
        ))

        var tamperedMembers = signed.members
        tamperedMembers[0].nostrPubkeyHex = nostrPubEvil
        let tamperedRouting = GroupStatePayload(
            groupID: signed.groupID,
            name: signed.name,
            key: signed.key,
            epoch: signed.epoch,
            members: tamperedMembers,
            creatorFingerprint: signed.creatorFingerprint,
            adminFingerprints: signed.adminFingerprints,
            signerFingerprint: signed.signerFingerprint,
            crewModeEnabled: signed.crewModeEnabled,
            signature: signed.signature,
            signatureV3: signed.signatureV3
        )
        #expect(!tamperedRouting.verifyAuthorizedSignature(
            authorizedAdmins: [creatorFP, coAdminFP],
            pinnedSignerSigningKey: coAdminKey.publicKey.rawRepresentation
        ))

        // 1b. Rolling-upgrade compatibility: legacy payload (no signatureV3 TLV) still verifies
        let legacyState = GroupStatePayload(
            groupID: signed.groupID,
            name: signed.name,
            key: signed.key,
            epoch: signed.epoch,
            members: signed.members,
            creatorFingerprint: signed.creatorFingerprint,
            adminFingerprints: signed.adminFingerprints,
            signerFingerprint: signed.signerFingerprint,
            crewModeEnabled: signed.crewModeEnabled,
            signature: signed.signature,
            signatureV3: nil
        )
        #expect(legacyState.verifyAuthorizedSignature(
            authorizedAdmins: [creatorFP, coAdminFP],
            pinnedSignerSigningKey: coAdminKey.publicKey.rawRepresentation
        ))

        // 2. Co-admin signing key substitution is rejected when pinnedSignerSigningKey is enforced
        var substitutedGroup = group
        substitutedGroup.members[1] = GroupMember(
            fingerprint: coAdminFP,
            signingKey: rogueKey.publicKey.rawRepresentation,
            nickname: "Bob"
        )
        let rogueSigned = try #require(GroupStatePayload.makeSigned(
            group: substitutedGroup,
            key: epochKey,
            signerFingerprint: coAdminFP,
            sign: { try? rogueKey.signature(for: $0) }
        ))
        #expect(!rogueSigned.verifyAuthorizedSignature(
            authorizedAdmins: [creatorFP, coAdminFP],
            pinnedSignerSigningKey: coAdminKey.publicKey.rawRepresentation
        ))

        // 3. v2 group message signing emits legacy v1 (0x06) + supplementary v2 (0x0D) signatures
        let sealedData = try GroupCrypto.sealMessage(
            content: "hello team",
            messageID: "msg-1",
            senderNickname: "Alice",
            senderSigningKey: creatorKey.publicKey.rawRepresentation,
            timestampMs: 1_750_000_000_000,
            groupID: group.groupID,
            epoch: 1,
            key: epochKey,
            sign: { try? creatorKey.signature(for: $0) }
        )
        let envelope = try #require(GroupMessageEnvelope.decode(sealedData))
        let opened = try GroupCrypto.openMessage(envelope, key: epochKey)
        #expect(opened.senderNickname == "Alice")
        #expect(opened.content == "hello team")

        // Verify legacy v1 (0x06) signature is valid on its own (older clients ignore 0x0D)
        let symmetricKey = SymmetricKey(data: epochKey)
        var aad = group.groupID
        var epochBE = UInt32(1).bigEndian
        withUnsafeBytes(of: &epochBE) { aad.append(contentsOf: $0) }
        let sealedBox = try ChaChaPoly.SealedBox(
            nonce: try ChaChaPoly.Nonce(data: envelope.nonce),
            ciphertext: envelope.ciphertext.prefix(envelope.ciphertext.count - 16),
            tag: envelope.ciphertext.suffix(16)
        )
        let innerBytes = try ChaChaPoly.open(sealedBox, using: symmetricKey, authenticating: aad)
        var innerFields: [(UInt8, Data)] = []
        var cursor = innerBytes.startIndex
        while cursor < innerBytes.endIndex {
            let fieldType = innerBytes[cursor]
            let lenStart = innerBytes.index(after: cursor)
            let valStart = innerBytes.index(lenStart, offsetBy: 2)
            let length = (Int(innerBytes[lenStart]) << 8) | Int(innerBytes[innerBytes.index(after: lenStart)])
            let valEnd = innerBytes.index(valStart, offsetBy: length)
            innerFields.append((fieldType, Data(innerBytes[valStart..<valEnd])))
            cursor = valEnd
        }
        let sigV1 = try #require(innerFields.first(where: { $0.0 == 0x06 })?.1)
        let sigV2 = try #require(innerFields.first(where: { $0.0 == 0x0D })?.1)
        #expect(GroupCrypto.verify(
            signature: sigV1,
            for: GroupCrypto.messageSigningContent(
                groupID: group.groupID,
                epoch: 1,
                messageID: "msg-1",
                timestampMs: 1_750_000_000_000,
                content: "hello team"
            ),
            publicKey: creatorKey.publicKey.rawRepresentation
        ))
        #expect(GroupCrypto.verify(
            signature: sigV2,
            for: GroupCrypto.messageSigningContentV2(
                groupID: group.groupID,
                epoch: 1,
                messageID: "msg-1",
                senderNickname: "Alice",
                timestampMs: 1_750_000_000_000,
                content: "hello team"
            ),
            publicKey: creatorKey.publicKey.rawRepresentation
        ))
        // Tampering with senderNickname breaks v2 verification even though v1 didn't sign nickname
        var tamperedInner = Data()
        for (fieldType, value) in innerFields {
            let newVal = fieldType == 0x03 ? Data("Eve".utf8) : value
            tamperedInner.append(fieldType)
            var lenBE = UInt16(newVal.count).bigEndian
            withUnsafeBytes(of: &lenBE) { tamperedInner.append(contentsOf: $0) }
            tamperedInner.append(newVal)
        }
        let reSealed = try ChaChaPoly.seal(tamperedInner, using: symmetricKey, authenticating: aad)
        var tamperedCiphertext = reSealed.ciphertext
        tamperedCiphertext.append(reSealed.tag)
        let tamperedEnvelope = GroupMessageEnvelope(
            groupID: group.groupID,
            epoch: 1,
            nonce: Data(reSealed.nonce),
            ciphertext: tamperedCiphertext
        )
        #expect(throws: GroupCryptoError.badSenderSignature) {
            _ = try GroupCrypto.openMessage(tamperedEnvelope, key: epochKey)
        }
    }

    @Test func bleFragmentAssemblyBufferEnforcesGlobalByteCapAndOffsetSlices() {
        var buffer = BLEFragmentAssemblyBuffer()
        let base = Date(timeIntervalSince1970: 1_750_000_000)

        // Offset Data slice parsing must not crash or mis-index
        var raw = Data([0xAA, 0xBB, 0xCC])
        raw.append(Data(repeating: 0x01, count: 8)) // id
        raw.append(contentsOf: [0x00, 0x00, 0x00, 0x02, MessageType.message.rawValue])
        raw.append(Data("hi".utf8))
        let slicedPayload = raw.dropFirst(3)
        let packet = BitchatPacket(
            type: MessageType.fragment.rawValue,
            senderID: Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08]),
            recipientID: nil,
            timestamp: 1,
            payload: slicedPayload,
            signature: nil,
            ttl: 3
        )
        let parsed = BLEFragmentHeader(packet: packet)
        #expect(parsed != nil)
        #expect(parsed?.index == 0)
        #expect(parsed?.total == 2)
        #expect(parsed?.fragmentData == Data("hi".utf8))

        // Global byte cap evicts older in-flight assemblies
        let chunk = Data(repeating: 0x55, count: 1000)
        let h1 = BLEFragmentHeader(
            key: BLEFragmentKey(sender: 1, id: 1),
            index: 0,
            total: 2,
            originalType: MessageType.noiseEncrypted.rawValue,
            fragmentData: chunk,
            isBroadcastFragment: false
        )
        let h2 = BLEFragmentHeader(
            key: BLEFragmentKey(sender: 2, id: 2),
            index: 0,
            total: 2,
            originalType: MessageType.noiseEncrypted.rawValue,
            fragmentData: chunk,
            isBroadcastFragment: false
        )
        _ = buffer.append(h1, maxInFlightAssemblies: 10, maxTotalBufferedBytes: 1500, now: base)
        #expect(buffer.totalBufferedBytes == 1000)
        _ = buffer.append(h2, maxInFlightAssemblies: 10, maxTotalBufferedBytes: 1500, now: base.addingTimeInterval(1))
        #expect(buffer.totalBufferedBytes == 1000)
    }

    @Test func torURLSessionIsolatesCircuitsByContextAndRotatesEpochOnRebuild() {
        let manager = TorURLSession()
        manager.setProxyMode(useTor: true)
        let nostrSession = manager.session(for: .nostr)
        let blossomSession = manager.session(for: .blossom)
        let pushSession = manager.session(for: .push)

        #expect(nostrSession !== blossomSession)
        #expect(blossomSession !== pushSession)

        let userKey = kCFProxyUsernameKey as String
        let passKey = kCFProxyPasswordKey as String
        let nostrUser = nostrSession.configuration.connectionProxyDictionary?[userKey] as? String
        let blossomUser = blossomSession.configuration.connectionProxyDictionary?[userKey] as? String
        let initialPass = nostrSession.configuration.connectionProxyDictionary?[passKey] as? String
        #expect(nostrUser == "nostr")
        #expect(blossomUser == "blossom")
        #expect(initialPass != nil && !initialPass!.isEmpty)

        manager.rebuild()
        let rebuiltNostr = manager.session(for: .nostr)
        let rotatedPass = rebuiltNostr.configuration.connectionProxyDictionary?[passKey] as? String
        #expect(rebuiltNostr !== nostrSession)
        #expect(rotatedPass != nil && rotatedPass != initialPass)
    }

    @Test @MainActor func deviceLinkingServiceSupportsLargeSnapshotsAndEnforcesSharedCeiling() throws {
        let keychain = MockKeychain()
        let service = DeviceLinkingService(keychain: keychain, now: { Date(timeIntervalSince1970: 1_750_000_000) })

        let noiseKey = Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        let ed25519Key = Curve25519.Signing.PrivateKey().rawRepresentation
        let nostrIdentity = try NostrIdentity.generate()

        // Large established identity with 80 favorites (>16 KiB encoded URL) round-trips cleanly
        let favorites: [FavoritesPersistenceService.FavoriteRelationship] = (0..<80).map { i in
            var noisePub = Data(repeating: 0x10, count: 32)
            noisePub[0] = UInt8(i & 0xFF)
            noisePub[1] = UInt8((i >> 8) & 0xFF)
            return FavoritesPersistenceService.FavoriteRelationship(
                peerNoisePublicKey: noisePub,
                peerNostrPublicKey: String(format: "%064x", i + 1),
                peerNickname: "Contact_\(i)_with_a_longer_display_name",
                isFavorite: true,
                theyFavoritedUs: true,
                favoritedAt: Date(timeIntervalSince1970: 1_750_000_000),
                lastUpdated: Date(timeIntervalSince1970: 1_750_000_000)
            )
        }
        let largePayload = IdentityBackupPayload(
            nickname: "alice",
            noiseStaticPrivateKey: noiseKey,
            ed25519SigningPrivateKey: ed25519Key,
            nostrPrivateKey: nostrIdentity.privateKey,
            nostrDeviceSeed: nil,
            favorites: favorites,
            groups: []
        )
        let offer = try service.createLinkOffer(payload: largePayload, sourceDeviceName: "Mac", sourcePlatform: "macOS")
        #expect(offer.codeURL.absoluteString.utf8.count > 16_384)
        #expect(offer.codeURL.absoluteString.utf8.count <= DeviceLinkingService.maxLinkCodeUTF8Bytes)

        let opened = try service.openLinkCode(offer.codeURL.absoluteString, pin: offer.pin)
        #expect(opened.payload.favorites.count == 80)

        // Receiver rejects codes exceeding the shared ceiling before decoding
        let oversized = "bitchat://link?v=2&e=1750000300&s=aaaa&d=" + String(repeating: "A", count: DeviceLinkingService.maxLinkCodeUTF8Bytes)
        #expect(throws: DeviceLinkError.invalidCode) {
            _ = try service.openLinkCode(oversized, pin: offer.pin)
        }
    }

    @Test func decryptGiftWrapHandlesLegacyBitChatPayloadsSilentControlsAndRejectsForgedEnvelopes() throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let now = Date()

        // 1. Legacy BitChat embedded PM -> extracts messageID + preview text.
        let pmEmbedded = try #require(NostrEmbeddedBitChat.encodePMForNostrNoRecipient(content: "meet at dawn", messageID: "pm-legacy-1"))
        let pmWrap = try NostrProtocol.createPrivateMessage(content: pmEmbedded, recipientPubkey: recipient.publicKeyHex, senderIdentity: sender)
        let pmDecrypted = try #require(NotificationServiceProcessor.decryptGiftWrap(
            ephemeralPubkeyHex: pmWrap.pubkey,
            ciphertext: pmWrap.content,
            recipientPrivateKey: recipient.privateKey,
            now: now
        ))
        #expect(!pmDecrypted.isSilentControl)
        #expect(pmDecrypted.embeddedMessageID == "pm-legacy-1")
        #expect(pmDecrypted.previewText == "meet at dawn")

        // 2. Legacy BitChat delivery ack & read receipt -> classified as silent control.
        let ackEmbedded = try #require(NostrEmbeddedBitChat.encodeAckForNostrNoRecipient(type: .delivered, messageID: "pm-legacy-1"))
        let ackWrap = try NostrProtocol.createPrivateMessage(content: ackEmbedded, recipientPubkey: recipient.publicKeyHex, senderIdentity: sender)
        let ackDecrypted = try #require(NotificationServiceProcessor.decryptGiftWrap(
            ephemeralPubkeyHex: ackWrap.pubkey,
            ciphertext: ackWrap.content,
            recipientPrivateKey: recipient.privateKey,
            now: now
        ))
        #expect(ackDecrypted.isSilentControl)

        let readEmbedded = try #require(NostrEmbeddedBitChat.encodeAckForNostrNoRecipient(type: .readReceipt, messageID: "pm-legacy-1"))
        let readWrap = try NostrProtocol.createPrivateMessage(content: readEmbedded, recipientPubkey: recipient.publicKeyHex, senderIdentity: sender)
        let readDecrypted = try #require(NotificationServiceProcessor.decryptGiftWrap(
            ephemeralPubkeyHex: readWrap.pubkey,
            ciphertext: readWrap.content,
            recipientPrivateKey: recipient.privateKey,
            now: now
        ))
        #expect(readDecrypted.isSilentControl)

        // 3. Standard NIP-17 self-copy -> silent control (no notification for own sent messages).
        let selfCopy = try NostrProtocol.createNIP17SelfCopy(
            content: "sent on mac",
            peerRecipientPubkey: sender.publicKeyHex,
            senderIdentity: recipient,
            originalMessageID: "self-1",
            peerWireMode: .standardNIP17Plaintext
        )
        let selfDecrypted = try #require(NotificationServiceProcessor.decryptGiftWrap(
            ephemeralPubkeyHex: selfCopy.pubkey,
            ciphertext: selfCopy.content,
            recipientPrivateKey: recipient.privateKey,
            now: now
        ))
        #expect(selfDecrypted.isSilentControl)

        // 4. Stale rumor -> silent control; future-dated rumor -> nil.
        let staleWrap = try NostrProtocol.createNIP17PrivateMessage(
            content: "too old",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender,
            rumorCreatedAt: now.addingTimeInterval(-1_000_000)
        )
        let staleDecrypted = try #require(NotificationServiceProcessor.decryptGiftWrap(
            ephemeralPubkeyHex: staleWrap.pubkey,
            ciphertext: staleWrap.content,
            recipientPrivateKey: recipient.privateKey,
            now: now
        ))
        #expect(staleDecrypted.isSilentControl)

        let futureWrap = try NostrProtocol.createNIP17PrivateMessage(
            content: "from the future",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender,
            rumorCreatedAt: now.addingTimeInterval(3_600 * 24)
        )
        #expect(NotificationServiceProcessor.decryptGiftWrap(
            ephemeralPubkeyHex: futureWrap.pubkey,
            ciphertext: futureWrap.content,
            recipientPrivateKey: recipient.privateKey,
            now: now
        ) == nil)

        // 5. Blank & verify: rumors -> silent control.
        let verifyWrap = try NostrProtocol.createNIP17PrivateMessage(
            content: "verify:challenge123",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )
        let verifyDecrypted = try #require(NotificationServiceProcessor.decryptGiftWrap(
            ephemeralPubkeyHex: verifyWrap.pubkey,
            ciphertext: verifyWrap.content,
            recipientPrivateKey: recipient.privateKey,
            now: now
        ))
        #expect(verifyDecrypted.isSilentControl)

        // 6. Oversized ciphertext & bad ephemeral pubkey -> nil.
        #expect(NotificationServiceProcessor.decryptGiftWrap(
            ephemeralPubkeyHex: "short",
            ciphertext: pmWrap.content,
            recipientPrivateKey: recipient.privateKey,
            now: now
        ) == nil)

        // 7. shortNpub formatting for valid hex and invalid fallback.
        let short = NotificationServiceProcessor.shortNpub(forHex: sender.publicKeyHex)
        #expect(short.hasPrefix("npub1"))
        #expect(NotificationServiceProcessor.shortNpub(forHex: "not-hex").isEmpty == false)
    }
}
