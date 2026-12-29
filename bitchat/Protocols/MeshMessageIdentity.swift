//
// MeshMessageIdentity.swift
// bitchat
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import BitFoundation
import Foundation

/// Content-derived identity for public mesh messages.
///
/// The BLE wire carries no message ID for public broadcasts, so every device
/// recomputes the same stable ID from the signed wire fields (sender ID,
/// millisecond timestamp, content). That gives the mesh a
/// cross-device-consistent radio identity with zero wire change. The ID is a
/// hash of the sender's peer ID over fields a bridged copy shows, so it stays
/// off relays: a bridged copy carries `radioCopyTag` instead. Copies from
/// earlier releases carry the coordinates, and receivers recompute this value
/// from them only as a hint for detecting a radio copy that is already
/// present: sender/timestamp/content are public, so a different Nostr signer
/// can copy them and must never be allowed to reserve the genuine event's
/// authenticated dedup slot.
enum MeshMessageIdentity {
    /// Matches the wire truncation in `BLEService.sendMessage`.
    ///
    /// Total on purpose: the date can come from a relay event's `created_at`,
    /// and converting a negative or out-of-range `Double` to `UInt64` traps.
    /// A date before 1970 maps to 0 and one past the range to `UInt64.max`.
    static func millisecondTimestamp(_ date: Date) -> UInt64 {
        let milliseconds = (date.timeIntervalSince1970 * 1000).rounded(.towardZero)
        guard milliseconds > 0 else { return 0 }
        return UInt64(exactly: milliseconds) ?? .max
    }

    static func stableID(senderIDHex: String, timestampMs: UInt64, content: String) -> String {
        let input = senderIDHex.lowercased() + "|" + String(timestampMs) + "|" + content.trimmed
        return String(Data(input.utf8).sha256Hex().prefix(32))
    }

    // MARK: - Radio-copy tag

    /// The value a bridged copy of a public message carries so that a device
    /// which also heard the message over radio can pair the two, without the
    /// copy naming its mesh sender.
    ///
    /// It is a hash of the radio packet's signature. Every device that
    /// received the packet holds those bytes and derives the same tag. A
    /// relay does not hold them, and neither does someone who knows the
    /// sender's peer ID and public keys but did not receive this packet, so
    /// they can neither derive the tag nor test a guess against it. Each
    /// packet gets its own signature, so two tags of one device have nothing
    /// in common.
    ///
    /// Lowercase hex of the first 16 bytes of
    /// `SHA256("bitchat-bridge-radio-copy-v1" || signature)`; nil without a
    /// signature.
    static func radioCopyTag(signature: Data) -> String? {
        guard !signature.isEmpty else { return nil }
        var input = Data(radioCopyTagDomain.utf8)
        input.append(signature)
        return input.sha256PrefixHex(bytes: radioCopyTagByteCount)
    }

    /// `value` in the form `radioCopyTag` produces, or nil when it is not a
    /// tag.
    static func normalizedRadioCopyTag(_ value: String) -> String? {
        guard value.utf8.count == radioCopyTagByteCount * 2,
              value.utf8.allSatisfy({ byte in
                  (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                      || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte)
                      || (UInt8(ascii: "A")...UInt8(ascii: "F")).contains(byte)
              }) else {
            return nil
        }
        return value.lowercased()
    }

    private static let radioCopyTagDomain = "bitchat-bridge-radio-copy-v1"
    private static let radioCopyTagByteCount = 16
}
