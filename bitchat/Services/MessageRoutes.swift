import BitFoundation
import Foundation

/// Transport selection shared by new messages, retries, receipts and
/// favorite notifications. Read live connectivity and privacy policy on
/// each lookup. The router owns the decision to retry an individual DM.
@MainActor
final class MessageRoutes {
    typealias Target = (transport: Transport, peerID: PeerID)

    let transports: [Transport]
    var isNostrDeliveryAllowed: (@MainActor () -> Bool)?

    init(transports: [Transport]) {
        self.transports = transports
    }

    var nostrTransport: NostrTransport? {
        transports.first(where: { $0 is NostrTransport }) as? NostrTransport
    }

    func isTransportAllowed(_ transport: Transport) -> Bool {
        guard transport is NostrTransport else { return true }
        return isNostrDeliveryAllowed?() ?? true
    }

    /// BLE mesh transports stay strictly on the legacy 255-byte `0x01` limit
    /// until capability-gated, while Nostr may also carry extended `0x02`
    /// `[bitchat-media:v1:...]` remote media markers.
    func canTransportCarry(_ transport: Transport, content: String) -> Bool {
        if PrivateMessagePacket.contentFitsOnWire(content) {
            return true
        }
        return transport is NostrTransport
            && PrivateMessagePacket.contentFitsOnNostrWire(content)
    }

    func reachableTransport(for peerID: PeerID, content: String? = nil) -> Transport? {
        transports.first { transport in
            isTransportAllowed(transport)
                && (content.map { canTransportCarry(transport, content: $0) } ?? true)
                && transport.isPeerReachable(peerID)
        }
    }

    func connectedTransport(for peerID: PeerID, content: String? = nil) -> Transport? {
        transports.first { transport in
            isTransportAllowed(transport)
                && (content.map { canTransportCarry(transport, content: $0) } ?? true)
                && transport.isPeerConnected(peerID)
        }
    }

    func promptTransport(for peerID: PeerID, content: String? = nil) -> Transport? {
        transports.first { transport in
            isTransportAllowed(transport)
                && (content.map { canTransportCarry(transport, content: $0) } ?? true)
                && transport.isPeerReachable(peerID)
                && transport.canDeliverPromptly(to: peerID)
        }
    }

    /// True when `peerID` has an allowed direct Nostr route that can carry
    /// `content` (regardless of whether DM relays have finished reconnecting).
    /// Used to skip redundant kind-1401 bridge courier drops on the same DM
    /// relays and give Nostr relays a wakeup grace window before falling back
    /// to physical BLE couriers.
    func hasAllowedNostrRoute(for peerID: PeerID, content: String? = nil) -> Bool {
        guard let nostr = nostrTransport,
              isTransportAllowed(nostr),
              content.map({ canTransportCarry(nostr, content: $0) }) ?? true else {
            return false
        }
        return nostr.isPeerReachable(peerID)
    }

    /// Prefer a directly connected secure link (live BLE), then live Nostr
    /// (avoiding stale 60s BLE reachability retention windows when a peer just
    /// walked out of Bluetooth range), then any other reachable secure link
    /// (multi-hop mesh), then connected / prompt fallbacks.
    func receiptTransport(for peerID: PeerID) -> Transport? {
        transports.first { isTransportAllowed($0) && $0.isPeerConnected(peerID) && $0.canDeliverSecurely(to: peerID) }
            ?? transports.first { $0 is NostrTransport && isTransportAllowed($0) && $0.isPeerReachable(peerID) && $0.canDeliverSecurely(to: peerID) }
            ?? transports.first { isTransportAllowed($0) && $0.isPeerReachable(peerID) && $0.canDeliverSecurely(to: peerID) }
            ?? connectedTransport(for: peerID)
            ?? promptTransport(for: peerID)
    }

    func isAcceptedByCurrentNostrRoute(_ message: MessageOutboxStore.QueuedMessage, for peerID: PeerID) -> Bool {
        guard let acceptedNpub = message.acceptedNostrRecipientNpub else { return false }
        if let currentNpub = nostrTransport?.resolveRecipientNpub(for: peerID) {
            return currentNpub == acceptedNpub
        }
        return true
    }

    /// Prefer the queued identity before considering short or stable aliases.
    func connectedTarget(
        for peerID: PeerID, fallbackAliases: [PeerID], content: String, requireSecure: Bool
    ) -> Target? {
        func target(_ id: PeerID) -> Target? {
            guard let transport = connectedTransport(for: id, content: content),
                  !requireSecure || transport.canDeliverSecurely(to: id) else { return nil }
            return (transport, id)
        }
        if let direct = target(peerID) { return direct }
        for alias in fallbackAliases where alias != peerID && alias.toShort() == peerID.toShort() {
            if let fallback = target(alias) { return fallback }
        }
        return nil
    }

    func promptReachableTargets(
        for peerID: PeerID,
        fallbackPeerID: PeerID?
    ) -> [Target] {
        var targets: [Target] = []
        for transport in transports where isTransportAllowed(transport) {
            if transport.isPeerReachable(peerID) && transport.canDeliverPromptly(to: peerID) {
                targets.append((transport, peerID))
            } else if let fallbackPeerID, fallbackPeerID != peerID,
                      transport.isPeerReachable(fallbackPeerID) && transport.canDeliverPromptly(to: fallbackPeerID) {
                targets.append((transport, fallbackPeerID))
            }
        }
        return targets
    }

    func alternatePromptTargets(
        for peerID: PeerID,
        fallbackAliases: [PeerID],
        excluding disconnectedTransport: Transport
    ) -> [Target] {
        var targets: [Target] = []
        for transport in transports where transport !== disconnectedTransport && isTransportAllowed(transport) {
            if transport.isPeerConnected(peerID) || (transport.isPeerReachable(peerID) && transport.canDeliverPromptly(to: peerID)) {
                targets.append((transport, peerID))
                continue
            }
            for alias in fallbackAliases where alias != peerID && alias.toShort() == peerID.toShort() {
                if transport.isPeerConnected(alias) || (transport.isPeerReachable(alias) && transport.canDeliverPromptly(to: alias)) {
                    targets.append((transport, alias))
                    break
                }
            }
        }
        return targets
    }
}
