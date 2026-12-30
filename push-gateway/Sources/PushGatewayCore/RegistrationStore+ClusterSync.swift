//
// RegistrationStore+ClusterSync.swift
// PushGatewayCore
//
// Multi-region anti-entropy snapshot sync, remote register/unregister merge,
// cursor-based pagination, and digest verification for RegistrationStore.
//
// This is free and unencumbered software released into the public domain.
//

import Foundation

extension RegistrationStore {
    /// Applies a registration replicated from a peer machine using last-write-wins rules.
    /// Returns both whether the active pubkey set changed and whether replication capacity was hit.
    public func applyRemoteRegisterDetailed(
        pubkeyHex: String,
        device: DeviceRegistration,
        now: Date? = nil
    ) -> RemoteRegisterOutcome {
        let key = pubkeyHex.lowercased()
        let current = now ?? clock()
        return lock.withLock {
            let pruneResult = pruneIfDueLocked(at: current, persistIfChanged: false)
            var mutated = pruneResult.removedAny
            var pubkeySetChanged = pruneResult.removedPubkeys > 0
            if devicesByPubkey[key] == nil && devicesByPubkey.count >= replicationMaxPubkeys {
                let capPrune = pruneLockedDetailed(at: current, persistIfChanged: false)
                if capPrune.removedAny { mutated = true }
                if capPrune.removedPubkeys > 0 { pubkeySetChanged = true }
            }
            let existedBefore = devicesByPubkey[key] != nil
            var capacityRejected = false
            switch mergeDeviceLocked(pubkeyHex: key, device: device, at: current) {
            case .merged:
                mutated = true
                if !existedBefore && devicesByPubkey[key] != nil {
                    pubkeySetGeneration &+= 1
                    pubkeySetChanged = true
                }
            case .promotedTombstone:
                mutated = true
            case .capacityRejected:
                capacityRejected = true
            case .unchanged:
                break
            }
            if mutated {
                persistLocked()
            }
            return RemoteRegisterOutcome(
                pubkeySetChanged: pubkeySetChanged,
                capacityRejected: capacityRejected
            )
        }
    }

    /// Applies a registration replicated from a peer machine using last-write-wins rules.
    /// Returns `true` if the active registered pubkey set changed.
    @discardableResult
    public func applyRemoteRegister(
        pubkeyHex: String,
        device: DeviceRegistration,
        now: Date? = nil
    ) -> Bool {
        applyRemoteRegisterDetailed(pubkeyHex: pubkeyHex, device: device, now: now).pubkeySetChanged
    }

    /// Applies an unregistration tombstone replicated from a peer machine using LWW rules.
    /// Returns `true` if the active registered pubkey set changed.
    @discardableResult
    public func applyRemoteUnregister(
        pubkeyHex: String,
        token: String,
        deletedAt: Date,
        now: Date? = nil
    ) -> Bool {
        let key = pubkeyHex.lowercased()
        let current = now ?? clock()
        return lock.withLock {
            let pruneResult = pruneIfDueLocked(at: current, persistIfChanged: false)
            var mutated = pruneResult.removedAny
            var pubkeySetChanged = pruneResult.removedPubkeys > 0
            let existedBefore = devicesByPubkey[key] != nil
            if mergeTombstoneLocked(
                key: Self.tombstoneKey(pubkeyHex: key, token: token),
                owner: (pubkey: key, token: token),
                deletedAt: deletedAt,
                at: current
            ) {
                mutated = true
                if existedBefore && devicesByPubkey[key] == nil {
                    pubkeySetGeneration &+= 1
                    pubkeySetChanged = true
                }
            }
            if mutated {
                persistLocked()
            }
            return pubkeySetChanged
        }
    }

    /// Returns a pruned snapshot of all registrations, active tombstones, and
    /// recently seen event IDs for peer sync.
    public func snapshot(now: Date? = nil) -> RegistrationSnapshot {
        let current = now ?? clock()
        return lock.withLock {
            _ = pruneLockedDetailed(at: current, persistIfChanged: true)
            return RegistrationSnapshot(
                devicesByPubkey: devicesByPubkey,
                tombstones: tombstones,
                seenEventIDs: seenEventTimestamps
            )
        }
    }

    /// Deterministically merges a peer snapshot into local state (CRDT LWW-Element-Set).
    /// Returns both whether the active pubkey set changed and whether any remote device
    /// was rejected due to reaching `replicationMaxPubkeys`.
    public func mergeDetailed(snapshot remote: RegistrationSnapshot, now: Date? = nil) -> MergeOutcome {
        let current = now ?? clock()
        return lock.withLock {
            let pruneResult = pruneIfDueLocked(at: current, persistIfChanged: false)
            var mutated = pruneResult.removedAny
            var pubkeySetChangedFromPrune = pruneResult.removedPubkeys > 0
            var removedByTombstone: Set<String> = []
            var addedNewPubkey = false
            var didCapacityPrune = false
            var capacityRejected = false

            // Apply tombstones first so deletions win deterministically over older devices.
            // Fast-path known canonical tombstones before running hex/legacy key parsing.
            for (storedKey, deletedAt) in remote.tombstones {
                if let known = tombstones[storedKey], known >= deletedAt { continue }
                guard let pairKey = Self.tombstoneDigest(fromStoredKey: storedKey) else { continue }
                // Already applied at this time or later (covers legacy `pubkey:token` or uppercase hex).
                if pairKey != storedKey, let known = tombstones[pairKey], known >= deletedAt { continue }
                let owner = deviceOwnerByTombstoneKey[pairKey]
                let existedBefore = owner.map { devicesByPubkey[$0.pubkey] != nil } ?? false
                if mergeTombstoneLocked(key: pairKey, owner: owner, deletedAt: deletedAt, at: current) {
                    mutated = true
                    if let owner, existedBefore, devicesByPubkey[owner.pubkey] == nil {
                        removedByTombstone.insert(owner.pubkey)
                    }
                }
            }

            for (rawPubkey, devices) in remote.devicesByPubkey {
                let pubkey = rawPubkey.lowercased()
                guard Self.isHexPubkey(pubkey) else { continue }
                if !didCapacityPrune && devicesByPubkey[pubkey] == nil && devicesByPubkey.count >= replicationMaxPubkeys {
                    didCapacityPrune = true
                    let capPrune = pruneLockedDetailed(at: current, persistIfChanged: false)
                    if capPrune.removedAny {
                        mutated = true
                    }
                    if capPrune.removedPubkeys > 0 { pubkeySetChangedFromPrune = true }
                }
                let existedBefore = devicesByPubkey[pubkey] != nil
                var mergedForPubkey = false
                for device in devices {
                    switch mergeDeviceLocked(pubkeyHex: pubkey, device: device, at: current) {
                    case .merged:
                        mutated = true
                        mergedForPubkey = true
                    case .promotedTombstone:
                        mutated = true
                    case .capacityRejected:
                        capacityRejected = true
                    case .unchanged:
                        break
                    }
                }
                if mergedForPubkey && !existedBefore && devicesByPubkey[pubkey] != nil {
                    if removedByTombstone.remove(pubkey) == nil {
                        addedNewPubkey = true
                    }
                }
            }

            if !remote.seenEventIDs.isEmpty {
                if totalSeenCountLocked() >= Self.maxSeenEvents,
                   let oldest = oldestLiveSeenTimestampLocked(),
                   isSeenEventExpired(oldest, at: current) {
                    if pruneSeenEventsLocked(at: current) > 0 {
                        mutated = true
                    }
                }
                for (storedKey, seenAt) in remote.seenEventIDs {
                    guard !storedKey.isEmpty, !isSeenEventExpired(seenAt, at: current) else { continue }
                    // Fast cutoff at capacity: strictly older than the minimum live timestamp
                    // can neither update an existing key nor survive eviction.
                    if totalSeenCountLocked() >= Self.maxSeenEvents,
                       let oldest = oldestLiveSeenTimestampLocked(),
                       seenAt < oldest {
                        continue
                    }
                    let eventID = Self.hashedSeenKey(storedKey)
                    if let existing = seenEventTimestamps[eventID] {
                        if seenAt > existing {
                            insertSeenKeyLocked(eventID, at: seenAt)
                            mutated = true
                        }
                    } else if let hashes = seenEventHashesLocked(for: eventID),
                              let persistedTS = persistedSeenHashes[hashes.eventHash] {
                        // Promote pre-restart persisted hash into in-memory replicable set
                        // so cluster digests converge; only persist if remote timestamp is newer.
                        let effectiveTS = max(seenAt, persistedTS)
                        removePersistedSeenHashLocked(hashes.eventHash, recordPersistence: false)
                        let shouldWrite = seenAt > persistedTS
                        insertSeenKeyLocked(eventID, at: effectiveTS, recordPersistence: shouldWrite)
                        if shouldWrite {
                            mutated = true
                        }
                    } else {
                        insertSeenKeyLocked(eventID, at: seenAt)
                        if totalSeenCountLocked() > Self.maxSeenEvents {
                            _ = trimSeenEventsLocked()
                        }
                        mutated = true
                    }
                }
                if trimSeenEventsLocked() {
                    mutated = true
                }
            }

            if mutated {
                persistLocked()
            }
            let mergePubkeySetChanged = !removedByTombstone.isEmpty || addedNewPubkey
            if mergePubkeySetChanged {
                pubkeySetGeneration &+= 1
            }
            return MergeOutcome(
                pubkeySetChanged: pubkeySetChangedFromPrune || mergePubkeySetChanged,
                capacityRejected: capacityRejected
            )
        }
    }

    /// Deterministically merges a peer snapshot into local state (CRDT LWW-Element-Set).
    /// Returns `true` if the active registered pubkey set changed.
    @discardableResult
    public func merge(snapshot remote: RegistrationSnapshot, now: Date? = nil) -> Bool {
        mergeDetailed(snapshot: remote, now: now).pubkeySetChanged
    }

    /// Returns O(1) incrementally maintained order-independent per-section SHA-256 multiset digests.
    public func syncDigests(now: Date? = nil) -> ClusterSyncDigests {
        let current = now ?? clock()
        return lock.withLock {
            _ = pruneIfDueLocked(at: current, persistIfChanged: true)

            let devicesDigest: String
            if let cached = cachedDevicesDigest, cached.gen == devicesStateGeneration {
                devicesDigest = cached.digest
            } else {
                devicesDigest = devicesDigestAcc.hexString
                cachedDevicesDigest = (gen: devicesStateGeneration, digest: devicesDigest)
            }

            let tombstonesDigest: String
            if let cached = cachedTombstonesDigest, cached.gen == tombstonesStateGeneration {
                tombstonesDigest = cached.digest
            } else {
                tombstonesDigest = tombstonesDigestAcc.hexString
                cachedTombstonesDigest = (gen: tombstonesStateGeneration, digest: tombstonesDigest)
            }

            let seenDigest: String
            if let cached = cachedSeenEventsDigest, cached.gen == seenEventsStateGeneration {
                seenDigest = cached.digest
            } else {
                seenDigest = seenEventsDigestAcc.hexString
                cachedSeenEventsDigest = (gen: seenEventsStateGeneration, digest: seenDigest)
            }

            return ClusterSyncDigests(
                devices: devicesDigest,
                tombstones: tombstonesDigest,
                seenEvents: seenDigest
            )
        }
    }

    /// Full recomputation of section digests for verification tests.
    internal func recomputedSyncDigestsForTesting(now: Date? = nil) -> ClusterSyncDigests {
        let current = now ?? clock()
        let (devSnap, tombSnap, seenSnap) = lock.withLock {
            _ = pruneIfDueLocked(at: current, persistIfChanged: false)
            return (devicesByPubkey, tombstones, seenEventTimestamps)
        }
        return ClusterSyncDigests(
            devices: Self.computeDevicesDigest(devSnap),
            tombstones: Self.computeTombstonesDigest(tombSnap),
            seenEvents: Self.computeSeenEventsDigest(seenSnap)
        )
    }

    internal static func firstIndexStrictlyGreater(in sorted: [String], than cursor: String?) -> Int {
        guard let cursor else { return 0 }
        var low = 0
        var high = sorted.count
        while low < high {
            let mid = low + (high - low) / 2
            if sorted[mid] <= cursor {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    /// Builds a bounded, cursor-paginated `/internal/sync` response page safely below `maxEncodedBytes`,
    /// reusing generation-cached sorted key arrays with O(log N) binary-search cursor positioning.
    public func snapshotPage(
        cursor: ClusterSyncCursor? = nil,
        limit: Int = defaultSyncPageLimit,
        maxEncodedBytes: Int = defaultMaxSyncPageBytes,
        includeDevices: Bool = true,
        includeTombstones: Bool = true,
        includeSeenEvents: Bool = true,
        seenSince: Date? = nil,
        includeDigests: Bool = false,
        devicesCapacityRejected: Bool? = nil,
        now: Date? = nil
    ) -> (response: ClusterSyncResponse, encoded: Data) {
        let effectiveLimit = max(1, min(limit, Self.maxSyncPageLimit))
        let safeMaxBytes = max(4_096, maxEncodedBytes)
        let current = now ?? clock()

        let afterPub = cursor?.afterPubkey
        let pubExhausted = !includeDevices || (cursor?.pubkeysExhausted ?? false)
        let afterTomb = cursor?.afterTombstone
        let tombExhausted = !includeTombstones || (cursor?.tombstonesExhausted ?? false)
        let afterSeen = cursor?.afterSeenEvent
        let seenExhausted = !includeSeenEvents || (cursor?.seenEventsExhausted ?? false)

        // O(1) Copy-on-Write dictionary and cached sorted-key capture under `lock`;
        // any cache-miss sort and all JSON encoding run unlocked.
        let captured: (
            devices: [String: [DeviceRegistration]],
            pubGen: UInt64,
            cachedPubKeys: [String]?,
            tombstones: [String: Date],
            tombGen: UInt64,
            cachedTombKeys: [String]?,
            seen: [String: Date],
            seenGen: UInt64,
            cachedSeenKeys: [String]?
        ) = lock.withLock {
            _ = pruneIfDueLocked(at: current, persistIfChanged: true)
            let d = pubExhausted ? [:] : devicesByPubkey
            let cPub = (!pubExhausted && cachedSortedDeviceKeys?.gen == pubkeySetGeneration)
                ? cachedSortedDeviceKeys?.keys : nil
            let t = tombExhausted ? [:] : tombstones
            let cTomb = (!tombExhausted && cachedSortedTombstoneKeys?.gen == tombstonesStateGeneration)
                ? cachedSortedTombstoneKeys?.keys : nil
            let s = seenExhausted ? [:] : seenEventTimestamps
            let cSeen = (!seenExhausted && cachedSortedSeenKeys?.gen == seenEventsStateGeneration)
                ? cachedSortedSeenKeys?.keys : nil
            return (
                d, pubkeySetGeneration, cPub,
                t, tombstonesStateGeneration, cTomb,
                s, seenEventsStateGeneration, cSeen
            )
        }

        var newlySortedPubKeys: [String]?
        var newlySortedTombKeys: [String]?
        var newlySortedSeenKeys: [String]?

        let pubEntries: [(String, [DeviceRegistration])]
        let hasExtraPub: Bool
        if pubExhausted || captured.devices.isEmpty {
            pubEntries = []
            hasExtraPub = false
        } else {
            let sortedKeys: [String]
            if let cached = captured.cachedPubKeys {
                sortedKeys = cached
            } else {
                let built = Array(captured.devices.keys).sorted()
                newlySortedPubKeys = built
                sortedKeys = built
            }
            let startIdx = Self.firstIndexStrictlyGreater(in: sortedKeys, than: afterPub)
            let remaining = sortedKeys.count - startIdx
            hasExtraPub = remaining > effectiveLimit
            let endIdx = min(sortedKeys.count, startIdx + effectiveLimit)
            var entries: [(String, [DeviceRegistration])] = []
            entries.reserveCapacity(endIdx - startIdx)
            for idx in startIdx..<endIdx {
                let k = sortedKeys[idx]
                if let v = captured.devices[k] {
                    entries.append((k, v))
                }
            }
            pubEntries = entries
        }

        let tombEntries: [(String, Date)]
        let hasExtraTomb: Bool
        if tombExhausted || captured.tombstones.isEmpty {
            tombEntries = []
            hasExtraTomb = false
        } else {
            let sortedKeys: [String]
            if let cached = captured.cachedTombKeys {
                sortedKeys = cached
            } else {
                let built = Array(captured.tombstones.keys).sorted()
                newlySortedTombKeys = built
                sortedKeys = built
            }
            let startIdx = Self.firstIndexStrictlyGreater(in: sortedKeys, than: afterTomb)
            let remaining = sortedKeys.count - startIdx
            hasExtraTomb = remaining > effectiveLimit
            let endIdx = min(sortedKeys.count, startIdx + effectiveLimit)
            var entries: [(String, Date)] = []
            entries.reserveCapacity(endIdx - startIdx)
            for idx in startIdx..<endIdx {
                let k = sortedKeys[idx]
                if let v = captured.tombstones[k] {
                    entries.append((k, v))
                }
            }
            tombEntries = entries
        }

        let seenEntries: [(String, Date)]
        let hasExtraSeen: Bool
        if seenExhausted || captured.seen.isEmpty {
            seenEntries = []
            hasExtraSeen = false
        } else if let seenSince, captured.cachedSeenKeys == nil {
            // Delta sync fast-path: filter first and sort only the small recent subset.
            var filteredKeys: [String] = []
            for (key, seenAt) in captured.seen {
                if let afterSeen, key <= afterSeen { continue }
                if seenAt < seenSince { continue }
                filteredKeys.append(key)
            }
            filteredKeys.sort()
            hasExtraSeen = filteredKeys.count > effectiveLimit
            seenEntries = filteredKeys.prefix(effectiveLimit).compactMap { k in
                captured.seen[k].map { (k, $0) }
            }
        } else {
            let sortedKeys: [String]
            if let cached = captured.cachedSeenKeys {
                sortedKeys = cached
            } else {
                let built = Array(captured.seen.keys).sorted()
                newlySortedSeenKeys = built
                sortedKeys = built
            }
            let startIdx = Self.firstIndexStrictlyGreater(in: sortedKeys, than: afterSeen)
            if let seenSince {
                var entries: [(String, Date)] = []
                entries.reserveCapacity(min(effectiveLimit, max(0, sortedKeys.count - startIdx)))
                var extra = false
                for idx in startIdx..<sortedKeys.count {
                    let k = sortedKeys[idx]
                    guard let ts = captured.seen[k], ts >= seenSince else { continue }
                    if entries.count < effectiveLimit {
                        entries.append((k, ts))
                    } else {
                        extra = true
                        break
                    }
                }
                seenEntries = entries
                hasExtraSeen = extra
            } else {
                let remaining = sortedKeys.count - startIdx
                hasExtraSeen = remaining > effectiveLimit
                let endIdx = min(sortedKeys.count, startIdx + effectiveLimit)
                var entries: [(String, Date)] = []
                entries.reserveCapacity(endIdx - startIdx)
                for idx in startIdx..<endIdx {
                    let k = sortedKeys[idx]
                    if let v = captured.seen[k] {
                        entries.append((k, v))
                    }
                }
                seenEntries = entries
            }
        }

        if newlySortedPubKeys != nil || newlySortedTombKeys != nil || newlySortedSeenKeys != nil {
            lock.withLock {
                if let keys = newlySortedPubKeys, pubkeySetGeneration == captured.pubGen {
                    cachedSortedDeviceKeys = (gen: captured.pubGen, keys: keys)
                }
                if let keys = newlySortedTombKeys, tombstonesStateGeneration == captured.tombGen {
                    cachedSortedTombstoneKeys = (gen: captured.tombGen, keys: keys)
                }
                if let keys = newlySortedSeenKeys, seenEventsStateGeneration == captured.seenGen {
                    cachedSortedSeenKeys = (gen: captured.seenGen, keys: keys)
                }
            }
        }

        let responseDigests = includeDigests ? syncDigests(now: current) : nil
        let encoder = JSONEncoder()
        var currentCap = effectiveLimit
        while true {
            let pTake = Array(pubEntries.prefix(currentCap))
            let tTake = Array(tombEntries.prefix(currentCap))
            let sTake = Array(seenEntries.prefix(currentCap))

            let pStillMore = hasExtraPub || pTake.count < pubEntries.count
            let tStillMore = hasExtraTomb || tTake.count < tombEntries.count
            let sStillMore = hasExtraSeen || sTake.count < seenEntries.count

            let nextCursor: ClusterSyncCursor?
            if pStillMore || tStillMore || sStillMore {
                nextCursor = ClusterSyncCursor(
                    afterPubkey: pTake.last?.0 ?? afterPub,
                    pubkeysExhausted: !pStillMore,
                    afterTombstone: tTake.last?.0 ?? afterTomb,
                    tombstonesExhausted: !tStillMore,
                    afterSeenEvent: sTake.last?.0 ?? afterSeen,
                    seenEventsExhausted: !sStillMore
                )
            } else {
                nextCursor = nil
            }

            let response = ClusterSyncResponse(
                devicesByPubkey: Dictionary(pTake, uniquingKeysWith: { _, latest in latest }),
                tombstones: Dictionary(tTake, uniquingKeysWith: { _, latest in latest }),
                seenEventIDs: Dictionary(sTake, uniquingKeysWith: { _, latest in latest }),
                nextCursor: nextCursor,
                digests: responseDigests,
                devicesCapacityRejected: devicesCapacityRejected
            )
            let encoded = (try? encoder.encode(response)) ?? Data("{}".utf8)
            if encoded.count <= safeMaxBytes || currentCap <= 1 {
                return (response, encoded)
            }
            currentCap = max(1, currentCap / 2)
        }
    }

    /// Splits the store's current snapshot into bounded `RegistrationSnapshot` chunks
    /// so outbound `/internal/sync` pushes never approach the 4 MiB wire limit.
    public func snapshotPagesForPush(
        limit: Int = defaultSyncPageLimit,
        maxEncodedBytes: Int = defaultMaxSyncPageBytes,
        now: Date? = nil
    ) -> [RegistrationSnapshot] {
        let effectiveLimit = max(1, min(limit, Self.maxSyncPageLimit))
        let safeMaxBytes = max(4_096, maxEncodedBytes)
        let full = snapshot(now: now)
        if full.isEmpty {
            return [RegistrationSnapshot()]
        }

        let pubKeys = Array(full.devicesByPubkey.keys)
        let tombKeys = Array(full.tombstones.keys)
        let seenKeys = Array(full.seenEventIDs.keys)
        let encoder = JSONEncoder()

        var pages: [RegistrationSnapshot] = []
        var pIdx = 0
        var tIdx = 0
        var sIdx = 0

        while pIdx < pubKeys.count || tIdx < tombKeys.count || sIdx < seenKeys.count {
            var step = effectiveLimit
            while true {
                let pEnd = min(pubKeys.count, pIdx + step)
                let tEnd = min(tombKeys.count, tIdx + step)
                let sEnd = min(seenKeys.count, sIdx + step)

                var pDict: [String: [DeviceRegistration]] = [:]
                pDict.reserveCapacity(pEnd - pIdx)
                for k in pubKeys[pIdx..<pEnd] {
                    if let v = full.devicesByPubkey[k] { pDict[k] = v }
                }

                var tDict: [String: Date] = [:]
                tDict.reserveCapacity(tEnd - tIdx)
                for k in tombKeys[tIdx..<tEnd] {
                    if let v = full.tombstones[k] { tDict[k] = v }
                }

                var sDict: [String: Date] = [:]
                sDict.reserveCapacity(sEnd - sIdx)
                for k in seenKeys[sIdx..<sEnd] {
                    if let v = full.seenEventIDs[k] { sDict[k] = v }
                }

                let candidate = RegistrationSnapshot(
                    devicesByPubkey: pDict,
                    tombstones: tDict,
                    seenEventIDs: sDict
                )
                let encodedCount = (try? encoder.encode(candidate).count) ?? 0
                if encodedCount <= safeMaxBytes || step <= 1 {
                    pages.append(candidate)
                    pIdx = pEnd
                    tIdx = tEnd
                    sIdx = sEnd
                    break
                }
                step = max(1, step / 2)
            }
        }

        return pages.isEmpty ? [RegistrationSnapshot()] : pages
    }

    /// Creates a streaming single-encode paginator for outbound `/internal/sync` pushes.
    /// Captures O(1) CoW dictionary references under `lock` and encodes one page at a time.
    internal func makePushSyncPaginator(
        includeDevices: Bool = true,
        includeTombstones: Bool = true,
        includeSeenEvents: Bool = true,
        seenSince: Date? = nil,
        limit: Int = defaultSyncPageLimit,
        maxEncodedBytes: Int = defaultMaxSyncPageBytes,
        now: Date? = nil
    ) -> PushSyncPaginator {
        let current = now ?? clock()
        let (devicesCopy, tombstonesCopy, seenCopy): (
            [String: [DeviceRegistration]],
            [String: Date],
            [String: Date]
        ) = lock.withLock {
            _ = pruneIfDueLocked(at: current, persistIfChanged: true)
            return (
                includeDevices ? devicesByPubkey : [:],
                includeTombstones ? tombstones : [:],
                includeSeenEvents ? seenEventTimestamps : [:]
            )
        }
        return PushSyncPaginator(
            devicesCopy: devicesCopy,
            tombstonesCopy: tombstonesCopy,
            seenCopy: seenCopy,
            includeDevices: includeDevices,
            includeTombstones: includeTombstones,
            includeSeenEvents: includeSeenEvents,
            seenSince: seenSince,
            limit: limit,
            maxEncodedBytes: maxEncodedBytes
        )
    }

}
