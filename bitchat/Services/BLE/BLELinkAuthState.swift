import BitFoundation
import Foundation

/// Per-link Noise authentication and rebind-containment state.
///
/// A peer ID can retain an established Noise session after its physical
/// link disappears, and link bindings heal on announces whose directness
/// is forgeable (TTL is unsigned). This state pins the stronger facts the
/// containment rules need: which exact ingress link a Noise handshake
/// completed on, each link's revalidation epoch, and the cooldowns that
/// stop a replayed announce from flip-flopping bindings or survivor
/// selection.
///
/// Engine-owned (option-B boundary, docs/BLE-ARCHITECTURE-V3.md),
/// alongside the link bindings it qualifies: BLEService debug-traps any
/// access off the engine queue.
struct BLELinkAuthState {
    private var authenticatedOwners: [BLEIngressLinkID: PeerID] = [:]
    // Links that repeated the packet that completed their peer's handshake.
    // Anyone can repeat a packet, so this is not a proof.
    private var handshakeCopyOwners: [BLEIngressLinkID: PeerID] = [:]
    private var reconnectPolicy = BLENoiseReconnectPolicy()
    // Entries older than the cooldown are pruned on each check.
    private var lastRebindAt: [BLEIngressLinkID: Date] = [:]
    private var lastRedundantRetirementAt: [PeerID: Date] = [:]

    // MARK: - Authentication ownership

    /// Whether `peerID`'s Noise session was established on this exact link.
    func isAuthenticated(_ link: BLEIngressLinkID, for peerID: PeerID) -> Bool {
        authenticatedOwners[link] == peerID
    }

    func links(ownedBy peerID: PeerID) -> [BLEIngressLinkID] {
        authenticatedOwners.compactMap { link, owner in
            owner == peerID ? link : nil
        }
    }

    mutating func markAuthenticated(_ link: BLEIngressLinkID, owner peerID: PeerID) {
        authenticatedOwners[link] = peerID
        handshakeCopyOwners.removeValue(forKey: link)
    }

    /// Records that `link` repeated the packet that completed `peerID`'s
    /// handshake on another link. The peer is probably on this link and the
    /// relayed copy was faster, so do not refresh the new session yet. Only a
    /// fresh message can then prove the link (`noteFreshMessage`).
    mutating func noteHandshakeCopy(on link: BLEIngressLinkID, from peerID: PeerID, now: Date) {
        handshakeCopyOwners[link] = peerID
        reconnectPolicy.holdRevalidation(on: link, now: now)
    }

    /// Proves a link that repeated the handshake, once it is also the first to
    /// deliver a message that decrypts in `peerID`'s session. A repeated
    /// message never gets here: deduplication and the Noise nonce refuse it.
    mutating func noteFreshMessage(on link: BLEIngressLinkID, from peerID: PeerID) {
        guard handshakeCopyOwners[link] == peerID else { return }
        markAuthenticated(link, owner: peerID)
    }

    /// Retires a link's proof and closes its revalidation epoch — the pair
    /// every teardown path (disconnect, unsubscribe, timeout, rebind,
    /// redundant retirement) must apply together.
    mutating func retireLink(_ link: BLEIngressLinkID) {
        authenticatedOwners.removeValue(forKey: link)
        handshakeCopyOwners.removeValue(forKey: link)
        reconnectPolicy.endLinkEpoch(link)
    }

    /// Retires every link the departing peer's proofs still own; returns
    /// the retired links.
    mutating func retireLinks(ownedBy peerID: PeerID) -> [BLEIngressLinkID] {
        let departed = links(ownedBy: peerID)
        for link in departed {
            retireLink(link)
        }
        return departed
    }

    /// Drops every link proof and revalidation epoch. The containment
    /// cooldowns deliberately SURVIVE this: panic and emergency resets can
    /// restart services well inside `bleLinkRebindCooldownSeconds`, and a
    /// stable CoreBluetooth UUID must not get a fresh rebind/retirement
    /// allowance just because the session state around it was wiped. The
    /// maps stay time-pruned on each permit check.
    mutating func removeAll() {
        authenticatedOwners.removeAll()
        handshakeCopyOwners.removeAll()
        reconnectPolicy.removeAll()
    }

    // MARK: - Session revalidation

    /// Whether a fresh direct link warrants revalidating a cached
    /// peer-level session with a new XX exchange.
    mutating func shouldRevalidate(
        on link: BLEIngressLinkID,
        for peerID: PeerID,
        hasEstablishedSession: Bool,
        hasAuthenticatedPeerLink: Bool,
        now: Date
    ) -> Bool {
        reconnectPolicy.shouldRevalidate(
            on: link,
            hasEstablishedSession: hasEstablishedSession,
            isNoiseAuthenticatedLink: isAuthenticated(link, for: peerID),
            hasAuthenticatedPeerLink: hasAuthenticatedPeerLink,
            now: now
        )
    }

    // MARK: - Rebind containment cooldowns

    /// At most one rotation rebind per link per cooldown window, so two
    /// identities can't fight over a link in a replay flip-flop. Prunes,
    /// checks, and records in one transition; true = permitted (recorded).
    mutating func permitRebind(link: BLEIngressLinkID, now: Date, cooldown: TimeInterval) -> Bool {
        lastRebindAt = lastRebindAt.filter {
            now.timeIntervalSince($0.value) < cooldown
        }
        guard lastRebindAt[link] == nil else { return false }
        lastRebindAt[link] = now
        return true
    }

    /// At most one redundant-link retirement per peer per cooldown window,
    /// bounding how often a replayed announce could flip which duplicate
    /// link survives. True = permitted (recorded).
    mutating func permitRedundantRetirement(peerID: PeerID, now: Date, cooldown: TimeInterval) -> Bool {
        lastRedundantRetirementAt = lastRedundantRetirementAt.filter {
            now.timeIntervalSince($0.value) < cooldown
        }
        guard lastRedundantRetirementAt[peerID] == nil else { return false }
        lastRedundantRetirementAt[peerID] = now
        return true
    }
}


// MARK: - Reconnect Revalidation Policy

/// Bounds ordinary Noise revalidation to one attempt per physical-link epoch.
/// A live epoch may retry after the cooldown so a lost handshake cannot leave
/// the link permanently unauthenticated.
struct BLENoiseReconnectPolicy {
    static let minimumRetryInterval: TimeInterval = 60

    private var lastAttemptAt: [BLEIngressLinkID: Date] = [:]

    mutating func shouldRevalidate(
        on link: BLEIngressLinkID,
        hasEstablishedSession: Bool,
        isNoiseAuthenticatedLink: Bool,
        hasAuthenticatedPeerLink: Bool,
        now: Date
    ) -> Bool {
        guard hasEstablishedSession,
              !isNoiseAuthenticatedLink,
              !hasAuthenticatedPeerLink else {
            return false
        }
        if let previous = lastAttemptAt[link],
           now.timeIntervalSince(previous) < Self.minimumRetryInterval {
            return false
        }
        lastAttemptAt[link] = now
        return true
    }

    /// Counts a handshake that just completed as this link's attempt.
    mutating func holdRevalidation(on link: BLEIngressLinkID, now: Date) {
        lastAttemptAt[link] = now
    }

    /// Link identifiers can be stable across CoreBluetooth reconnects, so a
    /// disconnect explicitly starts a new epoch and permits one fresh attempt.
    mutating func endLinkEpoch(_ link: BLEIngressLinkID) {
        lastAttemptAt.removeValue(forKey: link)
    }

    mutating func removeAll() {
        lastAttemptAt.removeAll()
    }
}
