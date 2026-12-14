import BitFoundation
import Foundation
import Testing
@testable import bitchat

/// Media used to be bounded only by a 100 MB incoming quota, so a received
/// photo or a sent voice note could sit on disk indefinitely — outliving the
/// conversation it belonged to, which is exactly what a seized device gives up.
/// These cover the age-based sweep that bounds it in time as well.
struct MediaRetentionTests {
    private func makeRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("media-retention-\(UUID().uuidString)", isDirectory: true)
    }

    private func write(
        _ name: String,
        in directory: URL,
        modified: Date
    ) throws -> URL {
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let url = directory.appendingPathComponent(name)
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: url)
        try FileManager.default.setAttributes(
            [.modificationDate: modified],
            ofItemAtPath: url.path
        )
        return url
    }

    @Test
    func expiresOutgoingMediaPastRetentionAndKeepsFreshMedia() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BLEIncomingFileStore(baseDirectory: root)
        let outgoing = root.appendingPathComponent("files/images/outgoing", isDirectory: true)

        // Outgoing media had no lifetime at all before this sweep: the quota
        // only ever considered incoming directories.
        let stale = try write(
            "sent_old.jpg",
            in: outgoing,
            modified: Date(timeIntervalSinceNow: -8 * 24 * 60 * 60)
        )
        let fresh = try write(
            "sent_new.jpg",
            in: outgoing,
            modified: Date(timeIntervalSinceNow: -60)
        )

        let removed = store.expireAgedMedia()

        #expect(removed == 1)
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(FileManager.default.fileExists(atPath: fresh.path))
    }

    @Test
    func expiresIncomingMediaPastRetention() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BLEIncomingFileStore(baseDirectory: root)
        let incoming = try store.incomingDirectory(subdirectory: "voicenotes/incoming")

        let stale = try write(
            "received.m4a",
            in: incoming,
            modified: Date(timeIntervalSinceNow: -8 * 24 * 60 * 60)
        )

        #expect(store.expireAgedMedia() == 1)
        #expect(!FileManager.default.fileExists(atPath: stale.path))
    }

    @Test
    func retentionSweepSkipsInFlightLiveCaptures() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BLEIncomingFileStore(baseDirectory: root)
        let incoming = try store.incomingDirectory(subdirectory: "voicenotes/incoming")

        // Deleting a live capture mid-stream unlinks the inode under the
        // coordinator's open FileHandle, so age must not override the guard.
        let inFlight = try write(
            "\(BLEIncomingFileStore.liveCapturePrefix)00112233445566ff_dm.aac",
            in: incoming,
            modified: Date(timeIntervalSinceNow: -30 * 24 * 60 * 60)
        )

        #expect(store.expireAgedMedia() == 0)
        #expect(FileManager.default.fileExists(atPath: inFlight.path))
    }

    @Test
    func nonPositiveRetentionIsANoOp() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BLEIncomingFileStore(baseDirectory: root)
        let incoming = try store.incomingDirectory(subdirectory: "images/incoming")

        let file = try write(
            "received.jpg",
            in: incoming,
            modified: Date(timeIntervalSinceNow: -365 * 24 * 60 * 60)
        )

        #expect(store.expireAgedMedia(retention: 0) == 0)
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test
    func defaultRetentionIsSevenDays() {
        #expect(BLEIncomingFileStore.defaultMediaRetention == 7 * 24 * 60 * 60)
    }

    @Test
    func quotaEvictionSkipsFilesAwaitingUIDeliveryUntilFinalized() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BLEIncomingFileStore(baseDirectory: root, quotaBytes: 12)

        let pending = try #require(store.save(
            data: Data(repeating: 0xAA, count: 10),
            preferredName: "first.jpg",
            subdirectory: "images/incoming",
            fallbackExtension: "jpg",
            defaultPrefix: "img"
        ))
        store.beginPendingDelivery(at: pending)

        // Even under quota pressure from a second arrival, the pending file
        // stays protected on disk until UI delivery finishes.
        store.enforceQuota(reservingBytes: 10)
        #expect(FileManager.default.fileExists(atPath: pending.path))

        store.finishPendingDelivery(at: pending)
        store.enforceQuota(reservingBytes: 10)
        #expect(!FileManager.default.fileExists(atPath: pending.path))
    }

    @Test
    func publicQuotaEvictionNeverDeletesCommittedPrivateMedia() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BLEIncomingFileStore(baseDirectory: root, quotaBytes: 25)

        let privateFileName = "img_\(UUID().uuidString).jpg"
        let privateFile = try #require(store.save(
            data: Data(repeating: 0x11, count: 15),
            preferredName: privateFileName,
            subdirectory: "images/incoming",
            fallbackExtension: "jpg",
            defaultPrefix: "img"
        ))
        let stableID = try #require(PrivateMediaMessageIdentity.stableID(
            senderPeerID: PeerID(str: "1122334455667788"),
            recipientPeerID: PeerID(str: "aabbccddeeff0011"),
            fileName: privateFileName
        ))
        #expect(store.commitPrivateMediaFile(messageID: stableID, storedURL: privateFile))

        let publicFile = try #require(store.save(
            data: Data(repeating: 0x22, count: 10),
            preferredName: "pub.jpg",
            subdirectory: "images/incoming",
            fallbackExtension: "jpg",
            defaultPrefix: "img"
        ))

        // Public broadcast flood under tight quota evicts old public media
        // but leaves committed private media intact.
        store.enforceQuota(reservingBytes: 20, isPrivate: false)
        #expect(FileManager.default.fileExists(atPath: privateFile.path))
        #expect(!FileManager.default.fileExists(atPath: publicFile.path))

        // Private arrivals may still reclaim oldest private media once no
        // public files remain to satisfy the quota.
        store.enforceQuota(reservingBytes: 20, isPrivate: true)
        #expect(!FileManager.default.fileExists(atPath: privateFile.path))
    }

    @Test
    func saveRecreatesDeletedFilesDirectoryAndFormatsFallbackTimestamp() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let store = BLEIncomingFileStore(baseDirectory: root, dateProvider: { fixedDate })

        let first = try #require(store.save(
            data: Data([0x01, 0x02]),
            preferredName: nil,
            subdirectory: "images/incoming",
            fallbackExtension: "jpg",
            defaultPrefix: "img"
        ))
        #expect(FileManager.default.fileExists(atPath: first.path))

        // Validate deterministic yyyyMMdd_HHmmss fallback naming when preferredName is nil.
        let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: fixedDate)
        let expectedStamp = String(
            format: "%04d%02d%02d_%02d%02d%02d",
            locale: Locale(identifier: "en_US_POSIX"),
            comps.year ?? 0,
            comps.month ?? 0,
            comps.day ?? 0,
            comps.hour ?? 0,
            comps.minute ?? 0,
            comps.second ?? 0
        )
        #expect(first.lastPathComponent.contains("_img_\(expectedStamp).jpg"))

        // Removing files/ externally must not leave a stale directory cache.
        try FileManager.default.removeItem(at: root.appendingPathComponent("files", isDirectory: true))
        let second = try #require(store.save(
            data: Data([0x03, 0x04]),
            preferredName: "second.jpg",
            subdirectory: "images/incoming",
            fallbackExtension: "jpg",
            defaultPrefix: "img"
        ))
        #expect(FileManager.default.fileExists(atPath: second.path))
    }

    @Test
    func concurrentMutationsAcrossCopiesShareStorageLockAndPanicWipe() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BLEIncomingFileStore(baseDirectory: root, quotaBytes: 64)
        let copy = store

        try await withThrowingTaskGroup(of: Void.self) { group in
            for idx in 0..<8 {
                let targetStore = idx.isMultiple(of: 2) ? store : copy
                group.addTask {
                    for iter in 0..<10 {
                        if let saved = targetStore.save(
                            data: Data(repeating: UInt8((idx + iter) & 0xFF), count: 32),
                            preferredName: "item-\(idx)-\(iter).jpg",
                            subdirectory: "images/incoming",
                            fallbackExtension: "jpg",
                            defaultPrefix: "img"
                        ) {
                            if iter.isMultiple(of: 3) {
                                targetStore.removeIncomingFile(at: saved)
                            }
                        }
                        targetStore.enforceQuota(reservingBytes: 16)
                        _ = targetStore.expireAgedMedia()
                    }
                }
            }
            try await group.waitForAll()
        }

        try copy.panicWipe()
        let incoming = root.appendingPathComponent("files/images/incoming", isDirectory: true)
        let remaining = try FileManager.default.contentsOfDirectory(at: incoming, includingPropertiesForKeys: nil)
        #expect(remaining.isEmpty)
    }

    #if os(iOS)
    /// Media was the one persistence layer that never stated a protection
    /// class at its write site, so payloads inherited the container
    /// default. Saves must survive the added write option,
    /// and on device the class must read back. The simulator's filesystem
    /// does not model data protection (the attribute reads back nil there),
    /// so the readback assertion is device-only.
    @Test
    func savedMediaSurvivesExplicitProtectionClass() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BLEIncomingFileStore(baseDirectory: root)

        let payload = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let saved = try #require(store.save(
            data: payload,
            preferredName: "note.m4a",
            subdirectory: "voicenotes/incoming",
            fallbackExtension: "m4a",
            defaultPrefix: "voice"
        ))

        #expect(try Data(contentsOf: saved) == payload)
        #if !targetEnvironment(simulator)
        let protection = try FileManager.default.attributesOfItem(
            atPath: saved.path
        )[.protectionKey] as? FileProtectionType
        #expect(protection == .completeUntilFirstUserAuthentication)
        #endif
    }

    /// Files written before payloads carried an explicit class are stamped
    /// by the launch-time migration that follows the retention sweep: the
    /// directory plus each resident file, without error. In-flight live
    /// captures are left alone, exactly as the sweep leaves them: the
    /// coordinator may still be writing to one through an open FileHandle,
    /// and new captures receive the class at creation. Readback is device-only for the same
    /// reason as above.
    @Test
    func migrationStampsPreexistingMediaAndSkipsLiveCaptures() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BLEIncomingFileStore(baseDirectory: root)
        let incoming = try store.incomingDirectory(subdirectory: "voicenotes/incoming")

        let legacy = try write(
            "received.m4a",
            in: incoming,
            modified: Date(timeIntervalSinceNow: -60)
        )
        _ = try write(
            "\(BLEIncomingFileStore.liveCapturePrefix)00112233445566ff_dm.aac",
            in: incoming,
            modified: Date(timeIntervalSinceNow: -60)
        )

        // Exactly the directory itself plus the legacy file; strict equality
        // is what proves the live capture was not stamped.
        #expect(store.migrateFileProtectionIfNeeded() == 2)
        #expect(FileManager.default.fileExists(atPath: legacy.path))
        #if !targetEnvironment(simulator)
        let protection = try FileManager.default.attributesOfItem(
            atPath: legacy.path
        )[.protectionKey] as? FileProtectionType
        #expect(protection == .completeUntilFirstUserAuthentication)
        #endif
    }

    /// A store with no media on disk has nothing to stamp.
    @Test
    func migrationWithNoMediaIsANoOp() {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BLEIncomingFileStore(baseDirectory: root)

        #expect(store.migrateFileProtectionIfNeeded() == 0)
    }
    #endif

    #if os(iOS)
    private final class RecordingMediaFileManager: FileManager, @unchecked Sendable {
        private let lock = NSLock()
        private var directoryAttributesByPath: [String: [FileAttributeKey: Any]] = [:]
        private var fileAttributesByPath: [String: [FileAttributeKey: Any]] = [:]

        override func createDirectory(
            at url: URL,
            withIntermediateDirectories createIntermediates: Bool,
            attributes: [FileAttributeKey: Any]? = nil
        ) throws {
            if let attributes {
                lock.withLock {
                    directoryAttributesByPath[url.standardizedFileURL.path] = attributes
                }
            }
            try super.createDirectory(
                at: url,
                withIntermediateDirectories: createIntermediates,
                attributes: attributes
            )
        }

        override func setAttributes(
            _ attributes: [FileAttributeKey: Any],
            ofItemAtPath path: String
        ) throws {
            let standardizedPath = URL(fileURLWithPath: path).standardizedFileURL.path
            lock.withLock {
                fileAttributesByPath[standardizedPath] = attributes
            }
            try super.setAttributes(attributes, ofItemAtPath: path)
        }

        func recordedDirectoryAttributes(for url: URL) -> [FileAttributeKey: Any]? {
            lock.withLock {
                directoryAttributesByPath[url.standardizedFileURL.path]
            }
        }

        func recordedFileAttributes(for url: URL) -> [FileAttributeKey: Any]? {
            lock.withLock {
                fileAttributesByPath[url.standardizedFileURL.path]
            }
        }
    }
    #endif

    private func isExcludedFromBackup(_ url: URL) throws -> Bool {
        try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
    }

    @Test
    func panicWipeAndMarkerExcludeFromBackupAndApplyProtection() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        #if os(iOS)
        let fileManager = RecordingMediaFileManager()
        #else
        let fileManager = FileManager.default
        #endif
        let store = BLEIncomingFileStore(fileManager: fileManager, baseDirectory: root)

        _ = try #require(store.save(
            data: Data([0x01, 0x02]),
            preferredName: "pre-panic.jpg",
            subdirectory: "images/incoming",
            fallbackExtension: "jpg",
            defaultPrefix: "img"
        ))

        try store.panicWipe()

        let filesDir = root.appendingPathComponent("files", isDirectory: true)
        let markerURL = root.appendingPathComponent(".panic-recovery-pending", isDirectory: false)
        let expectedSubdirectories = [
            "voicenotes",
            "voicenotes/incoming",
            "voicenotes/outgoing",
            "images",
            "images/incoming",
            "images/outgoing",
            "files",
            "files/incoming",
            "files/outgoing"
        ]

        #expect(try isExcludedFromBackup(root))
        #expect(try isExcludedFromBackup(filesDir))
        #expect(try isExcludedFromBackup(markerURL))
        for subdirectory in expectedSubdirectories {
            let dir = filesDir.appendingPathComponent(subdirectory, isDirectory: true)
            #expect(try isExcludedFromBackup(dir), "Expected \(subdirectory) excluded from backup")
            #if os(iOS)
            let protection = fileManager.recordedDirectoryAttributes(for: dir)?[.protectionKey] as? FileProtectionType
            #expect(protection == .completeUntilFirstUserAuthentication)
            #endif
        }

        #if os(iOS)
        #expect(BLEIncomingFileStore.mediaWriteOptions.contains(.completeFileProtectionUntilFirstUserAuthentication))
        let rootProtection = fileManager.recordedDirectoryAttributes(for: root)?[.protectionKey] as? FileProtectionType
        let filesProtection = fileManager.recordedDirectoryAttributes(for: filesDir)?[.protectionKey] as? FileProtectionType
        #expect(rootProtection == .completeUntilFirstUserAuthentication)
        #expect(filesProtection == .completeUntilFirstUserAuthentication)
        #endif
    }

    @Test
    func saveAndIncomingDirectoryExcludeMediaTreeAndFilesFromBackup() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        #if os(iOS)
        let fileManager = RecordingMediaFileManager()
        #else
        let fileManager = FileManager.default
        #endif
        let store = BLEIncomingFileStore(fileManager: fileManager, baseDirectory: root)

        let saved = try #require(store.save(
            data: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            preferredName: "photo.jpg",
            subdirectory: "images/incoming",
            fallbackExtension: "jpg",
            defaultPrefix: "img"
        ))
        let incomingVoice = try store.incomingDirectory(subdirectory: "voicenotes/incoming")

        #expect(try isExcludedFromBackup(root))
        #expect(try isExcludedFromBackup(root.appendingPathComponent("files", isDirectory: true)))
        #expect(try isExcludedFromBackup(saved.deletingLastPathComponent()))
        #expect(try isExcludedFromBackup(saved))
        #expect(try isExcludedFromBackup(incomingVoice))
        #expect(try isExcludedFromBackup(incomingVoice.deletingLastPathComponent()))

        #if os(iOS)
        let savedDirProtection = fileManager.recordedDirectoryAttributes(for: saved.deletingLastPathComponent())?[.protectionKey] as? FileProtectionType
        let voiceDirProtection = fileManager.recordedDirectoryAttributes(for: incomingVoice)?[.protectionKey] as? FileProtectionType
        #expect(savedDirProtection == .completeUntilFirstUserAuthentication)
        #expect(voiceDirProtection == .completeUntilFirstUserAuthentication)
        #endif
    }

    @Test
    func privateMediaReceiptStoreExcludesFilesDirectoryAndAppliesProtection() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        #if os(iOS)
        let fileManager = RecordingMediaFileManager()
        #else
        let fileManager = FileManager.default
        #endif
        let store = BLEPrivateMediaReceiptStore(fileManager: fileManager, baseDirectory: root)
        let messageID = "media-00112233445566778899aabbccddeeff"

        #expect(store.state(for: messageID) == .absent)

        let filesDir = root.appendingPathComponent("files", isDirectory: true)
        #expect(try isExcludedFromBackup(root))
        #expect(try isExcludedFromBackup(filesDir))

        #if os(iOS)
        let filesProtection = fileManager.recordedDirectoryAttributes(for: filesDir)?[.protectionKey] as? FileProtectionType
        #expect(filesProtection == .completeUntilFirstUserAuthentication)
        #endif
    }

    @Test
    func mediaHelpersExcludeFilesDirectoriesFromBackupAndApplyProtection() throws {
        let messageRoot = makeRoot()
        let coordinatorRoot = makeRoot()
        let fileTarget = messageRoot.appendingPathComponent("note.m4a", isDirectory: false)
        defer {
            try? FileManager.default.removeItem(at: messageRoot)
            try? FileManager.default.removeItem(at: coordinatorRoot)
        }
        #if os(iOS)
        let fileManager = RecordingMediaFileManager()
        #else
        let fileManager = FileManager.default
        #endif

        let messageFilesDir = try BitchatMessage.makeFilesDirectory(
            in: messageRoot,
            fileManager: fileManager
        )
        let coordinatorFilesDir = try ChatMediaTransferCoordinator.makeApplicationFilesDirectory(
            in: coordinatorRoot,
            fileManager: fileManager
        )
        try Data([0x01, 0x02]).write(to: fileTarget)
        BLEIncomingFileStore.applyMediaProtectionAndBackupExclusion(
            to: fileTarget,
            fileManager: fileManager
        )

        #expect(try isExcludedFromBackup(messageRoot))
        #expect(try isExcludedFromBackup(messageFilesDir))
        #expect(try isExcludedFromBackup(coordinatorRoot))
        #expect(try isExcludedFromBackup(coordinatorFilesDir))
        #expect(try isExcludedFromBackup(fileTarget))

        #if os(iOS)
        let messageProtection = fileManager.recordedDirectoryAttributes(for: messageFilesDir)?[.protectionKey] as? FileProtectionType
        let coordinatorProtection = fileManager.recordedDirectoryAttributes(for: coordinatorFilesDir)?[.protectionKey] as? FileProtectionType
        let fileProtection = fileManager.recordedFileAttributes(for: fileTarget)?[.protectionKey] as? FileProtectionType
        #expect(messageProtection == .completeUntilFirstUserAuthentication)
        #expect(coordinatorProtection == .completeUntilFirstUserAuthentication)
        #expect(fileProtection == .completeUntilFirstUserAuthentication)
        #endif
    }

    @Test
    func clearAllMediaWipesManagedDirectoriesReceiptsAndDecodedCachesWithoutPanicMarker() async throws {
        try await SharedStateTestGate.shared.withExclusiveAccess {
            let root = makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }

            let store = BLEIncomingFileStore(
                baseDirectory: root,
                persistenceEnabledProvider: { true }
            )
            let filesRoot = root.appendingPathComponent("files", isDirectory: true)
            let incomingImage = try #require(store.save(
                data: TestImageFixtures.makeJPEG(width: 4, height: 4),
                preferredName: "incoming.jpg",
                subdirectory: "images/incoming",
                fallbackExtension: "jpg",
                defaultPrefix: "img"
            ))
            let outgoingImage = try write(
                "outgoing.jpg",
                in: filesRoot.appendingPathComponent("images/outgoing", isDirectory: true),
                modified: Date()
            )
            let outgoingVoice = try write(
                "outgoing.m4a",
                in: filesRoot.appendingPathComponent("voicenotes/outgoing", isDirectory: true),
                modified: Date()
            )
            let incomingFile = try #require(store.save(
                data: Data("attachment".utf8),
                preferredName: "doc.bin",
                subdirectory: "files/incoming",
                fallbackExtension: "bin",
                defaultPrefix: "file"
            ))

            var wav = Data()
            let sampleCount: UInt32 = 800
            let dataSize = sampleCount * 2
            wav.append(contentsOf: [0x52, 0x49, 0x46, 0x46])
            withUnsafeBytes(of: (36 + dataSize).littleEndian) { wav.append(contentsOf: $0) }
            wav.append(contentsOf: [0x57, 0x41, 0x56, 0x45, 0x66, 0x6D, 0x74, 0x20])
            withUnsafeBytes(of: UInt32(16).littleEndian) { wav.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt16(1).littleEndian) { wav.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt16(1).littleEndian) { wav.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt32(16_000).littleEndian) { wav.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt32(32_000).littleEndian) { wav.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt16(2).littleEndian) { wav.append(contentsOf: $0) }
            withUnsafeBytes(of: UInt16(16).littleEndian) { wav.append(contentsOf: $0) }
            wav.append(contentsOf: [0x64, 0x61, 0x74, 0x61])
            withUnsafeBytes(of: dataSize.littleEndian) { wav.append(contentsOf: $0) }
            for i in 0..<Int(sampleCount) {
                let sample = Int16(sin(Double(i) * 0.2) * 16_000)
                withUnsafeBytes(of: sample.littleEndian) { wav.append(contentsOf: $0) }
            }
            let incomingVoice = try #require(store.save(
                data: wav,
                preferredName: "incoming.wav",
                subdirectory: "voicenotes/incoming",
                fallbackExtension: "wav",
                defaultPrefix: "voice"
            ))

            defer {
                ImageDownsampler.purge(url: incomingImage)
                WaveformCache.shared.purge(url: incomingVoice)
            }

            let messageID = "media-00112233445566778899aabbccddeeff"
            #expect(store.commitPrivateMediaFile(messageID: messageID, storedURL: incomingImage))
            #expect(store.privateMediaReceiptState(messageID: messageID) == .accepted(incomingImage))
            let ledgerURL = filesRoot.appendingPathComponent(BLEPrivateMediaReceiptStore.ledgerFileName)
            #expect(FileManager.default.fileExists(atPath: ledgerURL.path))

            _ = try #require(
                ImageDownsampler.loadDownsampledImage(
                    from: incomingImage,
                    maxPixelSize: ImageDownsampler.inlineMaxPixelSize
                )
            )

            let waveformLoaded = await withCheckedContinuation { continuation in
                WaveformCache.shared.waveformAndDuration(for: incomingVoice, bins: 16) { samples, duration in
                    continuation.resume(returning: !samples.isEmpty && duration > 0)
                }
            }
            #expect(waveformLoaded)

            store.clearAllMedia()

            for removedURL in [incomingImage, outgoingImage, outgoingVoice, incomingFile, incomingVoice, ledgerURL] {
                #expect(!FileManager.default.fileExists(atPath: removedURL.path))
            }
            for subdir in ["images/incoming", "images/outgoing", "voicenotes/incoming", "voicenotes/outgoing", "files/incoming", "files/outgoing"] {
                let dirURL = filesRoot.appendingPathComponent(subdir, isDirectory: true)
                var isDir: ObjCBool = false
                #expect(FileManager.default.fileExists(atPath: dirURL.path, isDirectory: &isDir) && isDir.boolValue)
            }
            #expect(try !store.isPanicRecoveryPending())
            #expect(store.privateMediaReceiptState(messageID: messageID) == .absent)
            #expect(
                ImageDownsampler.cachedImage(
                    for: incomingImage,
                    maxPixelSize: ImageDownsampler.inlineMaxPixelSize
                ) == nil
            )
            #expect(WaveformCache.shared.cachedWaveform(for: incomingVoice) == nil)
        }
    }
}
