//
// NostrRelayManager+GiftWrapSendPools.swift
// bitchat
//
// Keeps outgoing gift wraps off the relay connections that read an inbox.
//
// This is free and unencumbered software released into the public domain.
//

import BitLogger
import Foundation
import Tor

/// A gift wrap (kind 1059) is signed by a one-time key, so the event does not
/// name its sender. The connection it travels on can: a relay that sees a wrap
/// arrive on the connection that asked for one key's own wraps (`#p`) knows
/// who sent it. Wraps are therefore published in a context of their own, one
/// per inbox context. That context opens a separate socket, and with Tor on a
/// separate circuit, and it never carries a subscription.
///
/// The tokens cannot collide with the wrap context of a place: a geohash has
/// no `-` and none of the letters `a`, `i`, `l` and `o`.
extension TorURLSession.IsolationContext {
    private static let giftWrapSendPrefix = "wraps-"

    /// Where copies for the relays on a contact's own list are published. Next
    /// to the wraps for our default relays, one live listed relay would stop
    /// the backoff recovery and the Tor circuit change of the default relays.
    static let contactListedGiftWrapSend = TorURLSession.IsolationContext.nostrGeo(giftWrapSendPrefix + "listed")

    /// Whether this context only publishes gift wraps.
    var isGiftWrapSend: Bool {
        if case .nostrGeo(let token) = self {
            return token.hasPrefix(Self.giftWrapSendPrefix)
        }
        return false
    }

    /// Where a gift wrap bound for this context is published.
    var giftWrapSend: TorURLSession.IsolationContext {
        giftWrapContext(marker: "")
    }

    /// Where a wrap addressed to the sender's own key is published (the copy
    /// for a linked device). Next to wraps for other people it would name the
    /// sender: the relay would see each of them followed by a wrap to one key.
    var ownKeyGiftWrapSend: TorURLSession.IsolationContext {
        giftWrapContext(marker: "own-")
    }

    /// Whether a send in this context is one of the account's private
    /// messages: the inbox context itself or one of its wrap contexts.
    var carriesAccountDMs: Bool {
        self == .nostrDM
            || self == TorURLSession.IsolationContext.nostrDM.giftWrapSend
            || self == TorURLSession.IsolationContext.nostrDM.ownKeyGiftWrapSend
    }

    private func giftWrapContext(marker: String) -> TorURLSession.IsolationContext {
        switch self {
        case .nostrDM:
            return .nostrGeo(Self.giftWrapSendPrefix + marker + "account")
        case .nostrGeo(let token) where !isGiftWrapSend:
            return .nostrGeo(Self.giftWrapSendPrefix + marker + token)
        default:
            return self
        }
    }
}

extension NostrRelayManager {
    /// Closes a wrap pool once it has sent nothing for one idle period. No
    /// subscription holds such a pool open, so no unsubscribe would close it.
    ///
    /// The first check after the pool opens never closes it. A pool opens
    /// because a wrap wants it, and a wrap that gave up waiting for a slow
    /// relay is sent again later: that retry must find the pool open, or it
    /// would wait for a new connection each time and never go out.
    func closeGiftWrapSendPoolWhenQuiet(
        _ poolKey: RelayPoolKey,
        connection: NostrRelayConnectionProtocol,
        justOpened: Bool = true
    ) {
        guard poolKey.context.isGiftWrapSend else { return }
        let generation = connectionGeneration
        let sentBefore = relayIndexByKey[poolKey].map { relayStates[$0].messagesSent } ?? 0
        dependencies.scheduleAfter(TransportConfig.nostrIdleRelayTeardownSeconds) { [weak self, weak connection] in
            Task { @MainActor [weak self, weak connection] in
                guard let self,
                      let connection,
                      self.connectionGeneration == generation,
                      self.connections[poolKey] === connection,
                      let index = self.relayIndexByKey[poolKey] else {
                    return
                }
                guard !justOpened,
                      self.relayStates[index].messagesSent == sentBefore,
                      self.isRelayPoolIdle(poolKey) else {
                    self.closeGiftWrapSendPoolWhenQuiet(poolKey, connection: connection, justOpened: false)
                    return
                }
                SecureLogger.debug("🧹 Closing quiet gift-wrap pool: \(poolKey.pipelineKey)", category: .nostr)
                self.dropOnDemandPools([poolKey])
            }
        }
    }

    /// Forgets pools for wraps and list lookups that have no connection and
    /// nothing to do. A reconnect of all pools would open them again together
    /// with the inbox: the relay could link the two by time, for a pool that
    /// nobody needs. Listed relays would also add up, because each contact
    /// brings their own.
    func forgetUnusedOnDemandPools(where isCandidate: (RelayPoolKey) -> Bool = { _ in true }) {
        // An expired wrap still counts as waiting in `isRelayPoolIdle`.
        removeExpiredPendingSends()
        dropOnDemandPools(Set(relayIndexByKey.keys.filter {
            ($0.context.isGiftWrapSend || $0.context == .dmRelayListLookup)
                && isCandidate($0)
                && connections[$0] == nil
                && isRelayPoolIdle($0)
                && !isRunningLookup(on: $0)
        }))
    }

    /// Whether a lookup asks this relay again after a reconnect.
    /// `isRelayPoolIdle` does not count a request while its relay is down.
    private func isRunningLookup(on poolKey: RelayPoolKey) -> Bool {
        subscriptionRequestState.values.contains {
            $0.isolationContext == poolKey.context && $0.relayURLs.contains(poolKey.url)
        }
    }

    private func dropOnDemandPools(_ poolKeys: Set<RelayPoolKey>) {
        guard !poolKeys.isEmpty else { return }
        dropRelayPools(poolKeys)
        for context in Set(poolKeys.map(\.context))
        where !relayStates.contains(where: { $0.isolationContext == context }) {
            dependencies.evictSessionForContext?(context)
        }
    }

    /// Ends a list lookup. Its connections close soon, unless another lookup
    /// uses them, also those that were still reconnecting.
    func endLookup(id: String) {
        unsubscribe(id: id)
        forgetUnusedOnDemandPools { $0.context == .dmRelayListLookup }
        for poolKey in relayIndexByKey.keys where poolKey.context == .dmRelayListLookup {
            scheduleIdleTeardownIfUnused(for: poolKey)
        }
    }

    /// Sends the wraps that waited for this pool to open, one per
    /// `nostrReadAckInterval`. Acks are spaced before they get here, but they
    /// collect while the pool opens, and a relay can refuse a burst.
    func sendWaitingGiftWraps(to poolKey: RelayPoolKey) {
        guard let connection = connectedConnection(for: poolKey) else { return }
        if flushConfirmedSendsAwaitingConnect(for: poolKey, limit: 1) == 0 {
            guard hasPendingMessages(for: poolKey) else { return }
            flushMessageQueue(for: poolKey, limit: 1)
        }
        dependencies.scheduleAfter(TransportConfig.nostrReadAckInterval) { [weak self, weak connection] in
            Task { @MainActor [weak self, weak connection] in
                guard let self, let connection, self.connections[poolKey] === connection else { return }
                self.sendWaitingGiftWraps(to: poolKey)
            }
        }
    }

    /// Sends a wrap that one relay accepted to the relays that it did not
    /// reach yet. Its sender is done with it, so nobody sends it again, and
    /// its recipient may read only one of these relays.
    func sendAcceptedGiftWrap(_ wrap: NostrEvent, to poolKeys: Set<RelayPoolKey>) {
        let reachable = poolKeys.filter { relayIndexByKey[$0] != nil && !isPermanentlyFailed($0) }
        guard let context = reachable.first?.context else { return }
        sendCopy(of: wrap, to: reachable.map(\.url), in: context)
    }

    /// The send queue drops its oldest event when it is full. A wrap that a
    /// relay already has waits there only while half of the queue is free, so
    /// that it does not push out an event that no relay has.
    private func sendCopy(of wrap: NostrEvent, to relayURLs: [String], in context: TorURLSession.IsolationContext) {
        removeExpiredPendingSends()
        sendEvent(
            wrap,
            to: relayURLs,
            isolationContext: context,
            queueIfDisconnected: messageQueue.count < TransportConfig.nostrPendingSendQueueCap / 2
        )
    }

    /// Whether a wrap still waits for the first relay that accepts it. A
    /// disconnect now would fail it.
    var hasUnconfirmedGiftWraps: Bool {
        confirmedSends.values.contains { $0.event.kind == NostrProtocol.EventKind.giftWrap.rawValue }
    }

    /// Wrap pools open on demand, so a send can find all of them backed off
    /// after an outage while the inbox pools are connected. Retry them now
    /// instead of waiting out the backoff, at most once per
    /// `sendTriggeredRecoveryCooldownSeconds`, as a DM send does for the inbox
    /// pools. Relays from a contact's list keep their backoff: a dead one must
    /// not use up the retry of the default relays.
    func recoverGiftWrapSendPoolsIfBackedOff(in context: TorURLSession.IsolationContext) {
        guard context.isGiftWrapSend,
              context != .contactListedGiftWrapSend,
              isInboxConnected(forSendsIn: context),
              !connections.keys.contains(where: { $0.context == context }),
              relayStates.contains(where: {
                  $0.isolationContext == context && ($0.reconnectAttempts > 0 || $0.lastError != nil)
              }) else {
            return
        }
        let now = dependencies.now()
        if let last = lastSendTriggeredRecovery[context],
           now.timeIntervalSince(last) < Self.sendTriggeredRecoveryCooldownSeconds {
            return
        }
        lastSendTriggeredRecovery[context] = now
        recoverFailedRelays(in: context)
    }

    /// Whether a connected inbox shows that relays can be reached, so a pool
    /// for sends in `context` may open while a message waits for it. The
    /// account's inbox counts for every pool. The inbox of a place also counts
    /// for the wraps of that place: it can stay connected while the account's
    /// relays are down.
    func isInboxConnected(forSendsIn context: TorURLSession.IsolationContext) -> Bool {
        if isDMRelayConnected { return true }
        guard context.isGiftWrapSend, !context.carriesAccountDMs else { return false }
        return relayStates.contains {
            $0.isConnected
                && ($0.isolationContext.giftWrapSend == context || $0.isolationContext.ownKeyGiftWrapSend == context)
        }
    }

    static let maxContactListedRelays = 4

    /// Publishes a wrap that the default relays already have to relays that
    /// its recipient named, up to `maxContactListedRelays`.
    func sendGiftWrap(_ wrap: NostrEvent, toContactListedRelays relayURLs: [String]) {
        let targets = allowedRelayList(from: relayURLs).filter {
            let poolKey = RelayPoolKey(url: $0, context: .contactListedGiftWrapSend)
            return !defaultRelaySet.contains($0) && mayConnect(to: poolKey) && !isPermanentlyFailed(poolKey)
        }
        guard !targets.isEmpty else { return }
        sendCopy(of: wrap, to: Array(targets.prefix(Self.maxContactListedRelays)), in: .contactListedGiftWrapSend)
    }

    /// A contact chooses the relays on their list, so a listed relay can be
    /// their own server. Without Tor it would see our IP address: then only
    /// relays from the public directory are used. Checked at each connect,
    /// because the user can turn Tor off while a copy waits.
    func mayConnect(to poolKey: RelayPoolKey) -> Bool {
        poolKey.context != .contactListedGiftWrapSend
            || shouldUseTor
            || dependencies.isInRelayDirectory(poolKey.url)
    }
}
