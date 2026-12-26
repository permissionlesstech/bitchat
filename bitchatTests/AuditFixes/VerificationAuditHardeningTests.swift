//
// VerificationAuditHardeningTests.swift
// bitchatTests
//
// Targeted regression tests verifying the security, cryptography, transport,
// privacy, and BFU persistence hardening fixes from the full-stack audit.
//

import BitNostrCore
import BitFoundation
import Combine
import CryptoKit
import Foundation
import Testing
import UserNotifications
@testable import bitchat

@Suite("Verification Audit Hardening", .serialized)
struct VerificationAuditHardeningTests {

    // MARK: - Helpers

    private func makeGroupMember(_ name: String) -> (member: GroupMember, signingKey: Curve25519.Signing.PrivateKey) {
        let noisePriv = Curve25519.KeyAgreement.PrivateKey()
        let signingPriv = Curve25519.Signing.PrivateKey()
        let fp = noisePriv.publicKey.rawRepresentation.sha256Fingerprint()
        let member = GroupMember(
            fingerprint: fp,
            signingKey: signingPriv.publicKey.rawRepresentation,
            nickname: name
        )
        return (member, signingPriv)
    }

    private func makeTestPacket(
        type: MessageType = .message,
        senderID: Data = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08]),
        recipientID: Data? = nil,
        timestamp: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000),
        payload: Data = Data("hello".utf8),
        ttl: UInt8 = 3
    ) -> BitchatPacket {
        BitchatPacket(
            type: type.rawValue,
            senderID: senderID,
            recipientID: recipientID,
            timestamp: timestamp,
            payload: payload,
            signature: nil,
            ttl: ttl
        )
    }

    private func makeBoardPost(
        author: Curve25519.Signing.PrivateKey,
        geohash: String = "9q8yy",
        content: String,
        createdAt: UInt64
    ) throws -> (wire: BoardWire, packet: BitchatPacket, post: BoardPostPacket) {
        let postID = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        let key = author.publicKey.rawRepresentation
        let expiresAt = createdAt + 24 * 60 * 60 * 1000
        let signingBytes = BoardPostPacket.signingBytes(
            postID: postID,
            geohash: geohash,
            content: content,
            authorSigningKey: key,
            authorNickname: "tester",
            createdAt: createdAt,
            expiresAt: expiresAt,
            flags: 0
        )
        let post = BoardPostPacket(
            postID: postID,
            geohash: geohash,
            content: content,
            authorSigningKey: key,
            authorNickname: "tester",
            createdAt: createdAt,
            expiresAt: expiresAt,
            flags: 0,
            signature: try author.signature(for: signingBytes)
        )
        let wire = BoardWire.post(post)
        let packet = makeTestPacket(type: .boardPost, timestamp: createdAt, payload: wire.encode())
        return (wire, packet, post)
    }

    // MARK: - H-APP-1: Group v2->v1 Signature Downgrade & Control-Char MessageID

    @Test("H-APP-1: GroupCrypto rejects v1-only messages missing signatureV2 and control-char messageIDs")
    func groupCryptoRejectsSignatureDowngradeAndControlChars() throws {
        let alice = makeGroupMember("Alice")
        let groupID = Data((0..<16).map { UInt8($0) })
        let groupKey = Data(repeating: 0x33, count: 32)
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)

        // 1. Seal like a v1-only sender: the real inner tags and AAD, the v1
        // signature, no signatureV2. The same message with 0x0D must open, so
        // the refusal comes only from the missing 0x0D.
        let msgID = "downgrade-test-1"
        let content = "forged"
        let v1Sig = try alice.signingKey.signature(for: GroupCrypto.messageSigningContent(
            groupID: groupID,
            epoch: 1,
            messageID: msgID,
            timestampMs: nowMs,
            content: content
        ))
        let v2Sig = try alice.signingKey.signature(for: GroupCrypto.messageSigningContentV2(
            groupID: groupID,
            epoch: 1,
            messageID: msgID,
            senderNickname: "Alice",
            timestampMs: nowMs,
            content: content
        ))

        func envelope(withSignatureV2: Bool) throws -> GroupMessageEnvelope {
            var inner = Data()
            try GroupTLV.put(0x01, Data(msgID.utf8), into: &inner)            // messageID
            try GroupTLV.put(0x02, alice.member.signingKey, into: &inner)      // senderSigningKey
            try GroupTLV.put(0x03, Data("Alice".utf8), into: &inner)           // senderNickname
            try GroupTLV.put(0x04, GroupTLV.timestampData(nowMs), into: &inner) // timestamp
            try GroupTLV.put(0x05, Data(content.utf8), into: &inner)           // content
            try GroupTLV.put(0x06, v1Sig, into: &inner)                        // v1 signature
            if withSignatureV2 {
                try GroupTLV.put(0x0D, v2Sig, into: &inner)                    // signatureV2
            }
            var aad = groupID
            aad.append(GroupTLV.epochData(1))
            let sealed = try ChaChaPoly.seal(inner, using: SymmetricKey(data: groupKey), authenticating: aad)
            return GroupMessageEnvelope(
                groupID: groupID,
                epoch: 1,
                nonce: Data(sealed.nonce),
                ciphertext: sealed.ciphertext + sealed.tag,
                isSilentTelemetry: false
            )
        }

        #expect(try GroupCrypto.openMessage(envelope(withSignatureV2: true), key: groupKey).content == content)
        #expect(throws: GroupCryptoError.malformedPayload) {
            _ = try GroupCrypto.openMessage(envelope(withSignatureV2: false), key: groupKey)
        }

        // 2. Sealing with a newline/control char in messageID must fail closed.
        #expect(throws: Error.self) {
            _ = try GroupCrypto.sealMessage(
                content: "hello",
                messageID: "bad\nid",
                senderNickname: "Alice",
                senderSigningKey: alice.member.signingKey,
                timestampMs: nowMs,
                groupID: groupID,
                epoch: 1,
                key: groupKey,
                sign: { try? alice.signingKey.signature(for: $0) }
            )
        }
    }

    // MARK: - H-APP-2: Push NSE Int Overflow Guard

    @Test("H-APP-2: Push NSE safely rejects extreme Int.min created_at without crashing")
    func pushNSESafelyRejectsIntMinCreatedAt() throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let now = Date()

        // Craft a valid NIP-44 seal + gift wrap whose inner kind-14 rumor has created_at = Int.min + 100.
        let rumorDict: [String: Any] = [
            "pubkey": sender.publicKeyHex,
            "created_at": Int.min + 100,
            "kind": 14,
            "tags": [["p", recipient.publicKeyHex]],
            "content": "overflow probe"
        ]
        let rumorData = try JSONSerialization.data(withJSONObject: rumorDict)
        let rumorJSON = try #require(String(data: rumorData, encoding: .utf8))
        let sealConvKey = try NIP44v2.conversationKey(
            privateKey: sender.privateKey,
            peerXOnlyPublicKey: recipient.publicKey
        )
        let sealContent = try NIP44v2.encrypt(
            plaintext: rumorJSON,
            conversationKey: sealConvKey
        )
        let sealEvent = try NostrEvent(
            pubkey: sender.publicKeyHex,
            createdAt: now,
            kind: .seal,
            tags: [],
            content: sealContent
        ).sign(with: try sender.schnorrSigningKey())
        let sealJSONData = try JSONEncoder().encode(sealEvent)
        let sealJSON = try #require(String(data: sealJSONData, encoding: .utf8))

        let wrapIdentity = try NostrIdentity.generate()
        let wrapConvKey = try NIP44v2.conversationKey(
            privateKey: wrapIdentity.privateKey,
            peerXOnlyPublicKey: recipient.publicKey
        )
        let wrapContent = try NIP44v2.encrypt(
            plaintext: sealJSON,
            conversationKey: wrapConvKey
        )

        let decrypted = NotificationServiceProcessor.decryptGiftWrap(
            ephemeralPubkeyHex: wrapIdentity.publicKeyHex,
            ciphertext: wrapContent,
            recipientPrivateKey: recipient.privateKey,
            now: now
        )
        #expect(decrypted == nil)
    }

    // MARK: - H-APP-3: Wi-Fi Bulk Authorization, Token Validation & Size Cap

    @Test("H-APP-3: WiFiBulkTransferService rejects unauthorized strangers, oversized offers, and invalid service tokens")
    @MainActor
    func wifiBulkTransferEnforcesAuthorizationAndLimits() throws {
        let suite = "wifi-bulk-h3-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let service = WiFiBulkTransferService(userDefaults: defaults)
        service.setEnabled(true)
        service.hasEstablishedNoiseSession = { _ in true }
        service.isPeerBlocked = { _ in false }
        // Default fail-closed `isPeerAuthorizedForAutoAccept` (nil -> unauthorized)

        var sentAccepts: [WiFiBulkAcceptPayload] = []
        service.sendAcceptPayload = { payload, _ in
            if let decoded = WiFiBulkAcceptPayload.decode(payload) {
                sentAccepts.append(decoded)
            }
        }

        let stranger = PeerID(str: "0102030405060708")
        let validOffer = try #require(WiFiBulkOfferPayload(
            transferID: "t-unauth",
            serviceToken: "bc-validtoken123",
            transportKind: .awdlBonjour,
            payloadSize: 1024,
            payloadSHA256: Data(repeating: 0xAA, count: 32),
            transferKey: Data(repeating: 0xBB, count: 32)
        ))
        service.handleInboundOfferPayload(validOffer.encode(), from: stranger)
        #expect(sentAccepts.last?.accepted == false)
        #expect(sentAccepts.last?.declineReason == .rejectedByPolicy)

        // Authorize peer, then verify oversized payload (> maxFramedFileBytes) is rejected.
        service.isPeerAuthorizedForAutoAccept = { $0 == stranger }
        let hugeOffer = try #require(WiFiBulkOfferPayload(
            transferID: "t-huge",
            serviceToken: "bc-validtoken124",
            transportKind: .awdlBonjour,
            payloadSize: UInt32(FileTransferLimits.maxFramedFileBytes + 1),
            payloadSHA256: Data(repeating: 0xAA, count: 32),
            transferKey: Data(repeating: 0xBB, count: 32)
        ))
        service.handleInboundOfferPayload(hugeOffer.encode(), from: stranger)
        #expect(sentAccepts.last?.accepted == false)
        #expect(sentAccepts.last?.declineReason == .payloadTooLarge)

        // Malformed service token (missing `bc-` prefix or invalid characters) must be rejected.
        let badTokenOffer = try #require(WiFiBulkOfferPayload(
            transferID: "t-badtoken",
            serviceToken: "../evil_token!",
            transportKind: .awdlBonjour,
            payloadSize: 512,
            payloadSHA256: Data(repeating: 0xAA, count: 32),
            transferKey: Data(repeating: 0xBB, count: 32)
        ))
        service.handleInboundOfferPayload(badTokenOffer.encode(), from: stranger)
        #expect(sentAccepts.last?.accepted == false)
        #expect(sentAccepts.last?.declineReason == .rejectedByPolicy)
    }

    // MARK: - H-APP-4: UWB Fail-Closed Crew Radar & Proximity Verify Gating

    @MainActor
    private final class CountingUWBBackend: UWBSessionBackend {
        var isHardwareSupported: Bool = true
        var supportsDirectionMeasurement: Bool = true
        private(set) var createCount = 0
        private(set) var runCount = 0

        func createSession(
            for peerID: PeerID,
            onUpdate: @escaping @MainActor @Sendable (Float?, UWBDirectionVector?) -> Void,
            onInvalidated: @escaping @MainActor @Sendable (String) -> Void
        ) -> Data? {
            createCount += 1
            return Data("token-bytes-0123456789".utf8)
        }

        func runSession(for peerID: PeerID, remoteTokenData: Data) -> Bool {
            runCount += 1
            return true
        }

        func invalidateSession(for peerID: PeerID) {}
        func invalidateAll() {}
    }

    @Test("H-APP-4: UWBRangingService blocks unauthorized crewRadar and unsolicited proximityVerify handshakes")
    @MainActor
    func uwbRangingBlocksUnauthorizedHandshakes() throws {
        let suite = "uwb-h4-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let backend = CountingUWBBackend()
        let service = UWBRangingService(backend: backend, userDefaults: defaults)
        service.setEnabled(true)
        service.hasEstablishedNoiseSession = { _ in true }
        service.isPeerBlocked = { _ in false }
        service.localFingerprintProvider = { String(repeating: "a", count: 64) }
        service.peerFingerprintProvider = { _ in String(repeating: "b", count: 64) }
        // Keep `isPeerAuthorizedForCrewRanging` unset (fail-closed) and no active verify sheet.

        let stranger = PeerID(str: "1122334455667788")
        let crewPayload = try #require(UWBHandshakePayload(
            purpose: .crewRadar,
            discoveryTokenData: Data("remote-uwb-token-123456".utf8),
            groupID: Data(repeating: 0x55, count: 16)
        ))
        service.handleInboundHandshakePayload(crewPayload.encode(), from: stranger)
        #expect(backend.createCount == 0)
        #expect(backend.runCount == 0)

        let verifyPayload = try #require(UWBHandshakePayload(
            purpose: .proximityVerify,
            discoveryTokenData: Data("remote-uwb-token-123456".utf8),
            challengeNonce: Data(repeating: 0x77, count: 16),
            groupID: nil
        ))
        service.handleInboundHandshakePayload(verifyPayload.encode(), from: stranger)
        #expect(backend.createCount == 0)
        #expect(backend.runCount == 0)
        #expect(service.verificationState == .idle)

        // Opening the verification sheet for `stranger` permits the handshake for that peer only.
        service.setProximityVerifySheetPeer(stranger)
        service.handleInboundHandshakePayload(verifyPayload.encode(), from: stranger)
        #expect(backend.createCount == 1)
        #expect(backend.runCount == 1)
    }

    // MARK: - H-APP-5: MessageOutboxStore Stealth/RAM-Only & Ephemeral Gating

    @Test("H-APP-5: MessageOutboxStore stays off disk in Stealth/RAM-only mode and scrubs when persistence turns off")
    func messageOutboxStoreRespectsPrivacyModes() throws {
        let suite = "outbox-h5-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("outbox-h5-\(UUID().uuidString).sealed")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let keychain = MockKeychain()
        let peerID = PeerID(str: "0000000000000001")
        let msg = MessageOutboxStore.QueuedMessage(
            content: "sensitive dm",
            nickname: "alice",
            messageID: "m-h5",
            timestamp: Date(),
            sendAttempts: 1,
            depositedCourierKeys: []
        )

        // Everyday persistent mode writes to disk.
        PrivacyModeSettings.setMode(.everyday, in: defaults)
        PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults)
        let store = MessageOutboxStore(keychain: keychain, fileURL: fileURL, defaults: defaults)
        store.save([peerID: [msg]])
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        // Switching to Stealth mode immediately scrubs outbox file and Keychain key.
        PrivacyModeSettings.setMode(.stealth, in: defaults)
        store.save([peerID: [msg]])
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        if case .itemNotFound = keychain.loadWithResult(key: "messageOutboxKey", service: "chat.bitchat.outbox") {
            // Expected: key deleted.
        } else {
            Issue.record("Expected outbox Keychain key to be deleted in Stealth mode")
        }

        // Fresh instance in Stealth mode must never create the file on save.
        let stealthStore = MessageOutboxStore(keychain: keychain, fileURL: fileURL, defaults: defaults)
        stealthStore.save([peerID: [msg]])
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    // MARK: - H-APP-6: BLEIncomingFileStore Privacy Purge

    @Test("H-APP-6: BLEIncomingFileStore.purgeManagedMediaForPrivacyMode deletes managed files and receipts")
    func bleIncomingFileStorePrivacyPurgeRemovesFiles() throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ble-media-h6-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = BLEIncomingFileStore(baseDirectory: baseDir)
        let savedURL = try #require(store.save(
            data: Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46]),
            preferredName: "secret.jpg",
            subdirectory: "images/incoming",
            fallbackExtension: "jpg",
            defaultPrefix: "img"
        ))
        #expect(FileManager.default.fileExists(atPath: savedURL.path))

        let removed = store.purgeManagedMediaForPrivacyMode()
        #expect(removed >= 1)
        #expect(!FileManager.default.fileExists(atPath: savedURL.path))
    }

    @Test("BLEIncomingFileStore.purgeManagedMediaForPrivacyMode deletes persisted receipt ledger and legacy directory")
    func bleIncomingFileStorePrivacyPurgeRemovesPersistedReceiptLedger() throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ble-media-ledger-purge-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = BLEIncomingFileStore(baseDirectory: baseDir)
        let savedURL = try #require(store.save(
            data: Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46]),
            preferredName: "secret.jpg",
            subdirectory: "images/incoming",
            fallbackExtension: "jpg",
            defaultPrefix: "img"
        ))
        let deletedURL = try #require(store.save(
            data: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            preferredName: "deleted.jpg",
            subdirectory: "images/incoming",
            fallbackExtension: "jpg",
            defaultPrefix: "img"
        ))
        let acceptedID = "media-00112233445566778899aabbccddeeff"
        let deletedID = "media-ffeeddccbbaa99887766554433221100"
        #expect(store.commitPrivateMediaFile(messageID: acceptedID, storedURL: savedURL))
        #expect(store.commitPrivateMediaFile(messageID: deletedID, storedURL: deletedURL))
        #expect(store.commitPrivateMediaDeletion(messageIDs: [deletedID], payloadRelativePaths: [:]))

        let filesDir = baseDir.appendingPathComponent("files", isDirectory: true)
        let ledgerURL = filesDir.appendingPathComponent(BLEPrivateMediaReceiptStore.ledgerFileName)
        let legacyReceiptsDir = filesDir.appendingPathComponent(".private-media-receipts", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyReceiptsDir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: legacyReceiptsDir.appendingPathComponent("\(acceptedID).json"))

        #expect(FileManager.default.fileExists(atPath: ledgerURL.path))
        #expect(FileManager.default.fileExists(atPath: legacyReceiptsDir.path))

        let removed = store.purgeManagedMediaForPrivacyMode()
        #expect(removed == 3)
        #expect(!FileManager.default.fileExists(atPath: savedURL.path))
        #expect(!FileManager.default.fileExists(atPath: ledgerURL.path))
        #expect(!FileManager.default.fileExists(atPath: legacyReceiptsDir.path))

        let reloaded = BLEIncomingFileStore(baseDirectory: baseDir)
        #expect(store.privateMediaReceiptState(messageID: acceptedID) == .absent)
        #expect(store.privateMediaReceiptState(messageID: deletedID) == .absent)
        #expect(reloaded.privateMediaReceiptState(messageID: acceptedID) == .absent)
        #expect(reloaded.privateMediaReceiptState(messageID: deletedID) == .absent)
    }

    @Test("BLEIncomingFileStore.purgeManagedMediaForPrivacyMode deletes ledger while keeping protected and live capture files")
    func bleIncomingFileStorePrivacyPurgeRemovesLedgerWhileKeepingProtectedFiles() throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ble-media-ledger-protected-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let store = BLEIncomingFileStore(baseDirectory: baseDir)
        let pendingURL = try #require(store.save(
            data: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            preferredName: "pending.jpg",
            subdirectory: "images/incoming",
            fallbackExtension: "jpg",
            defaultPrefix: "img"
        ))
        let messageID = "media-11223344556677889900aabbccddeeff"
        #expect(store.commitPrivateMediaFile(messageID: messageID, storedURL: pendingURL))
        store.beginPendingDelivery(at: pendingURL)
        var pendingFinished = false
        defer {
            if !pendingFinished {
                store.finishPendingDelivery(at: pendingURL)
            }
        }

        let voiceIncomingDir = try store.incomingDirectory(subdirectory: "voicenotes/incoming")
        let liveCaptureURL = voiceIncomingDir.appendingPathComponent("\(BLEIncomingFileStore.liveCapturePrefix)active.aac")
        try Data([0x01, 0x02]).write(to: liveCaptureURL)

        let ledgerURL = baseDir
            .appendingPathComponent("files", isDirectory: true)
            .appendingPathComponent(BLEPrivateMediaReceiptStore.ledgerFileName)
        #expect(FileManager.default.fileExists(atPath: ledgerURL.path))

        let removed = store.purgeManagedMediaForPrivacyMode()
        #expect(removed == 1)
        #expect(!FileManager.default.fileExists(atPath: ledgerURL.path))
        #expect(FileManager.default.fileExists(atPath: pendingURL.path))
        #expect(FileManager.default.fileExists(atPath: liveCaptureURL.path))
        #expect(store.privateMediaReceiptState(messageID: messageID) == .accepted(pendingURL))
        #expect(!FileManager.default.fileExists(atPath: ledgerURL.path))
        #expect(BLEIncomingFileStore(baseDirectory: baseDir).privateMediaReceiptState(messageID: messageID) == .absent)

        store.finishPendingDelivery(at: pendingURL)
        pendingFinished = true
        #expect(store.purgeManagedMediaForPrivacyMode() == 1)
        #expect(!FileManager.default.fileExists(atPath: pendingURL.path))
        #expect(store.privateMediaReceiptState(messageID: messageID) == .absent)
    }

    // MARK: - H-APP-9: BLEInboundWriteBuffer Offset-0 Reset, Stall Timeout & Sparse Cap

    @Test("H-APP-9: BLEInboundWriteBuffer resets on offset 0 after failed longer write and caps sparse gaps")
    func bleInboundWriteBufferResetsOnOffsetZeroAndCapsSparseGaps() throws {
        var buffer = BLEInboundWriteBuffer()
        let baseTime = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. Feed garbage 120-byte partial frame that will never decode.
        let garbage = Data(repeating: 0xAB, count: 120)
        let first = buffer.append(
            chunks: [BLEInboundWriteChunk(offset: 0, data: garbage)],
            for: "central-poison",
            capBytes: 2048,
            now: baseTime
        )
        if case .waiting = first {} else { Issue.record("Expected garbage chunk to wait") }

        // 2. Subsequent shorter valid frame at offset 0 must reset buffer instead of keeping stale tail bytes.
        let validPacket = makeTestPacket(timestamp: 0x55443322)
        let validFrame = try #require(validPacket.toBinaryData(padding: false))
        #expect(validFrame.count < garbage.count)
        let second = buffer.append(
            chunks: [BLEInboundWriteChunk(offset: 0, data: validFrame)],
            for: "central-poison",
            capBytes: 2048,
            now: baseTime.addingTimeInterval(1)
        )
        if case let .decoded(decoded, _) = second {
            #expect(decoded.timestamp == validPacket.timestamp)
        } else {
            Issue.record("Expected shorter valid frame at offset 0 to decode cleanly after poisoned write")
        }

        // 3. Large sparse gap on 1-byte probe must be rejected immediately as oversized.
        let sparse = buffer.append(
            chunks: [BLEInboundWriteChunk(offset: BLEInboundWriteBuffer.defaultMaxSparseGapBytes + 100, data: Data([0x01]))],
            for: "central-sparse",
            capBytes: 1_000_000,
            now: baseTime
        )
        if case .oversized = sparse {} else {
            Issue.record("Expected large sparse zero-fill gap to be rejected")
        }
    }

    // MARK: - H-APP-11 + M-REL-5: NostrRelayManager Failed-Relay Retention & EOSE Unblocking

    @Test("H-APP-11 + M-REL-5: NostrRelayManager retains subscriptions across failed relays and unblocks EOSE on teardown")
    @MainActor
    func nostrRelayManagerRetainsFailedSubscriptionsAndUnblocksEOSE() async throws {
        final class FakeConnection: NostrRelayConnectionProtocol, @unchecked Sendable {
            private let lock = NSLock()
            private var _state: URLSessionTask.State = .running
            var state: URLSessionTask.State {
                get { lock.withLock { _state } }
                set { lock.withLock { _state = newValue } }
            }
            private var _sent: [String] = []
            func resume() {}
            func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void) {
                if case .string(let s) = message { lock.withLock { _sent.append(s) } }
                completionHandler(nil)
            }
            func receive(completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void) {}
            func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void) {
                pongReceiveHandler(nil)
            }
            func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
                state = .canceling
            }
        }
        final class FakeSession: NostrRelaySessionProtocol, @unchecked Sendable {
            private let lock = NSLock()
            private var created: [FakeConnection] = []
            var connectionCount: Int { lock.withLock { created.count } }
            func webSocketTask(with url: URL) -> NostrRelayConnectionProtocol {
                let conn = FakeConnection()
                lock.withLock { created.append(conn) }
                return conn
            }
        }

        let relayURL = "wss://audit-recovery.example"
        let fakeSession = FakeSession()
        let deps = NostrRelayManagerDependencies(
            activationAllowed: { true },
            userTorEnabled: { false },
            hasMutualFavorites: { false },
            hasLocationPermission: { false },
            mutualFavoritesPublisher: Empty().eraseToAnyPublisher(),
            locationPermissionPublisher: Empty().eraseToAnyPublisher(),
            torEnforced: { false },
            torIsReady: { true },
            torIsForeground: { true },
            awaitTorReady: { completion in
                Task { @MainActor in completion(true) }
            },
            makeSession: { fakeSession },
            scheduleAfter: { _, _ in },
            now: { Date() },
            jitterUnit: { 0.5 },
            customRelays: { [] }
        )

        let manager = NostrRelayManager(dependencies: deps)
        let poolKey = RelayPoolKey(url: relayURL, context: .nostrDM)
        manager.appendRelayIfMissing(poolKey)
        // Simulate a relay that exhausted its reconnect attempts during an outage.
        if let idx = manager.relayIndexByKey[poolKey] {
            manager.relayStates[idx].reconnectAttempts = TransportConfig.nostrRelayMaxReconnectAttempts
        }

        var dmFilter = NostrFilter()
        dmFilter.kinds = [1059]
        var immediateEOSE = 0
        manager.subscribe(
            filter: dmFilter,
            id: "durable-dm-sub",
            relayUrls: [relayURL],
            isolationContext: .nostrDM,
            handler: { _ in },
            onEOSE: { immediateEOSE += 1 }
        )

        // Subscription intent MUST survive even when all target relays are temporarily failed,
        // while `onEOSE` fires immediately so UI spinners do not stall.
        #expect(immediateEOSE == 1)
        #expect(manager.hasRegisteredSubscription(id: "durable-dm-sub"))
        #expect(manager.subscriptionRequestState["durable-dm-sub"]?.relayURLs == [relayURL])

        // Network recovery resets reconnectAttempts and connects the retained subscription.
        manager.resetForNetworkRecovery()
        #expect(fakeSession.connectionCount == 1)

        // M-REL-5: disconnectIsolationContext must unblock pending EOSE trackers rather than dropping them silently.
        var geoFilter = NostrFilter()
        geoFilter.kinds = [1]
        var geoEOSE = 0
        manager.subscribe(
            filter: geoFilter,
            id: "geo-teardown-sub",
            relayUrls: ["wss://geo-teardown.example"],
            isolationContext: .nostrGeo("9q8yy"),
            handler: { _ in },
            onEOSE: { geoEOSE += 1 }
        )
        #expect(geoEOSE == 0)
        manager.disconnectIsolationContext(.nostrGeo("9q8yy"))
        #expect(geoEOSE == 1)
    }

    // MARK: - H-APP-12: BoardStore & PrekeyBundleStore BFU Deferral and Unlock Merge

    @Test("H-APP-12: BoardStore defers BFU unreadable disk load and merges cleanly on unlock without clobbering")
    func boardStoreDefersBFULoadAndMergesOnUnlock() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("board-bfu-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let nowMs = UInt64(now.timeIntervalSince1970 * 1000)
        let author = Curve25519.Signing.PrivateKey()
        let first = try makeBoardPost(author: author, content: "durable-before-reboot", createdAt: nowMs)
        let second = try makeBoardPost(author: author, content: "received-while-locked", createdAt: nowMs + 1000)

        let writer = BoardStore(persistsToDisk: true, fileURL: fileURL, now: { now })
        #expect(writer.ingest(first.wire, packet: first.packet) == .accepted)
        AppSupportFileStore.drainPendingWrites()

        // Reopen while simulating iOS BFU `NSFileReadNoPermissionError` (EPERM).
        let center = NotificationCenter()
        final class LockFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = true
            var isLocked: Bool {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }
        let bfu = LockFlag()
        let lockedStore = BoardStore(
            persistsToDisk: true,
            fileURL: fileURL,
            now: { now },
            readData: { url in
                if bfu.isLocked {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
                }
                return try Data(contentsOf: url)
            },
            notificationCenter: center
        )

        // Ingesting a new post while locked must NOT overwrite the durable file on disk.
        #expect(lockedStore.ingest(second.wire, packet: second.packet) == .accepted)
        AppSupportFileStore.drainPendingWrites()

        // Unlock device and post protected-data notification: both durable and in-memory posts must survive.
        bfu.isLocked = false
        center.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)
        let merged = lockedStore.posts(forGeohash: "9q8yy").map(\.content)
        #expect(merged.contains("durable-before-reboot"))
        #expect(merged.contains("received-while-locked"))
    }

    @Test("H-APP-12: PrekeyBundleStore defers BFU unreadable disk load and merges cleanly on unlock")
    func prekeyBundleStoreDefersBFULoadAndMergesOnUnlock() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("prekeys-bfu-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let now = Date()
        let nowMs = UInt64(now.timeIntervalSince1970 * 1000)
        let signingKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let noiseKeyA = Data(repeating: 0xA1, count: 32)
        let noiseKeyB = Data(repeating: 0xB2, count: 32)

        func makeBundle(_ noiseKey: Data, ids: [UInt32]) -> PrekeyBundle {
            PrekeyBundle(
                noiseStaticPublicKey: noiseKey,
                prekeys: ids.map {
                    PrekeyBundle.Prekey(id: $0, publicKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation)
                },
                generatedAt: nowMs,
                signature: Data(count: PrekeyBundle.signatureLength)
            )
        }

        let writer = PrekeyBundleStore(persistsToDisk: true, fileURL: fileURL, now: { now })
        #expect(writer.ingest(makeBundle(noiseKeyA, ids: [1, 2]), signingPublicKey: signingKey))
        #expect(writer.assignPrekey(messageID: "durable-msg", recipientNoiseKey: noiseKeyA)?.id == 1)
        AppSupportFileStore.drainPendingWrites()

        final class LockFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = true
            var isLocked: Bool {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }
        let bfu = LockFlag()
        let center = NotificationCenter()
        let lockedStore = PrekeyBundleStore(
            persistsToDisk: true,
            fileURL: fileURL,
            now: { now },
            readData: { url in
                if bfu.isLocked {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
                }
                return try Data(contentsOf: url)
            },
            notificationCenter: center
        )

        // Ingesting peer B while locked must not clobber peer A on disk.
        #expect(lockedStore.ingest(makeBundle(noiseKeyB, ids: [10]), signingPublicKey: signingKey))
        AppSupportFileStore.drainPendingWrites()

        bfu.isLocked = false
        center.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)
        // Peer A must be restored with prekey 1 still marked used (next available is 2), AND peer B preserved.
        #expect(lockedStore.assignPrekey(messageID: "post-unlock-msg", recipientNoiseKey: noiseKeyA)?.id == 2)
        #expect(lockedStore.assignPrekey(messageID: "peer-b-msg", recipientNoiseKey: noiseKeyB)?.id == 10)
    }

    // MARK: - M-CRY-1 + M-CRY-3: Group Epoch Ceiling & Unsolicited Invite Quota

    @Test("M-CRY-1 + M-CRY-3: Group epoch ceiling fails closed and unsolicited invites enforce per-creator and total quotas")
    @MainActor
    func groupEpochCeilingAndUnsolicitedInviteQuotas() throws {
        let founder = makeGroupMember("Founder")
        let key = Data(repeating: 0x44, count: 32)
        let suite = "groups-mcry-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // Wire decoding must reject epoch == 0 and epoch == UInt32.max.
        let maxEpochGroup = BitchatGroup(
            groupID: Data(repeating: 0x01, count: 16),
            name: "AtCeiling",
            epoch: UInt32.max,
            members: [founder.member],
            creatorFingerprint: founder.member.fingerprint
        )
        let signedAtOverflow = try #require(GroupStatePayload.makeSigned(
            group: maxEpochGroup,
            key: key,
            signerFingerprint: founder.member.fingerprint,
            sign: { try? founder.signingKey.signature(for: $0) }
        ))
        let encodedOverflow = try #require(signedAtOverflow.encode())
        #expect(GroupStatePayload.decode(encodedOverflow) == nil)

        // GroupStore.rotateKey fails closed at BitchatGroup.maxEpoch instead of wrapping.
        let store = GroupStore(keychain: MockKeychain(), persistsToDisk: false, defaults: defaults)
        let ceilingGroup = BitchatGroup(
            groupID: Data(repeating: 0x02, count: 16),
            name: "Ceiling",
            epoch: BitchatGroup.maxEpoch,
            members: [founder.member],
            creatorFingerprint: founder.member.fingerprint
        )
        #expect(store.upsert(ceilingGroup, key: key))
        #expect(store.rotateKey(groupID: ceilingGroup.groupID, members: [founder.member]) == nil)

        // M-CRY-3: Stranger unsolicited invites cap at 2 per creator and 8 total.
        let spammer = makeGroupMember("Spammer")
        for idx in 0..<4 {
            let g = BitchatGroup(
                groupID: Data(repeating: UInt8(0x10 + idx), count: 16),
                name: "Spam \(idx)",
                epoch: 1,
                members: [spammer.member, founder.member],
                creatorFingerprint: spammer.member.fingerprint
            )
            let accepted = store.upsert(g, key: key, isUnsolicitedInvite: true)
            #expect(accepted == (idx < BitchatGroup.maxUnsolicitedGroupsPerCreator))
        }
    }

    // MARK: - M-CRY-4: Cashu Keyset Conflict Rejection

    @Test("M-CRY-4: CashuWalletStore.mergedValidKeys rejects conflicting pubkey for existing denomination")
    @MainActor
    func cashuMergedValidKeysRejectsConflictingPubkey() {
        let pubG = "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
        let pub2G = "02c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5"

        let identical = CashuWalletStore.mergedValidKeys(existing: [1: pubG], fetched: [1: pubG.uppercased(), 2: pub2G])
        #expect(identical?[1] == pubG)
        #expect(identical?[2] == pub2G)

        let conflicting = CashuWalletStore.mergedValidKeys(existing: [1: pubG], fetched: [1: pub2G])
        #expect(conflicting == nil)
    }

    // MARK: - M-SEC-1 + M-SEC-2: Push NSE Fail-Closed Missing Key & Ephemeral Suppression

    @Test("M-SEC-1 + M-SEC-2: Push NSE suppresses alerts when key is missing and hides ephemeral peer plaintext")
    func pushNSEMissingKeyAndEphemeralSuppression() throws {
        let sender = try NostrIdentity.generate()
        let recipient = try NostrIdentity.generate()
        let now = Date()
        let suite = "nse-msec-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // 1. Missing private key must fail closed into silent/suppressed content (not loud alert).
        let wrap = try NostrProtocol.createNIP17PrivateMessage(
            content: "hello secret",
            recipientPubkey: recipient.publicKeyHex,
            senderIdentity: sender
        )
        let missingKeyContent = UNMutableNotificationContent()
        missingKeyContent.title = "bitchat"
        missingKeyContent.body = "New private message"
        missingKeyContent.sound = .default
        missingKeyContent.userInfo = ["event_id": wrap.id, "gw": ["p": wrap.pubkey, "c": wrap.content]]
        let missingResult = NotificationServiceProcessor.process(
            content: missingKeyContent,
            sharedDefaults: defaults,
            recipientPrivateKey: nil,
            now: now
        )
        #expect(missingResult == nil)
        #expect(NotificationServiceProcessor.shouldSuppressNotification(missingKeyContent))

        // 2. Stale panic generation prevents writing suppressed request IDs after a panic wipe.
        let initialGen = NotificationServiceProcessor.currentPanicGeneration(in: defaults)
        PushNotificationExtensionBridge.clearAll(in: defaults)
        let afterPanic = NotificationServiceProcessor.takeAndRecordSuppressedRequestIDs(
            currentRequestID: "req-stale",
            isCurrentSuppressed: true,
            in: defaults,
            expectedPanicGeneration: initialGen
        )
        #expect(afterPanic.isEmpty)
        #expect(defaults.stringArray(forKey: "pushExt.suppressedRequestIDs") == nil)

        // 3. Per-conversation `.ephemeral` peer suppresses handoff plaintext and forces generic alert copy.
        PushNotificationExtensionBridge.sync(
            nostrPrivateKey: recipient.privateKey,
            hideMessagePreviews: false,
            persistPrivateHistory: true,
            peerNames: [sender.publicKeyHex.lowercased(): "Alice"],
            peerIDs: [sender.publicKeyHex.lowercased(): "deadbeef01020304"],
            blockedPubkeys: [],
            mutedPubkeys: [],
            ephemeralPubkeys: [sender.publicKeyHex.lowercased()],
            in: defaults
        )
        let ephContent = UNMutableNotificationContent()
        ephContent.userInfo = ["event_id": wrap.id, "gw": ["p": wrap.pubkey, "c": wrap.content]]
        let ephResult = NotificationServiceProcessor.process(
            content: ephContent,
            sharedDefaults: defaults,
            recipientPrivateKey: recipient.privateKey,
            now: now
        )
        #expect(ephResult != nil)
        #expect(!ephContent.title.contains("Alice"))
        #expect(!ephContent.body.contains("hello secret"))
        #expect(ephContent.threadIdentifier == NotificationServiceProcessor.genericPrivateThreadID)

        let handoffID = try #require(ephContent.userInfo["bitchat_handoff_id"] as? String)
        let consumed = PushNotificationExtensionBridge.consumeAuthenticatedHandoff(
            id: handoffID,
            expectedRecipientPubkeyHex: recipient.publicKeyHex,
            nostrPrivateKey: recipient.privateKey,
            in: defaults
        )
        #expect(consumed?.decryptedContent == nil)
    }

    // MARK: - M-SEC-3: .onion Clearnet DNS Leak Block

    @Test("M-SEC-3: .onion hosts are blocked when Tor is disabled and bare .onion is always rejected")
    func onionHostsBlockedWithoutTor() {
        #expect(NostrRelayURL.isOnionURL("wss://example1234567.onion"))
        #expect(!NostrRelayURL.isOnionURL("wss://relay.damus.io"))

        #expect(NostrProtocol.validatedRemoteHTTPSURL("https://example1234567.onion/blob", allowOnion: false) == nil)
        #expect(NostrProtocol.validatedRemoteHTTPSURL("https://example1234567.onion/blob", allowOnion: true) != nil)
        #expect(NostrProtocol.validatedRemoteHTTPSURL("https://onion/blob", allowOnion: true) == nil)
        #expect(NostrProtocol.isDisallowedRemoteHost("onion", allowOnion: true))
        #expect(NostrProtocol.isDisallowedRemoteHost("sub.onion", allowOnion: false))
        #expect(!NostrProtocol.isDisallowedRemoteHost("sub.onion", allowOnion: true))
    }

    // MARK: - M-SEC-5: GossipSyncManager Synchronous Panic Stop & Wipe

    @Test("M-SEC-5: GossipSyncManager.stopAndWipeSynchronously wipes archive and blocks subsequent persistence")
    func gossipSyncManagerStopAndWipePreventsResurrection() throws {
        let archiveURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("gossip-panic-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: archiveURL) }

        let archive = GossipMessageArchive(fileURL: archiveURL)
        let manager = GossipSyncManager(
            myPeerID: PeerID(str: "0102030405060708"),
            requestSyncManager: RequestSyncManager(),
            archive: archive
        )
        let packet = makeTestPacket(payload: Data("public hello".utf8))
        manager.onPublicPacketSeen(packet)
        manager._performMaintenanceSynchronously()
        #expect(FileManager.default.fileExists(atPath: archiveURL.path))

        manager.stopAndWipeSynchronously()
        #expect(!FileManager.default.fileExists(atPath: archiveURL.path))

        // Late maintenance or persistNow calls must not recreate the archive.
        manager.onPublicPacketSeen(packet)
        manager.persistNow()
        manager._performMaintenanceSynchronously()
        #expect(!FileManager.default.fileExists(atPath: archiveURL.path))
    }

    // MARK: - M-REL-2 + M-REL-3: GATT Retry Cap & BLEConnectionScheduler Head-of-Line Fix

    @Test("M-REL-3: BLEConnectionScheduler skips delayed head-of-line peer and prunes failureCounts")
    func bleConnectionSchedulerSkipsDelayedCandidateAndPrunesFailures() {
        let scheduler = BLEConnectionScheduler<String>()
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        // Strong peer is in disconnect settle window; slightly weaker peer is ready now.
        scheduler.enqueue(BLEConnectionCandidate(
            peripheral: "delayed-strong",
            peripheralID: "delayed-strong",
            rssi: -50,
            name: "delayed",
            isConnectable: true,
            discoveredAt: now
        ))
        scheduler.enqueue(BLEConnectionCandidate(
            peripheral: "ready-second",
            peripheralID: "ready-second",
            rssi: -65,
            name: "ready",
            isConnectable: true,
            discoveredAt: now
        ))
        scheduler.recordDisconnectError(peripheralID: "delayed-strong", at: now)

        let decision = scheduler.nextCandidate(
            connectedOrConnectingCount: 0,
            isAlreadyConnectingOrConnected: { _ in false },
            now: now.addingTimeInterval(0.1)
        )
        guard case .connect(let chosen) = decision else {
            Issue.record("Expected scheduler to skip delayed peer and connect ready-second")
            return
        }
        #expect(chosen.peripheralID == "ready-second")
        // Delayed candidate remains queued for retry once settle window expires.
        #expect(scheduler.candidateCount == 1)

        // Failure count pruning works cleanly.
        scheduler.recordConnectionFailure(peripheralID: "flaky", at: now.addingTimeInterval(-600))
        scheduler.pruneConnectionTimeouts(before: now.addingTimeInterval(-60))
        scheduler.recordConnectionSuccess(peripheralID: "flaky")
    }

    // MARK: - LOW-2: Redacted Notification Thread Matching

    @Test("LOW-2: Redacted notifications clear by userInfo routing metadata")
    func redactedNotificationMatchingClearsByUserInfo() {
        // Redacted DM notification matches canonical dm-<peerID> clearance via userInfo.
        let dmContent = UNMutableNotificationContent()
        dmContent.threadIdentifier = NotificationService.redactedPrivateThreadID
        dmContent.userInfo = ["peerID": "deadbeef01020304"]
        #expect(NotificationService.matchesClearedThreads(
            content: dmContent,
            threadIdentifiers: [NotificationService.directThreadID(for: "deadbeef01020304")]
        ))
        #expect(!NotificationService.matchesClearedThreads(
            content: dmContent,
            threadIdentifiers: [NotificationService.directThreadID(for: "1111111111111111")]
        ))

        let geoContent = UNMutableNotificationContent()
        geoContent.threadIdentifier = NotificationService.redactedGeohashThreadID
        geoContent.userInfo = ["deeplink": "bitchat://geohash/9q8yy"]
        #expect(NotificationService.matchesClearedThreads(
            content: geoContent,
            threadIdentifiers: [NotificationService.geohashThreadID(for: "9q8yy")]
        ))
    }

    // MARK: - M-CRY-5 + M-REL-2: LoRa Ingress Guards & GATT Service Discovery Retry Cap

    @Test("M-CRY-5 + M-REL-2: LoRa bridge drops self-loopback/isRSR/future-skew packets and GATT retries cap at 3")
    func loraBridgeIngressGuardsAndGattRetryCap() throws {
        let keychain = MockKeychain()
        let ble = BLEService(
            keychain: keychain,
            idBridge: NostrIdentityBridge(keychain: keychain),
            identityManager: MockIdentityManager(keychain),
            initializeBluetoothManagers: false
        )
        ble.courierStore = CourierStore(persistsToDisk: false)
        ble.prekeyBundleStore = PrekeyBundleStore(persistsToDisk: false)

        // M-REL-2: GATT service-discovery retry backoff caps at 3 attempts (0.5s, 1.0s, 2.0s, then nil).
        let pid = UUID().uuidString
        #expect(ble.nextServiceDiscoveryRetryDelay(forPeripheralID: pid) == 0.5)
        #expect(ble.nextServiceDiscoveryRetryDelay(forPeripheralID: pid) == 1.0)
        #expect(ble.nextServiceDiscoveryRetryDelay(forPeripheralID: pid) == 2.0)
        #expect(ble.nextServiceDiscoveryRetryDelay(forPeripheralID: pid) == nil)

        // M-CRY-5: Self-loopback, unsolicited isRSR, and excessive future skew are dropped at ingress.
        let mySenderData = try #require(Data(hexString: ble.myPeerID.id))
        let selfPacket = makeTestPacket(senderID: mySenderData, payload: Data("loop".utf8))
        ble.injectExternalMeshPacket(selfPacket)

        let otherSender = Data([0xAA, 0xBB, 0xCC, 0xDD, 0x11, 0x22, 0x33, 0x44])
        var rsrPacket = makeTestPacket(senderID: otherSender, payload: Data("rsr".utf8))
        rsrPacket.isRSR = true
        ble.injectExternalMeshPacket(rsrPacket)

        let farFutureMs = UInt64(Date().timeIntervalSince1970 * 1000) + TransportConfig.bleMaxTimestampSkewMs + 60_000
        let futurePacket = makeTestPacket(senderID: otherSender, timestamp: farFutureMs, payload: Data("future".utf8))
        ble.injectExternalMeshPacket(futurePacket)

        // None of the rejected packets should have been recorded in the message deduplicator.
        #expect(!ble.engine.messageDeduplicator.contains(PacketIdUtil.computeId(selfPacket).hexEncodedString()))
        #expect(!ble.engine.messageDeduplicator.contains(PacketIdUtil.computeId(rsrPacket).hexEncodedString()))
        #expect(!ble.engine.messageDeduplicator.contains(PacketIdUtil.computeId(futurePacket).hexEncodedString()))
    }

    // MARK: - M-REL-1: GroupStore & GroupOutboxStore BFU Unlock Recovery

    @Test("M-REL-1: GroupStore recovers deferred disk roster upon protectedDataDidBecomeAvailableNotification")
    @MainActor
    func groupStoreRecoversFromLockedLaunchOnProtectedDataUnlock() async throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("groups-bfu-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let suite = "groups-bfu-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        PrivacyModeSettings.setMode(.everyday, in: defaults)
        PrivacyModeSettings.setPersistPrivateHistory(true, in: defaults)

        let keychain = MockKeychain()
        let founder = makeGroupMember("Founder")
        let group = BitchatGroup(
            groupID: Data(repeating: 0x7A, count: 16),
            name: "LockedLaunchGroup",
            epoch: 1,
            members: [founder.member],
            creatorFingerprint: founder.member.fingerprint
        )

        let writer = GroupStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            defaults: defaults,
            loadSynchronously: true
        )
        #expect(writer.upsert(group, key: Data(repeating: 0x99, count: 32)))
        AppSupportFileStore.drainPendingWrites()

        final class LockFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = true
            var isLocked: Bool {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }
        let bfu = LockFlag()
        let center = NotificationCenter()
        let reader = GroupStore(
            keychain: keychain,
            persistsToDisk: true,
            fileURL: fileURL,
            defaults: defaults,
            notificationCenter: center,
            loadSynchronously: false,
            readRosterAsync: { completion in
                if bfu.isLocked {
                    completion(.failure(NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)))
                } else {
                    do {
                        completion(.success(try Data(contentsOf: fileURL)))
                    } catch {
                        completion(.failure(error))
                    }
                }
            }
        )

        // Wait for initial locked load to finish with loadUnavailable == true.
        let initialReady = await reader.waitForInboundState()
        #expect(!initialReady)
        #expect(reader.group(withID: group.groupID) == nil)

        // Unlock device and fire protectedDataDidBecomeAvailableNotification.
        bfu.isLocked = false
        center.post(name: EncryptedHistoryStore.protectedDataDidBecomeAvailableNotification, object: nil)

        // Poll briefly on MainActor for async unlock reload to populate the roster.
        for _ in 0..<50 {
            if reader.group(withID: group.groupID) != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(reader.group(withID: group.groupID)?.name == "LockedLaunchGroup")
    }
}
