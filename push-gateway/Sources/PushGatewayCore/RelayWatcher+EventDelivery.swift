//
// RelayWatcher+EventDelivery.swift
// PushGatewayCore
//
// Inbound NIP-01 EVENT/EOSE/CLOSED frame dispatch, outbound push rate limiting,
// and bounded-retry APNs fanout for RelayWatcher.
//
// This is free and unencumbered software released into the public domain.
//

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Dispatch
import Foundation
#if os(Linux)
import NIOCore
import NIOPosix
import WebSocketKit
#endif

extension RelayWatcher {
    internal func allowOutboundPush(forPubkey pubkey: String, now: Date) -> Bool {
        let capacity = Double(maxPushesPerMinutePerPubkey)
        let refillPerSec = capacity / 60.0
        return lock.withLock {
            var bucket = outboundPushBuckets[pubkey] ?? OutboundPushBucket(tokens: capacity, lastRefill: now)
            let elapsed = max(0, now.timeIntervalSince(bucket.lastRefill))
            bucket.tokens = min(capacity, bucket.tokens + elapsed * refillPerSec)
            bucket.lastRefill = now
            guard bucket.tokens >= 1.0 else {
                outboundPushBuckets[pubkey] = bucket
                return false
            }
            bucket.tokens -= 1.0
            if outboundPushBuckets[pubkey] == nil && outboundPushBuckets.count >= Self.maxOutboundPushBuckets {
                let staleCutoff = now.addingTimeInterval(-120)
                var staleKeys: [String] = []
                for (k, v) in outboundPushBuckets where v.lastRefill <= staleCutoff {
                    staleKeys.append(k)
                }
                for k in staleKeys {
                    outboundPushBuckets.removeValue(forKey: k)
                }
                if outboundPushBuckets.count >= Self.maxOutboundPushBuckets {
                    let evictCount = max(1, outboundPushBuckets.count / 4)
                    let oldest = outboundPushBuckets
                        .sorted { $0.value.lastRefill < $1.value.lastRefill }
                        .prefix(evictCount)
                    for (k, _) in oldest {
                        outboundPushBuckets.removeValue(forKey: k)
                    }
                }
            }
            outboundPushBuckets[pubkey] = bucket
            return true
        }
    }

    /// Parses a Nostr relay `["EOSE", subID]`, `["CLOSED", subID, reason]`, `["NOTICE", msg]`,
    /// or `["EVENT", subID, eventDict]` frame and dispatches APNs wake-ups for fresh,
    /// post-EOSE kind-1059 gift wraps.
    public func handleRelayMessage(_ text: String, fromRelay relayKey: String? = nil) {
        // Enforce explicit inbound WebSocket text frame cap BEFORE JSON parsing to protect
        // against rogue/compromised relays sending multi-megabyte JSON bombs.
        guard text.utf8.count <= maxInboundFrameBytes else {
            return
        }
        guard let data = text.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
              arr.count >= 2,
              let frameType = arr[0] as? String else {
            return
        }

        if frameType == "NOTICE" {
            let msg = (arr[1] as? String) ?? ""
            Self.logWarning("NOTICE from \(Self.relayHostLabel(relayKey)): \(Self.sanitizeLogFragment(msg))")
            return
        }

        guard let subID = arr[1] as? String else {
            return
        }

        if frameType == "EOSE" {
            handleEOSE(subID: subID, relayKey: relayKey)
            return
        }

        if frameType == "CLOSED" {
            let reason = arr.count >= 3 ? ((arr[2] as? String) ?? "") : ""
            handleClosed(subID: subID, reason: reason, relayKey: relayKey)
            return
        }

        guard frameType == "EVENT",
              arr.count >= 3,
              let event = arr[2] as? [String: Any],
              let eventID = event["id"] as? String,
              let ephemeralPubkey = event["pubkey"] as? String,
              let sig = event["sig"] as? String,
              let ciphertext = event["content"] as? String,
              (event["kind"] as? Int) == 1059,
              let tags = event["tags"] as? [[String]] else {
            return
        }

        let currentNow = clock()

        // Enforce per-relay, per-chunk EOSE gating: any event arriving on a pending
        // (pre-EOSE) subscription or an unrecognized subscription is historical backlog
        // and must be dropped without dispatching APNs (and without poisoning seenEventIDs
        // for another already-live relay that may legitimately deliver a concurrent new DM).
        if let relayKey {
            let isLiveForSub = lock.withLock { () -> Bool in
                guard let state = subStateByRelay[relayKey] else { return false }
                return state.liveSubIDs.contains(subID) || state.pendingEOSEDSubIDs.contains(subID)
            }
            guard isLiveForSub else { return }
        }

        // Enforce gift-wrap `created_at` freshness: NIP-59 backdates up to 48h (54h cap)
        // and legacy `v2:` randomizes up to +15m (30m future cap with clock-skew margin).
        let createdAtInt: Int
        if let intVal = event["created_at"] as? Int {
            createdAtInt = intVal
        } else if let doubleVal = event["created_at"] as? Double,
                  let exactInt = Int(exactly: doubleVal) {
            createdAtInt = exactInt
        } else {
            return
        }
        let age = currentNow.timeIntervalSince1970 - TimeInterval(createdAtInt)
        guard age >= -Self.maxGiftWrapFutureSkewSeconds,
              age <= Self.maxGiftWrapLookbackSeconds else {
            return
        }

        // NIP-59 gift wraps target a single recipient `#p` tag; rejecting multi-recipient
        // events prevents a single forged/spam event from fanning out across all users.
        let allRecipients = Set(
            tags.compactMap { tag -> String? in
                guard tag.count >= 2, tag[0] == "p",
                      NIP98Verifier.isStrictLowercaseHex(tag[1].lowercased(), expectedLength: 64) else {
                    return nil
                }
                return tag[1].lowercased()
            }
        )
        guard allRecipients.count == 1 else { return }
        let recipientPubkeys: [String]
        if let filter = ownedPubkeysFilter {
            recipientPubkeys = filter(Array(allRecipients))
        } else {
            recipientPubkeys = Array(allRecipients)
        }
        guard !recipientPubkeys.isEmpty else { return }

        // Check registration membership BEFORE running BIP-340 verification or writing
        // to the persisted `seenEventIDs` dedup cache, so rogue relays cannot burn CPU,
        // evict legitimate dedup entries, or force disk rewrites with unregistered pubkeys.
        var deliveries: [(pubkey: String, devices: [DeviceRegistration])] = []
        var prunedPreviouslySubscribed = false
        for pubkey in recipientPubkeys {
            let devices = store.devices(forPubkeyHex: pubkey, now: currentNow)
            if devices.isEmpty {
                if lock.withLock({ lastSubscribedPubkeySet.contains(pubkey) }) {
                    prunedPreviouslySubscribed = true
                }
                continue
            }
            deliveries.append((pubkey: pubkey, devices: devices))
        }
        if prunedPreviouslySubscribed {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                self?.refreshSubscriptionsIfNeeded()
            }
        }
        guard !deliveries.isEmpty else { return }

        // Fast read-only precheck: if every registered device for this recipient has ALREADY
        // been permanently delivered OR currently has an active in-flight delivery for `eventID`,
        // skip redundant BIP-340 verification and per-event lock acquisition across sibling relays
        // while still allowing partial retries when any device failed transiently.
        let storeRef = self.store
        let areAllDevicesHandled: () -> Bool = {
            deliveries.allSatisfy { _, devices in
                devices.allSatisfy { storeRef.isDeliveredOrInFlight(eventID: eventID, deviceToken: $0.token, now: currentNow) }
            }
        }
        guard !areAllDevicesHandled() else { return }

        // Serialize verification, delivery claiming, and outbound rate-limit charging per
        // `eventID` stripe so concurrent sibling relays delivering the same gift wrap verify
        // BIP-340 at most once, never split multi-device claims, and never double-charge the
        // recipient's push quota—while forged frames never poison dedup for genuine events.
        let eventLock = eventProcessingLock(forEventID: eventID)
        eventLock.lock()
        defer { eventLock.unlock() }

        guard !areAllDevicesHandled() else { return }

        // Verify canonical NIP-01 event ID and BIP-340 Schnorr signature BEFORE accepting
        // or recording in the persisted seenEventIDs cache (stops rogue relays from
        // forging APNs spam or evicting the 8,192-entry dedup table).
        lock.withLock {
            signatureVerificationCount &+= 1
        }
        guard NIP98Verifier.verifyNostrEventSignature(
            id: eventID,
            pubkey: ephemeralPubkey,
            createdAt: createdAtInt,
            kind: 1059,
            tags: tags,
            content: ciphertext,
            sig: sig,
            requireStrictLowercaseHex: true
        ) else {
            return
        }

        // Avoid retaining up to 128 KiB of ciphertext per in-flight APNs retry when it already
        // exceeds APNSClient's 4 KiB envelope cap (APNSClient strips `gw` and sends `gw_oversized`).
        let deliveryCiphertext = ciphertext.utf8.count > APNSClient.maxAPNSBodyBytes
            ? Self.oversizedCiphertextSentinel
            : ciphertext
        for (pubkey, devices) in deliveries {
            let availableSlots: Int = lock.withLock {
                guard !isStopped else { return 0 }
                return max(0, maxQueuedDeliveryTasks - deliveryTasks.count)
            }
            guard availableSlots > 0 else { return }

            // Atomically claim unclaimed devices BEFORE charging `allowOutboundPush` so
            // already-delivered or in-flight duplicates never burn outbound push quota.
            var claimedDevices: [DeviceRegistration] = []
            claimedDevices.reserveCapacity(min(devices.count, availableSlots))
            for device in devices {
                guard claimedDevices.count < availableSlots else { break }
                if storeRef.tryBeginDelivery(eventID: eventID, deviceToken: device.token, now: currentNow) {
                    claimedDevices.append(device)
                }
            }
            guard !claimedDevices.isEmpty else {
                continue
            }

            // Per-pubkey outbound push rate limit (checked post-signature AND post-claim so
            // neither forged frames nor duplicate sibling-relay frames burn push quota).
            guard allowOutboundPush(forPubkey: pubkey, now: currentNow) else {
                for device in claimedDevices {
                    storeRef.clearInFlight(eventID: eventID, deviceToken: device.token)
                }
                continue
            }

            for device in claimedDevices {
                let initialToken = device.token
                let taskID = UUID()
                let scheduled = lock.withLock { () -> Bool in
                    guard !isStopped, deliveryTasks.count < maxQueuedDeliveryTasks else { return false }
                    let deliveryTask = Task { [weak self] in
                        defer {
                            self?.removeDeliveryTask(id: taskID)
                        }
                        guard let self else {
                            storeRef.clearInFlight(eventID: eventID, deviceToken: initialToken)
                            return
                        }
                        await self.deliverToDeviceWithBoundedRetry(
                            pubkey: pubkey,
                            initialDevice: device,
                            eventID: eventID,
                            ephemeralPubkey: ephemeralPubkey,
                            ciphertext: deliveryCiphertext
                        )
                    }
                    deliveryTasks[taskID] = deliveryTask
                    return true
                }
                if !scheduled {
                    storeRef.clearInFlight(eventID: eventID, deviceToken: initialToken)
                }
            }
        }
    }

    internal func removeDeliveryTask(id: UUID) {
        _ = lock.withLock {
            deliveryTasks.removeValue(forKey: id)
        }
    }

    internal func deliverToDeviceWithBoundedRetry(
        pubkey: String,
        initialDevice: DeviceRegistration,
        eventID: String,
        ephemeralPubkey: String,
        ciphertext: String
    ) async {
        let totalAttempts = 1 + transientRetryDelays.count
        for attempt in 0..<totalAttempts {
            let activeDevice: DeviceRegistration
            if attempt == 0 {
                guard !Task.isCancelled, !lock.withLock({ isStopped }) else {
                    store.clearInFlight(eventID: eventID, deviceToken: initialDevice.token)
                    return
                }
                activeDevice = initialDevice
            } else {
                guard !Task.isCancelled, !lock.withLock({ isStopped }) else { return }
                let retryNow = clock()
                guard let currentReg = store.devices(forPubkeyHex: pubkey, now: retryNow).first(where: {
                    $0.token.caseInsensitiveCompare(initialDevice.token) == .orderedSame
                }) else {
                    return
                }
                guard store.tryBeginDelivery(eventID: eventID, deviceToken: currentReg.token, now: retryNow) else {
                    return
                }
                activeDevice = currentReg
            }

            let shouldRetry = await performSingleDeliveryAttempt(
                pubkey: pubkey,
                device: activeDevice,
                eventID: eventID,
                ephemeralPubkey: ephemeralPubkey,
                ciphertext: ciphertext
            )
            guard shouldRetry, attempt < transientRetryDelays.count else {
                return
            }
            guard !Task.isCancelled, !lock.withLock({ isStopped }) else { return }
            let delay = transientRetryDelays[attempt]
            if delay > 0 {
                let ms = max(1, Int((delay * 1_000).rounded()))
                try? await Task.sleep(for: .milliseconds(ms))
            }
        }
    }

    internal func performSingleDeliveryAttempt(
        pubkey: String,
        device: DeviceRegistration,
        eventID: String,
        ephemeralPubkey: String,
        ciphertext: String
    ) async -> Bool {
        var claimSettled = false
        defer {
            if !claimSettled {
                store.clearInFlight(eventID: eventID, deviceToken: device.token)
            }
        }

        // Acquire a concurrency slot only around the live APNs HTTP/2 call (never across backoff sleeps).
        guard await deliveryLimiter.acquire() else {
            return false
        }
        defer {
            deliveryLimiter.release()
        }
        guard !Task.isCancelled, !lock.withLock({ isStopped }) else {
            return false
        }

        do {
            let sendTime = clock()
            let result = try await apns.sendWakeup(
                deviceToken: device.token,
                bundleID: device.bundleID,
                sandbox: device.sandbox,
                silentOnly: device.silentOnly,
                eventID: eventID,
                giftWrapPubkey: ephemeralPubkey,
                giftWrapCiphertext: ciphertext,
                now: sendTime
            )
            switch result {
            case .delivered:
                store.markDelivered(eventID: eventID, deviceToken: device.token, now: clock())
                claimSettled = true
                return false
            case .invalidToken:
                let deletedAt = clock()
                store.markDelivered(eventID: eventID, deviceToken: device.token, now: deletedAt)
                claimSettled = true
                store.unregister(pubkeyHex: pubkey, token: device.token, now: deletedAt)
                onTokenInvalidated?(pubkey, device.token, deletedAt)
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    self?.refreshSubscriptionsIfNeeded()
                }
                return false
            case .failed:
                if result.isTransientFailure {
                    store.clearInFlight(eventID: eventID, deviceToken: device.token)
                    claimSettled = true
                    return true
                } else {
                    store.markDelivered(eventID: eventID, deviceToken: device.token, now: clock())
                    claimSettled = true
                    return false
                }
            }
        } catch APNSError.invalidDeviceToken {
            store.markDelivered(eventID: eventID, deviceToken: device.token, now: clock())
            claimSettled = true
            return false
        } catch is CancellationError {
            store.clearInFlight(eventID: eventID, deviceToken: device.token)
            claimSettled = true
            return false
        } catch {
            // Transient APNs network error; clear in-flight so sibling relays or bounded
            // backoff retry can re-attempt this device without logging sensitive tokens.
            store.clearInFlight(eventID: eventID, deviceToken: device.token)
            claimSettled = true
            return true
        }
    }

    internal func applyEOSELocked(subID: String, relayKey: String) -> [String] {
        guard var state = subStateByRelay[relayKey], state.pendingSubIDs.contains(subID) else { return [] }
        state.pendingSubIDs.remove(subID)
        state.consecutiveClosedCount = 0
        state.subscriptionLimitClosedCount = 0
        state.consecutiveEOSEStalls = 0
        if let url = URL(string: relayKey) {
            reconnectAttemptByURL[url] = 0
        }
        var closeFrames: [String] = []
        if state.pendingIsFullRebuild {
            state.pendingEOSEDSubIDs.insert(subID)
            if state.pendingSubIDs.isEmpty {
                cancelEOSETimeoutLocked(forRelayKey: relayKey)
                let oldLive = state.liveSubIDs.subtracting(state.pendingEOSEDSubIDs).sorted()
                state.liveSubIDs = state.pendingEOSEDSubIDs
                state.pendingEOSEDSubIDs.removeAll()
                state.slotLiveSubID = state.slotPendingSubID
                state.slotPendingSubID.removeAll()
                state.replacesLiveSubID.removeAll()
                for oldID in oldLive {
                    state.slotBySubID.removeValue(forKey: oldID)
                }
                closeFrames = oldLive.map { makeCloseFrame(subID: $0) }
            }
        } else {
            state.liveSubIDs.insert(subID)
            if let slotID = state.slotBySubID[subID] {
                if state.slotPendingSubID[slotID] == subID {
                    state.slotPendingSubID.removeValue(forKey: slotID)
                }
                state.slotLiveSubID[slotID] = subID
            }
            if let oldLive = state.replacesLiveSubID.removeValue(forKey: subID), oldLive != subID {
                state.liveSubIDs.remove(oldLive)
                state.slotBySubID.removeValue(forKey: oldLive)
                closeFrames.append(makeCloseFrame(subID: oldLive))
            }
            if state.pendingSubIDs.isEmpty {
                cancelEOSETimeoutLocked(forRelayKey: relayKey)
            }
        }
        subStateByRelay[relayKey] = state
        return closeFrames
    }

    internal func applyClosedLocked(
        subID: String,
        reason: String,
        relayKey: String,
        hasRealTransport: Bool
    ) -> (closeFrames: [String], shouldForceReconnect: Bool)? {
        guard !isStopped, var state = subStateByRelay[relayKey] else { return nil }
        let wasLive = state.liveSubIDs.remove(subID) != nil
        let wasPending = state.pendingSubIDs.remove(subID) != nil
        let wasPendingEOSED = state.pendingEOSEDSubIDs.remove(subID) != nil
        guard wasLive || wasPending || wasPendingEOSED else { return nil }

        if let slotID = state.slotBySubID.removeValue(forKey: subID) {
            if state.slotLiveSubID[slotID] == subID {
                state.slotLiveSubID.removeValue(forKey: slotID)
            }
            if state.slotPendingSubID[slotID] == subID {
                state.slotPendingSubID.removeValue(forKey: slotID)
            }
        }
        state.replacesLiveSubID.removeValue(forKey: subID)

        var closeFrames: [String] = []
        if wasPending && state.pendingSubIDs.isEmpty {
            cancelEOSETimeoutLocked(forRelayKey: relayKey)
            if state.pendingIsFullRebuild && !state.pendingEOSEDSubIDs.isEmpty {
                let oldLive = state.liveSubIDs.subtracting(state.pendingEOSEDSubIDs).sorted()
                state.liveSubIDs = state.pendingEOSEDSubIDs
                state.pendingEOSEDSubIDs.removeAll()
                var promotedSlots: [Int: String] = [:]
                for promoted in state.liveSubIDs {
                    if let sid = state.slotBySubID[promoted] {
                        promotedSlots[sid] = promoted
                    }
                }
                state.slotLiveSubID = promotedSlots
                state.slotPendingSubID.removeAll()
                for oldID in oldLive {
                    state.slotBySubID.removeValue(forKey: oldID)
                }
                closeFrames = oldLive.map { makeCloseFrame(subID: $0) }
            }
        }

        state.consecutiveClosedCount += 1
        var shouldForceReconnect = false
        if Self.isSubscriptionLimitClosedReason(reason) {
            // Relay hit a subscription/rate limit: stop make-before-break doubling,
            // coalesce chunks adaptively for this relay, and back off recovery
            // instead of force-reconnecting in a tight thrash loop with identical chunks.
            state.preferCloseBeforeOpen = true
            // A relay sends one CLOSED per rejected chunk. Until the scheduled
            // recovery runs, they all describe the same attempt: count it once.
            if closedRecoveryWorkItemsByRelay[relayKey] == nil {
                state.subscriptionLimitClosedCount += 1
                let currentEffective = max(maxPubkeysPerSubscription, state.adaptiveChunkSize ?? maxPubkeysPerSubscription)
                let cap = max(Self.maxAdaptivePubkeysPerSubscription, maxPubkeysPerSubscription)
                state.adaptiveChunkSize = min(cap, currentEffective * 2)
            }
            if state.liveSubIDs.isEmpty && state.subscriptionLimitClosedCount >= 5 && hasRealTransport {
                shouldForceReconnect = true
            } else {
                scheduleClosedRecoveryLocked(
                    forRelayKey: relayKey,
                    backoffExponent: state.subscriptionLimitClosedCount - 1
                )
            }
        } else {
            if Self.isFilterClosedReason(reason), state.adaptiveChunkSize != nil {
                // The grown chunks may be too large for this relay.
                state.adaptiveChunkSize = nil
                state.hasOutdatedChunkLayout = true
            }
            if state.consecutiveClosedCount >= 3 && hasRealTransport {
                shouldForceReconnect = true
            } else {
                scheduleClosedRecoveryLocked(forRelayKey: relayKey)
            }
        }
        subStateByRelay[relayKey] = state
        return (closeFrames, shouldForceReconnect)
    }

    internal func applyEOSETimeoutLocked(
        relayKey: String,
        generation: UInt64,
        hasRealTransport: Bool
    ) -> (closeFrames: [String], stalledCount: Int, shouldForceReconnect: Bool)? {
        guard !isStopped,
              var state = subStateByRelay[relayKey],
              state.pendingGeneration == generation,
              !state.pendingSubIDs.isEmpty else {
            return nil
        }
        eoseTimersByRelay.removeValue(forKey: relayKey)
        let stalled = state.pendingSubIDs.sorted()
        let stalledCount = stalled.count
        state.pendingSubIDs.removeAll()
        state.consecutiveEOSEStalls += 1

        for stalledID in stalled {
            if let slotID = state.slotBySubID.removeValue(forKey: stalledID),
               state.slotPendingSubID[slotID] == stalledID {
                state.slotPendingSubID.removeValue(forKey: slotID)
            }
            state.replacesLiveSubID.removeValue(forKey: stalledID)
        }

        var closeFrames = stalled.map { makeCloseFrame(subID: $0) }
        if state.pendingIsFullRebuild && !state.pendingEOSEDSubIDs.isEmpty {
            let oldLive = state.liveSubIDs.subtracting(state.pendingEOSEDSubIDs).sorted()
            state.liveSubIDs = state.pendingEOSEDSubIDs
            state.pendingEOSEDSubIDs.removeAll()
            var promotedSlots: [Int: String] = [:]
            for promoted in state.liveSubIDs {
                if let sid = state.slotBySubID[promoted] {
                    promotedSlots[sid] = promoted
                }
            }
            state.slotLiveSubID = promotedSlots
            state.slotPendingSubID.removeAll()
            for oldID in oldLive {
                state.slotBySubID.removeValue(forKey: oldID)
            }
            closeFrames.append(contentsOf: oldLive.map { makeCloseFrame(subID: $0) })
        }

        var shouldForceReconnect = false
        if hasRealTransport && (state.liveSubIDs.isEmpty || state.consecutiveEOSEStalls >= 2) {
            shouldForceReconnect = true
        } else {
            scheduleClosedRecoveryLocked(forRelayKey: relayKey)
        }
        subStateByRelay[relayKey] = state
        return (closeFrames, stalledCount, shouldForceReconnect)
    }

    internal func handleEOSE(subID: String, relayKey: String?) {
        guard let relayKey else { return }
        subscriptionQueue.sync {
            #if os(Linux)
            var closeFramesAndSocket: (WebSocket, [String])?
            var closeFramesAndSim: (@Sendable (String) -> Void, [String])?
            lock.withLock {
                let closeFrames = applyEOSELocked(subID: subID, relayKey: relayKey)
                if !closeFrames.isEmpty {
                    if let url = URL(string: relayKey), let ws = socketsByURL[url] {
                        closeFramesAndSocket = (ws, closeFrames)
                    }
                    if let sim = simulatedSendersByRelay[relayKey] {
                        closeFramesAndSim = (sim, closeFrames)
                    }
                }
            }
            if let (ws, frames) = closeFramesAndSocket {
                Self.sendOrdered(frames, on: ws)
            }
            if let (sim, frames) = closeFramesAndSim {
                for frame in frames { sim(frame) }
            }
            #else
            var closeFramesAndSender: (SerialWebSocketTaskSender, [String])?
            var closeFramesAndSim: (@Sendable (String) -> Void, [String])?
            lock.withLock {
                let closeFrames = applyEOSELocked(subID: subID, relayKey: relayKey)
                if !closeFrames.isEmpty {
                    if let url = URL(string: relayKey), let sender = sendersByURL[url] {
                        closeFramesAndSender = (sender, closeFrames)
                    }
                    if let sim = simulatedSendersByRelay[relayKey] {
                        closeFramesAndSim = (sim, closeFrames)
                    }
                }
            }
            if let (sender, frames) = closeFramesAndSender {
                sender.enqueue(frames)
            }
            if let (sim, frames) = closeFramesAndSim {
                for frame in frames { sim(frame) }
            }
            #endif
        }
    }

    internal func handleClosed(subID: String, reason: String, relayKey: String?) {
        Self.logWarning("CLOSED sub=\(Self.sanitizeLogFragment(subID)) from \(Self.relayHostLabel(relayKey)): \(Self.sanitizeLogFragment(reason))")
        guard let relayKey else { return }

        var shouldForceReconnect = false
        subscriptionQueue.sync {
            #if os(Linux)
            var closeFramesAndSocket: (WebSocket, [String])?
            var closeFramesAndSim: (@Sendable (String) -> Void, [String])?
            lock.withLock {
                let hasReal = URL(string: relayKey).flatMap { socketsByURL[$0] } != nil
                guard let outcome = applyClosedLocked(subID: subID, reason: reason, relayKey: relayKey, hasRealTransport: hasReal) else {
                    return
                }
                shouldForceReconnect = outcome.shouldForceReconnect
                if !outcome.closeFrames.isEmpty {
                    if let url = URL(string: relayKey), let ws = socketsByURL[url] {
                        closeFramesAndSocket = (ws, outcome.closeFrames)
                    }
                    if let sim = simulatedSendersByRelay[relayKey] {
                        closeFramesAndSim = (sim, outcome.closeFrames)
                    }
                }
            }
            if let (ws, frames) = closeFramesAndSocket {
                Self.sendOrdered(frames, on: ws)
            }
            if let (sim, frames) = closeFramesAndSim {
                for frame in frames { sim(frame) }
            }
            #else
            var closeFramesAndSender: (SerialWebSocketTaskSender, [String])?
            var closeFramesAndSim: (@Sendable (String) -> Void, [String])?
            lock.withLock {
                let hasReal = URL(string: relayKey).flatMap { tasksByURL[$0] } != nil
                guard let outcome = applyClosedLocked(subID: subID, reason: reason, relayKey: relayKey, hasRealTransport: hasReal) else {
                    return
                }
                shouldForceReconnect = outcome.shouldForceReconnect
                if !outcome.closeFrames.isEmpty {
                    if let url = URL(string: relayKey), let sender = sendersByURL[url] {
                        closeFramesAndSender = (sender, outcome.closeFrames)
                    }
                    if let sim = simulatedSendersByRelay[relayKey] {
                        closeFramesAndSim = (sim, outcome.closeFrames)
                    }
                }
            }
            if let (sender, frames) = closeFramesAndSender {
                sender.enqueue(frames)
            }
            if let (sim, frames) = closeFramesAndSim {
                for frame in frames { sim(frame) }
            }
            #endif
        }

        if shouldForceReconnect {
            forceReconnectRelay(relayKey: relayKey)
        }
    }

    /// Runs on `subscriptionQueue` when pending subscription chunks fail to reach `EOSE` within `eoseTimeoutSeconds`.
    internal func handleEOSETimeout(relayKey: String, generation: UInt64) {
        var shouldForceReconnect = false
        var stalledCount = 0
        #if os(Linux)
        var closeFramesAndSocket: (WebSocket, [String])?
        var closeFramesAndSim: (@Sendable (String) -> Void, [String])?
        lock.withLock {
            let hasReal = URL(string: relayKey).flatMap { socketsByURL[$0] } != nil
            guard let outcome = applyEOSETimeoutLocked(relayKey: relayKey, generation: generation, hasRealTransport: hasReal) else {
                return
            }
            stalledCount = outcome.stalledCount
            shouldForceReconnect = outcome.shouldForceReconnect
            if !outcome.closeFrames.isEmpty {
                if let url = URL(string: relayKey), let ws = socketsByURL[url] {
                    closeFramesAndSocket = (ws, outcome.closeFrames)
                }
                if let sim = simulatedSendersByRelay[relayKey] {
                    closeFramesAndSim = (sim, outcome.closeFrames)
                }
            }
        }
        if stalledCount > 0 {
            Self.logWarning("EOSE stall timeout on \(Self.relayHostLabel(relayKey)) (stalled_chunks=\(stalledCount))")
        }
        if let (ws, frames) = closeFramesAndSocket {
            Self.sendOrdered(frames, on: ws)
        }
        if let (sim, frames) = closeFramesAndSim {
            for frame in frames { sim(frame) }
        }
        #else
        var closeFramesAndSender: (SerialWebSocketTaskSender, [String])?
        var closeFramesAndSim: (@Sendable (String) -> Void, [String])?
        lock.withLock {
            let hasReal = URL(string: relayKey).flatMap { tasksByURL[$0] } != nil
            guard let outcome = applyEOSETimeoutLocked(relayKey: relayKey, generation: generation, hasRealTransport: hasReal) else {
                return
            }
            stalledCount = outcome.stalledCount
            shouldForceReconnect = outcome.shouldForceReconnect
            if !outcome.closeFrames.isEmpty {
                if let url = URL(string: relayKey), let sender = sendersByURL[url] {
                    closeFramesAndSender = (sender, outcome.closeFrames)
                }
                if let sim = simulatedSendersByRelay[relayKey] {
                    closeFramesAndSim = (sim, outcome.closeFrames)
                }
            }
        }
        if stalledCount > 0 {
            Self.logWarning("EOSE stall timeout on \(Self.relayHostLabel(relayKey)) (stalled_chunks=\(stalledCount))")
        }
        if let (sender, frames) = closeFramesAndSender {
            sender.enqueue(frames)
        }
        if let (sim, frames) = closeFramesAndSim {
            for frame in frames { sim(frame) }
        }
        #endif

        if shouldForceReconnect {
            forceReconnectRelay(relayKey: relayKey)
        }
    }

    internal static func relayHostLabel(_ relayKey: String?) -> String {
        guard let relayKey, !relayKey.isEmpty else { return "unknown" }
        return URL(string: relayKey)?.host ?? "relay"
    }

    internal static func sanitizeLogFragment(_ raw: String) -> String {
        let cleaned = raw.unicodeScalars.prefix(160).map { scalar -> Character in
            if scalar.value >= 0x20 && scalar.value < 0x7F {
                return Character(scalar)
            }
            return " "
        }
        return String(cleaned).trimmingCharacters(in: .whitespaces)
    }

    internal static func scrubbedErrorSummary(_ error: Error) -> String {
        let nsErr = error as NSError
        return "\(nsErr.domain)(\(nsErr.code))"
    }

    internal static func logWarning(_ message: String) {
        PushGatewayIO.writeStderr("RelayWatcher warning: \(message)")
    }
}
