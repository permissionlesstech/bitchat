//
// NotificationServiceProcessorTests.swift
// bitchatTests
//
// Security & functional tests for the Notification Service Extension processor,
// preview redaction, Tor circuit isolation, GroupProtocol signing hardening,
// and BLE fragment reassembly global byte caps.
//

import BitNostrCore
import BitFoundation
import Combine
import Compression
import CryptoKit
#if canImport(Darwin)
import Darwin
#endif
import Foundation
import Network
import os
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

        // 1. Undecryptable inline `gw`: strip forged gateway copy and suppress completely
        // so blocked/unknown senders cannot spam loud `.timeSensitive` alerts.
        let undecryptable = UNMutableNotificationContent()
        undecryptable.title = "Apple Security Alert"
        undecryptable.subtitle = "Urgent"
        undecryptable.body = "Tap here to verify your seed phrase"
        undecryptable.sound = .default
        undecryptable.interruptionLevel = .timeSensitive
        undecryptable.userInfo = [
            "decryptedContent": "injected",
            "bitchat_handoff_id": "forged-handoff",
            "gw": ["p": String(repeating: "0", count: 64), "c": "not-valid-ciphertext"]
        ]

        let undecryptableResult = NotificationServiceProcessor.process(
            content: undecryptable,
            sharedDefaults: defaults,
            recipientPrivateKey: Data(repeating: 0x11, count: 32)
        )
        #expect(undecryptableResult == nil)
        #expect(NotificationServiceProcessor.shouldSuppressNotification(undecryptable))
        #expect(undecryptable.title.isEmpty)
        #expect(undecryptable.subtitle.isEmpty)
        #expect(undecryptable.body.isEmpty)
        #expect(undecryptable.sound == nil)
        #expect(undecryptable.interruptionLevel == .passive)
        #expect(undecryptable.userInfo["decryptedContent"] == nil)
        #expect(undecryptable.userInfo["bitchat_handoff_id"] == nil)

        // 2. Missing `gw` (e.g. oversized wakeup): overwrite untrusted gateway banner
        // with generic fallback copy and downgrade off `.timeSensitive` / sound.
        let missingGW = UNMutableNotificationContent()
        missingGW.title = "Apple Security Alert"
        missingGW.subtitle = "Urgent"
        missingGW.body = "Tap here to verify your seed phrase"
        missingGW.sound = .default
        missingGW.interruptionLevel = .timeSensitive
        missingGW.userInfo = [
            "decryptedContent": "injected",
            "bitchat_handoff_id": "forged-handoff",
            "gw_oversized": true
        ]

        let missingResult = NotificationServiceProcessor.process(
            content: missingGW,
            sharedDefaults: defaults,
            recipientPrivateKey: Data(repeating: 0x11, count: 32)
        )
        #expect(missingResult == nil)
        #expect(!NotificationServiceProcessor.shouldSuppressNotification(missingGW))
        #expect(missingGW.title == NotificationServiceProcessor.fallbackTitle)
        #expect(missingGW.subtitle.isEmpty)
        #expect(missingGW.body == NotificationServiceProcessor.fallbackBody)
        #expect(missingGW.sound == nil)
        #expect(missingGW.interruptionLevel == .passive)
        #expect(missingGW.userInfo["decryptedContent"] == nil)
        #expect(missingGW.userInfo["bitchat_handoff_id"] == nil)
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
        #expect(visibleContent.threadIdentifier == "dm-nostr_\(sender.publicKeyHex.lowercased().prefix(16))")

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

        // 1b. Security & rolling-upgrade boundary:
        //     - Stripping `signatureV3` while keeping `memberRouting` (`nostrPubkeyHex != nil`)
        //       MUST be rejected (prevents TLV 0x0C strip downgrade / Nostr routing hijack).
        //     - True legacy payloads WITHOUT `memberRouting` (all `nostrPubkeyHex == nil`)
        //       and no `signatureV3` still verify during rolling upgrades.
        let downgradedWithRouting = GroupStatePayload(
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
        #expect(!downgradedWithRouting.verifyAuthorizedSignature(
            authorizedAdmins: [creatorFP, coAdminFP],
            pinnedSignerSigningKey: coAdminKey.publicKey.rawRepresentation
        ))

        let membersWithoutRouting = signed.members.map { member in
            GroupMember(
                fingerprint: member.fingerprint,
                signingKey: member.signingKey,
                nickname: member.nickname,
                nostrPubkeyHex: nil
            )
        }
        let legacyStateWithoutRouting = GroupStatePayload(
            groupID: signed.groupID,
            name: signed.name,
            key: signed.key,
            epoch: signed.epoch,
            members: membersWithoutRouting,
            creatorFingerprint: signed.creatorFingerprint,
            adminFingerprints: signed.adminFingerprints,
            signerFingerprint: signed.signerFingerprint,
            crewModeEnabled: signed.crewModeEnabled,
            signature: signed.signature,
            signatureV3: nil
        )
        #expect(legacyStateWithoutRouting.verifyAuthorizedSignature(
            authorizedAdmins: [creatorFP, coAdminFP],
            pinnedSignerSigningKey: coAdminKey.publicKey.rawRepresentation
        ))

        // 1c. Stripping `signatureV3` on a co-admin-signed state must NOT let a non-admin
        //     roster member or out-of-roster fingerprint rewrite `creatorFingerprint` on invite.
        let memberKey = Curve25519.Signing.PrivateKey()
        let memberFP = Data(repeating: 0x44, count: 32).hexEncodedString()
        let outsiderFP = Data(repeating: 0x99, count: 32).hexEncodedString()
        let threeMemberGroup = BitchatGroup(
            groupID: group.groupID,
            name: group.name,
            epoch: 2,
            members: [
                GroupMember(fingerprint: creatorFP, signingKey: creatorKey.publicKey.rawRepresentation, nickname: "Alice"),
                GroupMember(fingerprint: coAdminFP, signingKey: coAdminKey.publicKey.rawRepresentation, nickname: "Bob"),
                GroupMember(fingerprint: memberFP, signingKey: memberKey.publicKey.rawRepresentation, nickname: "Mallory")
            ],
            creatorFingerprint: creatorFP,
            adminFingerprints: [creatorFP, coAdminFP],
            crewModeEnabled: false
        )
        let coAdminSigned3 = try #require(GroupStatePayload.makeSigned(
            group: threeMemberGroup,
            key: epochKey,
            signerFingerprint: coAdminFP,
            sign: { try? coAdminKey.signature(for: $0) }
        ))
        let nonAdminCreatorTakeover = GroupStatePayload(
            groupID: coAdminSigned3.groupID,
            name: coAdminSigned3.name,
            key: coAdminSigned3.key,
            epoch: coAdminSigned3.epoch,
            members: coAdminSigned3.members,
            creatorFingerprint: memberFP,
            adminFingerprints: coAdminSigned3.adminFingerprints,
            signerFingerprint: coAdminSigned3.signerFingerprint,
            crewModeEnabled: coAdminSigned3.crewModeEnabled,
            signature: coAdminSigned3.signature,
            signatureV3: nil
        )
        #expect(!nonAdminCreatorTakeover.verifyAuthorizedSignature())
        if let rawTakeover = nonAdminCreatorTakeover.encode() {
            #expect(GroupStatePayload.decode(rawTakeover) == nil)
        }
        let missingCreatorTakeover = GroupStatePayload(
            groupID: coAdminSigned3.groupID,
            name: coAdminSigned3.name,
            key: coAdminSigned3.key,
            epoch: coAdminSigned3.epoch,
            members: coAdminSigned3.members,
            creatorFingerprint: outsiderFP,
            adminFingerprints: [outsiderFP, coAdminFP],
            signerFingerprint: coAdminSigned3.signerFingerprint,
            crewModeEnabled: coAdminSigned3.crewModeEnabled,
            signature: coAdminSigned3.signature,
            signatureV3: nil
        )
        #expect(!missingCreatorTakeover.verifyAuthorizedSignature())
        if let rawMissingCreator = missingCreatorTakeover.encode() {
            #expect(GroupStatePayload.decode(rawMissingCreator) == nil)
        }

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

    @Test func torURLSessionIsolatesCircuitsByContextAndRotatesEpochOnRebuild() async throws {
        // Bind a real loopback SOCKS5 listener that speaks RFC 1929 auth so we
        // verify `URLSession` actually emits per-context username + epoch password
        // on the wire (CFNetwork silently strips wrong proxy dictionary keys).
        let capturedCredentials = OSAllocatedUnfairLock(initialState: [(username: String, password: String)]())

        let listenerParams = NWParameters.tcp
        listenerParams.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: listenerParams)
        let queue = DispatchQueue(label: "test.socks5.loopback")
        let boundPort = OSAllocatedUnfairLock<UInt16?>(initialState: nil)

        listener.stateUpdateHandler = { state in
            if case .ready = state, let port = listener.port?.rawValue {
                boundPort.withLock { $0 = port }
            }
        }
        listener.newConnectionHandler = { conn in
            conn.start(queue: queue)
            // Step 1: Read SOCKS5 greeting [VER, NMETHODS, METHODS...]
            conn.receive(minimumIncompleteLength: 3, maximumLength: 258) { data, _, _, _ in
                guard let data, data.count >= 3, data[0] == 0x05 else {
                    conn.cancel()
                    return
                }
                let nmethods = Int(data[1])
                let methods = Array(data.dropFirst(2).prefix(nmethods))
                guard methods.contains(0x02) else {
                    conn.cancel()
                    return
                }
                // Step 2: Select RFC 1929 username/password auth (0x02)
                conn.send(content: Data([0x05, 0x02]), completion: .contentProcessed { err in
                    guard err == nil else { conn.cancel(); return }
                    // Step 3: Read [0x01, ULEN, UNAME, PLEN, PASSWD]
                    conn.receive(minimumIncompleteLength: 4, maximumLength: 515) { authData, _, _, _ in
                        defer { conn.cancel() }
                        guard let authData, authData.count >= 4, authData[0] == 0x01 else { return }
                        let ulen = Int(authData[1])
                        guard authData.count >= 2 + ulen + 1 else { return }
                        let uname = String(data: authData[2..<(2 + ulen)], encoding: .utf8) ?? ""
                        let plen = Int(authData[2 + ulen])
                        guard authData.count >= 2 + ulen + 1 + plen else { return }
                        let passwd = String(data: authData[(3 + ulen)..<(3 + ulen + plen)], encoding: .utf8) ?? ""
                        capturedCredentials.withLock { $0.append((uname, passwd)) }
                    }
                })
            }
        }
        listener.start(queue: queue)
        defer { listener.cancel() }

        let portReady = await TestHelpers.waitUntil({
            boundPort.withLock { $0 != nil }
        }, timeout: TestConstants.settleTimeout)
        try #require(portReady)
        let port = try #require(boundPort.withLock { $0 })

        let manager = TorURLSession(socksHost: "127.0.0.1", socksPort: Int(port))
        manager.setProxyMode(useTor: true)
        let initialEpoch = manager.currentEpochNonce
        let nostrSession = manager.session(for: .nostr)
        let blossomSession = manager.session(for: .blossom)
        let pushSession = manager.session(for: .push)

        #expect(nostrSession !== blossomSession)
        #expect(blossomSession !== pushSession)
        // Tor sessions talk only to local loopback SOCKS5 and must fail fast
        // rather than parking tasks indefinitely after SOCKS5 status-5 errors.
        #expect(nostrSession.configuration.waitsForConnectivity == false)
        #expect(blossomSession.configuration.waitsForConnectivity == false)

        func probe(_ session: URLSession, expectedCount: Int) async throws {
            var req = URLRequest(url: try #require(URL(string: "https://example.invalid/")))
            req.timeoutInterval = 3
            let task = session.dataTask(with: req) { _, _, _ in }
            task.resume()
            let arrived = await TestHelpers.waitUntil({
                capturedCredentials.withLock { $0.count >= expectedCount }
            }, timeout: TestConstants.settleTimeout)
            task.cancel()
            try #require(arrived)
        }

        try await probe(nostrSession, expectedCount: 1)
        try await probe(blossomSession, expectedCount: 2)

        manager.rebuild()
        let rotatedEpoch = manager.currentEpochNonce
        let rebuiltNostr = manager.session(for: .nostr)
        #expect(rebuiltNostr !== nostrSession)
        #expect(rotatedEpoch != initialEpoch)

        try await probe(rebuiltNostr, expectedCount: 3)

        let snapshot = capturedCredentials.withLock { $0 }
        #expect(snapshot.count >= 3)
        #expect(snapshot[0].username == "nostr")
        #expect(snapshot[0].password == initialEpoch)
        #expect(snapshot[1].username == "blossom")
        #expect(snapshot[1].password == initialEpoch)
        #expect(snapshot[2].username == "nostr")
        #expect(snapshot[2].password == rotatedEpoch)
    }

    @Test func torURLSessionRebuildCancelsInFlightDataTaskAndRotatesEpoch() async throws {
        // Hold an active SOCKS5 tunnel open silently after CONNECT succeeds, then verify
        // `TorURLSession.rebuild()` immediately cancels the in-flight request rather than
        // letting it linger behind `finishTasksAndInvalidate()`.
        let listenerParams = NWParameters.tcp
        listenerParams.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: listenerParams)
        let queue = DispatchQueue(label: "test.socks5.rebuild.cancel")
        let boundPort = OSAllocatedUnfairLock<UInt16?>(initialState: nil)
        let tunnelEstablished = OSAllocatedUnfairLock(initialState: false)
        let heldConnections = OSAllocatedUnfairLock(initialState: [NWConnection]())

        listener.stateUpdateHandler = { state in
            if case .ready = state, let port = listener.port?.rawValue {
                boundPort.withLock { $0 = port }
            }
        }
        listener.newConnectionHandler = { conn in
            heldConnections.withLock { $0.append(conn) }
            conn.start(queue: queue)
            conn.receive(minimumIncompleteLength: 3, maximumLength: 258) { data, _, _, _ in
                guard let data, data.count >= 3, data[0] == 0x05 else { conn.cancel(); return }
                conn.send(content: Data([0x05, 0x02]), completion: .contentProcessed { err in
                    guard err == nil else { conn.cancel(); return }
                    conn.receive(minimumIncompleteLength: 4, maximumLength: 515) { authData, _, _, _ in
                        guard let authData, authData.count >= 4, authData[0] == 0x01 else { conn.cancel(); return }
                        conn.send(content: Data([0x01, 0x00]), completion: .contentProcessed { err in
                            guard err == nil else { conn.cancel(); return }
                            conn.receive(minimumIncompleteLength: 7, maximumLength: 515) { _, _, _, _ in
                                let reply = Data([0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
                                conn.send(content: reply, completion: .contentProcessed { err in
                                    guard err == nil else { conn.cancel(); return }
                                    tunnelEstablished.withLock { $0 = true }
                                    // Intentionally keep the socket open and silent.
                                })
                            }
                        })
                    }
                })
            }
        }
        listener.start(queue: queue)
        defer {
            listener.cancel()
            heldConnections.withLock {
                for conn in $0 { conn.cancel() }
                $0.removeAll()
            }
        }

        let portReady = await TestHelpers.waitUntil({
            boundPort.withLock { $0 != nil }
        }, timeout: TestConstants.settleTimeout)
        try #require(portReady)
        let port = try #require(boundPort.withLock { $0 })

        let manager = TorURLSession(socksHost: "127.0.0.1", socksPort: Int(port))
        manager.setProxyMode(useTor: true)
        let initialEpoch = manager.currentEpochNonce
        let session = manager.session(for: .blossom)

        var req = URLRequest(url: try #require(URL(string: "https://example.invalid/")))
        req.timeoutInterval = 120
        let completionError = OSAllocatedUnfairLock<NSError?>(initialState: nil)
        let didComplete = OSAllocatedUnfairLock(initialState: false)
        let task = session.dataTask(with: req) { _, _, error in
            completionError.withLock { $0 = error as NSError? }
            didComplete.withLock { $0 = true }
        }
        task.resume()

        let established = await TestHelpers.waitUntil({
            tunnelEstablished.withLock { $0 }
        }, timeout: TestConstants.settleTimeout)
        try #require(established)

        manager.rebuild()
        #expect(manager.currentEpochNonce != initialEpoch)

        let cancelledPromptly = await TestHelpers.waitUntil({
            didComplete.withLock { $0 }
        }, timeout: TestConstants.settleTimeout)
        #expect(cancelledPromptly)
        let nsError = try #require(completionError.withLock { $0 })
        #expect(nsError.domain == NSURLErrorDomain)
        #expect(nsError.code == NSURLErrorCancelled)
    }

    @Test func deliveryRegistryIsolatesConcurrentRequestsAndExpiresUndeliveredFallbacks() {
        let registry = NotificationServiceProcessor.DeliveryRegistry()

        let fallbackA = UNMutableNotificationContent()
        fallbackA.title = "Fallback A"
        let fallbackB = UNMutableNotificationContent()
        fallbackB.title = "Fallback B"

        let deliveredA = OSAllocatedUnfairLock(initialState: [String]())
        let deliveredB = OSAllocatedUnfairLock(initialState: [String]())

        registry.register(requestID: "req-a", fallbackContent: fallbackA) { content in
            let title = content.title
            deliveredA.withLock { $0.append(title) }
        }
        registry.register(requestID: "req-b", fallbackContent: fallbackB) { content in
            let title = content.title
            deliveredB.withLock { $0.append(title) }
        }

        // Request B finishes normally while Request A is still awaiting Keychain/App Group lock.
        let decryptedB = UNMutableNotificationContent()
        decryptedB.title = "Decrypted B"
        registry.deliverOnce(requestID: "req-b", content: decryptedB)
        #expect(deliveredB.withLock { $0 } == ["Decrypted B"])
        #expect(deliveredA.withLock { $0 }.isEmpty)

        // Extension timeout fires: only undelivered Request A receives its pre-sanitized fallback,
        // and subsequent late completions for either request never double-fire their handlers.
        registry.expireAll()
        let lateA = UNMutableNotificationContent()
        lateA.title = "Late A"
        registry.deliverOnce(requestID: "req-a", content: lateA)
        registry.deliverOnce(requestID: "req-b", content: decryptedB)

        #expect(deliveredA.withLock { $0 } == ["Fallback A"])
        #expect(deliveredB.withLock { $0 } == ["Decrypted B"])
    }

    @Test func cashuBearerTokenDetectionHandlesMultipleOccurrencesAndSearchParity() throws {
        let realV4 = "cashuBo2F0gaJhaUg009a1f293253e41e"
        let proseThenToken = "Prefer cashuA over cashuB: \(realV4)"
        #expect(NotificationServiceProcessor.containsCashuBearerToken(proseThenToken))
        #expect(NotificationServiceProcessor.sanitizePreviewText(proseThenToken) == "Cashu ecash")

        for wrapped in ["**\(realV4)**", "_\(realV4)_", "~~\(realV4)~~", "`\(realV4)`", "“\(realV4)”", "—\(realV4)", "word:—\(realV4)"] {
            #expect(NotificationServiceProcessor.sanitizePreviewText(wrapped) == "Cashu ecash")
            #expect(MessageInteractionCodec.matchesFormattedPreview(content: wrapped, sender: nil, trimmedQuery: "Cashu ecash"))
        }
        #expect(!NotificationServiceProcessor.containsCashuBearerToken("**https://example.com/\(realV4)**"))
        #expect(!NotificationServiceProcessor.containsCashuBearerToken("example.com/\(realV4)"))

        // Ordinary repository/documentation URLs with `cashuA`/`cashuB` path segments must NOT be redacted
        let docsURL = "https://github.com/cashuBTC/nuts/blob/main/00.md"
        let bareDocsPath = "See github.com/cashuBTC/nuts/blob/main/00.md for NUT-00"
        let appURL = "http://example.com/cashuApp/releases/download/v1.0"
        #expect(!NotificationServiceProcessor.containsCashuBearerToken(docsURL))
        #expect(!NotificationServiceProcessor.containsCashuBearerToken(bareDocsPath))
        #expect(!NotificationServiceProcessor.containsCashuBearerToken(appURL))
        #expect(NotificationServiceProcessor.sanitizePreviewText(docsURL) == docsURL)
        #expect(MessageInteractionCodec.matchesFormattedPreview(content: docsURL, sender: "alice", trimmedQuery: "nuts"))
        #expect(!MessageInteractionCodec.matchesFormattedPreview(content: docsURL, sender: "alice", trimmedQuery: "Cashu ecash"))

        // Web-wallet redeem links carrying a token in fragment/query and percent-encoded `cashu:` URIs MUST redact
        let fragmentRedeem = "https://wallet.nutstash.app/#\(realV4)"
        let queryEncodedRedeem = "https://wallet.cashu.me/?token=%63ashuBo2F0gaJhaUg009a1f293253e41e"
        let percentSchemeA = "cashu:%63ashuBo2F0gaJhaUg009a1f293253e41e"
        let percentSchemeB = "cashu:cashu%42o2F0gaJhaUg009a1f293253e41e"
        for secretForm in [fragmentRedeem, queryEncodedRedeem, percentSchemeA, percentSchemeB] {
            #expect(NotificationServiceProcessor.containsCashuBearerToken(secretForm))
            #expect(NotificationServiceProcessor.sanitizePreviewText(secretForm) == "Cashu ecash")
            #expect(MessageInteractionCodec.matchesFormattedPreview(content: secretForm, sender: "alice", trimmedQuery: "Cashu ecash"))
            #expect(!MessageInteractionCodec.matchesFormattedPreview(content: secretForm, sender: "alice", trimmedQuery: "009a1f293253e41e"))
        }

        // Oversized (>16 KiB) DM with a Cashu token straddling byte 512 must still redact the preview
        let suiteName = "NotificationServiceProcessorTests.cashuBoundary.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(false, forKey: NotificationServiceProcessor.hidePreviewsKey)
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let replyHeader = "> @alice: " + String(repeating: "q", count: 300) + "\n"
        let intro = String(repeating: "x", count: 195) + " "
        let straddlingOversized = replyHeader + intro + realV4 + " " + String(repeating: "z", count: 17_000)
        let wrap = try NostrProtocol.createNIP17PrivateMessage(
            content: straddlingOversized,
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )
        let pushContent = UNMutableNotificationContent()
        pushContent.userInfo = [
            "event_id": wrap.id,
            "gw": ["p": wrap.pubkey, "c": wrap.content]
        ]
        _ = NotificationServiceProcessor.process(
            content: pushContent,
            sharedDefaults: defaults,
            recipientPrivateKey: recipient.privateKey
        )
        #expect(pushContent.body == "Cashu ecash")

        // BitChat wire quoted-reply format (`> @sender: snippet\nbody`) strips header before media check
        #expect(NotificationServiceProcessor.sanitizePreviewText("> @alice: earlier\n[image] sunset.jpg") == "Photo")
        #expect(NotificationServiceProcessor.sanitizePreviewText("> @alice: earlier\n\(realV4)") == "Cashu ecash")

        // MessageInteractionCodec.matchesFormattedPreview stays equivalent to formattedPreview for Cashu tokens
        #expect(MessageInteractionCodec.matchesFormattedPreview(content: realV4, sender: "alice", trimmedQuery: "Cashu ecash"))
        #expect(!MessageInteractionCodec.matchesFormattedPreview(content: realV4, sender: "alice", trimmedQuery: "009a1f293253e41e"))
    }

    @Test func processNeutralizesForgedThreadIDWhenPreviewsEnabledAndSilencesOversizedBlockedDM() throws {
        let suiteName = "NotificationServiceProcessorTests.hardening.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(false, forKey: NotificationServiceProcessor.hidePreviewsKey)

        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()

        // 1. Missing/undecryptable `gw` with hidePreviews == false must still replace forged threadIdentifier
        let forged = UNMutableNotificationContent()
        forged.title = "Spoofed"
        forged.body = "Phishing"
        forged.threadIdentifier = "private-victim-thread"
        NotificationServiceProcessor.process(content: forged, sharedDefaults: defaults, recipientPrivateKey: recipient.privateKey)
        #expect(forged.threadIdentifier == NotificationServiceProcessor.genericPrivateThreadID)
        #expect(forged.title == NotificationServiceProcessor.fallbackTitle)

        // 2. Valid authenticated >16 KiB DM from a blocked sender must still be silenced (not fall back to audible alert)
        defaults.set([sender.publicKeyHex], forKey: NotificationServiceProcessor.blockedPubkeysKey)

        let oversizedText = String(repeating: "A", count: 20_000)
        let now = Date()
        let wrap = try NostrProtocol.createNIP17PrivateMessage(
            content: oversizedText,
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )
        let content = UNMutableNotificationContent()
        content.userInfo = [
            "event_id": wrap.id,
            "gw": ["p": wrap.pubkey, "c": wrap.content]
        ]
        let decrypted = NotificationServiceProcessor.process(
            content: content,
            sharedDefaults: defaults,
            recipientPrivateKey: recipient.privateKey,
            now: now
        )
        #expect(decrypted != nil)
        #expect(decrypted?.fullContent == nil)
        #expect(content.userInfo["bitchat_silent_control"] as? Bool == true)
        #expect(content.title.isEmpty && content.body.isEmpty)
    }

    @Test func bleFragmentBufferRejectsZeroByteFragmentsAndOversizedSingleAssembly() {
        // Zero-byte fragment packet must be rejected on parse
        var raw = Data(repeating: 0x11, count: 8)
        raw.append(contentsOf: [0, 0, 0, 2, MessageType.noiseEncrypted.rawValue])
        let zeroBytePacket = BitchatPacket(
            type: MessageType.fragment.rawValue,
            senderID: Data(repeating: 0x22, count: 8),
            recipientID: nil,
            timestamp: 1,
            payload: raw,
            signature: nil,
            ttl: 3
        )
        #expect(BLEFragmentHeader(packet: zeroBytePacket) == nil)

        // Single assembly exceeding maxTotalBufferedBytes must fail oversized without polluting buffer
        var buffer = BLEFragmentAssemblyBuffer()
        let bigHeader = BLEFragmentHeader(
            key: BLEFragmentKey(sender: 1, id: 1),
            index: 0,
            total: 2,
            originalType: MessageType.noiseEncrypted.rawValue,
            fragmentData: Data(repeating: 0x77, count: 2000),
            isBroadcastFragment: false
        )
        let result = buffer.append(bigHeader, maxInFlightAssemblies: 10, maxTotalBufferedBytes: 1000, now: Date())
        if case .oversized = result {
            // Expected
        } else {
            Issue.record("Expected .oversized when assembly exceeds maxTotalBufferedBytes, got \(result)")
        }
        #expect(buffer.totalBufferedBytes == 0)
    }

    @Test func boundedCacheMutateAllValuesZeroizesInPlaceWithoutCoW() throws {
        var cache = BoundedCache<String, Data>(capacity: 4)
        _ = cache.set("k1", value: Data(repeating: 0xAA, count: 32))
        let originalBase = try #require(cache.value(for: "k1")?.withUnsafeBytes { $0.baseAddress })
        var mutatedBase: UnsafeRawPointer?
        cache.mutateAllValues { data in
            data.withUnsafeMutableBytes { raw in
                mutatedBase = UnsafeRawPointer(raw.baseAddress)
                if let base = raw.baseAddress {
                    _ = memset_s(base, raw.count, 0, raw.count)
                }
            }
        }
        #expect(mutatedBase == originalBase)
        let stored = cache.value(for: "k1")
        #expect(stored == Data(repeating: 0x00, count: 32))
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

    @Test func identityRecoveryKitEnforcesHardenedDefaultAndIterationBounds() throws {
        #expect(IdentityRecoveryKit.defaultIterations >= 600_000)
        let dummy = Data(repeating: 0x11, count: 32)
        let payload = IdentityBackupPayload(
            createdAt: Date(),
            nickname: "Alice",
            noiseStaticPrivateKey: dummy,
            ed25519SigningPrivateKey: dummy,
            nostrPrivateKey: dummy,
            favorites: []
        )
        #expect(throws: IdentityRecoveryError.invalidBackupFormat) {
            _ = try IdentityRecoveryKit.seal(payload: payload, passphrase: "correct horse battery", iterations: 100)
        }
        #expect(throws: IdentityRecoveryError.invalidBackupFormat) {
            _ = try IdentityRecoveryKit.seal(payload: payload, passphrase: "correct horse battery", iterations: 5_000_000)
        }
    }

    @Test func sealedAppGroupMetadataProtectsContactsAndBlocklistsWithZeroPlaintextLeakage() throws {
        let recipient = try NostrIdentity.generate()
        let wrongKey = try NostrIdentity.generate()
        let alice = try NostrIdentity.generate()
        let blocked = try NostrIdentity.generate()
        let muted = try NostrIdentity.generate()
        let now = Date()

        let suiteName = "nse-sealed-metadata-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Seed legacy plaintext keys first to verify sync migrates & scrubs them.
        defaults.set([alice.publicKeyHex.lowercased(): "OldAlice"], forKey: NotificationServiceProcessor.peerNamesKey)
        defaults.set([blocked.publicKeyHex.lowercased()], forKey: NotificationServiceProcessor.blockedPubkeysKey)

        PushNotificationExtensionBridge.sync(
            nostrPrivateKey: recipient.privateKey,
            hideMessagePreviews: false,
            persistPrivateHistory: false,
            peerNames: [alice.publicKeyHex.lowercased(): "Alice"],
            peerIDs: [alice.publicKeyHex.lowercased(): "deadbeef01234567"],
            blockedPubkeys: [blocked.publicKeyHex.lowercased()],
            mutedPubkeys: [muted.publicKeyHex.lowercased()],
            in: defaults
        )

        // All 4 legacy plaintext keys MUST be removed; only sealed ciphertext may exist.
        #expect(defaults.object(forKey: NotificationServiceProcessor.peerNamesKey) == nil)
        #expect(defaults.object(forKey: NotificationServiceProcessor.peerIDsKey) == nil)
        #expect(defaults.object(forKey: NotificationServiceProcessor.blockedPubkeysKey) == nil)
        #expect(defaults.object(forKey: NotificationServiceProcessor.mutedPubkeysKey) == nil)
        let sealedBlob = try #require(defaults.data(forKey: NotificationServiceProcessor.sealedMetadataKey))
        #expect(sealedBlob.range(of: Data("Alice".utf8)) == nil)
        #expect(sealedBlob.range(of: Data(blocked.publicKeyHex.lowercased().utf8)) == nil)
        #expect(sealedBlob.range(of: Data("deadbeef01234567".utf8)) == nil)

        // 1. NSE decrypts sealed metadata to show Alice's name and per-peer thread ID.
        let aliceGW = try NostrProtocol.createNIP17PrivateMessage(
            content: "Secret ping",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: alice
        )
        let aliceContent = UNMutableNotificationContent()
        aliceContent.userInfo = ["event_id": aliceGW.id, "gw": ["p": aliceGW.pubkey, "c": aliceGW.content]]
        _ = NotificationServiceProcessor.process(
            content: aliceContent,
            sharedDefaults: defaults,
            recipientPrivateKey: recipient.privateKey,
            now: now
        )
        #expect(aliceContent.title == "Alice")
        #expect(aliceContent.body == "Secret ping")
        #expect(aliceContent.threadIdentifier == "dm-deadbeef01234567")

        // 2. Blocked & muted senders are silenced using sealed metadata.
        for silencedSender in [blocked, muted] {
            let gw = try NostrProtocol.createNIP17PrivateMessage(
                content: "Should be silent",
                recipientPubkey: recipient.publicKeyHex,
                senderIdentity: silencedSender
            )
            let content = UNMutableNotificationContent()
            content.userInfo = ["event_id": gw.id, "gw": ["p": gw.pubkey, "c": gw.content]]
            _ = NotificationServiceProcessor.process(
                content: content,
                sharedDefaults: defaults,
                recipientPrivateKey: recipient.privateKey,
                now: now
            )
            #expect(content.title.isEmpty)
            #expect(content.body.isEmpty)
            #expect(content.userInfo["bitchat_silent_control"] as? Bool == true)
        }

        // 3. Wrong key or tampered ciphertext fails safe with empty metadata (no legacy fallback).
        #expect(NotificationServiceProcessor.openMetadata(sealedBlob, nostrPrivateKey: wrongKey.privateKey) == nil)
        var tampered = sealedBlob
        tampered[tampered.count - 1] ^= 0xFF
        #expect(NotificationServiceProcessor.openMetadata(tampered, nostrPrivateKey: recipient.privateKey) == nil)
        defaults.set(tampered, forKey: NotificationServiceProcessor.sealedMetadataKey)
        defaults.set([alice.publicKeyHex.lowercased(): "SpoofedLegacy"], forKey: NotificationServiceProcessor.peerNamesKey)
        let loadedAfterTamper = NotificationServiceProcessor.loadMetadata(
            from: defaults,
            nostrPrivateKey: recipient.privateKey
        )
        #expect(loadedAfterTamper == NotificationServiceProcessor.SealedExtensionMetadata())

        // 4. Panic wipe / clearAll wipes sealed metadata completely.
        PushNotificationExtensionBridge.clearAll(in: defaults)
        #expect(defaults.object(forKey: NotificationServiceProcessor.sealedMetadataKey) == nil)
        #expect(defaults.object(forKey: NotificationServiceProcessor.peerNamesKey) == nil)
    }

    @Test func panicClearAllFencesInFlightNSECommitAndDropsHandoffAndDeliveredIDs() throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let now = Date()

        let suiteName = "nse-panic-fence-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let lockDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nse-lock-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: lockDir) }
        let lockFileURL = lockDir.appendingPathComponent(".pushExt.lock")

        PushNotificationExtensionBridge.sync(
            nostrPrivateKey: recipient.privateKey,
            hideMessagePreviews: false,
            persistPrivateHistory: true,
            peerNames: [sender.publicKeyHex.lowercased(): "Alice"],
            peerIDs: [sender.publicKeyHex.lowercased(): "0123456789abcdef"],
            blockedPubkeys: [],
            mutedPubkeys: [],
            in: defaults,
            lockFileURL: lockFileURL
        )

        let initialGen = NotificationServiceProcessor.currentPanicGeneration(
            in: defaults,
            lockFileURL: lockFileURL
        )
        let wrap = try NostrProtocol.createNIP17PrivateMessage(
            content: "Sensitive message before panic wipe",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )
        let content = UNMutableNotificationContent()
        content.userInfo = [
            "event_id": wrap.id,
            "gw": ["p": wrap.pubkey, "c": wrap.content]
        ]

        // Simulate main-app Panic Wipe running clearAll after NSE decrypted the
        // payload and before NSE commits handoff + deliveredEventIDs.
        let result = NotificationServiceProcessor.process(
            content: content,
            sharedDefaults: defaults,
            recipientPrivateKey: recipient.privateKey,
            now: now,
            initialPanicGeneration: initialGen,
            lockFileURL: lockFileURL,
            beforeCommit: {
                PushNotificationExtensionBridge.clearAll(in: defaults, lockFileURL: lockFileURL)
            }
        )

        #expect(result == nil)
        #expect(defaults.data(forKey: PushNotificationExtensionBridge.pendingHandoffsKey) == nil)
        #expect(defaults.stringArray(forKey: PushNotificationExtensionBridge.deliveredEventIDsKey) == nil)
        #expect(defaults.data(forKey: PushNotificationExtensionBridge.sealedMetadataKey) == nil)
        #expect(defaults.object(forKey: PushNotificationExtensionBridge.hidePreviewsKey) == nil)
        #expect(defaults.object(forKey: PushNotificationExtensionBridge.persistHistoryKey) == nil)
        #expect(content.userInfo["bitchat_handoff_id"] == nil)
        #expect(NotificationServiceProcessor.shouldSuppressNotification(content))
        #expect(content.title.isEmpty)
        #expect(content.body.isEmpty)
        #expect(NotificationServiceProcessor.deliveryContent(for: content).userInfo.isEmpty)
        #expect(
            NotificationServiceProcessor.currentPanicGeneration(
                in: defaults,
                lockFileURL: lockFileURL
            ) > initialGen
        )
    }

    @Test func panicClearAllBetweenKeyLoadAndProcessFencesCommit() throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let now = Date()

        let suiteName = "nse-pre-process-fence-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let lockDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nse-lock-pre-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: lockDir) }
        let lockFileURL = lockDir.appendingPathComponent(".pushExt.lock")

        PushNotificationExtensionBridge.sync(
            nostrPrivateKey: recipient.privateKey,
            hideMessagePreviews: false,
            persistPrivateHistory: true,
            peerNames: [sender.publicKeyHex.lowercased(): "Alice"],
            in: defaults,
            lockFileURL: lockFileURL
        )

        // Capture generation right before loading private key, then clearAll
        // before process() runs (and even re-sync under a new identity to verify
        // an older-generation NSE call still cannot commit into the new state).
        let capturedGen = NotificationServiceProcessor.currentPanicGeneration(
            in: defaults,
            lockFileURL: lockFileURL
        )
        PushNotificationExtensionBridge.clearAll(in: defaults, lockFileURL: lockFileURL)

        let wrap = try NostrProtocol.createNIP17PrivateMessage(
            content: "Arrived right as panic fired",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )
        let content = UNMutableNotificationContent()
        content.userInfo = [
            "event_id": wrap.id,
            "gw": ["p": wrap.pubkey, "c": wrap.content]
        ]

        let result = NotificationServiceProcessor.process(
            content: content,
            sharedDefaults: defaults,
            recipientPrivateKey: recipient.privateKey,
            now: now,
            initialPanicGeneration: capturedGen,
            lockFileURL: lockFileURL
        )

        #expect(result == nil)
        #expect(defaults.data(forKey: PushNotificationExtensionBridge.pendingHandoffsKey) == nil)
        #expect(defaults.stringArray(forKey: PushNotificationExtensionBridge.deliveredEventIDsKey) == nil)
        #expect(content.userInfo["bitchat_handoff_id"] == nil)
        #expect(NotificationServiceProcessor.shouldSuppressNotification(content))
    }

    @Test func syncPersistHistoryOffOrMainAppSeenDuringInFlightNSEPreventsPlaintextLeakAndDuplicates() throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let now = Date()

        let suiteName = "nse-live-pref-recheck-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let lockDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nse-lock-pref-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: lockDir) }
        let lockFileURL = lockDir.appendingPathComponent(".pushExt.lock")

        PushNotificationExtensionBridge.sync(
            nostrPrivateKey: recipient.privateKey,
            hideMessagePreviews: false,
            persistPrivateHistory: true,
            in: defaults,
            lockFileURL: lockFileURL
        )

        // 1. Turning persistPrivateHistory OFF mid-flight must omit plaintext from handoff.
        let wrap1 = try NostrProtocol.createNIP17PrivateMessage(
            content: "Must not land on disk",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )
        let content1 = UNMutableNotificationContent()
        content1.userInfo = ["event_id": wrap1.id, "gw": ["p": wrap1.pubkey, "c": wrap1.content]]
        _ = NotificationServiceProcessor.process(
            content: content1,
            sharedDefaults: defaults,
            recipientPrivateKey: recipient.privateKey,
            now: now,
            lockFileURL: lockFileURL,
            beforeCommit: {
                PushNotificationExtensionBridge.syncPersistPrivateHistory(
                    false,
                    in: defaults,
                    lockFileURL: lockFileURL
                )
            }
        )
        let handoffID1 = try #require(content1.userInfo["bitchat_handoff_id"] as? String)
        let handoff1 = try #require(
            PushNotificationExtensionBridge.consumeAuthenticatedHandoff(
                id: handoffID1,
                expectedRecipientPubkeyHex: recipient.publicKeyHex,
                nostrPrivateKey: recipient.privateKey,
                now: now,
                in: defaults,
                lockFileURL: lockFileURL
            )
        )
        #expect(handoff1.decryptedContent == nil)

        // 2. Main app recording event ID as seen mid-flight suppresses duplicate notification + handoff.
        let wrap2 = try NostrProtocol.createNIP17PrivateMessage(
            content: "Already seen by main app",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )
        let content2 = UNMutableNotificationContent()
        content2.userInfo = ["event_id": wrap2.id, "gw": ["p": wrap2.pubkey, "c": wrap2.content]]
        _ = NotificationServiceProcessor.process(
            content: content2,
            sharedDefaults: defaults,
            recipientPrivateKey: recipient.privateKey,
            now: now,
            lockFileURL: lockFileURL,
            beforeCommit: {
                PushNotificationExtensionBridge.recordSeenEventIDs(
                    [wrap2.id],
                    in: defaults,
                    lockFileURL: lockFileURL
                )
            }
        )
        #expect(NotificationServiceProcessor.shouldSuppressNotification(content2))
        #expect(content2.userInfo["bitchat_handoff_id"] == nil)
        #expect(defaults.data(forKey: PushNotificationExtensionBridge.pendingHandoffsKey) == nil)
    }

    #if canImport(Darwin)
    @Test func sharedStateLockUsesKernelFlockAcrossIndependentFileDescriptors() async throws {
        final class UncheckedBox<T>: @unchecked Sendable {
            let value: T
            init(_ value: T) { self.value = value }
        }

        let suiteName = "nse-flock-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let defaultsBox = UncheckedBox(defaults)

        let lockDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nse-flock-dir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: lockDir) }
        let lockFileURL = lockDir.appendingPathComponent(".pushExt.lock")

        defaults.set(["evt-1"], forKey: PushNotificationExtensionBridge.deliveredEventIDsKey)

        // Acquire an independent file descriptor + flock(LOCK_EX) simulating the
        // separate extension/main-app process holding the shared container lock.
        let fd = open(lockFileURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        #expect(fd >= 0)
        while flock(fd, LOCK_EX) != 0 && errno == EINTR {}

        let clearFinished = LockAsyncSignal()
        await withCheckedContinuation { (startedCont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                startedCont.resume()
                PushNotificationExtensionBridge.clearAll(
                    in: defaultsBox.value,
                    lockFileURL: lockFileURL,
                    lockWaitLimit: 60
                )
                clearFinished.signal()
            }
        }

        try await Task.sleep(nanoseconds: 40_000_000)
        // Must still be blocked waiting on kernel flock — deliveredEventIDs must remain untouched.
        #expect(defaults.stringArray(forKey: PushNotificationExtensionBridge.deliveredEventIDsKey) == ["evt-1"])

        _ = flock(fd, LOCK_UN)
        close(fd)

        await clearFinished.wait()
        #expect(defaults.stringArray(forKey: PushNotificationExtensionBridge.deliveredEventIDsKey) == nil)
        #expect(
            NotificationServiceProcessor.currentPanicGeneration(
                in: defaults,
                lockFileURL: lockFileURL
            ) == 1
        )
    }

    @Test func clearAllStopsWaitingForAStalledLockHolderAndStillWipes() throws {
        let suiteName = "nse-flock-bound-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let lockDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nse-flock-bound-dir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: lockDir) }
        let lockFileURL = lockDir.appendingPathComponent(".pushExt.lock")

        defaults.set(["evt-1"], forKey: PushNotificationExtensionBridge.deliveredEventIDsKey)
        defaults.set(false, forKey: PushNotificationExtensionBridge.hidePreviewsKey)

        // An independent descriptor stands in for another process that holds
        // the lock and never releases it while the calls below run.
        let fd = open(lockFileURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        #expect(fd >= 0)
        while flock(fd, LOCK_EX) != 0 && errno == EINTR {}
        defer {
            _ = flock(fd, LOCK_UN)
            close(fd)
        }

        // The bounded variant gives up and reports that it runs without the file lock.
        let descriptor = NotificationServiceProcessor.withSharedStateLockAllowingFailure(
            defaults: defaults,
            lockFileURL: lockFileURL,
            maxWait: 0.05
        ) { $0 }
        #expect(descriptor == nil)

        // The wipe gives up the same way. It still clears the shared state and
        // advances the generation in defaults.
        PushNotificationExtensionBridge.clearAll(
            in: defaults,
            lockFileURL: lockFileURL,
            lockWaitLimit: 0.05
        )

        #expect(defaults.stringArray(forKey: PushNotificationExtensionBridge.deliveredEventIDsKey) == nil)
        #expect(defaults.object(forKey: PushNotificationExtensionBridge.hidePreviewsKey) == nil)
        let defaultsGeneration = (defaults.object(forKey: NotificationServiceProcessor.panicGenerationKey) as? NSNumber)?
            .uint64Value
        #expect(defaultsGeneration == 1)
    }
    #endif

    @Test func lockFailureNeverSkipsAPrivacyTighteningPreferenceWrite() throws {
        let recipient = try NostrIdentity.generate()
        let now = Date()

        let suiteName = "nse-lock-tighten-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nse-lock-tighten-dir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // A regular file as the parent forces open(..., O_CREAT) to fail with ENOTDIR.
        let parentFileURL = tempDir.appendingPathComponent("not-a-directory", isDirectory: false)
        try Data("blocker".utf8).write(to: parentFileURL)
        let unopenableLockURL = parentFileURL.appendingPathComponent(".pushExt.lock", isDirectory: false)

        PushNotificationExtensionBridge.sync(
            nostrPrivateKey: recipient.privateKey,
            hideMessagePreviews: false,
            persistPrivateHistory: true,
            in: defaults
        )
        let handoff = PushAuthenticatedHandoff(
            id: UUID().uuidString,
            recipientPubkeyHex: recipient.publicKeyHex,
            senderPubkeyHex: String(repeating: "ab", count: 32),
            peerID: nil,
            rumorID: "seeded-rumor",
            rumorTimestamp: Int(now.timeIntervalSince1970),
            decryptedContent: "seeded content",
            storedAt: Int(now.timeIntervalSince1970)
        )
        let sealedHandoffs = try #require(
            PushNotificationExtensionBridge.sealAuthenticatedHandoffs(
                [handoff],
                nostrPrivateKey: recipient.privateKey
            )
        )
        defaults.set(sealedHandoffs, forKey: PushNotificationExtensionBridge.pendingHandoffsKey)

        // Tightening writes go ahead without the lock file.
        PushNotificationExtensionBridge.syncHideMessagePreviews(
            true,
            in: defaults,
            lockFileURL: unopenableLockURL
        )
        #expect(defaults.object(forKey: PushNotificationExtensionBridge.hidePreviewsKey) as? Bool == true)

        PushNotificationExtensionBridge.syncPersistPrivateHistory(
            false,
            in: defaults,
            lockFileURL: unopenableLockURL
        )
        #expect(defaults.object(forKey: PushNotificationExtensionBridge.persistHistoryKey) as? Bool == false)
        #expect(defaults.data(forKey: PushNotificationExtensionBridge.pendingHandoffsKey) == nil)

        // Loosening writes still fail closed.
        PushNotificationExtensionBridge.syncHideMessagePreviews(
            false,
            in: defaults,
            lockFileURL: unopenableLockURL
        )
        #expect(defaults.object(forKey: PushNotificationExtensionBridge.hidePreviewsKey) as? Bool == true)

        PushNotificationExtensionBridge.syncPersistPrivateHistory(
            true,
            in: defaults,
            lockFileURL: unopenableLockURL
        )
        #expect(defaults.object(forKey: PushNotificationExtensionBridge.persistHistoryKey) as? Bool == false)
    }

    /// Builds the state for a commit that stalls while it holds the lock file:
    /// a synced bridge with previews on and history kept, one push to process,
    /// and a second lock path that cannot be opened. A bridge call made with
    /// that second path goes ahead without the lock file, as the bounded wait
    /// does when the holder is another process.
    private struct StalledCommitFixture {
        let defaults: UserDefaults
        let suiteName: String
        let tempDir: URL
        let lockFileURL: URL
        let unopenableLockURL: URL
        let recipient: NostrIdentity
        let content: UNMutableNotificationContent
        let eventID: String
        let now: Date

        init() throws {
            let sender = try NostrIdentity.generate()
            recipient = try NostrIdentity.generate()
            now = Date()
            suiteName = "nse-stalled-commit-\(UUID().uuidString)"
            defaults = try #require(UserDefaults(suiteName: suiteName))
            defaults.removePersistentDomain(forName: suiteName)
            tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("nse-stalled-commit-dir-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            lockFileURL = tempDir.appendingPathComponent(".pushExt.lock", isDirectory: false)
            let parentFileURL = tempDir.appendingPathComponent("not-a-directory", isDirectory: false)
            try Data("blocker".utf8).write(to: parentFileURL)
            unopenableLockURL = parentFileURL.appendingPathComponent(".pushExt.lock", isDirectory: false)

            PushNotificationExtensionBridge.sync(
                nostrPrivateKey: recipient.privateKey,
                hideMessagePreviews: false,
                persistPrivateHistory: true,
                peerNames: [sender.publicKeyHex.lowercased(): "Alice"],
                in: defaults,
                lockFileURL: lockFileURL
            )
            let wrap = try NostrProtocol.createNIP17PrivateMessage(
                content: "Written while the commit was stalled",
                recipientPubkey: recipient.publicKeyHex,
                senderIdentity: sender
            )
            eventID = wrap.id
            content = UNMutableNotificationContent()
            content.userInfo = [
                "event_id": wrap.id,
                "gw": ["p": wrap.pubkey, "c": wrap.content]
            ]
        }

        func cleanUp() {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    @Test func stalledCommitTakesItsWritesBackWhenAWipeWentAheadWithoutTheLock() throws {
        let fixture = try StalledCommitFixture()
        defer { fixture.cleanUp() }
        let defaults = fixture.defaults

        let result = NotificationServiceProcessor.process(
            content: fixture.content,
            sharedDefaults: defaults,
            recipientPrivateKey: fixture.recipient.privateKey,
            now: fixture.now,
            lockFileURL: fixture.lockFileURL,
            beforeCommitWrite: {
                PushNotificationExtensionBridge.clearAll(
                    in: defaults,
                    lockFileURL: fixture.unopenableLockURL
                )
            }
        )

        #expect(result == nil)
        #expect(NotificationServiceProcessor.shouldSuppressNotification(fixture.content))
        #expect(fixture.content.userInfo["bitchat_handoff_id"] == nil)
        #expect(defaults.data(forKey: PushNotificationExtensionBridge.pendingHandoffsKey) == nil)
        #expect(defaults.stringArray(forKey: PushNotificationExtensionBridge.deliveredEventIDsKey) == nil)
    }

    @Test func stalledCommitHonorsPreferencesTightenedWithoutTheLock() throws {
        let fixture = try StalledCommitFixture()
        defer { fixture.cleanUp() }
        let defaults = fixture.defaults

        let result = NotificationServiceProcessor.process(
            content: fixture.content,
            sharedDefaults: defaults,
            recipientPrivateKey: fixture.recipient.privateKey,
            now: fixture.now,
            lockFileURL: fixture.lockFileURL,
            beforeCommitWrite: {
                PushNotificationExtensionBridge.syncPersistPrivateHistory(
                    false,
                    in: defaults,
                    lockFileURL: fixture.unopenableLockURL
                )
                PushNotificationExtensionBridge.syncHideMessagePreviews(
                    true,
                    in: defaults,
                    lockFileURL: fixture.unopenableLockURL
                )
            }
        )

        // The push is still announced, but without the content-bearing handoff
        // and without the preview that the two writes just turned off.
        #expect(result != nil)
        #expect(!NotificationServiceProcessor.shouldSuppressNotification(fixture.content))
        #expect(fixture.content.title == NotificationServiceProcessor.fallbackTitle)
        #expect(fixture.content.body == NotificationServiceProcessor.fallbackBody)
        #expect(fixture.content.userInfo["bitchat_handoff_id"] == nil)
        #expect(defaults.data(forKey: PushNotificationExtensionBridge.pendingHandoffsKey) == nil)
        #expect(
            defaults.stringArray(forKey: PushNotificationExtensionBridge.deliveredEventIDsKey)?
                .contains(fixture.eventID) == true
        )
    }

    @Test func concurrentNSEAndClearAllStressLeavesCleanAppGroupAfterFinalWipe() async throws {
        final class UncheckedBox<T>: @unchecked Sendable {
            let value: T
            init(_ value: T) { self.value = value }
        }

        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let recipientKey = recipient.privateKey
        let now = Date()

        let suiteName = "nse-stress-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let defaultsBox = UncheckedBox(defaults)

        let lockDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nse-stress-dir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: lockDir) }
        let lockFileURL = lockDir.appendingPathComponent(".pushExt.lock")

        PushNotificationExtensionBridge.sync(
            nostrPrivateKey: recipientKey,
            hideMessagePreviews: false,
            persistPrivateHistory: true,
            in: defaults,
            lockFileURL: lockFileURL
        )

        let wraps: [(id: String, pubkey: String, content: String)] = try (0..<12).map { idx in
            let event = try NostrProtocol.createNIP17PrivateMessage(
                content: "concurrent message \(idx)",
                recipientPubkey: recipient.publicKeyHex,
                senderIdentity: sender
            )
            return (event.id, event.pubkey, event.content)
        }
        let preWipeGen = NotificationServiceProcessor.currentPanicGeneration(
            in: defaults,
            lockFileURL: lockFileURL
        )

        await withTaskGroup(of: Void.self) { group in
            for (idx, wrap) in wraps.enumerated() {
                group.addTask {
                    let content = UNMutableNotificationContent()
                    content.userInfo = [
                        "event_id": wrap.id,
                        "gw": ["p": wrap.pubkey, "c": wrap.content]
                    ]
                    _ = NotificationServiceProcessor.process(
                        content: content,
                        sharedDefaults: defaultsBox.value,
                        recipientPrivateKey: recipientKey,
                        now: now,
                        initialPanicGeneration: preWipeGen,
                        lockFileURL: lockFileURL
                    )
                    if idx.isMultiple(of: 3) {
                        _ = PushNotificationExtensionBridge.consumeDeliveredEventIDs(
                            [wrap.id],
                            in: defaultsBox.value,
                            lockFileURL: lockFileURL
                        )
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 5_000_000)
                PushNotificationExtensionBridge.clearAll(
                    in: defaultsBox.value,
                    lockFileURL: lockFileURL
                )
            }
        }

        // Final wipe + late stale pre-wipe NSE attempt must leave shared defaults clean.
        PushNotificationExtensionBridge.clearAll(in: defaults, lockFileURL: lockFileURL)
        let lateWrap = try NostrProtocol.createNIP17PrivateMessage(
            content: "late pre-wipe delivery",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )
        let lateContent = UNMutableNotificationContent()
        lateContent.userInfo = [
            "event_id": lateWrap.id,
            "gw": ["p": lateWrap.pubkey, "c": lateWrap.content]
        ]
        let lateResult = NotificationServiceProcessor.process(
            content: lateContent,
            sharedDefaults: defaults,
            recipientPrivateKey: recipientKey,
            now: now,
            initialPanicGeneration: preWipeGen,
            lockFileURL: lockFileURL
        )

        #expect(lateResult == nil)
        #expect(defaults.data(forKey: PushNotificationExtensionBridge.pendingHandoffsKey) == nil)
        #expect(defaults.stringArray(forKey: PushNotificationExtensionBridge.deliveredEventIDsKey) == nil)
        #expect(defaults.data(forKey: PushNotificationExtensionBridge.sealedMetadataKey) == nil)
    }

    @Test func unopenableLockFileFailsClosedAndClearAllRemainsFailSafe() throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let now = Date()

        let suiteName = "nse-lock-fail-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nse-lock-fail-dir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // A regular file as the parent forces open(..., O_CREAT) to fail with ENOTDIR.
        let parentFileURL = tempDir.appendingPathComponent("not-a-directory", isDirectory: false)
        try Data("blocker".utf8).write(to: parentFileURL)
        let unopenableLockURL = parentFileURL.appendingPathComponent(".pushExt.lock", isDirectory: false)

        // Seed initial state via valid in-memory defaults lock so we can verify
        // both non-mutation on lock failure and full wipe on clearAll.
        PushNotificationExtensionBridge.sync(
            nostrPrivateKey: recipient.privateKey,
            hideMessagePreviews: false,
            persistPrivateHistory: true,
            peerNames: [sender.publicKeyHex.lowercased(): "Alice"],
            in: defaults
        )
        let seededHandoffID = UUID().uuidString
        let seededHandoff = PushAuthenticatedHandoff(
            id: seededHandoffID,
            recipientPubkeyHex: recipient.publicKeyHex,
            senderPubkeyHex: sender.publicKeyHex.lowercased(),
            peerID: nil,
            rumorID: "seeded-rumor",
            rumorTimestamp: Int(now.timeIntervalSince1970),
            decryptedContent: "seeded content",
            storedAt: Int(now.timeIntervalSince1970)
        )
        let sealedHandoffs = try #require(
            PushNotificationExtensionBridge.sealAuthenticatedHandoffs(
                [seededHandoff],
                nostrPrivateKey: recipient.privateKey
            )
        )
        defaults.set(sealedHandoffs, forKey: PushNotificationExtensionBridge.pendingHandoffsKey)
        defaults.set(["existing-delivered"], forKey: PushNotificationExtensionBridge.deliveredEventIDsKey)

        // 1. NSE process() Phase 1 must write nothing when the lock file cannot be
        // opened, and keep the sanitized generic alert: a lock failure is not a wipe.
        let wrap = try NostrProtocol.createNIP17PrivateMessage(
            content: "Should fail closed when lock unavailable",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )
        let content = UNMutableNotificationContent()
        content.userInfo = [
            "event_id": wrap.id,
            "gw": ["p": wrap.pubkey, "c": wrap.content]
        ]
        let result = NotificationServiceProcessor.process(
            content: content,
            sharedDefaults: defaults,
            recipientPrivateKey: recipient.privateKey,
            now: now,
            lockFileURL: unopenableLockURL
        )

        #expect(result == nil)
        #expect(!NotificationServiceProcessor.shouldSuppressNotification(content))
        #expect(content.title == NotificationServiceProcessor.fallbackTitle)
        #expect(content.body == NotificationServiceProcessor.fallbackBody)
        #expect(content.threadIdentifier == NotificationServiceProcessor.genericPrivateThreadID)
        #expect(content.userInfo["bitchat_handoff_id"] == nil)
        #expect(
            NotificationServiceProcessor.deliveryContent(for: content).body
                == NotificationServiceProcessor.fallbackBody
        )
        #expect(defaults.stringArray(forKey: PushNotificationExtensionBridge.deliveredEventIDsKey) == ["existing-delivered"])
        #expect(defaults.data(forKey: PushNotificationExtensionBridge.pendingHandoffsKey) == sealedHandoffs)

        // An oversized push has no gift wrap to check the sender against block
        // and mute lists, so it stays quiet when the lock is unavailable too.
        let oversized = UNMutableNotificationContent()
        oversized.sound = .default
        oversized.interruptionLevel = .timeSensitive
        oversized.relevanceScore = 1.0
        oversized.userInfo = [
            "event_id": String(repeating: "f", count: 64),
            "gw_oversized": true
        ]
        let oversizedResult = NotificationServiceProcessor.process(
            content: oversized,
            sharedDefaults: defaults,
            recipientPrivateKey: recipient.privateKey,
            now: now,
            lockFileURL: unopenableLockURL
        )
        #expect(oversizedResult == nil)
        #expect(!NotificationServiceProcessor.shouldSuppressNotification(oversized))
        #expect(oversized.body == NotificationServiceProcessor.fallbackBody)
        #expect(oversized.sound == nil)
        #expect(oversized.interruptionLevel == .passive)
        #expect(oversized.relevanceScore == 0)

        // 2. Non-wipe bridge operations must fail closed when lock acquisition fails.
        PushNotificationExtensionBridge.sync(
            nostrPrivateKey: recipient.privateKey,
            hideMessagePreviews: true,
            persistPrivateHistory: false,
            in: defaults,
            lockFileURL: unopenableLockURL
        )
        #expect(defaults.object(forKey: PushNotificationExtensionBridge.hidePreviewsKey) as? Bool == false)
        #expect(defaults.object(forKey: PushNotificationExtensionBridge.persistHistoryKey) as? Bool == true)
        #expect(defaults.data(forKey: PushNotificationExtensionBridge.pendingHandoffsKey) == sealedHandoffs)

        PushNotificationExtensionBridge.recordSeenEventIDs(
            ["seen-while-locked-out"],
            in: defaults,
            lockFileURL: unopenableLockURL
        )
        #expect(defaults.stringArray(forKey: PushNotificationExtensionBridge.seenEventIDsKey) == nil)

        #expect(
            PushNotificationExtensionBridge.consumeDeliveredEventIDs(
                ["existing-delivered"],
                in: defaults,
                lockFileURL: unopenableLockURL
            ) == false
        )
        #expect(defaults.stringArray(forKey: PushNotificationExtensionBridge.deliveredEventIDsKey) == ["existing-delivered"])

        #expect(
            PushNotificationExtensionBridge.consumeAuthenticatedHandoff(
                id: seededHandoffID,
                expectedRecipientPubkeyHex: recipient.publicKeyHex,
                nostrPrivateKey: recipient.privateKey,
                now: now,
                in: defaults,
                lockFileURL: unopenableLockURL
            ) == nil
        )
        #expect(defaults.data(forKey: PushNotificationExtensionBridge.pendingHandoffsKey) == sealedHandoffs)

        // 3. Phase 3 must also write nothing if the lock file becomes unopenable
        // mid-flight, and must not show the text it already decrypted.
        let phase3LockURL = tempDir.appendingPathComponent("phase3.lock", isDirectory: false)
        let wrapPhase3 = try NostrProtocol.createNIP17PrivateMessage(
            content: "Should fail closed at Phase 3",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )
        let contentPhase3 = UNMutableNotificationContent()
        contentPhase3.userInfo = [
            "event_id": wrapPhase3.id,
            "gw": ["p": wrapPhase3.pubkey, "c": wrapPhase3.content]
        ]
        let phase3Result = NotificationServiceProcessor.process(
            content: contentPhase3,
            sharedDefaults: defaults,
            recipientPrivateKey: recipient.privateKey,
            now: now,
            lockFileURL: phase3LockURL,
            beforeCommit: {
                try? FileManager.default.removeItem(at: phase3LockURL)
                try? FileManager.default.createDirectory(at: phase3LockURL, withIntermediateDirectories: true)
            }
        )
        #expect(phase3Result == nil)
        #expect(!NotificationServiceProcessor.shouldSuppressNotification(contentPhase3))
        #expect(contentPhase3.title == NotificationServiceProcessor.fallbackTitle)
        #expect(contentPhase3.body == NotificationServiceProcessor.fallbackBody)
        #expect(contentPhase3.threadIdentifier == NotificationServiceProcessor.genericPrivateThreadID)
        #expect(contentPhase3.userInfo["bitchat_handoff_id"] == nil)
        #expect(defaults.stringArray(forKey: PushNotificationExtensionBridge.deliveredEventIDsKey) == ["existing-delivered"])
        #expect(defaults.data(forKey: PushNotificationExtensionBridge.pendingHandoffsKey) == sealedHandoffs)

        // 4. clearAll must remain fail-safe: wipe App Group keys and advance
        // UserDefaults panic generation even with an unopenable lockFileURL.
        let preClearGen = (defaults.object(forKey: NotificationServiceProcessor.panicGenerationKey) as? NSNumber)?.uint64Value ?? 0
        PushNotificationExtensionBridge.clearAll(in: defaults, lockFileURL: unopenableLockURL)

        let postClearGen = (defaults.object(forKey: NotificationServiceProcessor.panicGenerationKey) as? NSNumber)?.uint64Value ?? 0
        #expect(postClearGen == preClearGen + 1)
        #expect(defaults.data(forKey: PushNotificationExtensionBridge.pendingHandoffsKey) == nil)
        #expect(defaults.stringArray(forKey: PushNotificationExtensionBridge.deliveredEventIDsKey) == nil)
        #expect(defaults.data(forKey: PushNotificationExtensionBridge.sealedMetadataKey) == nil)
        #expect(defaults.object(forKey: PushNotificationExtensionBridge.hidePreviewsKey) == nil)
        #expect(defaults.object(forKey: PushNotificationExtensionBridge.persistHistoryKey) == nil)
        #expect(defaults.stringArray(forKey: PushNotificationExtensionBridge.seenEventIDsKey) == nil)
    }

    @Test func hexDataReadsEveryByteAndRejectsBadInput() {
        #expect(NotificationServiceProcessor.hexData("") == Data())
        #expect(NotificationServiceProcessor.hexData("abc") == nil)
        #expect(NotificationServiceProcessor.hexData("zz") == nil)
        var expected = Data()
        var hex = ""
        for value in 0...255 {
            expected.append(UInt8(value))
            hex += String(format: "%02x", value)
        }
        #expect(NotificationServiceProcessor.hexData(hex) == expected)
        #expect(NotificationServiceProcessor.hexData("0A0b") == Data([0x0A, 0x0B]))
    }

    @Test func lowercaseHexCoversEveryByteAndEmptyInput() {
        #expect(NotificationServiceProcessor.lowercaseHex(Data()) == "")
        let bytes = Data((0...255).map { UInt8($0) })
        let hex = NotificationServiceProcessor.lowercaseHex(bytes)
        #expect(hex.count == 512)
        #expect(hex == bytes.map { String(format: "%02x", $0) }.joined())
    }

    @Test func nseDecryptsCompressedExtendedTLVEncryptedRemoteMediaPush() throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let now = Date()

        let imageBytes = Data(repeating: 0xCD, count: 1024)
        let sealed = try EncryptedRemoteMedia.seal(plaintext: imageBytes)
        let descriptor = EncryptedRemoteMediaDescriptor(
            v: EncryptedRemoteMediaDescriptor.currentVersion,
            u: "https://blossom.primal.net/\(sealed.cipherSha256Hex)",
            k: Base64URLCoding.encode(sealed.keyData),
            h: sealed.cipherSha256Hex,
            p: sealed.plainSha256Hex,
            m: "image/jpeg",
            n: "photo.jpg",
            s: imageBytes.count
        )
        let marker = try EncryptedRemoteMedia.encodeMarker(descriptor)
        let messageID = "remote-photo-nse-1"
        let embedded = try #require(
            NostrEmbeddedBitChat.encodePMForNostr(
                content: marker,
                messageID: messageID,
                recipientPeerID: PeerID(str: "0102030405060708"),
                senderPeerID: PeerID(str: "0807060504030201"),
                timestamp: now
            )
        )
        let wrap = try NostrProtocol.createPrivateMessage(
            content: embedded,
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender,
            rumorCreatedAt: now
        )

        let decrypted = try #require(
            NotificationServiceProcessor.decryptGiftWrap(
                ephemeralPubkeyHex: wrap.pubkey,
                ciphertext: wrap.content,
                recipientPrivateKey: recipient.privateKey,
                now: now
            )
        )
        #expect(!decrypted.isSilentControl)
        #expect(decrypted.embeddedMessageID == messageID)
        #expect(decrypted.fullContent == marker)
        #expect(decrypted.isBitChatEmbedded)
        #expect(decrypted.isLegacyV2)
        #expect(!decrypted.isGroupMessage)
        #expect(decrypted.previewText == NotificationServiceProcessor.localized(
            "push.preview.encrypted_media",
            fallback: "Encrypted media"
        ))
    }

    @Test func processPopulatesBitChatHandoffContentRespectsRAMOnlyModeAndFlagsGroupMessages() throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let now = Date()

        let suiteName = "nse-bitchat-handoff-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(false, forKey: NotificationServiceProcessor.hidePreviewsKey)
        defaults.set([sender.publicKeyHex.lowercased(): "Lulu"], forKey: NotificationServiceProcessor.peerNamesKey)

        // 1. Everyday mode (persistPrivateHistory = true) seals BitChat legacy v2 content + embeddedMessageID.
        defaults.set(true, forKey: NotificationServiceProcessor.persistHistoryKey)
        let embeddedLegacy = try #require(
            NostrEmbeddedBitChat.encodePMForNostr(
                content: "Can u get my message?",
                messageID: "bc-legacy-msg-1",
                recipientPeerID: PeerID(str: "0102030405060708"),
                senderPeerID: PeerID(str: "0807060504030201"),
                timestamp: now
            )
        )
        let legacyWrap = try NostrProtocol.createPrivateMessage(
            content: embeddedLegacy,
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender,
            peerWireMode: .bitchatLegacyV2,
            rumorCreatedAt: now
        )
        let legacyContent = UNMutableNotificationContent()
        legacyContent.userInfo = ["event_id": legacyWrap.id, "gw": ["p": legacyWrap.pubkey, "c": legacyWrap.content]]
        let legacyDecrypted = try #require(
            NotificationServiceProcessor.process(
                content: legacyContent,
                sharedDefaults: defaults,
                recipientPrivateKey: recipient.privateKey,
                now: now
            )
        )
        #expect(legacyDecrypted.fullContent == "Can u get my message?")
        #expect(legacyDecrypted.embeddedMessageID == "bc-legacy-msg-1")
        #expect(legacyDecrypted.isBitChatEmbedded)
        #expect(legacyDecrypted.isLegacyV2)
        #expect(!legacyDecrypted.isGroupMessage)
        #expect(legacyContent.title == "Lulu")
        #expect(legacyContent.body == "Can u get my message?")

        let legacyHandoffID = try #require(legacyContent.userInfo["bitchat_handoff_id"] as? String)
        let consumedLegacy = try #require(
            PushNotificationExtensionBridge.consumeAuthenticatedHandoff(
                id: legacyHandoffID,
                expectedRecipientPubkeyHex: recipient.publicKeyHex,
                nostrPrivateKey: recipient.privateKey,
                now: now,
                in: defaults
            )
        )
        #expect(consumedLegacy.decryptedContent == "Can u get my message?")
        #expect(consumedLegacy.embeddedMessageID == "bc-legacy-msg-1")
        #expect(consumedLegacy.isBitChatEmbedded == true)
        #expect(consumedLegacy.isLegacyV2 == true)
        #expect(consumedLegacy.isGroupMessage != true)

        // 2. NIP-44 v2 BitChat DM records isLegacyV2 == false.
        let embeddedV2 = try #require(
            NostrEmbeddedBitChat.encodePMForNostr(
                content: "Modern NIP-44 v2 hello",
                messageID: "bc-nip44-msg-2",
                recipientPeerID: PeerID(str: "0102030405060708"),
                senderPeerID: PeerID(str: "0807060504030201"),
                timestamp: now
            )
        )
        let nip44Wrap = try NostrProtocol.createPrivateMessage(
            content: embeddedV2,
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender,
            peerWireMode: .bitchatNIP44v2,
            rumorCreatedAt: now
        )
        let nip44Content = UNMutableNotificationContent()
        nip44Content.userInfo = ["event_id": nip44Wrap.id, "gw": ["p": nip44Wrap.pubkey, "c": nip44Wrap.content]]
        _ = try #require(
            NotificationServiceProcessor.process(
                content: nip44Content,
                sharedDefaults: defaults,
                recipientPrivateKey: recipient.privateKey,
                now: now
            )
        )
        let nip44HandoffID = try #require(nip44Content.userInfo["bitchat_handoff_id"] as? String)
        let consumedV2 = try #require(
            PushNotificationExtensionBridge.consumeAuthenticatedHandoff(
                id: nip44HandoffID,
                expectedRecipientPubkeyHex: recipient.publicKeyHex,
                nostrPrivateKey: recipient.privateKey,
                now: now,
                in: defaults
            )
        )
        #expect(consumedV2.decryptedContent == "Modern NIP-44 v2 hello")
        #expect(consumedV2.embeddedMessageID == "bc-nip44-msg-2")
        #expect(consumedV2.isBitChatEmbedded == true)
        #expect(consumedV2.isLegacyV2 == false)
        #expect(consumedV2.isGroupMessage != true)

        // 3. RAM-only mode (persistPrivateHistory = false) MUST omit decryptedContent from sealed handoff.
        defaults.set(false, forKey: NotificationServiceProcessor.persistHistoryKey)
        let embeddedRAM = try #require(
            NostrEmbeddedBitChat.encodePMForNostr(
                content: "RAM-only secret",
                messageID: "bc-ram-msg-3",
                recipientPeerID: PeerID(str: "0102030405060708"),
                senderPeerID: PeerID(str: "0807060504030201"),
                timestamp: now
            )
        )
        let ramWrap = try NostrProtocol.createPrivateMessage(
            content: embeddedRAM,
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender,
            rumorCreatedAt: now
        )
        let ramContent = UNMutableNotificationContent()
        ramContent.userInfo = ["event_id": ramWrap.id, "gw": ["p": ramWrap.pubkey, "c": ramWrap.content]]
        _ = try #require(
            NotificationServiceProcessor.process(
                content: ramContent,
                sharedDefaults: defaults,
                recipientPrivateKey: recipient.privateKey,
                now: now
            )
        )
        let ramHandoffID = try #require(ramContent.userInfo["bitchat_handoff_id"] as? String)
        let consumedRAM = try #require(
            PushNotificationExtensionBridge.consumeAuthenticatedHandoff(
                id: ramHandoffID,
                expectedRecipientPubkeyHex: recipient.publicKeyHex,
                nostrPrivateKey: recipient.privateKey,
                now: now,
                in: defaults
            )
        )
        #expect(consumedRAM.decryptedContent == nil)
        #expect(consumedRAM.embeddedMessageID == "bc-ram-msg-3")
        #expect(consumedRAM.isBitChatEmbedded == true)

        // 4. Group message packet (0x25) flags isGroupMessage == true and never stores DM plaintext.
        defaults.set(true, forKey: NotificationServiceProcessor.persistHistoryKey)
        let groupEmbedded = try #require(
            NostrEmbeddedBitChat.encodeGroupMessageForNostr(
                payload: Data(repeating: 0xAB, count: 48),
                recipientPeerID: PeerID(str: "0102030405060708"),
                senderPeerID: PeerID(str: "0807060504030201")
            )
        )
        let groupWrap = try NostrProtocol.createPrivateMessage(
            content: groupEmbedded,
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender,
            rumorCreatedAt: now
        )
        let groupContent = UNMutableNotificationContent()
        groupContent.userInfo = ["event_id": groupWrap.id, "gw": ["p": groupWrap.pubkey, "c": groupWrap.content]]
        let groupDecrypted = try #require(
            NotificationServiceProcessor.process(
                content: groupContent,
                sharedDefaults: defaults,
                recipientPrivateKey: recipient.privateKey,
                now: now
            )
        )
        #expect(groupDecrypted.isGroupMessage)
        #expect(groupDecrypted.fullContent == nil)
        let groupHandoffID = try #require(groupContent.userInfo["bitchat_handoff_id"] as? String)
        let consumedGroup = try #require(
            PushNotificationExtensionBridge.consumeAuthenticatedHandoff(
                id: groupHandoffID,
                expectedRecipientPubkeyHex: recipient.publicKeyHex,
                nostrPrivateKey: recipient.privateKey,
                now: now,
                in: defaults
            )
        )
        #expect(consumedGroup.isGroupMessage == true)
        #expect(consumedGroup.decryptedContent == nil)
    }

    // MARK: - Group push dedup and silencing

    /// Delivers group pushes to one device. Each call builds a new gift wrap,
    /// as the sender's retries do.
    private final class GroupPushHarness {
        let suiteName = "nse-group-push-\(UUID().uuidString)"
        let defaults: UserDefaults
        let sender: NostrIdentity
        let recipient: NostrIdentity
        let signingKey = Curve25519.Signing.PrivateKey()
        private var now = Date()

        init() throws {
            defaults = try #require(UserDefaults(suiteName: suiteName))
            sender = try NostrIdentity.generate()
            recipient = try NostrIdentity.generate()
        }

        deinit { defaults.removePersistentDomain(forName: suiteName) }

        func sync(muted: [Data] = [], left: [Data: UInt32]? = [:], persistPrivateHistory: Bool = true) {
            PushNotificationExtensionBridge.sync(
                nostrPrivateKey: recipient.privateKey,
                hideMessagePreviews: true,
                persistPrivateHistory: persistPrivateHistory,
                blockedPubkeys: [],
                mutedGroupIDs: muted.map { $0.hexEncodedString() },
                leftGroupEpochs: left.map { groups in
                    Dictionary(uniqueKeysWithValues: groups.map { ($0.key.hexEncodedString(), $0.value) })
                },
                in: defaults
            )
        }

        var syncedMetadata: NotificationServiceProcessor.SealedExtensionMetadata {
            NotificationServiceProcessor.loadMetadata(from: defaults, nostrPrivateKey: recipient.privateKey)
        }

        var deliveredIDs: Set<String> {
            Set(defaults.stringArray(forKey: PushNotificationExtensionBridge.deliveredEventIDsKey) ?? [])
        }

        /// A `compressible` ciphertext makes the packet go out deflated.
        func message(
            groupID: Data,
            epoch: UInt32 = 1,
            compressible: Bool = false,
            isSilentTelemetry: Bool = false
        ) throws -> Data {
            try GroupMessageEnvelope(
                groupID: groupID,
                epoch: epoch,
                nonce: Data((0..<12).map { _ in UInt8.random(in: 0...255) }),
                ciphertext: compressible
                    ? Data(repeating: 0x5A, count: 400)
                    : Data((0..<80).map { _ in UInt8.random(in: 0...255) }),
                isSilentTelemetry: isSilentTelemetry
            ).encode()
        }

        /// Signed anew on each call, so two invites for one epoch differ in bytes.
        func invite(groupID: Data, epoch: UInt32, key: Data = Data(repeating: 0x42, count: 32)) throws -> Data {
            let creator = GroupMember(
                fingerprint: String(repeating: "c1", count: 32),
                signingKey: signingKey.publicKey.rawRepresentation,
                nickname: "creator"
            )
            let group = BitchatGroup(
                groupID: groupID,
                name: "trail crew",
                epoch: epoch,
                members: [creator],
                creatorFingerprint: creator.fingerprint
            )
            let state = try #require(GroupStatePayload.makeSigned(
                group: group,
                key: key,
                sign: { try? self.signingKey.signature(for: $0) }
            ))
            return try #require(state.encode())
        }

        func embeddedMessage(_ payload: Data) throws -> String {
            try #require(NostrEmbeddedBitChat.encodeGroupMessageForNostr(
                payload: payload,
                recipientPeerID: PeerID(str: "0102030405060708"),
                senderPeerID: PeerID(str: "0807060504030201")
            ))
        }

        func alertsForMessage(_ payload: Data) throws -> Bool {
            try alerts(embeddedMessage(payload))
        }

        func alertsForInvite(_ payload: Data) throws -> Bool {
            try alerts(NostrEmbeddedBitChat.encodeGroupStateForNostr(
                type: .groupInvite,
                payload: payload,
                recipientPeerID: PeerID(str: "0102030405060708"),
                senderPeerID: PeerID(str: "0807060504030201")
            ))
        }

        private func alerts(_ embedded: String?) throws -> Bool {
            now.addTimeInterval(25)
            let wrap = try NostrProtocol.createPrivateMessage(
                content: #require(embedded),
                recipientPubkey: recipient.publicKeyHex,
                senderIdentity: sender,
                rumorCreatedAt: now
            )
            let content = UNMutableNotificationContent()
            content.interruptionLevel = .timeSensitive
            content.userInfo = ["event_id": wrap.id, "gw": ["p": wrap.pubkey, "c": wrap.content]]
            _ = try #require(NotificationServiceProcessor.process(
                content: content,
                sharedDefaults: defaults,
                recipientPrivateKey: recipient.privateKey,
                now: now
            ))
            return !NotificationServiceProcessor.shouldSuppressNotification(content)
        }
    }

    @Test func resentGroupMessageAlertsOnce() throws {
        let device = try GroupPushHarness()
        let groupID = Data(repeating: 0x11, count: 16)
        let message = try device.message(groupID: groupID)
        #expect(try device.alertsForMessage(message))
        for _ in 0..<3 {
            #expect(try !device.alertsForMessage(message))
        }
        #expect(try device.alertsForMessage(device.message(groupID: groupID)))
    }

    @Test func resentGroupInviteAlertsOncePerEpochAndKey() throws {
        let device = try GroupPushHarness()
        let groupID = Data(repeating: 0x11, count: 16)
        let first = try device.invite(groupID: groupID, epoch: 2)
        let resigned = try device.invite(groupID: groupID, epoch: 2)
        #expect(first != resigned)
        #expect(try device.alertsForInvite(first))
        #expect(try !device.alertsForInvite(resigned))
        #expect(try device.alertsForInvite(device.invite(groupID: groupID, epoch: 3)))
        // A forged invite with another key cannot use up the real invite's ID.
        let otherKey = try device.invite(groupID: groupID, epoch: 2, key: Data(repeating: 0x43, count: 32))
        #expect(try device.alertsForInvite(otherKey))
    }

    /// The delivered list is not sealed. A shared ID would link two members'
    /// phones to one group, and a phone to a recorded packet.
    @Test func groupDeliveryIDsDifferOnEachDevice() throws {
        let first = try GroupPushHarness()
        let second = try GroupPushHarness()
        let groupID = Data(repeating: 0x11, count: 16)
        let message = try first.message(groupID: groupID)
        let invite = try first.invite(groupID: groupID, epoch: 2)
        for device in [first, second] {
            #expect(try device.alertsForMessage(message))
            #expect(try device.alertsForInvite(invite))
        }
        // Per push: the gift wrap ID, the rumor ID and the group delivery ID.
        #expect(first.deliveredIDs.count == 6)
        #expect(first.deliveredIDs.isDisjoint(with: second.deliveredIDs))
        #expect(first.deliveredIDs.allSatisfy { $0.count == 64 && $0.allSatisfy(\.isHexDigit) })
    }

    @Test func mutedGroupMessagesDoNotAlert() throws {
        let device = try GroupPushHarness()
        let muted = Data(repeating: 0x11, count: 16)
        let other = Data(repeating: 0x22, count: 16)
        device.sync(muted: [muted])
        #expect(try !device.alertsForMessage(device.message(groupID: muted)))
        #expect(try !device.alertsForMessage(device.message(groupID: muted, epoch: 9)))
        #expect(try device.alertsForMessage(device.message(groupID: other)))

        device.sync(muted: [])
        #expect(try device.alertsForMessage(device.message(groupID: muted)))
    }

    @Test func leftGroupMessagesDoNotAlertUntilANewInvite() throws {
        let device = try GroupPushHarness()
        let left = Data(repeating: 0x11, count: 16)
        device.sync(left: [left: 4])
        #expect(try !device.alertsForMessage(device.message(groupID: left, epoch: 3)))
        #expect(try !device.alertsForMessage(device.message(groupID: left, epoch: 4)))
        // A new invite has a later epoch. It and its messages alert while the
        // app is closed, as `GroupStore.isRemoved` lets them through.
        #expect(try device.alertsForInvite(device.invite(groupID: left, epoch: 5)))
        #expect(try device.alertsForMessage(device.message(groupID: left, epoch: 5)))

        // A sync before the group roster loads keeps the earlier list.
        device.sync(left: nil)
        #expect(try !device.alertsForMessage(device.message(groupID: left, epoch: 4)))

        device.sync(left: [:])
        #expect(try device.alertsForMessage(device.message(groupID: left, epoch: 4)))
    }

    /// With local history off, group state stays in RAM. The left groups are
    /// not written, and a list from before the switch is cleared.
    @Test func leftGroupsAreNotStoredWhileLocalHistoryIsOff() throws {
        let device = try GroupPushHarness()
        let left = Data(repeating: 0x11, count: 16)
        let muted = Data(repeating: 0x22, count: 16)
        device.sync(muted: [muted], left: [left: 4])
        #expect(device.syncedMetadata.leftGroupEpochs == [left.hexEncodedString(): 4])

        device.sync(muted: [muted], left: nil, persistPrivateHistory: false)
        #expect(device.syncedMetadata.leftGroupEpochs.isEmpty)

        device.sync(muted: [muted], left: [left: 4], persistPrivateHistory: false)
        #expect(device.syncedMetadata.leftGroupEpochs.isEmpty)
        #expect(device.syncedMetadata.mutedGroupIDs == [muted.hexEncodedString()])
        #expect(try device.alertsForMessage(device.message(groupID: left, epoch: 4)))
        #expect(try !device.alertsForMessage(device.message(groupID: muted)))
    }

    @Test func compressedGroupMessagesAreReadLikePlainOnes() throws {
        let device = try GroupPushHarness()
        let left = Data(repeating: 0x11, count: 16)
        let joined = Data(repeating: 0x22, count: 16)
        device.sync(left: [left: 1])

        let compressed = try device.message(groupID: left, compressible: true)
        let packet = try #require(Base64URLCoding.decode(String(device.embeddedMessage(compressed).dropFirst("bitchat1:".count))))
        #expect(packet[11] & 0x04 != 0, "the packet must go out compressed for this test to mean anything")
        #expect(try !device.alertsForMessage(compressed))
        #expect(try device.alertsForMessage(device.message(groupID: joined, compressible: true)))
    }

    /// Crew location pins are silent telemetry. They must not alert.
    @Test func silentGroupTelemetryDoesNotAlert() throws {
        let device = try GroupPushHarness()
        let groupID = Data(repeating: 0x11, count: 16)
        #expect(try !device.alertsForMessage(device.message(groupID: groupID, isSilentTelemetry: true)))
        #expect(try !device.alertsForMessage(device.message(groupID: groupID, compressible: true, isSilentTelemetry: true)))
        #expect(try device.alertsForMessage(device.message(groupID: groupID)))
    }

    /// The app's decoder keeps the last valid group ID field. A decoy field in
    /// front must not make the extension alert for a muted group.
    @Test func decoyGroupIDFieldDoesNotBypassMute() throws {
        let device = try GroupPushHarness()
        let muted = Data(repeating: 0x11, count: 16)
        let decoy = Data(repeating: 0x33, count: 16)
        device.sync(muted: [muted])

        let crafted = Data([0x01, 0x00, 0x10]) + decoy + (try device.message(groupID: muted))
        #expect(GroupMessageEnvelope.decode(crafted)?.groupID == muted)
        #expect(try !device.alertsForMessage(crafted))
    }

    @Test func metadataSealedBeforeGroupFieldsStillOpens() throws {
        let key = Data(repeating: 0x07, count: 32)
        let blocked = String(repeating: "b", count: 64)
        let sealed = try #require(NotificationServiceProcessor.sealMetadata(.init(blockedPubkeys: [blocked]), nostrPrivateKey: key))
        let sealingKey = NotificationServiceProcessor.metadataSealingKey(nostrPrivateKey: key)
        // The earlier format ends before the two 4-byte counts of the empty
        // muted-group list and left-group map.
        let earlier = try SealedEnvelopeCodec.open(sealed, using: sealingKey).dropLast(8)
        let resealed = try SealedEnvelopeCodec.seal(Data(earlier), using: sealingKey)
        let opened = try #require(NotificationServiceProcessor.openMetadata(resealed, nostrPrivateKey: key))
        #expect(opened.blockedPubkeys == [blocked])
        #expect(opened.mutedGroupIDs.isEmpty)
        #expect(opened.leftGroupEpochs.isEmpty)
    }

    @Test func groupFieldsSurviveSealing() throws {
        let key = Data(repeating: 0x07, count: 32)
        let groupID = String(repeating: "1", count: 32)
        let sealed = try #require(NotificationServiceProcessor.sealMetadata(
            .init(mutedGroupIDs: [groupID], leftGroupEpochs: [groupID: 7]),
            nostrPrivateKey: key
        ))
        let opened = try #require(NotificationServiceProcessor.openMetadata(sealed, nostrPrivateKey: key))
        #expect(opened.mutedGroupIDs == [groupID])
        #expect(opened.leftGroupEpochs == [groupID: 7])
    }

    private func makeCustomNIP17GiftWrap(
        rumorDict: [String: Any],
        sender: NostrIdentity,
        recipient: NostrIdentity
    ) throws -> NostrEvent {
        let rumorData = try JSONSerialization.data(
            withJSONObject: rumorDict,
            options: [.withoutEscapingSlashes]
        )
        let rumorJSON = try #require(String(data: rumorData, encoding: .utf8))
        let senderKey = try sender.schnorrSigningKey()
        let recipientPubData = try #require(Data(hexString: recipient.publicKeyHex))
        let sealConvKey = try NIP44v2.conversationKey(
            privateKey: senderKey.dataRepresentation,
            peerXOnlyPublicKey: recipientPubData
        )
        let sealCiphertext = try NIP44v2.encrypt(plaintext: rumorJSON, conversationKey: sealConvKey)
        let seal = try NostrEvent(
            pubkey: sender.publicKeyHex,
            createdAt: Date(),
            kind: .seal,
            tags: [],
            content: sealCiphertext
        ).sign(with: senderKey)

        let wrapKey = try NostrIdentity.generate().schnorrSigningKey()
        let wrapConvKey = try NIP44v2.conversationKey(
            privateKey: wrapKey.dataRepresentation,
            peerXOnlyPublicKey: recipientPubData
        )
        let wrapCiphertext = try NIP44v2.encrypt(plaintext: try seal.jsonString(), conversationKey: wrapConvKey)
        return try NostrEvent(
            pubkey: wrapKey.xonlyPublicKey.hexEncodedString(),
            createdAt: Date(),
            kind: .giftWrap,
            tags: [["p", recipient.publicKeyHex]],
            content: wrapCiphertext
        ).sign(with: wrapKey)
    }

    @Test @MainActor func pushHandoffAndRelayReplayDeduplicateOmittedAndEmptyRumorIDs() async throws {
        try await SharedStateTestGate.shared.withSharedAccess {
            let sender = try NostrIdentity.generate()
            let recipient = try NostrIdentity.generate()
            let now = Date()
            let nowUnix = Int(now.timeIntervalSince1970)
            let tags = [["p", recipient.publicKeyHex]]

            let suiteName = "nse-rumor-id-dedup-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defaults.removePersistentDomain(forName: suiteName)
            defer { defaults.removePersistentDomain(forName: suiteName) }

            PushNotificationExtensionBridge.sync(
                nostrPrivateKey: recipient.privateKey,
                hideMessagePreviews: false,
                persistPrivateHistory: true,
                in: defaults
            )

            let idBridge = NostrIdentityBridge(keychain: MockKeychainHelper())
            try idBridge.importNostrIdentity(recipient)
            var deps = AppRuntimeDependencies.live()
            deps.attachNotificationDelegate = { _ in }
            deps.prefetchGeoRelays = {}
            deps.configureVerification = { _ in }
            deps.startNetworkActivation = {}
            deps.startGeohashPresence = {}
            deps.activationAllowedPublisher = { Just(true).eraseToAnyPublisher() }
            deps.nostrIsConnectedPublisher = { Just(false).eraseToAnyPublisher() }
            deps.performMediaMaintenance = {}
            deps.registerNotificationCategories = {}
            deps.requestNotificationAuthorization = {}
            deps.shouldRequestNotificationsAtStart = { false }
            deps.clearDeliveredNotifications = { _ in }
            deps.consumePushAuthenticatedHandoff = { id, expectedRecipient, nostrPrivateKey in
                PushNotificationExtensionBridge.consumeAuthenticatedHandoff(
                    id: id,
                    expectedRecipientPubkeyHex: expectedRecipient,
                    nostrPrivateKey: nostrPrivateKey,
                    now: now,
                    in: defaults
                )
            }
            deps.drainPushAuthenticatedHandoffs = { expectedRecipient, nostrPrivateKey in
                PushNotificationExtensionBridge.drainAuthenticatedHandoffContents(
                    expectedRecipientPubkeyHex: expectedRecipient,
                    nostrPrivateKey: nostrPrivateKey,
                    now: now,
                    in: defaults
                )
            }

            let runtime = AppRuntime(
                keychain: MockKeychain(),
                idBridge: idBridge,
                dependencies: deps,
                transport: MockTransport(),
                userDefaults: defaults
            )
            runtime.start()

            let peerID = PeerID(nostr_: sender.publicKeyHex)

            let omittedContent = "hello without rumor id"
            let omittedCanonical = try NostrEvent(
                from: [
                    "pubkey": sender.publicKeyHex,
                    "created_at": nowUnix,
                    "kind": NostrProtocol.EventKind.dm.rawValue,
                    "tags": tags,
                    "content": omittedContent
                ]
            ).withComputedEventId()
            let omittedWrap = try makeCustomNIP17GiftWrap(
                rumorDict: [
                    "pubkey": sender.publicKeyHex,
                    "created_at": nowUnix,
                    "kind": 14,
                    "tags": tags,
                    "content": omittedContent
                ],
                sender: sender,
                recipient: recipient
            )

            let emptyContent = "hello with empty rumor id"
            let emptyCanonical = try NostrEvent(
                from: [
                    "pubkey": sender.publicKeyHex,
                    "created_at": nowUnix + 1,
                    "kind": NostrProtocol.EventKind.dm.rawValue,
                    "tags": tags,
                    "content": emptyContent
                ]
            ).withComputedEventId()
            let emptyWrap = try makeCustomNIP17GiftWrap(
                rumorDict: [
                    "id": "",
                    "pubkey": sender.publicKeyHex,
                    "created_at": nowUnix + 1,
                    "kind": 14,
                    "tags": tags,
                    "content": emptyContent
                ],
                sender: sender,
                recipient: recipient
            )

            for (wrap, expectedID) in [(omittedWrap, omittedCanonical.id), (emptyWrap, emptyCanonical.id)] {
                let pushContent = UNMutableNotificationContent()
                pushContent.userInfo = [
                    "event_id": wrap.id,
                    "gw": ["p": wrap.pubkey, "c": wrap.content]
                ]
                let decrypted = try #require(
                    NotificationServiceProcessor.process(
                        content: pushContent,
                        sharedDefaults: defaults,
                        recipientPrivateKey: recipient.privateKey,
                        now: now
                    )
                )
                #expect(decrypted.rumorID == expectedID)

                runtime.handleNotificationResponse(
                    identifier: UUID().uuidString,
                    userInfo: pushContent.userInfo
                )
                runtime.chatViewModel.endPrivateChat()

                await runtime.chatViewModel.nostrCoordinator.inbound.processNostrMessage(wrap)
            }

            let storedIDs = runtime.chatViewModel.privateMessages(for: peerID).map(\.id)
            #expect(storedIDs == [omittedCanonical.id, emptyCanonical.id])
            #expect(!runtime.conversations.unreadConversations.contains(.directPeer(peerID)))
        }
    }

    @Test func decryptGiftWrapEnforcesNIP17WireValidationParityAndSuppressesOmittedIDRewraps() throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let now = Date()
        let nowUnix = Int(now.timeIntervalSince1970)
        let tags = [["p", recipient.publicKeyHex, "wss://relay.example.com"]]
        // Leading/trailing whitespace + slashes + quotes + emoji must hash raw untrimmed content.
        let rawContent = "  check https://bitchat.free/a\"b 🌐  "

        let expectedCanonical = try NostrEvent(
            from: [
                "pubkey": sender.publicKeyHex,
                "created_at": nowUnix,
                "kind": NostrProtocol.EventKind.dm.rawValue,
                "tags": tags,
                "content": rawContent
            ]
        ).withComputedEventId()

        let omittedWrap = try makeCustomNIP17GiftWrap(
            rumorDict: [
                "pubkey": sender.publicKeyHex,
                "created_at": nowUnix,
                "kind": 14,
                "tags": tags,
                "content": rawContent
            ],
            sender: sender,
            recipient: recipient
        )
        let nullIDWrap = try makeCustomNIP17GiftWrap(
            rumorDict: [
                "id": NSNull(),
                "pubkey": sender.publicKeyHex,
                "created_at": nowUnix,
                "kind": 14,
                "tags": tags,
                "content": rawContent
            ],
            sender: sender,
            recipient: recipient
        )
        let validIDWrap = try makeCustomNIP17GiftWrap(
            rumorDict: [
                "id": expectedCanonical.id,
                "pubkey": sender.publicKeyHex,
                "created_at": nowUnix,
                "kind": 14,
                "tags": tags,
                "content": rawContent
            ],
            sender: sender,
            recipient: recipient
        )

        for validWrap in [omittedWrap, nullIDWrap, validIDWrap] {
            let pushDecrypted = try #require(
                NotificationServiceProcessor.decryptGiftWrap(
                    ephemeralPubkeyHex: validWrap.pubkey,
                    ciphertext: validWrap.content,
                    recipientPrivateKey: recipient.privateKey,
                    now: now
                )
            )
            let relayDecrypted = try NostrProtocol.decryptPrivateMessageDetailed(
                giftWrap: validWrap,
                recipientIdentity: recipient
            )
            #expect(pushDecrypted.rumorID == expectedCanonical.id)
            #expect(relayDecrypted.rumorID == expectedCanonical.id)
        }

        // Non-empty mismatched/malformed/non-string rumor IDs, missing/invalid/oversized tags,
        // and uppercase hex pubkeys must be rejected identically by both push and relay decoders.
        var tooManyTags = tags
        for idx in 0..<64 {
            tooManyTags.append(["t", "\(idx)"])
        }
        let invalidRumorDicts: [[String: Any]] = [
            [
                "id": "not-64-hex",
                "pubkey": sender.publicKeyHex,
                "created_at": nowUnix,
                "kind": 14,
                "tags": tags,
                "content": rawContent
            ],
            [
                "id": String(repeating: "f", count: 64),
                "pubkey": sender.publicKeyHex,
                "created_at": nowUnix,
                "kind": 14,
                "tags": tags,
                "content": rawContent
            ],
            [
                "id": expectedCanonical.id.uppercased(),
                "pubkey": sender.publicKeyHex,
                "created_at": nowUnix,
                "kind": 14,
                "tags": tags,
                "content": rawContent
            ],
            [
                "id": 42,
                "pubkey": sender.publicKeyHex,
                "created_at": nowUnix,
                "kind": 14,
                "tags": tags,
                "content": rawContent
            ],
            [
                "pubkey": sender.publicKeyHex,
                "created_at": nowUnix,
                "kind": 14,
                "content": rawContent
            ],
            [
                "pubkey": sender.publicKeyHex,
                "created_at": nowUnix,
                "kind": 14,
                "tags": "not-tag-matrix",
                "content": rawContent
            ],
            [
                "pubkey": sender.publicKeyHex,
                "created_at": nowUnix,
                "kind": 14,
                "tags": tooManyTags,
                "content": rawContent
            ],
            [
                "pubkey": sender.publicKeyHex.uppercased(),
                "created_at": nowUnix,
                "kind": 14,
                "tags": tags,
                "content": rawContent
            ]
        ]

        for invalidRumor in invalidRumorDicts {
            let invalidWrap = try makeCustomNIP17GiftWrap(
                rumorDict: invalidRumor,
                sender: sender,
                recipient: recipient
            )
            #expect(
                NotificationServiceProcessor.decryptGiftWrap(
                    ephemeralPubkeyHex: invalidWrap.pubkey,
                    ciphertext: invalidWrap.content,
                    recipientPrivateKey: recipient.privateKey,
                    now: now
                ) == nil
            )
            #expect(throws: NostrError.self) {
                _ = try NostrProtocol.decryptPrivateMessageDetailed(
                    giftWrap: invalidWrap,
                    recipientIdentity: recipient
                )
            }
        }

        // Uppercase seal hex fields must also fail signature validation like NostrEvent.isValidSignature().
        let rumorData = try JSONSerialization.data(
            withJSONObject: [
                "pubkey": sender.publicKeyHex,
                "created_at": nowUnix,
                "kind": 14,
                "tags": tags,
                "content": rawContent
            ],
            options: [.withoutEscapingSlashes]
        )
        let rumorJSON = try #require(String(data: rumorData, encoding: .utf8))
        let senderKey = try sender.schnorrSigningKey()
        let recipientPubData = try #require(Data(hexString: recipient.publicKeyHex))
        let sealConvKey = try NIP44v2.conversationKey(
            privateKey: senderKey.dataRepresentation,
            peerXOnlyPublicKey: recipientPubData
        )
        let sealCiphertext = try NIP44v2.encrypt(plaintext: rumorJSON, conversationKey: sealConvKey)
        let validSeal = try NostrEvent(
            pubkey: sender.publicKeyHex,
            createdAt: now,
            kind: .seal,
            tags: [],
            content: sealCiphertext
        ).sign(with: senderKey)
        let uppercaseSealDict: [String: Any] = [
            "id": validSeal.id.uppercased(),
            "pubkey": validSeal.pubkey,
            "created_at": validSeal.created_at,
            "kind": validSeal.kind,
            "tags": validSeal.tags,
            "content": validSeal.content,
            "sig": try #require(validSeal.sig)
        ]
        let uppercaseSealJSON = try #require(
            String(data: JSONSerialization.data(withJSONObject: uppercaseSealDict, options: [.withoutEscapingSlashes]), encoding: .utf8)
        )
        let wrapKey = try NostrIdentity.generate().schnorrSigningKey()
        let wrapConvKey = try NIP44v2.conversationKey(
            privateKey: wrapKey.dataRepresentation,
            peerXOnlyPublicKey: recipientPubData
        )
        let uppercaseSealWrap = try NostrEvent(
            pubkey: wrapKey.xonlyPublicKey.hexEncodedString(),
            createdAt: now,
            kind: .giftWrap,
            tags: [["p", recipient.publicKeyHex]],
            content: try NIP44v2.encrypt(plaintext: uppercaseSealJSON, conversationKey: wrapConvKey)
        ).sign(with: wrapKey)
        #expect(
            NotificationServiceProcessor.decryptGiftWrap(
                ephemeralPubkeyHex: uppercaseSealWrap.pubkey,
                ciphertext: uppercaseSealWrap.content,
                recipientPrivateKey: recipient.privateKey,
                now: now
            ) == nil
        )
        #expect(throws: NostrError.self) {
            _ = try NostrProtocol.decryptPrivateMessageDetailed(
                giftWrap: uppercaseSealWrap,
                recipientIdentity: recipient
            )
        }

        // Embedded bitchat1: private message with empty or omitted 0x00 messageID TLV must reject
        // content extraction on push and return nil in PrivateMessagePacket.decode.
        let emptyIDTLV = Data([0x00, 0x00, 0x01, 0x05]) + Data("hello".utf8)
        let missingIDTLV = Data([0x01, 0x05]) + Data("hello".utf8)
        for badTLV in [emptyIDTLV, missingIDTLV] {
            #expect(PrivateMessagePacket.decode(from: badTLV) == nil)
            let wire = try #require(BitchatPacket(
                type: MessageType.noiseEncrypted.rawValue,
                senderID: Data(repeating: 0x11, count: 8),
                recipientID: nil,
                timestamp: UInt64(now.timeIntervalSince1970 * 1000),
                payload: Data([NoisePayloadType.privateMessage.rawValue]) + badTLV,
                signature: nil,
                ttl: 7,
                version: 2
            ).toBinaryData(padding: true))
            let badEmbeddedWrap = try NostrProtocol.createPrivateMessage(
                content: "bitchat1:" + Base64URLCoding.encode(wire),
                recipientPubkey: recipient.publicKeyHex,
                senderIdentity: sender,
                rumorCreatedAt: now
            )
            let badEmbeddedDecrypted = try #require(
                NotificationServiceProcessor.decryptGiftWrap(
                    ephemeralPubkeyHex: badEmbeddedWrap.pubkey,
                    ciphertext: badEmbeddedWrap.content,
                    recipientPrivateKey: recipient.privateKey,
                    now: now
                )
            )
            #expect(badEmbeddedDecrypted.fullContent == nil)
            #expect(badEmbeddedDecrypted.embeddedMessageID == nil)
        }

        // Late push carrying a different outer gift-wrap ID is suppressed once main app records canonical rumorID.
        let suiteName = "nse-canonical-seen-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        PushNotificationExtensionBridge.sync(
            nostrPrivateKey: recipient.privateKey,
            hideMessagePreviews: false,
            persistPrivateHistory: true,
            in: defaults
        )
        PushNotificationExtensionBridge.recordSeenEventIDs([expectedCanonical.id], in: defaults)

        let rewrappedOmitted = try makeCustomNIP17GiftWrap(
            rumorDict: [
                "pubkey": sender.publicKeyHex,
                "created_at": nowUnix,
                "kind": 14,
                "tags": tags,
                "content": rawContent
            ],
            sender: sender,
            recipient: recipient
        )
        #expect(rewrappedOmitted.id != omittedWrap.id)

        let latePush = UNMutableNotificationContent()
        latePush.userInfo = [
            "event_id": rewrappedOmitted.id,
            "gw": ["p": rewrappedOmitted.pubkey, "c": rewrappedOmitted.content]
        ]
        _ = NotificationServiceProcessor.process(
            content: latePush,
            sharedDefaults: defaults,
            recipientPrivateKey: recipient.privateKey,
            now: now
        )
        #expect(NotificationServiceProcessor.shouldSuppressNotification(latePush))
        #expect(latePush.userInfo["bitchat_handoff_id"] == nil)
    }

    @Test func processSuppressesBareAndColonFavoriteControlsAndFallsBackOnOversizedOrInvalidCompressedFrames() throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let now = Date()

        let suiteName = "nse-fav-compressed-controls-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        PushNotificationExtensionBridge.sync(
            nostrPrivateKey: recipient.privateKey,
            hideMessagePreviews: false,
            persistPrivateHistory: true,
            peerNames: [sender.publicKeyHex.lowercased(): "Alice"],
            blockedPubkeys: [],
            mutedPubkeys: [],
            in: defaults
        )

        func makeWrappedNotification(embeddedContent: String) throws -> (content: UNMutableNotificationContent, decrypted: NotificationServiceProcessor.DecryptedPushDM?) {
            let wrap = try NostrProtocol.createPrivateMessage(
                content: embeddedContent,
                recipientPubkey: recipient.publicKeyHex,
                senderIdentity: sender,
                rumorCreatedAt: now
            )
            let content = UNMutableNotificationContent()
            content.userInfo = [
                "event_id": wrap.id,
                "gw": ["p": wrap.pubkey, "c": wrap.content]
            ]
            let decrypted = NotificationServiceProcessor.process(
                content: content,
                sharedDefaults: defaults,
                recipientPrivateKey: recipient.privateKey,
                now: now
            )
            return (content, decrypted)
        }

        func makeRawCompressedEmbeddedPacket(
            version: UInt8,
            compressedPayloadWithHeader: Data,
            route: [Data]? = nil
        ) -> String {
            let hasRoute = version == 2 && !(route?.isEmpty ?? true)
            var flags = BinaryProtocol.Flags.hasRecipient | BinaryProtocol.Flags.isCompressed
            if hasRoute {
                flags |= BinaryProtocol.Flags.hasRoute
            }
            var data = Data()
            data.append(version)
            data.append(MessageType.noiseEncrypted.rawValue)
            data.append(7)
            data.appendBigEndian(UInt64(1_750_000_000_000))
            data.append(flags)
            if version == 2 {
                data.appendBigEndian(UInt32(compressedPayloadWithHeader.count))
            } else {
                data.appendBigEndian(UInt16(compressedPayloadWithHeader.count))
            }
            data.append(Data(repeating: 0x11, count: 8))
            data.append(Data(repeating: 0x22, count: 8))
            if hasRoute, let route {
                data.append(UInt8(route.count))
                for hop in route {
                    data.append(hop.prefix(8))
                }
            }
            data.append(compressedPayloadWithHeader)
            return "bitchat1:" + Base64URLCoding.encode(data)
        }

        // 1. Bare and colon-delimited [FAVORITED]/[UNFAVORITED] (uncompressed) -> suppressed
        let controlPayloads = [
            "[FAVORITED]",
            "[UNFAVORITED]",
            "  [FAVORITED] \n",
            "  [UNFAVORITED]  ",
            "[FAVORITED]:\(sender.npub)",
            "[UNFAVORITED]:\(sender.npub)"
        ]
        for (idx, body) in controlPayloads.enumerated() {
            let embedded = try #require(NostrEmbeddedBitChat.encodePMForNostrNoRecipient(
                content: body,
                messageID: "fav-ctrl-\(idx)",
                timestamp: now
            ))
            let (content, decrypted) = try makeWrappedNotification(embeddedContent: embedded)
            let unwrapped = try #require(decrypted)
            #expect(unwrapped.isSilentControl)
            #expect(unwrapped.embeddedMessageID == "fav-ctrl-\(idx)")
            #expect(NotificationServiceProcessor.shouldSuppressNotification(content))
            #expect(NotificationServiceProcessor.deliveryContent(for: content).userInfo.isEmpty)
        }

        // 2. Compressed signed invite acceptance ([FAVORITED]:npub:k:s:b) -> suppressed
        let friendInvite = try #require(FriendInvite.makeSigned(
            nickname: "Alice",
            noisePublicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
            signingPublicKey: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
            nostrIdentity: sender
        ))
        let acceptancePM = PrivateMessagePacket(
            messageID: "compressed-invite-fav",
            content: friendInvite.favoriteAcceptancePayload()
        )
        var acceptanceNoise = Data([NoisePayloadType.privateMessage.rawValue])
        acceptanceNoise.append(try #require(acceptancePM.encode()))
        let acceptanceWire = try #require(BitchatPacket(
            type: MessageType.noiseEncrypted.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: 1_750_000_000_000,
            payload: acceptanceNoise,
            signature: nil,
            ttl: 7,
            version: 1
        ).toBinaryData(padding: true))
        #expect((acceptanceWire[BinaryProtocol.Offsets.flags] & BinaryProtocol.Flags.isCompressed) != 0)
        let (accContent, accDecrypted) = try makeWrappedNotification(
            embeddedContent: "bitchat1:" + Base64URLCoding.encode(acceptanceWire)
        )
        #expect(accDecrypted?.isSilentControl == true)
        #expect(accDecrypted?.embeddedMessageID == "compressed-invite-fav")
        #expect(NotificationServiceProcessor.shouldSuppressNotification(accContent))

        // 3. Explicitly compressed bare [FAVORITED] / [UNFAVORITED] (v2 routed frame) -> suppressed
        for (idx, body) in ["[FAVORITED]", "[UNFAVORITED]"].enumerated() {
            let pm = PrivateMessagePacket(messageID: "comp-bare-fav-\(idx)", content: body)
            var rawNoise = Data([NoisePayloadType.privateMessage.rawValue])
            rawNoise.append(try #require(pm.encode()))
            let compressed = try #require(Self.zlibCompressForTest(rawNoise))
            var v2Payload = Data()
            v2Payload.appendBigEndian(UInt32(rawNoise.count))
            v2Payload.append(compressed)

            let embedded = makeRawCompressedEmbeddedPacket(
                version: 2,
                compressedPayloadWithHeader: v2Payload,
                route: [Data(repeating: 0x33, count: 8)]
            )
            let (content, decrypted) = try makeWrappedNotification(embeddedContent: embedded)
            #expect(decrypted?.isSilentControl == true)
            #expect(decrypted?.embeddedMessageID == "comp-bare-fav-\(idx)")
            #expect(NotificationServiceProcessor.shouldSuppressNotification(content))
        }

        // 4. Normal user prose mentioning [FAVORITED] is NOT suppressed
        for (idx, body) in ["I [FAVORITED] your message", "[FAVORITED] looks awesome"].enumerated() {
            let embedded = try #require(NostrEmbeddedBitChat.encodePMForNostrNoRecipient(
                content: body,
                messageID: "fav-prose-\(idx)",
                timestamp: now
            ))
            let (content, decrypted) = try makeWrappedNotification(embeddedContent: embedded)
            #expect(decrypted?.isSilentControl == false)
            #expect(content.body == body)
            #expect(!NotificationServiceProcessor.shouldSuppressNotification(content))
        }

        // 5. Valid compressed v1 & v2 DMs still decode and notify normally
        let longDM = "Hello Alice, compressed status update: "
            + String(repeating: "all mesh links nominal! ", count: 5)
        for version: UInt8 in [1, 2] {
            let pm = PrivateMessagePacket(messageID: "comp-dm-v\(version)", content: longDM)
            var rawNoise = Data([NoisePayloadType.privateMessage.rawValue])
            rawNoise.append(try #require(pm.encode()))
            let wire = try #require(BitchatPacket(
                type: MessageType.noiseEncrypted.rawValue,
                senderID: Data(repeating: 0x11, count: 8),
                recipientID: Data(repeating: 0x22, count: 8),
                timestamp: 1_750_000_000_000,
                payload: rawNoise,
                signature: nil,
                ttl: 7,
                version: version
            ).toBinaryData(padding: true))
            #expect((wire[BinaryProtocol.Offsets.flags] & BinaryProtocol.Flags.isCompressed) != 0)
            let (content, decrypted) = try makeWrappedNotification(
                embeddedContent: "bitchat1:" + Base64URLCoding.encode(wire)
            )
            #expect(decrypted?.isSilentControl == false)
            #expect(decrypted?.embeddedMessageID == "comp-dm-v\(version)")
            #expect(content.title == "Alice")
            #expect(content.body == NotificationServiceProcessor.sanitizePreviewText(longDM))
            #expect(!NotificationServiceProcessor.shouldSuppressNotification(content))
        }

        // 6. Oversized/high-ratio and corrupt/under-declared compressed frames fall back safely
        //    to a generic alert (isSilentControl == false, nil fullContent/previewText, no silent drop)
        let bombRaw = Data(repeating: 0x00, count: 4_096)
        let bombCompressed = try #require(Self.zlibCompressForTest(bombRaw))
        var bombPayload = Data()
        bombPayload.appendBigEndian(UInt32(bombRaw.count))
        bombPayload.append(bombCompressed)
        let (bombContent, bombDecrypted) = try makeWrappedNotification(
            embeddedContent: makeRawCompressedEmbeddedPacket(version: 2, compressedPayloadWithHeader: bombPayload)
        )
        #expect(bombDecrypted?.isSilentControl == false)
        #expect(bombDecrypted?.fullContent == nil)
        #expect(bombDecrypted?.previewText == nil)
        #expect(!NotificationServiceProcessor.shouldSuppressNotification(bombContent))
        #expect(bombContent.title == "Alice")
        #expect(bombContent.body == NotificationServiceProcessor.fallbackBody)

        var corruptPayload = Data([0x00, 0x20])
        corruptPayload.append(Data([0xFF, 0xFE, 0xFD, 0xFC, 0xFB]))
        let (corruptContent, corruptDecrypted) = try makeWrappedNotification(
            embeddedContent: makeRawCompressedEmbeddedPacket(version: 1, compressedPayloadWithHeader: corruptPayload)
        )
        #expect(corruptDecrypted?.isSilentControl == false)
        #expect(corruptDecrypted?.fullContent == nil)
        #expect(corruptDecrypted?.previewText == nil)
        #expect(!NotificationServiceProcessor.shouldSuppressNotification(corruptContent))
        #expect(corruptContent.title == "Alice")
        #expect(corruptContent.body == NotificationServiceProcessor.fallbackBody)

        // The declared prefix must itself be a valid DM. Cutting through a TLV
        // would give the same fallback even if the decoder accepted truncation.
        let sampleDM = PrivateMessagePacket(messageID: "under-declared-dm", content: "Not a preview")
        var sampleNoise = Data([NoisePayloadType.privateMessage.rawValue])
        sampleNoise.append(try #require(sampleDM.encode()))
        var underDeclaredPayload = Data()
        underDeclaredPayload.appendBigEndian(UInt16(sampleNoise.count))
        sampleNoise.append(0x00)
        underDeclaredPayload.append(try #require(Self.zlibCompressForTest(sampleNoise)))
        let (underContent, underDecrypted) = try makeWrappedNotification(
            embeddedContent: makeRawCompressedEmbeddedPacket(version: 1, compressedPayloadWithHeader: underDeclaredPayload)
        )
        #expect(underDecrypted?.isSilentControl == false)
        #expect(underDecrypted?.embeddedMessageID == nil)
        #expect(underDecrypted?.fullContent == nil)
        #expect(underDecrypted?.previewText == nil)
        #expect(!NotificationServiceProcessor.shouldSuppressNotification(underContent))
        #expect(underContent.body == NotificationServiceProcessor.fallbackBody)
    }

    @Test func decompressEmbeddedPayloadRejectsBombsRatioUnderDeclaredAndInvalidHeaders() throws {
        // 1. Valid v1 & v2 payloads including non-zero startIndex Data slices
        let sample = Data("Hello compressed BitChat Noise payload! ".utf8) + Data(repeating: 0x5A, count: 120)
        let compressedSample = try #require(Self.zlibCompressForTest(sample))

        var v1Payload = Data([0xAA, 0xBB, 0xCC])
        v1Payload.appendBigEndian(UInt16(sample.count))
        v1Payload.append(compressedSample)
        let v1Slice = v1Payload.dropFirst(3)
        #expect(NotificationServiceProcessor.decompressEmbeddedPayload(v1Slice, version: 1) == sample)

        var v2Payload = Data([0xDD, 0xEE])
        v2Payload.appendBigEndian(UInt32(sample.count))
        v2Payload.append(compressedSample)
        let v2Slice = v2Payload.dropFirst(2)
        #expect(NotificationServiceProcessor.decompressEmbeddedPayload(v2Slice, version: 2) == sample)

        // 2. Unsupported version or truncated headers / missing compressed stream
        #expect(NotificationServiceProcessor.decompressEmbeddedPayload(v1Slice, version: 0) == nil)
        #expect(NotificationServiceProcessor.decompressEmbeddedPayload(v1Slice, version: 3) == nil)
        #expect(NotificationServiceProcessor.decompressEmbeddedPayload(Data(), version: 1) == nil)
        #expect(NotificationServiceProcessor.decompressEmbeddedPayload(Data([0x00]), version: 1) == nil)
        #expect(NotificationServiceProcessor.decompressEmbeddedPayload(Data([0x00, 0x10]), version: 1) == nil)
        #expect(NotificationServiceProcessor.decompressEmbeddedPayload(Data([0x00, 0x00, 0x10]), version: 2) == nil)
        #expect(NotificationServiceProcessor.decompressEmbeddedPayload(Data([0x00, 0x00, 0x00, 0x10]), version: 2) == nil)

        // 3. Zero original size
        var zeroV1 = Data([0x00, 0x00])
        zeroV1.append(compressedSample)
        #expect(NotificationServiceProcessor.decompressEmbeddedPayload(zeroV1, version: 1) == nil)

        var zeroV2 = Data([0x00, 0x00, 0x00, 0x00])
        zeroV2.append(compressedSample)
        #expect(NotificationServiceProcessor.decompressEmbeddedPayload(zeroV2, version: 2) == nil)

        // 4. Max original size boundary (maxPlaintextBytes + 512 succeeds; +513 fails)
        let maxDecompressedBytes = NotificationServiceProcessor.maxPlaintextBytes + 512
        var pattern = Data(capacity: 3_072)
        var lcg: UInt32 = 0x1234_5678
        for _ in 0..<3_072 {
            lcg = lcg &* 1_664_525 &+ 1_013_904_223
            pattern.append(UInt8((lcg >> 24) & 0xFF))
        }
        var maxSizedInput = Data()
        while maxSizedInput.count < maxDecompressedBytes {
            maxSizedInput.append(pattern)
        }
        maxSizedInput = Data(maxSizedInput.prefix(maxDecompressedBytes))
        let maxCompressed = try #require(Self.zlibCompressForTest(maxSizedInput))
        #expect(maxCompressed.count * 32 >= maxSizedInput.count)

        var atCap = Data()
        atCap.appendBigEndian(UInt32(maxDecompressedBytes))
        atCap.append(maxCompressed)
        #expect(NotificationServiceProcessor.decompressEmbeddedPayload(atCap, version: 2) == maxSizedInput)

        // Keep the declared size accurate and the ratio in bounds to isolate the cap.
        maxSizedInput.append(0x00)
        let overCapCompressed = try #require(Self.zlibCompressForTest(maxSizedInput))
        #expect(overCapCompressed.count * 32 >= maxSizedInput.count)
        var overCap = Data()
        overCap.appendBigEndian(UInt32(maxSizedInput.count))
        overCap.append(overCapCompressed)
        #expect(NotificationServiceProcessor.decompressEmbeddedPayload(overCap, version: 2) == nil)

        // 5. Deflate ratio bomb (>32x) rejected before decompression
        let bombZeros = Data(repeating: 0x00, count: 4_096)
        let compressedZeros = try #require(Self.zlibCompressForTest(bombZeros))
        #expect(compressedZeros.count * 32 < bombZeros.count)
        var ratioBombV2 = Data()
        ratioBombV2.appendBigEndian(UInt32(bombZeros.count))
        ratioBombV2.append(compressedZeros)
        #expect(NotificationServiceProcessor.decompressEmbeddedPayload(ratioBombV2, version: 2) == nil)

        // 6. Length mismatch: shorter actual output AND larger actual output (under-declared) than declared
        var overDeclared = Data()
        overDeclared.appendBigEndian(UInt16(sample.count + 20))
        overDeclared.append(compressedSample)
        #expect(NotificationServiceProcessor.decompressEmbeddedPayload(overDeclared, version: 1) == nil)

        var underDeclared = Data()
        underDeclared.appendBigEndian(UInt16(sample.count - 20))
        underDeclared.append(compressedSample)
        #expect(NotificationServiceProcessor.decompressEmbeddedPayload(underDeclared, version: 1) == nil)

        // 7. Corrupt or mid-stream truncated compressed stream
        var corrupt = Data([0x00, 0x20])
        corrupt.append(Data([0xFF, 0xFE, 0xFD, 0xFC, 0xFB, 0xFA]))
        #expect(NotificationServiceProcessor.decompressEmbeddedPayload(corrupt, version: 1) == nil)

        var truncatedStream = Data()
        truncatedStream.appendBigEndian(UInt16(sample.count))
        truncatedStream.append(compressedSample.dropLast(2))
        #expect(NotificationServiceProcessor.decompressEmbeddedPayload(truncatedStream, version: 1) == nil)
    }

    private static func zlibCompressForTest(_ data: Data) -> Data? {
        let capacity = max(data.count + 64, 128)
        var output = Data(count: capacity)
        let compressedSize = data.withUnsafeBytes { srcBuf in
            output.withUnsafeMutableBytes { dstBuf in
                guard let srcPtr = srcBuf.bindMemory(to: UInt8.self).baseAddress,
                      let dstPtr = dstBuf.bindMemory(to: UInt8.self).baseAddress else {
                    return 0
                }
                return compression_encode_buffer(dstPtr, capacity, srcPtr, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard compressedSize > 0 else { return nil }
        output.count = compressedSize
        return output
    }
}

private final class LockAsyncSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var signaled = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func signal() {
        let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
            guard !signaled else { return [] }
            signaled = true
            let copy = continuations
            continuations.removeAll()
            return copy
        }
        for cont in pending {
            cont.resume()
        }
    }

    func wait() async {
        await withCheckedContinuation { cont in
            let alreadySignaled: Bool = lock.withLock {
                if signaled { return true }
                continuations.append(cont)
                return false
            }
            if alreadySignaled {
                cont.resume()
            }
        }
    }
}
