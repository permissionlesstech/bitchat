//
// IdentityRestoreMediaTeardownTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Combine
import CoreBluetooth
import CryptoKit
import Foundation
import Testing
@testable import bitchat

@Suite("Identity Restore Media & BLE Transfer Teardown Tests")
@MainActor
struct IdentityRestoreMediaTeardownTests {

    @MainActor
    private final class MockExclusivePlaybackController: ExclusivePlayback {
        private(set) var pauseCount = 0

        func pauseForExclusivity() {
            pauseCount += 1
        }
    }

    private final class UploadGate: @unchecked Sendable {
        private let lock = NSLock()
        private var entered = false
        private var continuation: CheckedContinuation<(Data, Int), Error>?

        var hasEntered: Bool {
            lock.lock()
            defer { lock.unlock() }
            return entered
        }

        func suspendRequest() async throws -> (Data, Int) {
            try await withCheckedThrowingContinuation { cont in
                lock.lock()
                entered = true
                continuation = cont
                lock.unlock()
            }
        }

        func resume(with data: Data, statusCode: Int = 200) {
            lock.lock()
            let cont = continuation
            continuation = nil
            lock.unlock()
            cont?.resume(returning: (data, statusCode))
        }
    }

    private func makeTiny1x1PNGData() -> Data {
        // Minimal valid 1x1 RGB PNG (67 bytes).
        Data([
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
            0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
            0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
            0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41,
            0x54, 0x08, 0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00,
            0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D,
            0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E,
            0x44, 0xAE, 0x42, 0x60, 0x82
        ])
    }

    private func makeTinyPCM16WAVData() -> Data {
        // Minimal valid 8 kHz mono 16-bit PCM WAV with 64 non-zero samples.
        let sampleRate: UInt32 = 8_000
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let sampleCount = 64
        let dataByteCount = UInt32(sampleCount * 2)
        let riffChunkSize = 36 + dataByteCount
        let byteRate = sampleRate * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign = numChannels * (bitsPerSample / 8)

        var wav = Data()
        wav.append(contentsOf: "RIFF".utf8)
        withUnsafeBytes(of: riffChunkSize.littleEndian) { wav.append(contentsOf: $0) }
        wav.append(contentsOf: "WAVEfmt ".utf8)
        withUnsafeBytes(of: UInt32(16).littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(1).littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: numChannels.littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: sampleRate.littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: byteRate.littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: blockAlign.littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: bitsPerSample.littleEndian) { wav.append(contentsOf: $0) }
        wav.append(contentsOf: "data".utf8)
        withUnsafeBytes(of: dataByteCount.littleEndian) { wav.append(contentsOf: $0) }
        for idx in 0..<sampleCount {
            let sample: Int16 = (idx % 2 == 0) ? 12_000 : -12_000
            withUnsafeBytes(of: sample.littleEndian) { wav.append(contentsOf: $0) }
        }
        return wav
    }

    @Test("In-flight encrypted Blossom upload from Persona A is cancelled on restore and never sends or precaches under Persona B")
    func inFlightBlossomUploadFromPreviousIdentityIsCancelledAndNeverLeaksIntoNewPersona() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let tempRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("bitchat-restore-blossom-\(UUID().uuidString)", isDirectory: true)
            let cacheDir = tempRoot.appendingPathComponent("encrypted-cache", isDirectory: true)
            try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
            defer {
                try? FileManager.default.removeItem(at: tempRoot)
                CrewRadarStore.shared.wipe()
                NostrPeerInteropStore.shared.resetForPanic()
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            let priorServerPref = UserDefaults.standard.object(forKey: BlossomMediaService.serverURLKey)
            defer {
                if let priorServerPref {
                    UserDefaults.standard.set(priorServerPref, forKey: BlossomMediaService.serverURLKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: BlossomMediaService.serverURLKey)
                }
            }

            try await BlossomMediaCacheTestScope.$directoryOverride.withValue(cacheDir) {
                defer { BlossomMediaService.clearEncryptedRemoteMediaCache() }

                UserDefaults.standard.set(
                    "https://custom.blossom.example",
                    forKey: BlossomMediaService.serverURLKey
                )

                let keychain = MockKeychain()
                let idBridge = NostrIdentityBridge(keychain: keychain)
                let identityA = try NostrIdentity.generate()
                let identityB = try NostrIdentity.generate()
                _ = try idBridge.importNostrIdentity(identityA)

                let conversations = ConversationStore()
                let transport = MockTransport()
                let suite = "restore-media-blossom-\(UUID().uuidString)"
                let storage = UserDefaults(suiteName: suite) ?? .standard
                storage.removePersistentDomain(forName: suite)
                defer { storage.removePersistentDomain(forName: suite) }
                storage.set("https://custom.blossom.example", forKey: BlossomMediaService.serverURLKey)

                let gate = UploadGate()
                let blossomService = BlossomMediaService(
                    defaults: storage,
                    dependencies: BlossomMediaDependencies(
                        awaitTorReady: { true },
                        isNetworkActivationAllowed: { true },
                        performRequest: { _, _ in
                            try await gate.suspendRequest()
                        },
                        now: { Date() }
                    )
                )

                var sentNostrEvents: [NostrEvent] = []
                let nostrTransport = NostrTransport(
                    keychain: keychain,
                    idBridge: idBridge,
                    dependencies: NostrTransport.Dependencies(
                        notificationCenter: NotificationCenter(),
                        loadFavorites: { [:] },
                        favoriteStatusForNoiseKey: { _ in nil },
                        favoriteStatusForPeerID: { _ in nil },
                        currentIdentity: { try idBridge.getCurrentNostrIdentity() },
                        registerPendingGiftWrap: { _ in },
                        sendEvent: { sentNostrEvents.append($0) },
                        scheduleAfter: { delay, action in
                            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action)
                        },
                        relayConnectivity: { Just(true).eraseToAnyPublisher() },
                        ackPacer: NostrTransport.sharedAckPacer
                    )
                )

                let vm = ChatViewModel(
                    keychain: keychain,
                    idBridge: idBridge,
                    identityManager: MockIdentityManager(keychain),
                    transport: transport,
                    conversations: conversations,
                    locationManager: LocationChannelManager(storage: storage),
                    userDefaults: storage,
                    nostrTransport: nostrTransport,
                    nostrActivationAllowed: { true },
                    panicMediaWipe: {}
                )
                let voicePayload = Data("persona-a-secret-voice".utf8)
                vm.mediaTransferCoordinator = ChatMediaTransferCoordinator(
                    context: vm,
                    prepareVoiceNotePacket: { url in
                        BitchatFilePacket(
                            fileName: url.lastPathComponent,
                            fileSize: UInt64(voicePayload.count),
                            mimeType: "audio/mp4",
                            content: voicePayload
                        )
                    },
                    blossomMediaService: blossomService
                )

                let model = PrivateConversationModel(
                    chatViewModel: vm,
                    conversations: conversations,
                    nostrIdentityBridge: idBridge,
                    notificationCenter: NotificationCenter(),
                    hasLinkedDevicesProvider: { false }
                )

                let creator = GroupMember(
                    fingerprint: Data(repeating: 0xAA, count: 32).hexEncodedString(),
                    signingKey: Data(repeating: 0xBB, count: 32),
                    nickname: "personaA"
                )
                let group = try #require(vm.groupStore.createGroup(named: "CrewA", creator: creator))

                let dummyVoiceURL = tempRoot.appendingPathComponent("persona-a-note.m4a")
                try voicePayload.write(to: dummyVoiceURL)

                vm.mediaTransferCoordinator.sendVoiceNote(
                    at: dummyVoiceURL,
                    target: .privateChat(group.peerID)
                )

                let enteredUpload = await TestHelpers.waitUntil(
                    { gate.hasEntered && vm.mediaTransferCoordinator.activeRemoteUploadCount == 1 },
                    timeout: TestConstants.settleTimeout
                )
                #expect(enteredUpload)

                // Replace Persona A with Persona B while the Blossom upload HTTP call is suspended.
                _ = try idBridge.importNostrIdentity(identityB)
                model.reloadIdentityAfterRestore(previousNostrIdentity: identityA)

                #expect(vm.mediaTransferCoordinator.activeRemoteUploadCount == 0)

                // Let the suspended upload HTTP response resolve and settle.
                let responseJSON = Data(#"{"url":"https://custom.blossom.example/blob123"}"#.utf8)
                gate.resume(with: responseJSON, statusCode: 200)
                await Task.yield()
                try? await Task.sleep(nanoseconds: 100_000_000)
                await Task.yield()

                #expect(conversations.conversationsByID[.directPeer(group.peerID)]?.messages.isEmpty != false)
                #expect(vm.groupOutboxStore?.entries.isEmpty == true)
                #expect(sentNostrEvents.isEmpty)

                let cachedFiles = (try? FileManager.default.contentsOfDirectory(
                    at: cacheDir,
                    includingPropertiesForKeys: nil
                )) ?? []
                #expect(cachedFiles.isEmpty)

                // Normal identity restore must preserve user's custom Blossom server preference.
                #expect(
                    UserDefaults.standard.string(forKey: BlossomMediaService.serverURLKey)
                        == "https://custom.blossom.example"
                )
            }
        }
    }

    @Test("Retained BLE reconnect-retry packets and legacy private-media consents survive same-identity reload and clear on identity replacement")
    func retainedBLEReconnectRetryPacketsAndLegacyConsentsClearOnlyOnIdentityReplacement() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            defer {
                CrewRadarStore.shared.wipe()
                NostrPeerInteropStore.shared.resetForPanic()
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityA = try NostrIdentity.generate()
            let identityB = try NostrIdentity.generate()
            _ = try idBridge.importNostrIdentity(identityA)

            let conversations = ConversationStore()
            let transport = MockTransport()
            let suite = "restore-media-retry-\(UUID().uuidString)"
            let storage = UserDefaults(suiteName: suite) ?? .standard
            storage.removePersistentDomain(forName: suite)
            defer { storage.removePersistentDomain(forName: suite) }

            let vm = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: MockIdentityManager(keychain),
                transport: transport,
                conversations: conversations,
                locationManager: LocationChannelManager(storage: storage),
                userDefaults: storage,
                panicMediaWipe: {}
            )
            defer { vm.cancelAllLegacyPrivateMediaConsents() }

            let model = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                nostrIdentityBridge: idBridge,
                notificationCenter: NotificationCenter(),
                hasLinkedDevicesProvider: { false }
            )

            let peerID = PeerID(str: "0123456789abcdef")
            let stableFileName = "img_\(UUID().uuidString).jpg"
            let stableMessageID = try #require(
                PrivateMediaMessageIdentity.stableID(
                    senderPeerID: vm.myPeerID,
                    recipientPeerID: peerID,
                    fileName: stableFileName
                )
            )
            let packet = BitchatFilePacket(
                fileName: stableFileName,
                fileSize: 16,
                mimeType: "image/jpeg",
                content: Data(repeating: 0xAB, count: 16)
            )
            vm.mediaTransferCoordinator.reconnectRetryRecords[stableMessageID] =
                PrivateMediaReconnectRetryRecord(
                    messageID: stableMessageID,
                    peerID: peerID,
                    packet: packet,
                    receiptSessionGeneration: UUID(),
                    createdAt: Date(),
                    retryCount: 0,
                    activeTransferID: nil,
                    retryAfterCompletion: false,
                    idleOutcome: .locallyCompleted,
                    deferredTerminalFailureReason: nil,
                    expiryToken: nil
                )

            var consentOutcomes: [Bool] = []
            vm.requestLegacyPrivateMediaConsent(
                for: peerID,
                transferId: "legacy-transfer-1",
                messageID: stableMessageID
            ) { approved in
                consentOutcomes.append(approved)
            }
            let consentPresented = await TestHelpers.waitUntil(
                { vm.legacyPrivateMediaConsentRequest != nil },
                timeout: TestConstants.settleTimeout
            )
            #expect(consentPresented)
            #expect(vm.mediaTransferCoordinator.retainedReconnectRetryCount == 1)

            // Same-identity reload preserves retained BLE retries and pending consent prompt.
            model.reloadIdentityAfterRestore(previousNostrIdentity: identityA)
            #expect(vm.mediaTransferCoordinator.retainedReconnectRetryCount == 1)
            #expect(vm.legacyPrivateMediaConsentRequest != nil)
            #expect(consentOutcomes.isEmpty)

            // Different-identity restore clears retained BLE retries and denies pending consents.
            _ = try idBridge.importNostrIdentity(identityB)
            model.reloadIdentityAfterRestore(previousNostrIdentity: identityA)
            #expect(vm.mediaTransferCoordinator.retainedReconnectRetryCount == 0)
            #expect(vm.legacyPrivateMediaConsentRequest == nil)
            #expect(consentOutcomes == [false])
        }
    }

    @Test("BLEService.reloadIdentityFromKeychain flushes outbound transfers, buffers, prekeys, and managed media only when keys change")
    func bleReloadIdentityFromKeychainFlushesTransfersAndManagedMediaOnlyWhenKeysChange() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bitchat-ble-restore-media-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            TransferProgressManager.shared.resetForPanic()
        }

        let keychain = PreviewKeychainManager()
        let idBridge = NostrIdentityBridge(keychain: keychain)
        let identityManager = MockIdentityManager(keychain)
        let fileStore = BLEIncomingFileStore(baseDirectory: tempDir)
        let ble = BLEService(
            keychain: keychain,
            idBridge: idBridge,
            identityManager: identityManager,
            initializeBluetoothManagers: false,
            incomingFileStore: fileStore
        )
        ble.courierStore = CourierStore(persistsToDisk: false)
        ble.prekeyBundleStore = PrekeyBundleStore(persistsToDisk: false)

        let peerID = PeerID(str: "fedcba9876543210")
        let transferID = "ble-outbound-transfer-1"
        let admissionID = "ble-private-admission-1"
        let now = Date()

        // Seed active outbound fragment transfer + progress state.
        let dummyPacket = BitchatPacket(
            type: MessageType.fileTransfer.rawValue,
            senderID: Data(repeating: 0x11, count: 8),
            recipientID: Data(repeating: 0x22, count: 8),
            timestamp: UInt64(now.timeIntervalSince1970 * 1000),
            payload: Data(repeating: 0x44, count: 64),
            signature: nil,
            ttl: 3
        )
        let transferWorkItem = DispatchWorkItem {}
        let scheduledRelayWorkItem = DispatchWorkItem {}
        ble.onEngine {
            let request = BLEOutboundFragmentTransferRequest(
                packet: dummyPacket,
                pad: false,
                maxChunk: nil,
                directedPeer: peerID,
                transferId: transferID
            )
            _ = ble.outboundFragmentTransfers.submit(request, maxConcurrentTransfers: 2)
            _ = ble.outboundFragmentTransfers.activateReservedTransfer(
                id: transferID,
                totalFragments: 3,
                workItems: [transferWorkItem]
            )
            _ = ble.fragmentAssemblyBuffer.append(
                BLEFragmentHeader(
                    key: BLEFragmentKey(sender: 0x1234, id: 0x5678),
                    index: 0,
                    total: 2,
                    originalType: MessageType.fileTransfer.rawValue,
                    fragmentData: Data([0x01, 0x02, 0x03]),
                    isBroadcastFragment: true
                ),
                maxInFlightAssemblies: 8,
                now: now
            )
            _ = ble.pendingDirectedRelays.enqueue(
                packet: dummyPacket,
                recipient: peerID,
                messageID: "directed-1",
                enqueuedAt: now
            )
            ble.pendingPrekeyBundles[peerID] = dummyPacket
            ble.scheduledRelays.schedule(scheduledRelayWorkItem, messageID: "scheduled-1")
        }
        TransferProgressManager.shared.start(id: transferID, totalFragments: 3)
        let transferProgressStarted = await TestHelpers.waitUntil(
            { TransferProgressManager.shared.snapshot(id: transferID) != nil },
            timeout: TestConstants.settleTimeout
        )
        #expect(transferProgressStarted)
        #expect(ble._test_beginPrivateMediaAdmission(admissionID, now: now))

        // Seed saved incoming private media file + receipt ledger entry.
        let stableIncomingName = "img_\(UUID().uuidString).jpg"
        let savedURL = try #require(
            fileStore.save(
                data: Data("persona-a-private-image".utf8),
                preferredName: stableIncomingName,
                subdirectory: "images/incoming",
                fallbackExtension: "jpg",
                defaultPrefix: "img"
            )
        )
        let receiptMessageID = try #require(
            PrivateMediaMessageIdentity.stableID(
                senderPeerID: peerID,
                recipientPeerID: ble.myPeerID,
                fileName: stableIncomingName
            )
        )
        #expect(fileStore.commitPrivateMediaFile(messageID: receiptMessageID, storedURL: savedURL))
        #expect(FileManager.default.fileExists(atPath: savedURL.path))

        // 1. Same-identity reload preserves in-flight BLE transfers, buffers, prekeys, and managed media.
        ble.reloadIdentityFromKeychain()

        let sameKeySnapshot = ble.onEngine {
            (
                activeTransfers: ble.outboundFragmentTransfers.activeCount,
                assemblyEmpty: ble.fragmentAssemblyBuffer.isEmpty,
                directedCount: ble.pendingDirectedRelays.count,
                prekeyCount: ble.pendingPrekeyBundles.count,
                scheduledEmpty: ble.scheduledRelays.isEmpty
            )
        }
        #expect(sameKeySnapshot.activeTransfers == 1)
        #expect(!transferWorkItem.isCancelled)
        #expect(TransferProgressManager.shared.snapshot(id: transferID) != nil)
        #expect(ble._test_isPrivateMediaAdmissionActive(admissionID, now: now))
        #expect(!sameKeySnapshot.assemblyEmpty)
        #expect(sameKeySnapshot.directedCount == 1)
        #expect(sameKeySnapshot.prekeyCount == 1)
        #expect(!sameKeySnapshot.scheduledEmpty)
        #expect(!scheduledRelayWorkItem.isCancelled)
        #expect(FileManager.default.fileExists(atPath: savedURL.path))
        if case .accepted = fileStore.privateMediaReceiptState(messageID: receiptMessageID) {
            // Expected.
        } else {
            Issue.record("Expected private media receipt to remain .accepted on same-key reload")
        }

        // 2. Replacing Curve25519 static key in Keychain cancels transfers, clears buffers/prekeys, and wipes managed media.
        let replacementStaticKey = Curve25519.KeyAgreement.PrivateKey()
        _ = keychain.saveIdentityKey(replacementStaticKey.rawRepresentation, forKey: "noiseStaticKey")
        ble.reloadIdentityFromKeychain()

        let replacedSnapshot = ble.onEngine {
            (
                activeTransfers: ble.outboundFragmentTransfers.activeCount,
                pendingTransfers: ble.outboundFragmentTransfers.pendingCount,
                assemblyEmpty: ble.fragmentAssemblyBuffer.isEmpty,
                directedEmpty: ble.pendingDirectedRelays.isEmpty,
                prekeyCount: ble.pendingPrekeyBundles.count,
                scheduledEmpty: ble.scheduledRelays.isEmpty
            )
        }
        #expect(replacedSnapshot.activeTransfers == 0)
        #expect(replacedSnapshot.pendingTransfers == 0)
        #expect(transferWorkItem.isCancelled)
        let transferProgressCancelled = await TestHelpers.waitUntil(
            { TransferProgressManager.shared.snapshot(id: transferID) == nil },
            timeout: TestConstants.settleTimeout
        )
        #expect(transferProgressCancelled)
        #expect(ble._test_isPrivateMediaAdmissionActive(admissionID, now: now) == false)
        #expect(replacedSnapshot.assemblyEmpty)
        #expect(replacedSnapshot.directedEmpty)
        #expect(replacedSnapshot.prekeyCount == 0)
        #expect(replacedSnapshot.scheduledEmpty)
        #expect(scheduledRelayWorkItem.isCancelled)
        #expect(!FileManager.default.fileExists(atPath: savedURL.path))
        #expect(fileStore.privateMediaReceiptState(messageID: receiptMessageID) == .absent)
    }

    @Test("Voice playback, live voice, TransferProgressManager, Blossom decrypted cache, ImageDownsampler, and WaveformCache clear on identity replacement and survive same-identity reload")
    func voiceAndDecodedMediaCachesClearOnlyOnIdentityReplacement() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("bitchat-restore-caches-\(UUID().uuidString)", isDirectory: true)
            let blossomCacheDir = tempDir.appendingPathComponent("blossom", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer {
                try? FileManager.default.removeItem(at: tempDir)
                ImageDownsampler.resetForPanic()
                WaveformCache.shared.resetForPanic()
                TransferProgressManager.shared.resetForPanic()
                VoiceNotePlaybackCoordinator.shared.stopAllForPanic()
                CrewRadarStore.shared.wipe()
                NostrPeerInteropStore.shared.resetForPanic()
                NostrProtocol.clearCachedSharedKeys()
                NostrTransport.sharedAckPacer.resetForPanic()
            }

            try await BlossomMediaCacheTestScope.$directoryOverride.withValue(blossomCacheDir) {
                defer { BlossomMediaService.clearEncryptedRemoteMediaCache() }

                let keychain = MockKeychain()
                let idBridge = NostrIdentityBridge(keychain: keychain)
                let identityA = try NostrIdentity.generate()
                let identityB = try NostrIdentity.generate()
                _ = try idBridge.importNostrIdentity(identityA)

                let conversations = ConversationStore()
                let transport = MockTransport()
                let suite = "restore-media-caches-\(UUID().uuidString)"
                let storage = UserDefaults(suiteName: suite) ?? .standard
                storage.removePersistentDomain(forName: suite)
                defer { storage.removePersistentDomain(forName: suite) }

                let vm = ChatViewModel(
                    keychain: keychain,
                    idBridge: idBridge,
                    identityManager: MockIdentityManager(keychain),
                    transport: transport,
                    conversations: conversations,
                    locationManager: LocationChannelManager(storage: storage),
                    userDefaults: storage,
                    panicMediaWipe: {}
                )
                let model = PrivateConversationModel(
                    chatViewModel: vm,
                    conversations: conversations,
                    nostrIdentityBridge: idBridge,
                    notificationCenter: NotificationCenter(),
                    hasLinkedDevicesProvider: { false }
                )

                // 1. Seed Blossom decrypted file cache.
                let plaintext = Data("persona-a-decrypted-photo".utf8)
                let sealed = try EncryptedRemoteMedia.seal(plaintext: plaintext)
                let descriptor = EncryptedRemoteMediaDescriptor(
                    v: EncryptedRemoteMediaDescriptor.currentVersion,
                    u: "https://nostr.download/\(sealed.cipherSha256Hex)",
                    k: Base64URLCoding.encode(sealed.keyData),
                    h: sealed.cipherSha256Hex,
                    p: sealed.plainSha256Hex,
                    m: "image/jpeg",
                    n: "photo.jpg",
                    s: plaintext.count
                )
                let cachedBlossomURL = BlossomMediaService.precacheDecryptedFile(
                    plaintext: plaintext,
                    descriptor: descriptor,
                    defaults: storage,
                    allowDiskCache: true
                )
                #expect(cachedBlossomURL != nil)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: descriptor) != nil)

                // 2. Seed ImageDownsampler cache.
                let pngURL = tempDir.appendingPathComponent("sample.png")
                try makeTiny1x1PNGData().write(to: pngURL)
                #expect(ImageDownsampler.loadDownsampledImage(from: pngURL, maxPixelSize: 64) != nil)
                #expect(ImageDownsampler.cachedImage(for: pngURL, maxPixelSize: 64) != nil)

                // 3. Seed WaveformCache.shared cache.
                let wavURL = tempDir.appendingPathComponent("sample.wav")
                try makeTinyPCM16WAVData().write(to: wavURL)
                WaveformCache.shared.waveform(for: wavURL, bins: 8) { _ in }
                let waveformCached = await TestHelpers.waitUntil(
                    { WaveformCache.shared.cachedWaveform(for: wavURL) != nil },
                    timeout: TestConstants.settleTimeout
                )
                #expect(waveformCached)

                // 4. Seed TransferProgressManager.shared & VoiceNotePlaybackCoordinator.shared.
                TransferProgressManager.shared.start(id: "progress-persona-a", totalFragments: 5)
                let progressStarted = await TestHelpers.waitUntil(
                    { TransferProgressManager.shared.snapshot(id: "progress-persona-a") != nil },
                    timeout: TestConstants.settleTimeout
                )
                #expect(progressStarted)

                let mockPlayer = MockExclusivePlaybackController()
                _ = VoiceNotePlaybackCoordinator.shared.activate(mockPlayer)

                // Same-identity reload preserves all media caches and active playback.
                model.reloadIdentityAfterRestore(previousNostrIdentity: identityA)
                #expect(BlossomMediaService.cachedDecryptedFileURL(for: descriptor) != nil)
                #expect(ImageDownsampler.cachedImage(for: pngURL, maxPixelSize: 64) != nil)
                #expect(WaveformCache.shared.cachedWaveform(for: wavURL) != nil)
                #expect(TransferProgressManager.shared.snapshot(id: "progress-persona-a") != nil)
                #expect(mockPlayer.pauseCount == 0)

                // Different-identity restore clears all media caches, progress entries, and active playback.
                _ = try idBridge.importNostrIdentity(identityB)
                model.reloadIdentityAfterRestore(previousNostrIdentity: identityA)

                #expect(BlossomMediaService.cachedDecryptedFileURL(for: descriptor) == nil)
                #expect(ImageDownsampler.cachedImage(for: pngURL, maxPixelSize: 64) == nil)
                #expect(WaveformCache.shared.cachedWaveform(for: wavURL) == nil)
                #expect(TransferProgressManager.shared.snapshot(id: "progress-persona-a") == nil)
                #expect(mockPlayer.pauseCount == 1)
            }
        }
    }

    @Test("Identity replacement aborts active VoiceRecordingViewModel capture before system PTT transmit-ended callback can finalize or send")
    func identityReplacementAbortsOutgoingVoiceCaptureBeforeTransmitEndedCallback() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("bitchat-restore-voice-abort-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let keychain = MockKeychain()
            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityA = try NostrIdentity.generate()
            let identityB = try NostrIdentity.generate()
            _ = try idBridge.importNostrIdentity(identityA)

            let suite = "restore-voice-abort-\(UUID().uuidString)"
            let storage = try #require(UserDefaults(suiteName: suite))
            storage.removePersistentDomain(forName: suite)
            defer { storage.removePersistentDomain(forName: suite) }

            let conversations = ConversationStore()
            let vm = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: MockIdentityManager(keychain),
                transport: MockTransport(),
                conversations: conversations,
                locationManager: LocationChannelManager(storage: storage),
                userDefaults: storage,
                panicMediaWipe: {}
            )
            let isolatedCenter = NotificationCenter()
            let defaultRecordingVM = VoiceRecordingViewModel()
            let defaultMockSession = MockAbortableVoiceCaptureSession(
                outputURL: tempDir.appendingPathComponent("voice_default_center.m4a")
            )
            defaultRecordingVM.sessionProvider = { defaultMockSession }
            defaultRecordingVM.start(shouldShow: true, target: .publicMesh)
            let defaultStarted = await TestHelpers.waitUntil(
                {
                    if case .recording = defaultRecordingVM.state { return true }
                    return false
                },
                timeout: TestConstants.settleTimeout
            )
            #expect(defaultStarted)
            defer { defaultRecordingVM.panicWipe() }

            let otherVM = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: MockIdentityManager(keychain),
                transport: MockTransport(),
                conversations: ConversationStore(),
                locationManager: LocationChannelManager(storage: storage),
                userDefaults: storage,
                panicMediaWipe: {}
            )
            let siblingRecordingVM = VoiceRecordingViewModel(
                notificationCenter: isolatedCenter,
                identityAbortSource: otherVM
            )
            let siblingMockSession = MockAbortableVoiceCaptureSession(
                outputURL: tempDir.appendingPathComponent("voice_sibling_vm.m4a")
            )
            siblingRecordingVM.sessionProvider = { siblingMockSession }
            siblingRecordingVM.start(shouldShow: true, target: .publicMesh)
            let siblingStarted = await TestHelpers.waitUntil(
                {
                    if case .recording = siblingRecordingVM.state { return true }
                    return false
                },
                timeout: TestConstants.settleTimeout
            )
            #expect(siblingStarted)
            defer { siblingRecordingVM.panicWipe() }

            let model = PrivateConversationModel(
                chatViewModel: vm,
                conversations: conversations,
                nostrIdentityBridge: idBridge,
                notificationCenter: isolatedCenter,
                hasLinkedDevicesProvider: { false }
            )

            let mockSession = MockAbortableVoiceCaptureSession(
                outputURL: tempDir.appendingPathComponent("voice_0123456789abcdef.m4a")
            )
            var currentClock = Date(timeIntervalSince1970: 1_000)
            let recordingVM = VoiceRecordingViewModel()
            model.bindVoiceRecording(recordingVM)
            recordingVM.now = { currentClock }
            recordingVM.sessionProvider = { mockSession }

            recordingVM.start(shouldShow: true, target: .publicMesh, owner: ContentView.SystemPTTOwner.channel)
            let startedRecording = await TestHelpers.waitUntil(
                {
                    if case .recording = recordingVM.state { return true }
                    return false
                },
                timeout: TestConstants.settleTimeout
            )
            #expect(startedRecording)
            currentClock = currentClock.addingTimeInterval(2.0)

            // Same-identity reload leaves active voice capture running.
            model.reloadIdentityAfterRestore(previousNostrIdentity: identityA)
            #expect(recordingVM.isOwned(by: ContentView.SystemPTTOwner.channel))
            #expect(mockSession.panicCancelCount == 0)

            // Identity replacement aborts outgoing capture synchronously before any
            // `onSystemTransmitEnded -> handleSystemPTTTransmitEnded` callback can finalize.
            var sentNotes: [(URL, VoiceNoteTarget?)] = []
            _ = try idBridge.importNostrIdentity(identityB)
            model.reloadIdentityAfterRestore(previousNostrIdentity: identityA)
            ContentView.handleSystemPTTTransmitEnded(
                voiceRecordingVM: recordingVM,
                completion: { url, target in
                    sentNotes.append((url, target))
                }
            )

            #expect(recordingVM.state == .idle)
            #expect(!recordingVM.isOwned(by: ContentView.SystemPTTOwner.channel))
            #expect(mockSession.panicCancelCount == 1)
            #expect(mockSession.finishCount == 0)
            #expect(sentNotes.isEmpty)
            // Unrelated recorder VMs (unbound on .default or bound to another ChatViewModel on the same center) remain untouched.
            #expect(defaultMockSession.panicCancelCount == 0)
            #expect(siblingMockSession.panicCancelCount == 0)
        }
    }

    @Test("BLEService.reloadIdentityFromKeychain fences pre-restore queued transport deliveries when BLE keys rotate and delivers them when keys are unchanged")
    func bleReloadFencesQueuedTransportDeliveriesOnKeyChange() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("bitchat-restore-ble-fence-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let keychain = MockKeychain()
            let staticA = Curve25519.KeyAgreement.PrivateKey()
            let signA = Curve25519.Signing.PrivateKey()
            _ = keychain.saveIdentityKey(staticA.rawRepresentation, forKey: "noiseStaticKey")
            _ = keychain.saveIdentityKey(signA.rawRepresentation, forKey: "ed25519SigningKey")

            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityManager = MockIdentityManager(keychain)
            let fileStore = BLEIncomingFileStore(baseDirectory: tempDir)
            let ble = BLEService(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: identityManager,
                initializeBluetoothManagers: false,
                incomingFileStore: fileStore
            )
            defer { ble.stopServices() }

            let suite = "restore-ble-fence-\(UUID().uuidString)"
            let storage = try #require(UserDefaults(suiteName: suite))
            storage.removePersistentDomain(forName: suite)
            defer { storage.removePersistentDomain(forName: suite) }

            let conversations = ConversationStore()
            let vm = ChatViewModel(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: identityManager,
                transport: ble,
                conversations: conversations,
                locationManager: LocationChannelManager(storage: storage),
                userDefaults: storage,
                panicMediaWipe: {}
            )

            // The view model reads the radio state once, 0.1 s after it starts.
            // Let that read land now, so it cannot overwrite the state in step 5.
            vm.bluetoothState = .resetting
            #expect(await TestHelpers.waitUntil({ vm.bluetoothState != .resetting }))

            let senderPeer = PeerID(str: "fedcba9876543210")

            // 1. Same-key reload allows an already-queued MainActor transport delivery to land.
            let sameKeyOutcomeBox = LockedOutcomeBox()
            let sameKeyMessage = BitchatMessage(
                id: "ble-same-key-msg",
                sender: "PeerA",
                content: "[image]same_key.jpg",
                timestamp: Date(),
                isRelay: false,
                senderPeerID: senderPeer
            )
            ble._test_emitTransportEvent(
                .messageReceived(sameKeyMessage),
                completion: {},
                finalization: { sameKeyOutcomeBox.store($0) }
            )
            ble.reloadIdentityFromKeychain()

            let sameKeySettled = await TestHelpers.waitUntil(
                { sameKeyOutcomeBox.load() != nil },
                timeout: TestConstants.settleTimeout
            )
            #expect(sameKeySettled)
            #expect(sameKeyOutcomeBox.load() == .accepted)

            // 2. Key-rotating reload fences a pre-restore queued delivery so it is rejected
            // rather than repopulating the wiped ConversationStore with a deleted attachment.
            let rotatedOutcomeBox = LockedOutcomeBox()
            let stalePreRestoreMessage = BitchatMessage(
                id: "ble-stale-pre-restore-media",
                sender: "PeerA",
                content: "[image]deleted_pre_restore.jpg",
                timestamp: Date(),
                isRelay: false,
                senderPeerID: senderPeer
            )
            ble._test_emitTransportEvent(
                .messageReceived(stalePreRestoreMessage),
                completion: {},
                finalization: { rotatedOutcomeBox.store($0) }
            )
            conversations.clearAll()

            let staticB = Curve25519.KeyAgreement.PrivateKey()
            let signB = Curve25519.Signing.PrivateKey()
            _ = keychain.saveIdentityKey(staticB.rawRepresentation, forKey: "noiseStaticKey")
            _ = keychain.saveIdentityKey(signB.rawRepresentation, forKey: "ed25519SigningKey")
            ble.reloadIdentityFromKeychain()

            let rotatedSettled = await TestHelpers.waitUntil(
                { rotatedOutcomeBox.load() != nil },
                timeout: TestConstants.settleTimeout
            )
            #expect(rotatedSettled)
            #expect(rotatedOutcomeBox.load() == .rejected)
            #expect(conversations.conversationsByID[ConversationID(channelID: .mesh)]?.messages.isEmpty != false)

            // 3. A post-swap `messageQueue` receive task queued immediately behind `reloadIdentityFromKeychain`
            // saves its file AFTER the atomic in-engine media wipe, so the newly received file survives.
            let preWipeFile = try #require(
                fileStore.save(
                    data: Data([0xAA, 0xBB]),
                    preferredName: "pre_wipe.jpg",
                    subdirectory: "images/incoming",
                    fallbackExtension: "jpg",
                    defaultPrefix: "img"
                )
            )
            #expect(FileManager.default.fileExists(atPath: preWipeFile.path))

            let staticC = Curve25519.KeyAgreement.PrivateKey()
            let signC = Curve25519.Signing.PrivateKey()
            _ = keychain.saveIdentityKey(staticC.rawRepresentation, forKey: "noiseStaticKey")
            _ = keychain.saveIdentityKey(signC.rawRepresentation, forKey: "ed25519SigningKey")

            let postSwapFileBox = LockedURLBox()
            ble.reloadIdentityFromKeychain()
            ble.messageQueue.async {
                let saved = fileStore.save(
                    data: Data([0xCC, 0xDD]),
                    preferredName: "post_swap.jpg",
                    subdirectory: "images/incoming",
                    fallbackExtension: "jpg",
                    defaultPrefix: "img"
                )
                postSwapFileBox.store(saved)
            }
            ble._test_fenceEngine()

            #expect(!FileManager.default.fileExists(atPath: preWipeFile.path))
            let postSwapURL = try #require(postSwapFileBox.load())
            #expect(FileManager.default.fileExists(atPath: postSwapURL.path))

            // 4. Buffered 80 ms public media messages in `publicMessagePipeline` are discarded on identity change.
            let bufferedMediaMessage = BitchatMessage(
                id: "buffered-public-media-a",
                sender: "PeerA",
                content: "[image]deleted_pre_restore.jpg",
                timestamp: Date(),
                isRelay: false,
                senderPeerID: senderPeer
            )
            vm.publicMessagePipeline.enqueue(bufferedMediaMessage, to: ConversationID(channelID: .mesh))
            #expect(vm.publicMessagePipeline.containsMessage(withID: "buffered-public-media-a"))
            vm.resetMediaAndVoiceForIdentityChange(notificationCenter: NotificationCenter())
            #expect(!vm.publicMessagePipeline.containsMessage(withID: "buffered-public-media-a"))
            vm.publicMessagePipeline.flushIfNeeded()
            #expect(conversations.conversationsByID[ConversationID(channelID: .mesh)]?.messages.isEmpty != false)

            // 5. Hardware `.bluetoothStateUpdated` callbacks queued just before BLE key rotation still deliver.
            vm.bluetoothState = .poweredOff
            let btStateOutcomeBox = LockedOutcomeBox()
            ble._test_emitTransportEvent(
                .bluetoothStateUpdated(.poweredOn),
                completion: {},
                finalization: { btStateOutcomeBox.store($0) }
            )
            let staticD = Curve25519.KeyAgreement.PrivateKey()
            let signD = Curve25519.Signing.PrivateKey()
            _ = keychain.saveIdentityKey(staticD.rawRepresentation, forKey: "noiseStaticKey")
            _ = keychain.saveIdentityKey(signD.rawRepresentation, forKey: "ed25519SigningKey")
            ble.reloadIdentityFromKeychain()

            let btStateSettled = await TestHelpers.waitUntil(
                { btStateOutcomeBox.load() != nil },
                timeout: TestConstants.settleTimeout
            )
            #expect(btStateSettled)
            #expect(vm.bluetoothState == .poweredOn)
        }
    }

    @Test("BLEService.reloadIdentityFromKeychain defers teardown and preserves managed media when persisted keys are temporarily unavailable")
    func bleReloadDefersTeardownAndPreservesManagedMediaWhenKeychainUnavailable() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("bitchat-ble-restore-locked-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer {
                try? FileManager.default.removeItem(at: tempDir)
                TransferProgressManager.shared.resetForPanic()
            }

            let keychain = MockKeychain()
            let staticA = Curve25519.KeyAgreement.PrivateKey()
            let signA = Curve25519.Signing.PrivateKey()
            _ = keychain.saveIdentityKey(staticA.rawRepresentation, forKey: "noiseStaticKey")
            _ = keychain.saveIdentityKey(signA.rawRepresentation, forKey: "ed25519SigningKey")

            let idBridge = NostrIdentityBridge(keychain: keychain)
            let identityManager = MockIdentityManager(keychain)
            let fileStore = BLEIncomingFileStore(baseDirectory: tempDir)
            let ble = BLEService(
                keychain: keychain,
                idBridge: idBridge,
                identityManager: identityManager,
                initializeBluetoothManagers: false,
                incomingFileStore: fileStore
            )
            ble.courierStore = CourierStore(persistsToDisk: false)
            ble.prekeyBundleStore = PrekeyBundleStore(persistsToDisk: false)
            defer { ble.stopServices() }

            let originalPeerID = ble.myPeerID
            let originalStaticPub = ble.noiseStaticPublicKeyData()
            let originalSigningPub = ble.noiseSigningPublicKeyData()

            let peerID = PeerID(str: "fedcba9876543210")
            let transferID = "ble-locked-transfer-1"
            let now = Date()
            let dummyPacket = BitchatPacket(
                type: MessageType.fileTransfer.rawValue,
                senderID: Data(repeating: 0x11, count: 8),
                recipientID: Data(repeating: 0x22, count: 8),
                timestamp: UInt64(now.timeIntervalSince1970 * 1000),
                payload: Data(repeating: 0x44, count: 64),
                signature: nil,
                ttl: 3
            )
            let transferWorkItem = DispatchWorkItem {}
            ble.onEngine {
                let request = BLEOutboundFragmentTransferRequest(
                    packet: dummyPacket,
                    pad: false,
                    maxChunk: nil,
                    directedPeer: peerID,
                    transferId: transferID
                )
                _ = ble.outboundFragmentTransfers.submit(request, maxConcurrentTransfers: 2)
                _ = ble.outboundFragmentTransfers.activateReservedTransfer(
                    id: transferID,
                    totalFragments: 3,
                    workItems: [transferWorkItem]
                )
            }
            TransferProgressManager.shared.start(id: transferID, totalFragments: 3)
            let progressStarted = await TestHelpers.waitUntil(
                { TransferProgressManager.shared.snapshot(id: transferID) != nil },
                timeout: TestConstants.settleTimeout
            )
            #expect(progressStarted)

            let stableIncomingName = "img_\(UUID().uuidString).jpg"
            let savedURL = try #require(
                fileStore.save(
                    data: Data("persona-a-protected-attachment".utf8),
                    preferredName: stableIncomingName,
                    subdirectory: "images/incoming",
                    fallbackExtension: "jpg",
                    defaultPrefix: "img"
                )
            )
            let receiptMessageID = try #require(
                PrivateMediaMessageIdentity.stableID(
                    senderPeerID: peerID,
                    recipientPeerID: ble.myPeerID,
                    fileName: stableIncomingName
                )
            )
            #expect(fileStore.commitPrivateMediaFile(messageID: receiptMessageID, storedURL: savedURL))
            #expect(FileManager.default.fileExists(atPath: savedURL.path))

            // 1. Transient `.deviceLocked` on `noiseStaticKey` defers reload and preserves files + receipts.
            keychain.simulatedReadError = .deviceLocked
            keychain.simulatedReadErrorKeys = ["noiseStaticKey"]
            ble.reloadIdentityFromKeychain()

            #expect(ble.myPeerID == originalPeerID)
            #expect(ble.noiseStaticPublicKeyData() == originalStaticPub)
            #expect(ble.noiseSigningPublicKeyData() == originalSigningPub)
            #expect(ble.onEngine { ble.outboundFragmentTransfers.activeCount } == 1)
            #expect(!transferWorkItem.isCancelled)
            #expect(TransferProgressManager.shared.snapshot(id: transferID) != nil)
            #expect(FileManager.default.fileExists(atPath: savedURL.path))
            if case .accepted = fileStore.privateMediaReceiptState(messageID: receiptMessageID) {
                // Expected.
            } else {
                Issue.record("Expected private media receipt to survive transient noiseStaticKey read failure")
            }

            // 2. Transient `.authenticationFailed` on `ed25519SigningKey` also defers reload and preserves files.
            keychain.simulatedReadError = .authenticationFailed
            keychain.simulatedReadErrorKeys = ["ed25519SigningKey"]
            ble.reloadIdentityFromKeychain()

            #expect(ble.myPeerID == originalPeerID)
            #expect(ble.noiseStaticPublicKeyData() == originalStaticPub)
            #expect(ble.noiseSigningPublicKeyData() == originalSigningPub)
            #expect(ble.onEngine { ble.outboundFragmentTransfers.activeCount } == 1)
            #expect(!transferWorkItem.isCancelled)
            #expect(FileManager.default.fileExists(atPath: savedURL.path))

            // 3. Recovering Keychain access on the same persisted keys reloads cleanly without wiping media.
            keychain.simulatedReadError = nil
            keychain.simulatedReadErrorKeys = nil
            ble.reloadIdentityFromKeychain()

            #expect(ble.myPeerID == originalPeerID)
            #expect(ble.noiseStaticPublicKeyData() == originalStaticPub)
            #expect(ble.noiseSigningPublicKeyData() == originalSigningPub)
            #expect(ble.onEngine { ble.outboundFragmentTransfers.activeCount } == 1)
            #expect(!transferWorkItem.isCancelled)
            #expect(FileManager.default.fileExists(atPath: savedURL.path))
            if case .accepted = fileStore.privateMediaReceiptState(messageID: receiptMessageID) {
                // Expected.
            } else {
                Issue.record("Expected private media receipt to remain .accepted after Keychain recovery on same keys")
            }

            // 4. Persisted key replacement still defers while locked, then wipes media once Keychain unlocks.
            let signB = Curve25519.Signing.PrivateKey()
            _ = keychain.saveIdentityKey(signB.rawRepresentation, forKey: "ed25519SigningKey")
            keychain.simulatedReadError = .deviceLocked
            keychain.simulatedReadErrorKeys = ["ed25519SigningKey"]
            ble.reloadIdentityFromKeychain()
            #expect(FileManager.default.fileExists(atPath: savedURL.path))

            keychain.simulatedReadError = nil
            keychain.simulatedReadErrorKeys = nil
            ble.reloadIdentityFromKeychain()

            #expect(ble.noiseSigningPublicKeyData() == signB.publicKey.rawRepresentation)
            #expect(ble.onEngine { ble.outboundFragmentTransfers.activeCount } == 0)
            #expect(transferWorkItem.isCancelled)
            #expect(!FileManager.default.fileExists(atPath: savedURL.path))
            #expect(fileStore.privateMediaReceiptState(messageID: receiptMessageID) == .absent)
        }
    }

    @Test("Reloading the saved keys after a launch with a locked Keychain keeps managed media")
    func bleReloadFromInMemoryKeysToSavedKeysKeepsManagedMedia() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("bitchat-ble-locked-launch-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let keychain = MockKeychain()
            let savedStatic = Curve25519.KeyAgreement.PrivateKey()
            let savedSigning = Curve25519.Signing.PrivateKey()
            _ = keychain.saveIdentityKey(savedStatic.rawRepresentation, forKey: "noiseStaticKey")
            _ = keychain.saveIdentityKey(savedSigning.rawRepresentation, forKey: "ed25519SigningKey")

            // The app launches while the Keychain is locked, so BLE starts with in-memory keys.
            keychain.simulatedReadError = .deviceLocked
            keychain.simulatedReadErrorKeys = ["noiseStaticKey", "ed25519SigningKey"]
            let fileStore = BLEIncomingFileStore(baseDirectory: tempDir)
            let ble = BLEService(
                keychain: keychain,
                idBridge: NostrIdentityBridge(keychain: keychain),
                identityManager: MockIdentityManager(keychain),
                initializeBluetoothManagers: false,
                incomingFileStore: fileStore
            )
            ble.courierStore = CourierStore(persistsToDisk: false)
            ble.prekeyBundleStore = PrekeyBundleStore(persistsToDisk: false)
            defer { ble.stopServices() }
            #expect(ble.hasEphemeralStaticIdentityKey)
            #expect(ble.hasEphemeralSigningKey)

            let savedURL = try #require(
                fileStore.save(
                    data: Data("same-identity-attachment".utf8),
                    preferredName: "img_locked_launch.jpg",
                    subdirectory: "images/incoming",
                    fallbackExtension: "jpg",
                    defaultPrefix: "img"
                )
            )

            keychain.simulatedReadError = nil
            keychain.simulatedReadErrorKeys = nil
            ble.reloadIdentityFromKeychain()

            #expect(ble.noiseStaticPublicKeyData() == savedStatic.publicKey.rawRepresentation)
            #expect(ble.noiseSigningPublicKeyData() == savedSigning.publicKey.rawRepresentation)
            #expect(FileManager.default.fileExists(atPath: savedURL.path))
        }
    }
}

private final class LockedURLBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: URL?

    func store(_ url: URL?) {
        lock.withLock { value = url }
    }

    func load() -> URL? {
        lock.withLock { value }
    }
}

@MainActor
private final class MockAbortableVoiceCaptureSession: VoiceCaptureSession {
    let isLive = true
    let outputURL: URL
    private(set) var panicCancelCount = 0
    private(set) var finishCount = 0

    init(outputURL: URL) {
        self.outputURL = outputURL
    }

    func requestPermission() async -> Bool { true }

    func start() async throws {
        try Data("audio".utf8).write(to: outputURL)
    }

    func finish() async -> URL? {
        finishCount += 1
        return outputURL
    }

    func cancel() async {}

    func panicCancelSynchronously() {
        panicCancelCount += 1
        try? FileManager.default.removeItem(at: outputURL)
    }
}

private final class LockedOutcomeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TransportEventDeliveryOutcome?

    func store(_ outcome: TransportEventDeliveryOutcome) {
        lock.withLock { value = outcome }
    }

    func load() -> TransportEventDeliveryOutcome? {
        lock.withLock { value }
    }
}
