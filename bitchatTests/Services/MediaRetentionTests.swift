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

    private final class QuotaFallbackFileManager: FileManager {
        private let lock = NSLock()
        private var directoryScanCount = 0

        var contentsOfDirectoryCallCount: Int {
            lock.withLock { directoryScanCount }
        }

        override func contentsOfDirectory(
            at url: URL,
            includingPropertiesForKeys keys: [URLResourceKey]?,
            options mask: FileManager.DirectoryEnumerationOptions = []
        ) throws -> [URL] {
            lock.withLock { directoryScanCount += 1 }
            return try super.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: keys,
                options: mask
            )
        }
    }

    private func populateParityFixture(
        in root: URL,
        externalTarget: URL
    ) throws -> (
        filesDir: URL,
        oldest: URL,
        middle: URL,
        newest: URL,
        hidden: URL,
        nestedFile: URL,
        externalLink: URL,
        danglingLink: URL
    ) {
        let store = BLEIncomingFileStore(baseDirectory: root)
        let voiceDir = try store.incomingDirectory(subdirectory: "voicenotes/incoming")
        let imagesDir = try store.incomingDirectory(subdirectory: "images/incoming")
        let filesSubdir = try store.incomingDirectory(subdirectory: "files/incoming")
        let filesDir = root.appendingPathComponent("files", isDirectory: true)

        let oldest = voiceDir.appendingPathComponent("oldest.m4a")
        try Data(repeating: 0x11, count: 10).write(to: oldest)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_000)],
            ofItemAtPath: oldest.path
        )

        let middle = imagesDir.appendingPathComponent("middle.jpg")
        try Data(repeating: 0x22, count: 20).write(to: middle)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 2_000)],
            ofItemAtPath: middle.path
        )

        let newest = filesSubdir.appendingPathComponent("newest.bin")
        try Data(repeating: 0x33, count: 20).write(to: newest)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 3_000)],
            ofItemAtPath: newest.path
        )

        let hidden = imagesDir.appendingPathComponent(".hidden.jpg")
        try Data(repeating: 0x44, count: 200).write(to: hidden)

        let nestedDir = imagesDir.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        let nestedFile = nestedDir.appendingPathComponent("inside.jpg")
        try Data(repeating: 0x55, count: 200).write(to: nestedFile)

        let externalLink = imagesDir.appendingPathComponent("external-link.jpg")
        try FileManager.default.createSymbolicLink(at: externalLink, withDestinationURL: externalTarget)

        let danglingLink = filesSubdir.appendingPathComponent("dangling-link.bin")
        try FileManager.default.createSymbolicLink(
            atPath: danglingLink.path,
            withDestinationPath: root.appendingPathComponent("missing/external-target.bin").path
        )

        return (filesDir, oldest, middle, newest, hidden, nestedFile, externalLink, danglingLink)
    }

    @Test
    func quotaFastPathAndFallbackShareParityAndIgnoreNonRegularFiles() throws {
        let root = makeRoot()
        let fallbackRoot = makeRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: fallbackRoot)
        }

        let externalTarget = root.appendingPathComponent("external-huge.bin")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(repeating: 0xAA, count: 4096).write(to: externalTarget)

        let fastFixture = try populateParityFixture(in: root, externalTarget: externalTarget)
        #expect(BLEIncomingFileStore.incomingUsageBytesFast(base: fastFixture.filesDir) == 50)

        let fastStore = BLEIncomingFileStore(baseDirectory: root, quotaBytes: 100)
        fastStore.enforceQuota(reservingBytes: 50)
        #expect(FileManager.default.fileExists(atPath: fastFixture.oldest.path))
        #expect(FileManager.default.fileExists(atPath: fastFixture.middle.path))
        #expect(FileManager.default.fileExists(atPath: fastFixture.newest.path))

        fastStore.enforceQuota(reservingBytes: 51)
        #expect(!FileManager.default.fileExists(atPath: fastFixture.oldest.path))
        #expect(FileManager.default.fileExists(atPath: fastFixture.middle.path))
        #expect(FileManager.default.fileExists(atPath: fastFixture.newest.path))
        #expect(FileManager.default.fileExists(atPath: fastFixture.hidden.path))
        #expect(FileManager.default.fileExists(atPath: fastFixture.nestedFile.path))
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: fastFixture.externalLink.path)) != nil)
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: fastFixture.danglingLink.path)) != nil)
        #expect(FileManager.default.fileExists(atPath: externalTarget.path))

        let fallbackFixture = try populateParityFixture(in: fallbackRoot, externalTarget: externalTarget)
        let fallbackFileManager = QuotaFallbackFileManager()
        let fallbackStore = BLEIncomingFileStore(
            fileManager: fallbackFileManager,
            baseDirectory: fallbackRoot,
            quotaBytes: 100
        )

        fallbackStore.enforceQuota(reservingBytes: 50)
        #expect(fallbackFileManager.contentsOfDirectoryCallCount > 0)
        #expect(FileManager.default.fileExists(atPath: fallbackFixture.oldest.path))
        #expect(FileManager.default.fileExists(atPath: fallbackFixture.middle.path))
        #expect(FileManager.default.fileExists(atPath: fallbackFixture.newest.path))

        fallbackStore.enforceQuota(reservingBytes: 51)
        #expect(!FileManager.default.fileExists(atPath: fallbackFixture.oldest.path))
        #expect(FileManager.default.fileExists(atPath: fallbackFixture.middle.path))
        #expect(FileManager.default.fileExists(atPath: fallbackFixture.newest.path))
        #expect(FileManager.default.fileExists(atPath: fallbackFixture.hidden.path))
        #expect(FileManager.default.fileExists(atPath: fallbackFixture.nestedFile.path))
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: fallbackFixture.externalLink.path)) != nil)
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: fallbackFixture.danglingLink.path)) != nil)
    }

    @Test
    func fastQuotaScanCrossesDirectoryReadBufferBoundary() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let externalTarget = root.appendingPathComponent("external-large.bin")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(repeating: 0xEE, count: 4096).write(to: externalTarget)

        let baseStore = BLEIncomingFileStore(baseDirectory: root)
        let imagesDir = try baseStore.incomingDirectory(subdirectory: "images/incoming")
        let filesDir = root.appendingPathComponent("files", isDirectory: true)
        let fileCount = 250
        let fileBytes = 32
        let payload = Data(repeating: 0x77, count: fileBytes)

        var createdURLs: [URL] = []
        createdURLs.reserveCapacity(fileCount)
        for idx in 0..<fileCount {
            let fileURL = imagesDir.appendingPathComponent(String(format: "img_%03d_entry.jpg", idx))
            try payload.write(to: fileURL)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: TimeInterval(1_000 + idx))],
                ofItemAtPath: fileURL.path
            )
            createdURLs.append(fileURL)
        }

        try Data(repeating: 0x88, count: 512).write(to: imagesDir.appendingPathComponent(".hidden.jpg"))
        let nestedDir = imagesDir.appendingPathComponent("subdir", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try Data(repeating: 0x99, count: 512).write(to: nestedDir.appendingPathComponent("child.jpg"))
        try FileManager.default.createSymbolicLink(
            at: imagesDir.appendingPathComponent("link.jpg"),
            withDestinationURL: externalTarget
        )

        let expectedUsage = Int64(fileCount * fileBytes)
        #expect(BLEIncomingFileStore.incomingUsageBytesFast(base: filesDir) == expectedUsage)

        let quotaStore = BLEIncomingFileStore(baseDirectory: root, quotaBytes: expectedUsage + 64)
        quotaStore.enforceQuota(reservingBytes: 64)
        #expect(createdURLs.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })

        quotaStore.enforceQuota(reservingBytes: 128)
        let remainingRegularCount = createdURLs.filter { FileManager.default.fileExists(atPath: $0.path) }.count
        #expect(remainingRegularCount == fileCount - 2)
    }

    @Test
    func fastQuotaScanFailsClosedOnErrorAndEnforceQuotaFallsBack() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = BLEIncomingFileStore(baseDirectory: root, quotaBytes: 60)
        let voiceDir = try store.incomingDirectory(subdirectory: "voicenotes/incoming")
        let filesDir = root.appendingPathComponent("files", isDirectory: true)

        let payload = voiceDir.appendingPathComponent("voice.m4a")
        try Data(repeating: 0x12, count: 50).write(to: payload)

        // Replace `images/incoming` with a regular file so `opendir` fails with `ENOTDIR`.
        let imagesParent = filesDir.appendingPathComponent("images", isDirectory: true)
        try FileManager.default.createDirectory(at: imagesParent, withIntermediateDirectories: true)
        try Data([0x01]).write(to: imagesParent.appendingPathComponent("incoming"))

        #expect(BLEIncomingFileStore.incomingUsageBytesFast(base: filesDir) == nil)

        store.enforceQuota(reservingBytes: 20)
        #expect(!FileManager.default.fileExists(atPath: payload.path))
    }

    @Test
    func enforceQuotaClampsNegativeReservingBytes() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = BLEIncomingFileStore(baseDirectory: root, quotaBytes: 20)
        let dir = try store.incomingDirectory(subdirectory: "images/incoming")
        let overCap = dir.appendingPathComponent("over.jpg")
        try Data(repeating: 0x34, count: 32).write(to: overCap)

        store.enforceQuota(reservingBytes: .min)
        #expect(!FileManager.default.fileExists(atPath: overCap.path))
    }

    private func evaluateSyntheticDirent(
        allocatedBytes: Int,
        reclen: UInt16,
        namlen: UInt16,
        nameBytes: [UInt8]
    ) throws -> (kind: String, name: String?) {
        let nameOffset = try #require(MemoryLayout<dirent>.offset(of: \.d_name))
        let reclenOffset = try #require(MemoryLayout<dirent>.offset(of: \.d_reclen))
        let namlenOffset = try #require(MemoryLayout<dirent>.offset(of: \.d_namlen))

        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: allocatedBytes, alignment: 8)
        defer { buffer.deallocate() }
        buffer.initializeMemory(as: UInt8.self, repeating: 0)

        let base = try #require(buffer.baseAddress)
        base.storeBytes(of: reclen, toByteOffset: reclenOffset, as: UInt16.self)
        base.storeBytes(of: namlen, toByteOffset: namlenOffset, as: UInt16.self)
        for (idx, byte) in nameBytes.enumerated() where nameOffset + idx < allocatedBytes {
            base.storeBytes(of: byte, toByteOffset: nameOffset + idx, as: UInt8.self)
        }

        switch BLEIncomingFileStore.parseDirentEntry(UnsafeRawPointer(base)) {
        case .name(let ptr):
            return ("name", String(cString: ptr))
        case .hidden:
            return ("hidden", nil)
        case .malformed:
            return ("malformed", nil)
        }
    }

    @Test
    func parseDirentEntryValidatesBoundsAndNulTermination() throws {
        let nameOffset = try #require(MemoryLayout<dirent>.offset(of: \.d_name))

        let validBytes = Array("photo.jpg\0".utf8)
        let exactSize = nameOffset + validBytes.count
        let valid = try evaluateSyntheticDirent(
            allocatedBytes: exactSize,
            reclen: UInt16(exactSize),
            namlen: UInt16(validBytes.count - 1),
            nameBytes: validBytes
        )
        #expect(valid.kind == "name")
        #expect(valid.name == "photo.jpg")

        let hiddenBytes = Array(".hidden\0".utf8)
        let hiddenSize = nameOffset + hiddenBytes.count
        let hidden = try evaluateSyntheticDirent(
            allocatedBytes: hiddenSize,
            reclen: UInt16(hiddenSize),
            namlen: UInt16(hiddenBytes.count - 1),
            nameBytes: hiddenBytes
        )
        #expect(hidden.kind == "hidden")

        let zeroNamlen = try evaluateSyntheticDirent(
            allocatedBytes: nameOffset + 2,
            reclen: UInt16(nameOffset + 2),
            namlen: 0,
            nameBytes: [0, 0]
        )
        #expect(zeroNamlen.kind == "malformed")

        let oversizedNamlen = try evaluateSyntheticDirent(
            allocatedBytes: MemoryLayout<dirent>.size,
            reclen: UInt16(MemoryLayout<dirent>.size),
            namlen: 1024,
            nameBytes: []
        )
        #expect(oversizedNamlen.kind == "malformed")

        let truncatedReclen = try evaluateSyntheticDirent(
            allocatedBytes: exactSize,
            reclen: UInt16(exactSize - 1),
            namlen: UInt16(validBytes.count - 1),
            nameBytes: validBytes
        )
        #expect(truncatedReclen.kind == "malformed")

        let oversizedReclen = try evaluateSyntheticDirent(
            allocatedBytes: exactSize,
            reclen: UInt16(MemoryLayout<dirent>.size + 8),
            namlen: UInt16(validBytes.count - 1),
            nameBytes: validBytes
        )
        #expect(oversizedReclen.kind == "malformed")

        let missingNul = try evaluateSyntheticDirent(
            allocatedBytes: exactSize,
            reclen: UInt16(exactSize),
            namlen: UInt16(validBytes.count - 1),
            nameBytes: Array("photo.jpg!".utf8)
        )
        #expect(missingNul.kind == "malformed")

        let embeddedNul = try evaluateSyntheticDirent(
            allocatedBytes: exactSize,
            reclen: UInt16(exactSize),
            namlen: UInt16(validBytes.count - 1),
            nameBytes: Array("ph\0to.jpg\0".utf8)
        )
        #expect(embeddedNul.kind == "malformed")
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
    private final class RecordingMediaFileManager: FileManager {
        private let lock = NSLock()
        private var directoryAttributesByPath: [String: [FileAttributeKey: Any]] = [:]
        private var fileAttributesByPath: [String: [FileAttributeKey: Any]] = [:]

        override func createDirectory(
            at url: URL,
            withIntermediateDirectories createIntermediates: Bool,
            attributes: [FileAttributeKey: Any]? = nil
        ) throws {
            let key = BLEIncomingFileStore.canonicalFileURL(for: url).path
            if let attributes {
                lock.withLock {
                    directoryAttributesByPath[key] = attributes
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
            let canonicalPath = BLEIncomingFileStore.canonicalFileURL(
                for: URL(fileURLWithPath: path)
            ).path
            lock.withLock {
                fileAttributesByPath[canonicalPath] = attributes
            }
            try super.setAttributes(attributes, ofItemAtPath: path)
        }

        func recordedDirectoryAttributes(for url: URL) -> [FileAttributeKey: Any]? {
            let key = BLEIncomingFileStore.canonicalFileURL(for: url).path
            return lock.withLock {
                directoryAttributesByPath[key]
            }
        }

        func recordedFileAttributes(for url: URL) -> [FileAttributeKey: Any]? {
            let key = BLEIncomingFileStore.canonicalFileURL(for: url).path
            return lock.withLock {
                fileAttributesByPath[key]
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

    @Test
    func saveAndReceiptLookupPreserveFilenamesUnderPrivateSymlinkPrefix() throws {
        // Real iOS devices store app containers under `/var/mobile` -> `/private/var/mobile`.
        // Passing a `/private/...`-prefixed root reproduces the exact asymmetry where
        // `URL.standardizedFileURL` strips `/private` on existing directories while keeping
        // `/private` on not-yet-created files.
        let resolvedTmp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let root = resolvedTmp.appendingPathComponent("media-private-prefix-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = BLEIncomingFileStore(baseDirectory: root, persistenceEnabledProvider: { true })
        let saved = try #require(store.save(
            data: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            preferredName: "voice_123456789abcdef0.m4a",
            subdirectory: "voicenotes/incoming",
            fallbackExtension: "m4a",
            defaultPrefix: "voice"
        ))
        #expect(saved.lastPathComponent.hasSuffix("_voice_123456789abcdef0.m4a"))
        #expect(!saved.lastPathComponent.hasPrefix("blocked_"))

        let messageID = "media-aabbccddeeff00112233445566778899"
        #expect(store.commitPrivateMediaFile(messageID: messageID, storedURL: saved))
        #expect(store.privateMediaReceiptState(messageID: messageID) == .accepted(saved))

        let relaunched = BLEIncomingFileStore(baseDirectory: root, persistenceEnabledProvider: { true })
        #expect(relaunched.privateMediaReceiptState(messageID: messageID) == .accepted(saved))
    }

    @Test
    func clearTransientContainersForPanicRemovesTmpAttachmentsHTTPStoragesAndWebKitData() throws {
        let sandbox = makeRoot()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let tempDir = sandbox.appendingPathComponent("tmp", isDirectory: true)
        let libraryDir = sandbox.appendingPathComponent("Library", isDirectory: true)
        let bundleID = "chat.bitchat.test"
        let attachmentsDir = libraryDir.appendingPathComponent("Caches/Attachments", isDirectory: true)
        let httpDir = libraryDir.appendingPathComponent("HTTPStorages/\(bundleID)", isDirectory: true)
        let webKitDir = libraryDir.appendingPathComponent("WebKit/WebsiteData", isDirectory: true)
        let webKitCacheDir = libraryDir.appendingPathComponent("Caches/WebKit", isDirectory: true)
        let unrelatedDir = libraryDir.appendingPathComponent("Preferences", isDirectory: true)

        for dir in [tempDir, attachmentsDir, httpDir, webKitDir, webKitCacheDir, unrelatedDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let tempFile = tempDir.appendingPathComponent("PushToTalk-1234.jpeg")
        let attachmentFile = attachmentsDir.appendingPathComponent("preview.jpg")
        let httpFile = httpDir.appendingPathComponent("httpstorages.sqlite")
        let webKitFile = webKitDir.appendingPathComponent("cache.db")
        let webKitCacheFile = webKitCacheDir.appendingPathComponent("blob")
        let unrelatedFile = unrelatedDir.appendingPathComponent("keep.plist")
        for file in [tempFile, attachmentFile, httpFile, webKitFile, webKitCacheFile, unrelatedFile] {
            try Data([0x01, 0x02]).write(to: file)
        }

        let succeeded = ChatViewModel.clearTransientContainersForPanic(
            temporaryDirectory: tempDir,
            libraryDirectory: libraryDir,
            bundleID: bundleID
        )
        #expect(succeeded)
        #expect(!FileManager.default.fileExists(atPath: tempFile.path))
        #expect(!FileManager.default.fileExists(atPath: attachmentsDir.path))
        #expect(!FileManager.default.fileExists(atPath: httpDir.path))
        #expect(!FileManager.default.fileExists(atPath: webKitDir.path))
        #expect(!FileManager.default.fileExists(atPath: webKitCacheDir.path))
        #expect(FileManager.default.fileExists(atPath: unrelatedFile.path))
    }

    @Test
    func sweepStaleTemporaryFilesRemovesOnlyOldRegularFiles() throws {
        let tempDir = makeRoot()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let now = Date()
        let staleFile = tempDir.appendingPathComponent("PushToTalk-old.jpeg")
        let freshFile = tempDir.appendingPathComponent("PushToTalk-fresh.jpeg")
        let nestedDir = tempDir.appendingPathComponent("nested-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        let nestedFile = nestedDir.appendingPathComponent("inside.jpg")

        try Data([0xAA]).write(to: staleFile)
        try Data([0xBB]).write(to: freshFile)
        try Data([0xCC]).write(to: nestedFile)

        let oldDate = now.addingTimeInterval(-(48 * 3600))
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: staleFile.path)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: nestedDir.path)

        let removed = ChatViewModel.sweepStaleTemporaryFiles(
            in: tempDir,
            maxAge: 24 * 3600,
            now: now
        )
        #expect(removed == 1)
        #expect(!FileManager.default.fileExists(atPath: staleFile.path))
        #expect(FileManager.default.fileExists(atPath: freshFile.path))
        #expect(FileManager.default.fileExists(atPath: nestedFile.path))

        // Without a private app container, default temp sweeping must no-op so
        // unsandboxed macOS dev builds never touch shared user `$TMPDIR` files.
        #expect(ChatViewModel.sweepStaleTemporaryFiles(hasPrivateContainer: false) == 0)
    }

    @Test
    func saveClampsMultibyteFileNamesByUTF8BytesWithinFilesystemLimit() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BLEIncomingFileStore(baseDirectory: root)
        let payload = Data([0xFF, 0xD8, 0xFF, 0xD9])

        let cases: [(preferredName: String, subdirectory: String, fallbackExt: String?, prefix: String, expectedSanitized: String)] = [
            // 80 four-byte emojis + ".jpg" = 324 UTF-8 bytes; retains 19 complete emojis + ".jpg" (80 bytes).
            (String(repeating: "😀", count: 80) + ".jpg", "images/incoming", "jpg", "image", String(repeating: "😀", count: 19) + ".jpg"),
            // 10 flag emojis (multi-scalar graphemes, 8 UTF-8 bytes each; ZWJ is stripped by .controlCharacters) + ".jpg" = 84 bytes; retains 9 complete flags + ".jpg" (76 bytes).
            (String(repeating: "🇺🇸", count: 10), "images/incoming", "jpg", "image", String(repeating: "🇺🇸", count: 9) + ".jpg"),
            // 80 Japanese characters = 240 UTF-8 bytes; retains 25 characters + ".pdf" (79 bytes).
            (String(repeating: "あ", count: 80), "files/incoming", "pdf", "file", String(repeating: "あ", count: 25) + ".pdf"),
            // 80 ASCII characters with fallback "jpg" retains 76 ASCII bytes + ".jpg" (80 bytes).
            (String(repeating: "a", count: 80), "images/incoming", "jpg", "image", String(repeating: "a", count: 76) + ".jpg")
        ]

        for testCase in cases {
            let saved = try #require(store.save(
                data: payload,
                preferredName: testCase.preferredName,
                subdirectory: testCase.subdirectory,
                fallbackExtension: testCase.fallbackExt,
                defaultPrefix: testCase.prefix
            ))
            #expect(try Data(contentsOf: saved) == payload)
            #expect(saved.lastPathComponent.utf8.count == 37 + testCase.expectedSanitized.utf8.count)
            #expect(saved.lastPathComponent.utf8.count <= 117)
            #expect(!saved.lastPathComponent.hasPrefix("blocked_"))
            #expect(BitchatMessage.isSafeMediaFilename(saved.lastPathComponent))

            let sanitizedPart = String(saved.lastPathComponent.dropFirst(37))
            #expect(sanitizedPart == testCase.expectedSanitized)
            #expect(sanitizedPart.utf8.count <= 80)
            #expect(!sanitizedPart.hasPrefix("."))
        }
    }

    @Test
    func saveClampsOversizedExtensionsAndTrimsWhitespaceAndDots() throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let store = BLEIncomingFileStore(baseDirectory: root, dateProvider: { fixedDate })
        let payload = Data([0x01, 0x02, 0x03])

        func saveSanitized(
            _ preferredName: String?,
            subdirectory: String = "images/incoming",
            fallbackExtension: String? = nil,
            defaultPrefix: String = "image"
        ) throws -> (url: URL, sanitized: String) {
            let saved = try #require(store.save(
                data: payload,
                preferredName: preferredName,
                subdirectory: subdirectory,
                fallbackExtension: fallbackExtension,
                defaultPrefix: defaultPrefix
            ))
            #expect(try Data(contentsOf: saved) == payload)
            #expect(!saved.lastPathComponent.hasPrefix("blocked_"))
            #expect(saved.lastPathComponent.utf8.count <= 117)
            #expect(BitchatMessage.isSafeMediaFilename(saved.lastPathComponent))
            let sanitized = String(saved.lastPathComponent.dropFirst(37))
            #expect(!sanitized.isEmpty)
            #expect(sanitized.utf8.count <= 80)
            #expect(!sanitized.hasPrefix("."))
            #expect(sanitized.trimmed == sanitized)
            return (saved, sanitized)
        }

        // Pure ASCII oversized extension hits ENAMETOOLONG via the legacy max(10, ...) floor.
        #expect(try saveSanitized("a." + String(repeating: "x", count: 250), subdirectory: "files/incoming", fallbackExtension: nil, defaultPrefix: "file").sanitized == "a")
        #expect(try saveSanitized("a." + String(repeating: "x", count: 250), subdirectory: "files/incoming", fallbackExtension: "jpg", defaultPrefix: "file").sanitized == "a.jpg")

        // Trailing dots are trimmed before extension detection so "photo.jpg." keeps ".jpg" and "a." becomes "a.jpg".
        #expect(try saveSanitized("photo.jpg.", fallbackExtension: "jpg").sanitized == "photo.jpg")
        #expect(try saveSanitized("a.", fallbackExtension: "jpg").sanitized == "a.jpg")

        // Oversized multibyte extension drops extension and appends MIME fallback extension.
        #expect(try saveSanitized("😀." + String(repeating: "あ", count: 40), subdirectory: "files/incoming", fallbackExtension: "bin", defaultPrefix: "file").sanitized == "😀.bin")

        // Single combining-mark cluster exceeding 80 bytes falls back to defaultName + extension.
        let hugeCluster = try saveSanitized("a" + String(repeating: "\u{0301}", count: 50), fallbackExtension: "jpg")
        #expect(hugeCluster.sanitized.hasPrefix("image_"))
        #expect(hugeCluster.sanitized.hasSuffix(".jpg"))

        // 78-byte NFC cluster + 4-byte fitting extension (82 bytes) preserves ".jpg" and ".m4a" on fallback.
        let imageCluster = try saveSanitized("a" + String(repeating: "\u{0301}", count: 39) + ".jpg", fallbackExtension: "png")
        #expect(imageCluster.sanitized.hasPrefix("image_"))
        #expect(imageCluster.sanitized.hasSuffix(".jpg"))

        let voiceCluster = try saveSanitized("a" + String(repeating: "\u{0301}", count: 39) + ".m4a", subdirectory: "voicenotes/incoming", fallbackExtension: "m4a", defaultPrefix: "audio")
        #expect(voiceCluster.sanitized.hasPrefix("audio_"))
        #expect(voiceCluster.sanitized.hasSuffix(".m4a"))

        // APFS accepts up to 31 consecutive combining marks per run and rejects 32+ with EILSEQ.
        #expect(try saveSanitized("a" + String(repeating: "\u{0301}", count: 31) + ".jpg", fallbackExtension: "png").sanitized == "\u{00E1}" + String(repeating: "\u{0301}", count: 30) + ".jpg")
        for count in [32, 35, 38] {
            let rejectedCluster = try saveSanitized("a" + String(repeating: "\u{0301}", count: count) + ".jpg", fallbackExtension: "png")
            #expect(rejectedCluster.sanitized.hasPrefix("image_"))
            #expect(rejectedCluster.sanitized.hasSuffix(".jpg"))
        }
        let greekCluster = try saveSanitized("\u{0390}" + String(repeating: "\u{0301}", count: 30) + ".jpg", fallbackExtension: "png")
        #expect(greekCluster.sanitized.hasPrefix("image_"))
        #expect(greekCluster.sanitized.hasSuffix(".jpg"))
        let standaloneMarks = try saveSanitized(String(repeating: "\u{0301}", count: 32) + ".jpg", fallbackExtension: "png")
        #expect(standaloneMarks.sanitized.hasPrefix("image_"))
        #expect(standaloneMarks.sanitized.hasSuffix(".jpg"))
        let maxExt = String(repeating: "x", count: 16)
        let maxExtFallback = try saveSanitized("a" + String(repeating: "\u{0301}", count: 35) + "." + maxExt, fallbackExtension: "jpg")
        #expect(maxExtFallback.sanitized.hasPrefix("image_"))
        #expect(maxExtFallback.sanitized.hasSuffix("." + maxExt))
        #expect(maxExtFallback.sanitized.utf8.count == 21 + 1 + maxExt.utf8.count)

        // Extensions beyond 16 UTF-8 bytes are rejected so they cannot starve the stem or drop the MIME fallback.
        #expect(try saveSanitized("😀." + String(repeating: "x", count: 78), fallbackExtension: "jpg").sanitized == "😀.jpg")
        #expect(try saveSanitized("😀." + String(repeating: "x", count: 78), fallbackExtension: nil).sanitized == "😀")
        #expect(try saveSanitized("a." + maxExt, fallbackExtension: "jpg").sanitized == "a." + maxExt)
        #expect(try saveSanitized("a." + String(repeating: "x", count: 17), fallbackExtension: "jpg").sanitized == "a.jpg")
        #expect(try saveSanitized("a." + String(repeating: "\u{0301}", count: 32), fallbackExtension: "jpg").sanitized == "a.jpg")

        // Trailing whitespace and dots are trimmed before measuring and after truncation.
        #expect(try saveSanitized("photo" + String(repeating: " ", count: 75) + "." + String(repeating: "x", count: 80), fallbackExtension: nil).sanitized == "photo")
        #expect(try saveSanitized("photo" + String(repeating: " ", count: 75) + "." + String(repeating: "x", count: 80), fallbackExtension: "jpg").sanitized == "photo.jpg")
        #expect(try saveSanitized("a." + String(repeating: " ", count: 80) + "x", fallbackExtension: nil).sanitized == "a")
        #expect(try saveSanitized("a." + String(repeating: " ", count: 80) + "x", fallbackExtension: "jpg").sanitized == "a.jpg")
        #expect(try saveSanitized("a." + String(repeating: " ", count: 80) + ".x", fallbackExtension: nil).sanitized == "a.x")
        #expect(try saveSanitized("a" + String(repeating: "b", count: 79) + "." + String(repeating: "x", count: 79), fallbackExtension: nil).sanitized == "a" + String(repeating: "b", count: 79))
        #expect(try saveSanitized("a" + String(repeating: "b", count: 79) + "." + String(repeating: "x", count: 79), fallbackExtension: "jpg").sanitized == "a" + String(repeating: "b", count: 75) + ".jpg")
        #expect(try saveSanitized("a" + String(repeating: " ", count: 76) + ".jpg", fallbackExtension: nil).sanitized == "a.jpg")
        #expect(try saveSanitized("photo" + String(repeating: " ", count: 73) + ".jpg", fallbackExtension: nil).sanitized == "photo.jpg")

        // Dot-prefixed names stay bounded without leading or exposed trailing dots.
        #expect(try saveSanitized("." + String(repeating: "x", count: 100), subdirectory: "files/incoming", fallbackExtension: nil, defaultPrefix: "file").sanitized == "_")
        #expect(try saveSanitized("." + String(repeating: "x", count: 100), subdirectory: "files/incoming", fallbackExtension: "jpg", defaultPrefix: "file").sanitized == "_.jpg")
        #expect(try saveSanitized("..", subdirectory: "files/incoming", fallbackExtension: nil, defaultPrefix: "file").sanitized == "_")
        #expect(try saveSanitized("..", subdirectory: "files/incoming", fallbackExtension: "jpg", defaultPrefix: "file").sanitized == "_.jpg")
        #expect(try saveSanitized("..." + String(repeating: "x", count: 100), subdirectory: "files/incoming", fallbackExtension: nil, defaultPrefix: "file").sanitized == "_")
        #expect(try saveSanitized("..." + String(repeating: "x", count: 100), subdirectory: "files/incoming", fallbackExtension: "jpg", defaultPrefix: "file").sanitized == "_.jpg")
    }
}
