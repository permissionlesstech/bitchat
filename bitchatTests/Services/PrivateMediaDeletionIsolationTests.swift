//
// PrivateMediaDeletionIsolationTests.swift
// bitchatTests
//
// Deleting received media is decided per message: no message ID in a batch
// decides what happens to another message's file.
//

import Foundation
import Testing
@testable import bitchat

struct PrivateMediaDeletionIsolationTests {
    private let photoID = "media-00112233445566778899aabbccddeeff"
    private let secondPhotoID = "media-ffeeddccbbaa99887766554433221100"
    /// Has the shape of a received-media ID, but no media arrived under it.
    private let unknownID = "media-00000000000000000000000000000000"

    @Test
    func idWithoutReceivedMediaDoesNotStopTheDeletionOfOtherMedia() throws {
        let root = makeRoot("unknown-id")
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = try makePayload(in: root, name: "received-photo.jpg")
        let store = BLEPrivateMediaReceiptStore(baseDirectory: root)
        #expect(store.commitAccepted(messageID: photoID, storedURL: photo))

        #expect(store.recordDeleted(messageIDs: [photoID, unknownID]))

        #expect(store.state(for: photoID) == .tombstoned)
        #expect(!FileManager.default.fileExists(atPath: photo.path))
        // Nothing to unlink for the unknown ID, but the deletion is recorded,
        // so media that arrives under it later is not shown again.
        #expect(store.state(for: unknownID) == .tombstoned)

        let relaunched = BLEPrivateMediaReceiptStore(baseDirectory: root)
        #expect(relaunched.state(for: photoID) == .tombstoned)
        #expect(relaunched.state(for: unknownID) == .tombstoned)
    }

    @Test
    func idThatNamesAnotherMessagesFileDeletesNoneOfIt() throws {
        let root = makeRoot("foreign-path")
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = try makePayload(in: root, name: "first.jpg")
        let otherPhoto = try makePayload(in: root, name: "second.jpg")
        let store = BLEPrivateMediaReceiptStore(baseDirectory: root)
        #expect(store.commitAccepted(messageID: photoID, storedURL: photo))
        #expect(store.commitAccepted(messageID: secondPhotoID, storedURL: otherPhoto))

        // The row behind `unknownID` names the file of a message that is not
        // being deleted.
        #expect(store.recordDeleted(
            messageIDs: [photoID, unknownID],
            payloadRelativePaths: [unknownID: "images/incoming/second.jpg"]
        ))

        #expect(store.state(for: photoID) == .tombstoned)
        #expect(!FileManager.default.fileExists(atPath: photo.path))
        #expect(store.state(for: unknownID) == .tombstoned)
        #expect(store.state(for: secondPhotoID) == .accepted(otherPhoto))
        #expect(FileManager.default.fileExists(atPath: otherPhoto.path))

        // The file still goes when its own message is deleted.
        #expect(store.recordDeleted(messageID: secondPhotoID))
        #expect(!FileManager.default.fileExists(atPath: otherPhoto.path))
    }

    @Test
    func payloadThatCannotBeRemovedFailsAloneAndSucceedsOnRetry() throws {
        let root = makeRoot("undeletable")
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = try makePayload(in: root, name: "first.jpg")
        let otherPhoto = try makePayload(in: root, name: "second.jpg")
        let store = BLEPrivateMediaReceiptStore(baseDirectory: root)
        #expect(store.commitAccepted(messageID: photoID, storedURL: photo))
        #expect(store.commitAccepted(messageID: secondPhotoID, storedURL: otherPhoto))

        // A folder now sits where the first photo was. Deletion never removes
        // a folder, so this one ID cannot be completed.
        try FileManager.default.removeItem(at: photo)
        try FileManager.default.createDirectory(at: photo, withIntermediateDirectories: false)
        let keepsake = photo.appendingPathComponent("keep.jpg")
        try Data([0x01]).write(to: keepsake)

        // The failure is reported, and the other photo is deleted all the same.
        #expect(!store.recordDeleted(messageIDs: [photoID, secondPhotoID]))
        #expect(store.state(for: secondPhotoID) == .tombstoned)
        #expect(!FileManager.default.fileExists(atPath: otherPhoto.path))
        #expect(FileManager.default.fileExists(atPath: keepsake.path))

        // Once the obstacle is gone, the same request completes.
        try FileManager.default.removeItem(at: photo)
        #expect(store.recordDeleted(messageIDs: [photoID, secondPhotoID]))
        #expect(store.state(for: photoID) == .tombstoned)
    }

    @Test
    func batchLargerThanTheLedgerStillDeletesEveryFile() throws {
        let root = makeRoot("oversized")
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = try makePayload(in: root, name: "first.jpg")
        let otherPhoto = try makePayload(in: root, name: "second.jpg")
        let store = BLEPrivateMediaReceiptStore(baseDirectory: root, capacity: 2)
        #expect(store.commitAccepted(messageID: photoID, storedURL: photo))
        #expect(store.commitAccepted(messageID: secondPhotoID, storedURL: otherPhoto))

        #expect(store.recordDeleted(messageIDs: [photoID, secondPhotoID, unknownID]))

        #expect(!FileManager.default.fileExists(atPath: photo.path))
        #expect(!FileManager.default.fileExists(atPath: otherPhoto.path))
    }

    private func makeRoot(_ label: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(
            "private-media-deletion-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
    }

    private func makePayload(in root: URL, name: String) throws -> URL {
        let directory = root.appendingPathComponent("files/images/incoming", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let payload = directory.appendingPathComponent(name)
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: payload)
        return payload
    }
}
