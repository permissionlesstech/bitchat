//
// PushGatewayRouter+RateLimiting.swift
// PushGatewayCore
//
// Per-IP / global token buckets, sliding-window rate limits, NIP-98 replay
// cache, proof-of-work verification, and cached health counts.
//
// This is free and unencumbered software released into the public domain.
//

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

extension PushGatewayRouter {
    private static func normalizeClientIP(_ raw: String?) -> String {
        guard let raw else { return "unknown" }
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return "unknown" }
        if trimmed.hasPrefix("::ffff:") {
            trimmed = String(trimmed.dropFirst("::ffff:".count))
        }
        return trimmed
    }

    /// The name the rate limiters count a client under. An IPv6 client is counted by its
    /// /64: one subscriber usually holds a whole /64 and could otherwise use a new address
    /// for every request. An IPv4 address is counted as itself, also when it arrives in an
    /// IPv4-mapped IPv6 form.
    internal static func rateLimitKey(forClientIP clientIP: String) -> String {
        guard clientIP.contains(":") else { return clientIP }
        var address = in6_addr()
        guard inet_pton(AF_INET6, clientIP, &address) == 1 else { return clientIP }
        let bytes = withUnsafeBytes(of: address) { Array($0) }
        if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xff, bytes[11] == 0xff {
            return bytes[12...].map { String($0) }.joined(separator: ".")
        }
        return bytes[0..<8].map { String(format: "%02x", $0) }.joined() + "/64"
    }

    /// Refills `bucket` for the time since its last use and takes one token if it holds one.
    private static func takeToken(
        from bucket: inout TokenBucket?,
        capacity: Double,
        windowSeconds: Double = 60.0,
        now: Date
    ) -> Bool {
        var refilled = bucket ?? TokenBucket(tokens: capacity, lastRefill: now)
        let elapsed = max(0, now.timeIntervalSince(refilled.lastRefill))
        refilled.tokens = min(capacity, refilled.tokens + elapsed * (capacity / windowSeconds))
        refilled.lastRefill = now
        defer { bucket = refilled }
        guard refilled.tokens >= 1.0 else { return false }
        refilled.tokens -= 1.0
        return true
    }

    public func resolvedClientIP(for request: HTTPRequest) -> String {
        resolvedClientIP(headers: request.headers, remoteAddress: request.remoteAddress)
    }

    internal func resolvedClientIP(headers: [String: String], remoteAddress: String?) -> String {
        if trustFlyClientIP,
           let flyIP = headers["fly-client-ip"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !flyIP.isEmpty {
            return Self.normalizeClientIP(flyIP)
        }
        return Self.normalizeClientIP(remoteAddress)
    }

    /// `globalCapacity: nil` charges the client's own bucket only.
    private func consumeTokenBucket(
        clientIP: String,
        perIPCapacity: Double,
        globalCapacity: Double?,
        windowSeconds: Double = 60.0,
        ipBuckets: inout [String: TokenBucket],
        globalBucketStorage: inout TokenBucket?,
        now: Date
    ) -> Bool {
        let clientIP = Self.rateLimitKey(forClientIP: clientIP)
        let perIPRefillPerSec = perIPCapacity / windowSeconds

        var ipBucket = ipBuckets[clientIP] ?? TokenBucket(tokens: perIPCapacity, lastRefill: now)
        let ipElapsed = max(0, now.timeIntervalSince(ipBucket.lastRefill))
        ipBucket.tokens = min(perIPCapacity, ipBucket.tokens + ipElapsed * perIPRefillPerSec)
        ipBucket.lastRefill = now

        // Check per-IP bucket BEFORE global so one abusive IP cannot drain the global bucket.
        guard ipBucket.tokens >= 1.0 else {
            ipBuckets[clientIP] = ipBucket
            return false
        }

        if let globalCapacity {
            guard Self.takeToken(
                from: &globalBucketStorage,
                capacity: globalCapacity,
                windowSeconds: windowSeconds,
                now: now
            ) else {
                return false
            }
        }

        ipBucket.tokens -= 1.0

        if ipBuckets[clientIP] == nil && ipBuckets.count >= Self.maxPreAuthIPBuckets {
            let staleCutoff = now.addingTimeInterval(-120)
            var staleKeys: [String] = []
            for (k, v) in ipBuckets where v.lastRefill <= staleCutoff {
                staleKeys.append(k)
            }
            for k in staleKeys {
                ipBuckets.removeValue(forKey: k)
            }
            if ipBuckets.count >= Self.maxPreAuthIPBuckets {
                let evictCount = max(1, ipBuckets.count / 4)
                let oldest = ipBuckets
                    .sorted { $0.value.lastRefill < $1.value.lastRefill }
                    .prefix(evictCount)
                for (key, _) in oldest {
                    ipBuckets.removeValue(forKey: key)
                }
            }
        }
        ipBuckets[clientIP] = ipBucket
        return true
    }

    /// Enforces the per-IP token bucket BEFORE any NIP-98 Base64/JSON/SHA-256/Schnorr
    /// verification, so one client can force only a bounded amount of that work. Nothing
    /// shared is charged here: a request that has not proved a key must not be able to
    /// use up what signed requests need.
    internal func allowPreAuthRequest(_ request: HTTPRequest, now: Date) -> Bool {
        let clientIP = resolvedClientIP(for: request)
        return guardLock.withLock {
            var noSharedBucket: TokenBucket?
            return consumeTokenBucket(
                clientIP: clientIP,
                perIPCapacity: preAuthPerIPCapacity,
                globalCapacity: nil,
                ipBuckets: &preAuthIPBuckets,
                globalBucketStorage: &noSharedBucket,
                now: now
            )
        }
    }

    /// Decides in one step if a request with a valid signature may go on. Returns the
    /// answer for a request that may not.
    ///
    /// All signed `/v1/*` requests share `signedGlobalBucket`. It bounds store writes,
    /// fan-out to the other machines and test pushes. A replay and a key over its own
    /// limit do not use it up. The key and the event ID take a place in their tables only
    /// after all limits passed. Otherwise refused requests could fill the table of keys,
    /// or grow the replay cache without limit.
    ///
    /// `removesHeldRegistration` is the one way past the limits. It runs at most once, with
    /// the lock held and after the replay check. It must remove the registration the
    /// request names and return true only if there was one. Because the removal itself
    /// decides, one request passes for each registration: any other request for the same
    /// pair finds nothing to remove and is charged before it does anything. The store
    /// takes its own lock inside this one. Nothing takes them in the other order.
    internal func refusalOfSignedRequest(
        eventID: String,
        keyLimit: (bucketKey: String, perMinute: Int),
        now: Date,
        unmatchedQuotaClientIP: String? = nil,
        unmeteredIf removesHeldRegistration: () -> Bool = { false }
    ) -> HTTPResponse? {
        guardLock.withLock {
            guard !hasSeenNIP98EventLocked(eventID, now: now) else {
                return HTTPResponse(statusCode: 401, json: ["error": "Replayed NIP-98 authorization event."])
            }
            if !removesHeldRegistration() {
                guard isWithinRateLimitLocked(bucketKey: keyLimit.bucketKey, limitPerMinute: keyLimit.perMinute, now: now) else {
                    return HTTPResponse(statusCode: 429, json: ["error": "Rate limit exceeded."])
                }
                if let unmatchedQuotaClientIP {
                    // Enforce the stricter hourly admission cap on unmatched unregisters
                    // BEFORE charging `signedGlobalBucket` so throwaway-pubkey floods
                    // cannot starve `/v1/register` or storm cluster replication.
                    guard consumeTokenBucket(
                        clientIP: unmatchedQuotaClientIP,
                        perIPCapacity: newPubkeyPerIPPerHourCapacity,
                        globalCapacity: newPubkeyGlobalPerHourCapacity,
                        windowSeconds: 3600.0,
                        ipBuckets: &unmatchedUnregisterIPBuckets,
                        globalBucketStorage: &unmatchedUnregisterGlobalBucket,
                        now: now
                    ) else {
                        return HTTPResponse(statusCode: 429, json: ["error": "Rate limit exceeded."])
                    }
                }
                guard Self.takeToken(from: &signedGlobalBucket, capacity: signedGlobalCapacity, now: now),
                      allowRateLimitedLocked(bucketKey: keyLimit.bucketKey, limitPerMinute: keyLimit.perMinute, now: now) else {
                    return HTTPResponse(statusCode: 429, json: ["error": "Rate limit exceeded."])
                }
            }
            recordNIP98EventLocked(eventID, now: now)
            return nil
        }
    }

    /// Enforces stricter per-IP and global hourly admission quotas exclusively
    /// on brand-new pubkey registrations so Sybil attacks cannot exhaust
    /// `maxPubkeys` in minutes while existing users refresh uninterrupted.
    internal func allowNewPubkeyRegistration(_ request: HTTPRequest, now: Date) -> Bool {
        let clientIP = resolvedClientIP(for: request)
        return guardLock.withLock {
            consumeTokenBucket(
                clientIP: clientIP,
                perIPCapacity: newPubkeyPerIPPerHourCapacity,
                globalCapacity: newPubkeyGlobalPerHourCapacity,
                windowSeconds: 3600.0,
                ipBuckets: &newPubkeyIPBuckets,
                globalBucketStorage: &newPubkeyGlobalBucket,
                now: now
            )
        }
    }

    /// Counts leading zero bits in a lowercase 64-hex NIP-01 event ID (NIP-13 PoW).
    public static func leadingZeroBits(hex: String) -> Int {
        var bits = 0
        for byte in hex.utf8 {
            let nibble: UInt8
            switch byte {
            case 0x30...0x39: nibble = byte - 0x30
            case 0x61...0x66: nibble = byte - 0x61 + 10
            case 0x41...0x46: nibble = byte - 0x41 + 10
            default: return bits
            }
            if nibble == 0 {
                bits += 4
            } else {
                bits += Int(nibble.leadingZeroBitCount - 4)
                return bits
            }
        }
        return bits
    }

    /// Enforces dedicated pre-auth per-IP and global rate limits on `GET /health` without
    /// draining the `/v1/*` token buckets. Exempts internal non-proxied Fly.io health probes
    /// (`trustFlyClientIP && Fly-Client-IP == nil`) so public `/health` floods cannot trip
    /// Fly liveness checks.
    internal func allowHealthRequest(_ request: HTTPRequest, now: Date) -> Bool {
        if trustFlyClientIP && request.header("fly-client-ip") == nil {
            return true
        }
        let clientIP = resolvedClientIP(for: request)
        return guardLock.withLock {
            consumeTokenBucket(
                clientIP: clientIP,
                perIPCapacity: healthPerIPCapacity,
                globalCapacity: healthGlobalCapacity,
                ipBuckets: &healthIPBuckets,
                globalBucketStorage: &healthGlobalBucket,
                now: now
            )
        }
    }

    internal func resolveHealthPubkeyCounts(now: Date) -> (registered: Int, owned: Int) {
        let registered = store.pubkeyCount
        let storeGen = store.pubkeyGeneration
        if let cached = guardLock.withLock({ cachedHealthCounts }),
           cached.storeGen == storeGen,
           cached.registered == registered,
           abs(now.timeIntervalSince(cached.cachedAt)) < Self.healthCacheTTLSeconds {
            return (cached.registered, cached.owned)
        }

        let counts: (registered: Int, owned: Int)
        if let pubkeyCountsProvider {
            counts = pubkeyCountsProvider()
        } else if let ownedPubkeyCountProvider {
            counts = (registered, ownedPubkeyCountProvider())
        } else {
            counts = (registered, registered)
        }

        let latestGen = store.pubkeyGeneration
        guardLock.withLock {
            cachedHealthCounts = (
                storeGen: latestGen,
                cachedAt: now,
                registered: counts.registered,
                owned: counts.owned
            )
        }
        return counts
    }

    private func pruneExpiredNIP98Locked(cutoff: Date, now: Date) {
        lastNIP98PruneAt = now
        var expired: [String] = []
        for (id, ts) in seenNIP98EventIDs where ts < cutoff {
            expired.append(id)
        }
        for id in expired {
            seenNIP98EventIDs.removeValue(forKey: id)
        }
    }

    private func hasSeenNIP98EventLocked(_ eventID: String, now: Date) -> Bool {
        guard let seenAt = seenNIP98EventIDs[eventID] else { return false }
        return seenAt >= now.addingTimeInterval(-Self.nip98ReplayTTLSeconds)
    }

    /// An ID stays for as long as its event can pass the time check. None leaves earlier
    /// to make room, however many arrive: the request it stands for could then be sent a
    /// second time. What is let in bounds the cache instead. A metered request takes a
    /// shared token first. The removal of a held registration takes none, and it uses up
    /// a registration that was charged when it was made.
    private func recordNIP98EventLocked(_ eventID: String, now: Date) {
        if seenNIP98EventIDs.count > Self.nip98PruneThreshold {
            let pruneDue = lastNIP98PruneAt.map { abs(now.timeIntervalSince($0)) >= Self.nip98PruneMinIntervalSeconds } ?? true
            if pruneDue {
                pruneExpiredNIP98Locked(cutoff: now.addingTimeInterval(-Self.nip98ReplayTTLSeconds), now: now)
            }
        }
        seenNIP98EventIDs[eventID] = now
    }

    /// Reads the key's own limit without charging it.
    private func isWithinRateLimitLocked(bucketKey: String, limitPerMinute: Int, now: Date) -> Bool {
        let cutoff = now.addingTimeInterval(-60)
        let recentCount = rateBuckets[bucketKey]?.timestamps.filter { $0 > cutoff }.count ?? 0
        return recentCount < limitPerMinute
    }

    /// Call it only with `guardLock` held.
    internal func allowRateLimitedLocked(bucketKey: String, limitPerMinute: Int, now: Date) -> Bool {
        let cutoff = now.addingTimeInterval(-60)
        let existing = rateBuckets[bucketKey]
        var timestamps = (existing?.timestamps ?? []).filter { $0 > cutoff }
        guard timestamps.count < limitPerMinute else {
            rateBuckets[bucketKey] = RateBucket(
                timestamps: timestamps,
                limitPerMinute: limitPerMinute,
                lastSeen: now
            )
            return false
        }
        timestamps.append(now)
        if existing == nil && rateBuckets.count >= maxRateBuckets {
            rateBuckets = rateBuckets.compactMapValues { bucket in
                let active = bucket.timestamps.filter { $0 > cutoff }
                guard !active.isEmpty else { return nil }
                return RateBucket(
                    timestamps: active,
                    limitPerMinute: bucket.limitPerMinute,
                    lastSeen: bucket.lastSeen
                )
            }
            if rateBuckets.count >= maxRateBuckets {
                // Never reset an active quota just to admit a new key.
                let evictCount = max(1, rateBuckets.count / 4)
                let victims = rateBuckets
                    .filter { !$0.value.isSaturated }
                    .sorted { $0.value.lastSeen < $1.value.lastSeen }
                    .prefix(evictCount)
                guard !victims.isEmpty else { return false }
                for (key, _) in victims {
                    rateBuckets.removeValue(forKey: key)
                }
            }
        }
        rateBuckets[bucketKey] = RateBucket(
            timestamps: timestamps,
            limitPerMinute: limitPerMinute,
            lastSeen: now
        )
        return true
    }

}
