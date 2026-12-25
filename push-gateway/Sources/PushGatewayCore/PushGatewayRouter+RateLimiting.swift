//
// PushGatewayRouter+RateLimiting.swift
// PushGatewayCore
//
// Per-IP / global token buckets, sliding-window rate limits, NIP-98 replay
// cache, proof-of-work verification, and cached health counts.
//
// This is free and unencumbered software released into the public domain.
//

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

    private func consumeTokenBucket(
        clientIP: String,
        perIPCapacity: Double,
        globalCapacity: Double,
        windowSeconds: Double = 60.0,
        ipBuckets: inout [String: TokenBucket],
        globalBucketStorage: inout TokenBucket?,
        now: Date
    ) -> Bool {
        let perIPRefillPerSec = perIPCapacity / windowSeconds
        let globalRefillPerSec = globalCapacity / windowSeconds

        var ipBucket = ipBuckets[clientIP] ?? TokenBucket(tokens: perIPCapacity, lastRefill: now)
        let ipElapsed = max(0, now.timeIntervalSince(ipBucket.lastRefill))
        ipBucket.tokens = min(perIPCapacity, ipBucket.tokens + ipElapsed * perIPRefillPerSec)
        ipBucket.lastRefill = now

        // Check per-IP bucket BEFORE global so one abusive IP cannot drain the global bucket.
        guard ipBucket.tokens >= 1.0 else {
            ipBuckets[clientIP] = ipBucket
            return false
        }

        var globalBucket = globalBucketStorage ?? TokenBucket(tokens: globalCapacity, lastRefill: now)
        let globalElapsed = max(0, now.timeIntervalSince(globalBucket.lastRefill))
        globalBucket.tokens = min(globalCapacity, globalBucket.tokens + globalElapsed * globalRefillPerSec)
        globalBucket.lastRefill = now

        guard globalBucket.tokens >= 1.0 else {
            globalBucketStorage = globalBucket
            return false
        }

        ipBucket.tokens -= 1.0
        globalBucket.tokens -= 1.0
        globalBucketStorage = globalBucket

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

    /// Enforces pre-auth per-IP and global token-bucket rate limits BEFORE any NIP-98
    /// Base64/JSON/SHA-256/Schnorr verification so attackers cannot burn CPU or Sybil-fill `maxPubkeys`.
    internal func allowPreAuthRequest(_ request: HTTPRequest, now: Date) -> Bool {
        let clientIP = resolvedClientIP(for: request)
        return guardLock.withLock {
            consumeTokenBucket(
                clientIP: clientIP,
                perIPCapacity: preAuthPerIPCapacity,
                globalCapacity: preAuthGlobalCapacity,
                ipBuckets: &preAuthIPBuckets,
                globalBucketStorage: &preAuthGlobalBucket,
                now: now
            )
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

    /// Gives back the global token of a new pubkey that was not stored after the device
    /// token check: APNs rejected the token, the client is gone, or it unregistered.
    /// The client's own hourly bucket stays charged, so made-up tokens use up the
    /// sender's sign-ups and nobody else's.
    internal func refundNewPubkeyGlobalToken() {
        guardLock.withLock {
            guard var bucket = newPubkeyGlobalBucket else { return }
            bucket.tokens = min(newPubkeyGlobalPerHourCapacity, bucket.tokens + 1.0)
            newPubkeyGlobalBucket = bucket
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

    internal func recordNIP98EventIfFresh(_ eventID: String, now: Date) -> Bool {
        guardLock.withLock {
            let cutoff = now.addingTimeInterval(-Self.nip98ReplayTTLSeconds)
            if let seenAt = seenNIP98EventIDs[eventID], seenAt >= cutoff {
                return false
            }
            if seenNIP98EventIDs.count > Self.maxSeenNIP98Events / 2 {
                let pruneDue = lastNIP98PruneAt.map { abs(now.timeIntervalSince($0)) >= Self.nip98PruneMinIntervalSeconds } ?? true
                if pruneDue {
                    pruneExpiredNIP98Locked(cutoff: cutoff, now: now)
                }
            }
            if seenNIP98EventIDs.count >= Self.maxSeenNIP98Events {
                pruneExpiredNIP98Locked(cutoff: cutoff, now: now)
                if seenNIP98EventIDs.count >= Self.maxSeenNIP98Events {
                    let oldest = seenNIP98EventIDs.sorted { $0.value < $1.value }.prefix(Self.maxSeenNIP98Events / 4)
                    for (id, _) in oldest { seenNIP98EventIDs.removeValue(forKey: id) }
                }
            }
            seenNIP98EventIDs[eventID] = now
            return true
        }
    }

    func allowRateLimited(bucketKey: String, limitPerMinute: Int, now: Date) -> Bool {
        guardLock.withLock {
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

}
