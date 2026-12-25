import BitFoundation
import Foundation
import Synchronization

/// Radio-copy tags of recent public messages, by mesh message ID.
///
/// The message queue records a tag when it signs or authenticates a public
/// message packet. The mesh bridge reads it on the main actor a moment later,
/// to tag the bridged copy of a message this device sent or to recognise the
/// bridged copy of one it heard. Bounded, oldest first out.
final class BLERadioCopyTagStore: Sendable {
    private let tags: Mutex<BoundedCache<String, String>>

    init(capacity: Int = 512) {
        tags = Mutex(BoundedCache(capacity: capacity))
    }

    /// Records the tag of `packet`, the signed radio packet of the public
    /// message `messageID`. A packet without a signature has no tag.
    func record(tagOf packet: BitchatPacket, messageID: String) {
        guard let tag = packet.signature.flatMap(MeshMessageIdentity.radioCopyTag(signature:)) else { return }
        tags.withLock { _ = $0.set(messageID, value: tag) }
    }

    func tag(forMessageID messageID: String) -> String? {
        tags.withLock { $0.value(for: messageID) }
    }

    func removeAll() {
        tags.withLock { $0.removeAll() }
    }
}
