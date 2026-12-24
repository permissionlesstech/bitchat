//
// NotificationServiceProcessor+MetadataAndCrypto.swift
// bitchat / bitchatNotificationServiceExtension
//
// NIP-17 / legacy v2 gift-wrap decryption, embedded BitChat classification,
// and ChaCha20-Poly1305 sealed extension metadata & handoff persistence.
//
// This is free and unencumbered software released into the public domain.
//

import BitNostrCore
import BitSecp256k1
import CryptoKit
import Foundation

extension NotificationServiceProcessor {
    /// Lowercase hex without `String(format:)` per byte. Gift-wrap decrypt
    /// and event-id checks do this for every push.
    static func lowercaseHex(_ bytes: some Sequence<UInt8>) -> String {
        NostrEventCrypto.lowercaseHex(bytes)
    }

    // MARK: - NIP-17 / NIP-44 v2 Decryption

    static func decryptGiftWrap(
        ephemeralPubkeyHex: String,
        ciphertext: String,
        recipientPrivateKey: Data,
        now: Date = Date()
    ) -> DecryptedPushDM? {
        guard ciphertext.utf8.count <= maxCiphertextBytes,
              let ephemeralPubData = hexData(ephemeralPubkeyHex), ephemeralPubData.count == 32,
              let ownKey = try? BitSecp256k1.SchnorrPrivateKey(dataRepresentation: recipientPrivateKey) else {
            return nil
        }
        let ownPubHex = Self.lowercaseHex(ownKey.xonlyPublicKey)
        let outerIsLegacy = ciphertext.hasPrefix("v2:")

        // Layer 1: Gift Wrap (kind 1059) -> Seal (kind 13)
        guard let sealJSON = NostrEventCrypto.decryptNIP17Layer(
            ciphertext: ciphertext,
            recipientPrivateKey: recipientPrivateKey,
            senderPubkeyData: ephemeralPubData
        ),
              sealJSON.utf8.count <= maxCiphertextBytes,
              let sealData = sealJSON.data(using: .utf8),
              let sealDict = try? JSONSerialization.jsonObject(with: sealData) as? [String: Any],
              (sealDict["kind"] as? Int) == 13,
              let sealTags = sealDict["tags"] as? [[String]],
              sealTags.isEmpty,
              let sealPubHex = sealDict["pubkey"] as? String,
              let sealCreatedAt = sealDict["created_at"] as? Int,
              sealCreatedAt >= 0,
              let sealContent = sealDict["content"] as? String,
              sealContent.utf8.count <= maxCiphertextBytes,
              let sealID = sealDict["id"] as? String,
              let sealSigHex = sealDict["sig"] as? String,
              NostrEventCrypto.isLowercaseHex(sealID, expectedUTF8Count: 64),
              NostrEventCrypto.isLowercaseHex(sealPubHex, expectedUTF8Count: 64),
              NostrEventCrypto.isLowercaseHex(sealSigHex, expectedUTF8Count: 128),
              let sealPubData = hexData(sealPubHex), sealPubData.count == 32,
              let sealSigData = hexData(sealSigHex), sealSigData.count == 64,
              NostrEventCrypto.verifyEventSignature(
                  idHex: sealID,
                  pubkeyHex: sealPubHex,
                  pubkeyData: sealPubData,
                  createdAt: sealCreatedAt,
                  kind: 13,
                  tags: sealTags,
                  content: sealContent,
                  signatureData: sealSigData
              ),
              sealContent.hasPrefix("v2:") == outerIsLegacy else {
            return nil
        }

        // Layer 2: Seal (kind 13) -> Rumor (kind 14)
        guard let rumorJSON = NostrEventCrypto.decryptNIP17Layer(
            ciphertext: sealContent,
            recipientPrivateKey: recipientPrivateKey,
            senderPubkeyData: sealPubData
        ),
              rumorJSON.utf8.count <= maxCiphertextBytes,
              let rumorData = rumorJSON.data(using: .utf8),
              let rumorDict = try? JSONSerialization.jsonObject(with: rumorData) as? [String: Any],
              (rumorDict["kind"] as? Int) == 14,
              (rumorDict["sig"] == nil || rumorDict["sig"] is NSNull),
              let rumorPubHex = rumorDict["pubkey"] as? String,
              rumorPubHex == sealPubHex,
              let rumorTags = rumorDict["tags"] as? [[String]],
              NostrEventCrypto.isWithinInboundTagLimits(
                  rumorTags,
                  maxTags: maxEventTags,
                  maxTagValues: maxEventTagValues,
                  maxTagValueBytes: maxEventTagValueBytes
              ),
              let rawContent = rumorDict["content"] as? String,
              let createdAt = rumorDict["created_at"] as? Int else {
            return nil
        }

        let senderHex = rumorPubHex
        guard validRumorTags(
            rumorTags,
            isLegacy: outerIsLegacy,
            recipientPubkeyHex: ownPubHex,
            senderPubkeyHex: senderHex
        ) else {
            return nil
        }

        guard createdAt >= 0 else {
            return nil
        }
        let age = now.timeIntervalSince1970 - TimeInterval(createdAt)
        guard age >= -TimeInterval(maxRumorClockSkewSeconds) else {
            return nil
        }

        let rumorID = NostrEventCrypto.computeEventID(
            pubkey: senderHex,
            createdAt: createdAt,
            kind: 14,
            tags: rumorTags,
            content: rawContent
        ).idHex
        if let rawID = rumorDict["id"], !(rawID is NSNull) {
            guard let claimedID = rawID as? String,
                  claimedID.isEmpty || claimedID == rumorID else {
                return nil
            }
        }

        if age > TimeInterval(maxRumorLookbackSeconds + maxRumorClockSkewSeconds) {
            return DecryptedPushDM(
                recipientPubkeyHex: ownPubHex,
                senderPubkeyHex: senderHex,
                rumorID: rumorID,
                embeddedMessageID: nil,
                createdAt: createdAt,
                fullContent: nil,
                previewText: nil,
                isSilentControl: true
            )
        }

        if ownPubHex == senderHex {
            return DecryptedPushDM(
                recipientPubkeyHex: ownPubHex,
                senderPubkeyHex: senderHex,
                rumorID: rumorID,
                embeddedMessageID: nil,
                createdAt: createdAt,
                fullContent: nil,
                previewText: nil,
                isSilentControl: true
            )
        }

        if rawContent.hasPrefix("bitchat1:") {
            var groupMessage: GroupMessageRef?
            let classified = classifyEmbeddedBitChat(
                rawContent,
                recipientPrivateKey: recipientPrivateKey,
                groupMessage: &groupMessage
            )
            return DecryptedPushDM(
                recipientPubkeyHex: ownPubHex,
                senderPubkeyHex: senderHex,
                rumorID: rumorID,
                embeddedMessageID: classified.embeddedMessageID,
                createdAt: createdAt,
                fullContent: classified.fullContent,
                previewText: classified.previewText,
                isSilentControl: classified.isSilentControl,
                isBitChatEmbedded: true,
                isLegacyV2: outerIsLegacy,
                isGroupMessage: classified.isGroupMessage,
                groupMessage: groupMessage
            )
        }

        if rawContent.utf8.count > maxPlaintextBytes {
            // Preserve authenticated sender metadata so blocked/muted/already-seen
            // suppression still runs even when full content exceeds handoff limits.
            // Slice well past a quoted reply header + 240-char preview window so a
            // Cashu token near the preview boundary cannot be truncated mid-prefix.
            let truncated = String(rawContent.prefix(2048))
            let preview = sanitizePreviewText(truncated)
            return DecryptedPushDM(
                recipientPubkeyHex: ownPubHex,
                senderPubkeyHex: senderHex,
                rumorID: rumorID,
                embeddedMessageID: nil,
                createdAt: createdAt,
                fullContent: nil,
                previewText: preview.isEmpty ? nil : preview,
                isSilentControl: false
            )
        }
        let trimmed = rawContent.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.hasPrefix("verify:") {
            return DecryptedPushDM(
                recipientPubkeyHex: ownPubHex,
                senderPubkeyHex: senderHex,
                rumorID: rumorID,
                embeddedMessageID: nil,
                createdAt: createdAt,
                fullContent: nil,
                previewText: nil,
                isSilentControl: true
            )
        }

        let preview = sanitizePreviewText(trimmed)
        return DecryptedPushDM(
            recipientPubkeyHex: ownPubHex,
            senderPubkeyHex: senderHex,
            rumorID: rumorID,
            embeddedMessageID: nil,
            createdAt: createdAt,
            fullContent: rawContent,
            previewText: preview,
            isSilentControl: false
        )
    }

    private static func validRumorTags(
        _ tags: [[String]],
        isLegacy: Bool,
        recipientPubkeyHex: String,
        senderPubkeyHex: String
    ) -> Bool {
        if tags.isEmpty { return true }
        if isLegacy {
            return tags.count == 1
                && tags[0].count == 2
                && tags[0][0] == "p"
                && tags[0][1] == recipientPubkeyHex
        }
        let pTags = tags.filter { $0.first == "p" }
        guard !pTags.isEmpty else { return false }
        let addressesRecipient = pTags.contains { tag in
            tag.count >= 2 && tag[1].lowercased() == recipientPubkeyHex
        }
        let isSelfCopy = senderPubkeyHex == recipientPubkeyHex && pTags.contains { tag in
            tag.count >= 2 && tag[1].count == 64
        }
        return addressesRecipient || isSelfCopy
    }

    private static func handoffSealingKey(nostrPrivateKey: Data) -> SymmetricKey {
        HKDF<CryptoKit.SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: nostrPrivateKey),
            salt: Data("bitchat-push-handoff-v1".utf8),
            info: Data("pending-handoffs".utf8),
            outputByteCount: 32
        )
    }

    static func metadataSealingKey(nostrPrivateKey: Data) -> SymmetricKey {
        HKDF<CryptoKit.SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: nostrPrivateKey),
            salt: Data("bitchat-push-metadata-v1".utf8),
            info: Data("contact-blocklist-metadata".utf8),
            outputByteCount: 32
        )
    }

    private static let binaryMetadataMagic: [UInt8] = [0x42, 0x43, 0x4D, 0x31] // "BCM1"

    private static func encodeBinaryMetadata(_ metadata: SealedExtensionMetadata) -> Data {
        var out = Data()
        let estimated = 32
            + metadata.peerNames.count * 84
            + metadata.peerIDs.count * 136
            + (metadata.blockedPubkeys.count + metadata.mutedPubkeys.count + metadata.ephemeralPubkeys.count) * 68
            + (metadata.mutedGroupIDs.count + metadata.leftGroupEpochs.count) * 52
        out.reserveCapacity(estimated)
        out.append(contentsOf: binaryMetadataMagic)

        func appendUInt32(_ value: UInt32) {
            var big = value.bigEndian
            withUnsafeBytes(of: &big) { out.append(contentsOf: $0) }
        }
        func appendString(_ string: String) {
            let utf8 = string.utf8
            appendUInt32(UInt32(utf8.count))
            out.append(contentsOf: utf8)
        }
        func appendMap(_ map: [String: String]) {
            appendUInt32(UInt32(map.count))
            for (k, v) in map {
                appendString(k)
                appendString(v)
            }
        }
        func appendList(_ list: [String]) {
            appendUInt32(UInt32(list.count))
            for item in list {
                appendString(item)
            }
        }

        appendMap(metadata.peerNames)
        appendMap(metadata.peerIDs)
        appendList(metadata.blockedPubkeys)
        appendList(metadata.mutedPubkeys)
        appendList(metadata.ephemeralPubkeys)
        appendList(metadata.mutedGroupIDs)
        appendMap(metadata.leftGroupEpochs.mapValues { String($0) })
        return out
    }

    private static func decodeBinaryMetadata(_ data: Data) -> SealedExtensionMetadata? {
        guard data.count >= 24 else { return nil }
        return data.withUnsafeBytes { raw -> SealedExtensionMetadata? in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard bytes[0] == binaryMetadataMagic[0],
                  bytes[1] == binaryMetadataMagic[1],
                  bytes[2] == binaryMetadataMagic[2],
                  bytes[3] == binaryMetadataMagic[3] else {
                return nil
            }
            var offset = 4
            let total = bytes.count

            func readUInt32() -> Int? {
                guard offset + 4 <= total else { return nil }
                let value = (UInt32(bytes[offset]) << 24)
                    | (UInt32(bytes[offset + 1]) << 16)
                    | (UInt32(bytes[offset + 2]) << 8)
                    | UInt32(bytes[offset + 3])
                offset += 4
                return Int(value)
            }
            func readString() -> String? {
                guard let len = readUInt32(), len >= 0, offset + len <= total else { return nil }
                let slice = UnsafeBufferPointer(rebasing: bytes[offset..<(offset + len)])
                offset += len
                return String(bytes: slice, encoding: .utf8)
            }
            func readMap() -> [String: String]? {
                guard let count = readUInt32(), count <= 100_000 else { return nil }
                var map: [String: String] = [:]
                map.reserveCapacity(count)
                for _ in 0..<count {
                    guard let k = readString(), let v = readString() else { return nil }
                    map[k] = v
                }
                return map
            }
            func readList() -> [String]? {
                guard let count = readUInt32(), count <= 100_000 else { return nil }
                var list: [String] = []
                list.reserveCapacity(count)
                for _ in 0..<count {
                    guard let s = readString() else { return nil }
                    list.append(s)
                }
                return list
            }

            guard let peerNames = readMap(),
                  let peerIDs = readMap(),
                  let blockedPubkeys = readList(),
                  let mutedPubkeys = readList(),
                  let ephemeralPubkeys = readList(),
                  // Both are absent in metadata sealed before they existed.
                  let mutedGroupIDs = offset == total ? [] : readList(),
                  let leftGroupEpochs = offset == total ? [:] : readMap(),
                  offset == total else {
                return nil
            }
            return SealedExtensionMetadata(
                peerNames: peerNames,
                peerIDs: peerIDs,
                blockedPubkeys: blockedPubkeys,
                mutedPubkeys: mutedPubkeys,
                ephemeralPubkeys: ephemeralPubkeys,
                mutedGroupIDs: mutedGroupIDs,
                leftGroupEpochs: leftGroupEpochs.compactMapValues { UInt32($0) }
            )
        }
    }

    static func sealMetadata(
        _ metadata: SealedExtensionMetadata,
        nostrPrivateKey: Data
    ) -> Data? {
        guard nostrPrivateKey.count == 32 else { return nil }
        var encoded = encodeBinaryMetadata(metadata)
        defer { zeroize(&encoded) }
        return try? SealedEnvelopeCodec.seal(
            encoded,
            using: metadataSealingKey(nostrPrivateKey: nostrPrivateKey)
        )
    }

    static func openMetadata(
        _ combined: Data,
        nostrPrivateKey: Data
    ) -> SealedExtensionMetadata? {
        guard nostrPrivateKey.count == 32 else { return nil }
        return openMetadata(combined, metadataKey: metadataSealingKey(nostrPrivateKey: nostrPrivateKey))
    }

    static func openMetadata(
        _ combined: Data,
        metadataKey: SymmetricKey
    ) -> SealedExtensionMetadata? {
        guard var plaintext = try? SealedEnvelopeCodec.open(combined, using: metadataKey) else {
            return nil
        }
        defer { zeroize(&plaintext) }
        if let decoded = decodeBinaryMetadata(plaintext) {
            return decoded
        }
        return try? JSONDecoder().decode(SealedExtensionMetadata.self, from: plaintext)
    }

    static func loadMetadata(
        from sharedDefaults: UserDefaults?,
        nostrPrivateKey: Data
    ) -> SealedExtensionMetadata {
        guard let sharedDefaults, nostrPrivateKey.count == 32 else { return SealedExtensionMetadata() }
        let raw = sharedDefaults.data(forKey: sealedMetadataKey)
        return loadMetadata(
            from: sharedDefaults,
            preloadedRawSealed: raw,
            metadataKey: metadataSealingKey(nostrPrivateKey: nostrPrivateKey)
        )
    }

    static func loadMetadata(
        from sharedDefaults: UserDefaults,
        preloadedRawSealed: Data?,
        metadataKey: SymmetricKey
    ) -> SealedExtensionMetadata {
        if let raw = preloadedRawSealed {
            return openMetadata(raw, metadataKey: metadataKey) ?? SealedExtensionMetadata()
        }
        // Backwards-compatible fallback for pre-migration installs before the first
        // main-app sync seals and removes the legacy plaintext keys.
        return SealedExtensionMetadata(
            peerNames: sharedDefaults.dictionary(forKey: peerNamesKey) as? [String: String] ?? [:],
            peerIDs: sharedDefaults.dictionary(forKey: peerIDsKey) as? [String: String] ?? [:],
            blockedPubkeys: sharedDefaults.stringArray(forKey: blockedPubkeysKey) ?? [],
            mutedPubkeys: sharedDefaults.stringArray(forKey: mutedPubkeysKey) ?? []
        )
    }

    static func storeAuthenticatedHandoffLocked(
        _ handoff: PendingAuthenticatedHandoff,
        in sharedDefaults: UserDefaults,
        nostrPrivateKey: Data
    ) -> Bool {
        guard nostrPrivateKey.count == 32 else { return false }
        let sealingKey = handoffSealingKey(nostrPrivateKey: nostrPrivateKey)
        var handoffs: [PendingAuthenticatedHandoff] = []
        if let raw = sharedDefaults.data(forKey: pendingHandoffsKey),
           let decoded = try? SealedEnvelopeCodec.openJSON(
               [PendingAuthenticatedHandoff].self,
               from: raw,
               using: sealingKey
           ) {
            handoffs = decoded
        }
        let nowSeconds = handoff.storedAt
        handoffs.removeAll { entry in
            let age = nowSeconds - entry.storedAt
            return age > handoffTTLSeconds || age < -maxRumorClockSkewSeconds
        }
        handoffs.append(handoff)
        if handoffs.count > maxPendingHandoffs {
            handoffs.removeFirst(handoffs.count - maxPendingHandoffs)
        }
        guard let sealed = try? SealedEnvelopeCodec.sealJSON(handoffs, using: sealingKey) else {
            return false
        }
        sharedDefaults.set(sealed, forKey: pendingHandoffsKey)
        return true
    }

    /// A stable ID for the unsealed delivered list. It is keyed with this
    /// device's Nostr key, so it differs on every member's device and cannot
    /// be matched to a recorded packet, and it looks like any other event ID.
    private static func groupDeliveryID(_ kind: String, _ stableBytes: Data, recipientPrivateKey: Data) -> String {
        let key = HKDF<CryptoKit.SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: recipientPrivateKey),
            salt: Data("bitchat-push-group-delivery-id-v1".utf8),
            info: Data(kind.utf8),
            outputByteCount: 32
        )
        return lowercaseHex(HMAC<CryptoKit.SHA256>.authenticationCode(for: stableBytes, using: key))
    }

    /// An invite is signed again for each resend, so only its group ID, epoch
    /// and key are stable.
    private static func groupInviteStableBytes(_ state: Data) -> Data? {
        guard let groupID = EmbeddedBitChatCodec.groupField(0x01, length: 16, in: state),
              let key = EmbeddedBitChatCodec.groupField(0x03, length: 32, in: state),
              let epoch = EmbeddedBitChatCodec.groupField(0x04, length: 4, in: state) else { return nil }
        return groupID + epoch + key
    }

    private static func classifyEmbeddedBitChat(
        _ raw: String,
        recipientPrivateKey: Data,
        groupMessage: inout GroupMessageRef?
    ) -> (
        fullContent: String?,
        previewText: String?,
        embeddedMessageID: String?,
        isGroupMessage: Bool,
        isSilentControl: Bool
    ) {
        let encoded = String(raw.dropFirst("bitchat1:".count))
        var b64 = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem != 0 { b64 += String(repeating: "=", count: 4 - rem) }
        guard let packet = Data(base64Encoded: b64), packet.count >= 22 else {
            return (nil, nil, nil, false, true)
        }

        let version = packet[packet.startIndex]
        let headerSize: Int
        switch version {
        case 1: headerSize = 14
        case 2: headerSize = 16
        default: return (nil, nil, nil, false, true)
        }
        guard packet.count >= headerSize + 8 else { return (nil, nil, nil, false, true) }

        let msgType = packet[packet.startIndex + 1]
        let flags = packet[packet.startIndex + 11]
        let hasRecipient = (flags & 0x01) != 0
        let isCompressed = (flags & 0x04) != 0
        let hasRoute = version == 2 && (flags & 0x08) != 0

        let payloadLength: Int
        if version == 1 {
            payloadLength = (Int(packet[packet.startIndex + 12]) << 8) | Int(packet[packet.startIndex + 13])
        } else {
            payloadLength = (Int(packet[packet.startIndex + 12]) << 24)
                | (Int(packet[packet.startIndex + 13]) << 16)
                | (Int(packet[packet.startIndex + 14]) << 8)
                | Int(packet[packet.startIndex + 15])
        }

        var payloadOffset = headerSize + 8 + (hasRecipient ? 8 : 0)
        if hasRoute {
            guard payloadOffset < packet.count else { return (nil, nil, nil, false, true) }
            let hopCount = Int(packet[packet.startIndex + payloadOffset])
            payloadOffset += 1 + hopCount * 8
        }
        guard payloadLength > 0, payloadOffset + payloadLength <= packet.count else {
            return (nil, nil, nil, false, true)
        }
        let payload = packet[(packet.startIndex + payloadOffset)..<(packet.startIndex + payloadOffset + payloadLength)]

        if msgType == 0x25 {
            let envelope = isCompressed
                ? decompressEmbeddedPayload(payload, version: version) ?? Data()
                : Data(payload)
            if EmbeddedBitChatCodec.isSilentGroupTelemetryEnvelope(envelope) {
                return (nil, nil, nil, true, true)
            }
            if let groupID = EmbeddedBitChatCodec.groupField(0x01, length: 16, in: envelope) {
                let epoch = EmbeddedBitChatCodec.groupField(0x02, in: envelope)
                    .flatMap { $0.count == 4 ? $0.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } : nil }
                groupMessage = GroupMessageRef(groupID: lowercaseHex(groupID), epoch: epoch)
            }
            // Group messages have no readable message ID, and every resend
            // gets a new rumor ID. The sealed payload is resent unchanged.
            return (
                nil,
                localized("push.preview.new_group_message", fallback: "New group message"),
                groupDeliveryID("message", Data(payload), recipientPrivateKey: recipientPrivateKey),
                true,
                false
            )
        }

        guard msgType == 0x11 else {
            return (nil, nil, nil, false, true)
        }
        let decodedPayload: Data
        if isCompressed {
            guard let inflated = decompressEmbeddedPayload(payload, version: version) else {
                return (nil, nil, nil, false, false)
            }
            decodedPayload = inflated
        } else {
            decodedPayload = Data(payload)
        }
        guard let noiseType = decodedPayload.first else { return (nil, nil, nil, false, true) }
        switch noiseType {
        case 0x01:
            let tlvBytes = Data(decodedPayload.dropFirst())
            let decoded = EmbeddedBitChatCodec.decodePrivateMessageTLV(tlvBytes, maxPlaintextBytes: maxPlaintextBytes)
            if let text = decoded.content {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty
                    || isFavoriteControlContent(trimmed)
                    || trimmed.hasPrefix("verify:") {
                    return (nil, nil, decoded.messageID, false, true)
                }
                let handoffContent = text.utf8.count <= maxPlaintextBytes ? text : nil
                return (handoffContent, sanitizePreviewText(trimmed), decoded.messageID, false, false)
            }
            return (nil, nil, decoded.messageID, false, false)
        case 0x06:
            return (
                nil,
                localized("push.preview.group_invitation", fallback: "Group invitation"),
                groupInviteStableBytes(Data(decodedPayload.dropFirst()))
                    .map { groupDeliveryID("invite", $0, recipientPrivateKey: recipientPrivateKey) },
                true,
                false
            )
        case 0x20:
            return (nil, localized("push.preview.new_media_message", fallback: "New media message"), nil, false, false)
        default:
            return (nil, nil, nil, false, true)
        }
    }

    /// Shared with the DM receiver: a marker followed by prose is chat text,
    /// not a favorite update. Only a colon can introduce a control payload.
    static func isFavoriteControlContent(_ trimmed: String) -> Bool {
        EmbeddedBitChatCodec.isFavoriteControlContent(trimmed)
    }

    static func decompressEmbeddedPayload(_ payload: Data.SubSequence, version: UInt8) -> Data? {
        EmbeddedBitChatCodec.decompressEmbeddedPayload(
            payload,
            version: version,
            maxDecompressedBytes: maxPlaintextBytes + 512
        )
    }

    private static func zeroize(_ data: inout Data) {
        NostrEventCrypto.zeroize(&data)
    }

    static func shortNpub(forHex hex: String) -> String {
        if let data = hexData(hex),
           let npub = try? Bech32.encode(hrp: "npub", data: data),
           npub.count > 16 {
            return "\(npub.prefix(10))…\(npub.suffix(6))"
        }
        return String(hex.prefix(12))
    }

    static func hexData(_ hex: String) -> Data? {
        NostrEventCrypto.hexData(hex)
    }
}
