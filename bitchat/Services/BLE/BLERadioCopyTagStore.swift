import BitFoundation
import Foundation
import Synchronization

/// Radio-copy tags of the public messages this device sent, by mesh message
/// ID.
///
/// The message queue records a tag when it signs a public message packet.
/// The mesh bridge asks for it on the same queue, right behind the send, to
/// tag the bridged copy. Only this device's own sends fill the store, so
/// nothing a peer transmits can push a tag out before it is read: the tag of
/// a message this device hears travels with its delivery instead
/// (`TransportEvent.publicMessageReceived`). Bounded, oldest first out.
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
