//
// RegressionGuardrailTests.swift
// bitchatTests
//
// Structural CI guardrails derived from historical bugs and regressions across
// the repository. Each check targets an entire recurring failure mode rather
// than a single historical call site, with explicit inline waiver markers
// (`guardrail-ok: <reason>`) for audited exceptions.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import Testing
@testable import bitchat

@Suite("Regression Guardrail Contracts")
struct RegressionGuardrailTests {
    static let waiver = "guardrail-ok:"

    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // bitchatTests
        .deletingLastPathComponent() // repo root

    private struct SourceLine {
        let relativePath: String
        let number: Int
        let text: String
        let waived: Bool
    }

    private static func swiftFiles(under relativeSubpath: String) throws -> [URL] {
        let root = repoRoot.appendingPathComponent(relativeSubpath)
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: nil
        ) else {
            return []
        }
        var urls: [URL] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let path = url.path
            if path.contains("/.build/") || path.contains("/.swiftpm/") {
                continue
            }
            urls.append(url)
        }
        return urls.sorted { $0.path < $1.path }
    }

    private static func relativePath(of url: URL) -> String {
        let prefix = repoRoot.path.hasSuffix("/") ? repoRoot.path : repoRoot.path + "/"
        if url.path.hasPrefix(prefix) {
            return String(url.path.dropFirst(prefix.count))
        }
        return url.lastPathComponent
    }

    private static func readLines(at url: URL) throws -> [SourceLine] {
        let rel = relativePath(of: url)
        let rawLines = try String(contentsOf: url, encoding: .utf8)
            .components(separatedBy: .newlines)
        var result: [SourceLine] = []
        result.reserveCapacity(rawLines.count)
        for (idx, text) in rawLines.enumerated() {
            var waived = text.contains(waiver)
            var back = idx - 1
            while !waived, back >= 0 {
                let prev = rawLines[back].trimmingCharacters(in: .whitespaces)
                guard prev.hasPrefix("//") else { break }
                waived = prev.contains(waiver)
                back -= 1
            }
            result.append(SourceLine(relativePath: rel, number: idx + 1, text: text, waived: waived))
        }
        return result
    }

    private static func enclosingFunctionIsNonisolated(lines: [String], at index: Int) -> Bool {
        var back = index
        while back >= 0 {
            let candidate = lines[back].trimmingCharacters(in: .whitespaces)
            if candidate.contains(waiver) {
                return true
            }
            if !candidate.hasPrefix("//"),
               candidate.contains("func ") || candidate.contains("init(") {
                if candidate.contains("nonisolated") {
                    return true
                }
                if back > 0, lines[back - 1].trimmingCharacters(in: .whitespaces) == "nonisolated" {
                    return true
                }
                return false
            }
            back -= 1
        }
        return false
    }

    // MARK: - 1. Swift 6 Off-Main Callback Safety (#3072)

    /// `BGTaskScheduler.shared.register(` and `AVAudioInputNode.installTap(`
    /// take non-`@Sendable` Objective-C closures that the OS invokes on background
    /// queues (BackgroundTasks serial queue / CoreAudio real-time render thread).
    /// Calling them from a `@MainActor` context causes Swift 6 to synthesize a
    /// main-actor isolation assertion on the closure and crash with
    /// `_dispatch_assert_queue_fail`.
    static func scanObjCBackgroundCallbackIsolation(
        in source: String,
        file: String
    ) -> (matchedSites: Int, offenders: [String]) {
        let lines = source.components(separatedBy: .newlines)
        var matchedSites = 0
        var offenders: [String] = []
        let targetTokens = ["BGTaskScheduler.shared.register(", ".installTap("]

        for (idx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("//") else { continue }
            guard targetTokens.contains(where: { line.contains($0) }) else { continue }
            matchedSites += 1
            if line.contains(waiver) { continue }
            if !enclosingFunctionIsNonisolated(lines: lines, at: idx) {
                offenders.append("\(file):\(idx + 1): \(trimmed)")
            }
        }
        return (matchedSites, offenders)
    }

    @Test("ObjC background callback APIs (BGTaskScheduler.register, .installTap) are called only from nonisolated functions")
    func objcBackgroundCallbacksAreNonisolated() throws {
        let files = try Self.swiftFiles(under: "bitchat")
        #expect(!files.isEmpty)
        var totalMatched = 0
        var offenders: [String] = []
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            let result = Self.scanObjCBackgroundCallbackIsolation(
                in: source,
                file: Self.relativePath(of: file)
            )
            totalMatched += result.matchedSites
            offenders.append(contentsOf: result.offenders)
        }
        #expect(totalMatched >= 2, "Expected to inspect BGTaskScheduler.shared.register and .installTap call sites")
        #expect(
            offenders.isEmpty,
            "BGTaskScheduler.shared.register and .installTap must be invoked from a `nonisolated` function so Swift 6 does not infer @MainActor on their ObjC callbacks (#3072): \(offenders)"
        )
    }

    /// A `NotificationCenter.publisher(for:).sink` without `.receive(on: DispatchQueue.main)`
    /// (or `.receive(on: RunLoop.main)`) runs its sink closure synchronously on the
    /// posting thread. If the `.sink` closure is formed inside a `@MainActor`
    /// function, Swift 6 synthesizes a main-actor assertion at closure entry —
    /// BEFORE any `if Thread.isMainThread` check inside the closure body can run
    /// (the exact `#3072` crash in `NostrPeerRouteStore` and `PrivateConversationModel`).
    static func scanNonisolatedNotificationPublisherSinks(
        in source: String,
        file: String
    ) -> (matchedChains: Int, offenders: [String]) {
        let lines = source.components(separatedBy: .newlines)
        var matchedChains = 0
        var offenders: [String] = []

        var idx = 0
        while idx < lines.count {
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("//"),
                  trimmed.contains(".publisher(for:") else {
                idx += 1
                continue
            }

            // Walk forward through this single publisher chain until `.sink`
            // (stopping if another `.publisher(for:` or blank line starts).
            var sinkIndex: Int?
            var hasMainReceive = false
            var waived = lines[idx].contains(waiver)
            var scan = idx
            while scan < min(lines.count, idx + 12) {
                let candidate = lines[scan].trimmingCharacters(in: .whitespaces)
                if scan > idx, (candidate.isEmpty || candidate.contains(".publisher(for:")) {
                    break
                }
                if lines[scan].contains(waiver) { waived = true }
                if !candidate.hasPrefix("//") {
                    if candidate.contains("receive(on: DispatchQueue.main)")
                        || candidate.contains("receive(on: RunLoop.main)") {
                        hasMainReceive = true
                    }
                    if candidate.contains(".sink") {
                        sinkIndex = scan
                        break
                    }
                }
                scan += 1
            }

            if let sinkIndex {
                matchedChains += 1
                if !waived, !hasMainReceive,
                   !enclosingFunctionIsNonisolated(lines: lines, at: idx) {
                    offenders.append("\(file):\(sinkIndex + 1): \(lines[sinkIndex].trimmingCharacters(in: .whitespaces))")
                }
                idx = sinkIndex + 1
            } else {
                idx += 1
            }
        }
        return (matchedChains, offenders)
    }

    @Test("NotificationCenter publisher sinks without .receive(on: main) are created inside nonisolated functions")
    func notificationPublisherSinksWithoutMainHopAreNonisolated() throws {
        let files = try Self.swiftFiles(under: "bitchat")
        var totalChains = 0
        var offenders: [String] = []
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            let result = Self.scanNonisolatedNotificationPublisherSinks(
                in: source,
                file: Self.relativePath(of: file)
            )
            totalChains += result.matchedChains
            offenders.append(contentsOf: result.offenders)
        }
        #expect(totalChains >= 7, "Expected to inspect NotificationCenter publisher chains in bitchat/")
        #expect(
            offenders.isEmpty,
            "NotificationCenter.publisher(for:).sink without .receive(on: DispatchQueue.main) must be created inside a `nonisolated` function so Swift 6 does not assert @MainActor on off-main posts (#3072): \(offenders)"
        )
    }

    // MARK: - 2. Off-Main `deinit` Timer / CADisplayLink Safety (#2791)

    /// Invalidating a main-RunLoop `Timer` or `CADisplayLink` directly inside
    /// `deinit` crashes or leaks when the last reference drops off the main
    /// thread. Route teardown through `MainThreadDeinit.invalidate(...)` or
    /// `MainThreadDeinit.perform(...)` instead (#2791).
    static func scanUnsafeDeinitInvalidations(in source: String, file: String) -> [String] {
        let lines = source.components(separatedBy: .newlines)
        var offenders: [String] = []
        var inDeinit = false
        var braceDepth = 0
        var insideMainThreadDeinit = false
        var mainThreadDeinitDepth = 0

        for (idx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("//") { continue }

            let opens = line.filter { $0 == "{" }.count
            let closes = line.filter { $0 == "}" }.count

            if !inDeinit,
               trimmed.hasPrefix("deinit {") || trimmed.hasPrefix("nonisolated deinit {") || trimmed == "deinit" {
                inDeinit = true
                braceDepth = opens - closes
                insideMainThreadDeinit = false
                mainThreadDeinitDepth = 0
                if trimmed.contains(".invalidate()"), !trimmed.contains("MainThreadDeinit"), !line.contains(waiver) {
                    offenders.append("\(file):\(idx + 1): \(trimmed)")
                }
                if opens > 0 && braceDepth <= 0 {
                    inDeinit = false
                }
                continue
            }

            guard inDeinit else { continue }

            let nextDepth = braceDepth + opens - closes
            // Only enter block-scoped MainThreadDeinit mode when the line opens
            // a closure block (e.g. `MainThreadDeinit.perform(...) {`). A one-line
            // `MainThreadDeinit.invalidate(a)` must never exempt subsequent lines.
            if trimmed.contains("MainThreadDeinit."), opens > closes {
                insideMainThreadDeinit = true
                mainThreadDeinitDepth = nextDepth
            } else if insideMainThreadDeinit, nextDepth < mainThreadDeinitDepth {
                insideMainThreadDeinit = false
            }

            if trimmed.contains(".invalidate()"),
               !insideMainThreadDeinit,
               !trimmed.contains("MainThreadDeinit"),
               !line.contains(waiver) {
                offenders.append("\(file):\(idx + 1): \(trimmed)")
            }

            braceDepth = nextDepth
            if braceDepth <= 0 {
                inDeinit = false
                insideMainThreadDeinit = false
            }
        }
        return offenders
    }

    @Test("deinit blocks route Timer and CADisplayLink invalidation through MainThreadDeinit")
    func deinitInvalidationsUseMainThreadDeinit() throws {
        var files = try Self.swiftFiles(under: "bitchat")
        files.append(contentsOf: try Self.swiftFiles(under: "localPackages/Arti/Sources"))
        var offenders: [String] = []
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            offenders.append(contentsOf: Self.scanUnsafeDeinitInvalidations(in: source, file: Self.relativePath(of: file)))
        }
        #expect(
            offenders.isEmpty,
            "Use MainThreadDeinit.invalidate(...) or MainThreadDeinit.perform(...) inside deinit so off-main deallocation never invalidates a main-RunLoop Timer/CADisplayLink off-main (#2791): \(offenders)"
        )
    }

    // MARK: - 3. Panic Wipe & AppSupportFileStore / SealedFileStore Completeness (#2335, #2431, #2459, #2557)

    @Test("Every PanicWipeable conformance in PanicWipeRegistry is registered in builtInParticipants")
    func allPanicWipeableConformancesAreRegistered() throws {
        let registryURL = Self.repoRoot.appendingPathComponent("bitchat/Services/PanicWipeRegistry.swift")
        let source = try String(contentsOf: registryURL, encoding: .utf8)

        let conformanceRegex = try NSRegularExpression(
            pattern: #"extension\s+([A-Za-z0-9_.]+)\s*:\s*PanicWipeable\b"#
        )
        let fullRange = NSRange(source.startIndex..., in: source)
        let conformedTypes: [String] = conformanceRegex.matches(in: source, range: fullRange).compactMap { match in
            guard let range = Range(match.range(at: 1), in: source) else { return nil }
            let raw = String(source[range])
            return raw.split(separator: ".").first.map(String.init) ?? raw
        }
        #expect(!conformedTypes.isEmpty)

        guard let fnRange = source.range(of: "private static func builtInParticipants()") else {
            Issue.record("Could not locate PanicWipeRegistry.builtInParticipants()")
            return
        }
        let tail = source[fnRange.lowerBound...]
        guard let endRange = tail.range(of: "return participants") else {
            Issue.record("Could not locate end of builtInParticipants()")
            return
        }
        let participantsBody = String(tail[..<endRange.upperBound])

        let missing = conformedTypes.filter { !participantsBody.contains("\($0).shared") }
        #expect(
            missing.isEmpty,
            "Every PanicWipeable conformance in PanicWipeRegistry.swift must be registered in builtInParticipants(): \(missing)"
        )
    }

    @Test("Every AppSupportFileStore and SealedFileStore owner is wired into panic wipe")
    func allAppSupportAndSealedFileStoresAreCoveredByPanicWipe() throws {
        let registrySource = try String(
            contentsOf: Self.repoRoot.appendingPathComponent("bitchat/Services/PanicWipeRegistry.swift"),
            encoding: .utf8
        )
        let panicWipeSource = try String(
            contentsOf: Self.repoRoot.appendingPathComponent("bitchat/ViewModels/Extensions/ChatViewModel+PanicWipe.swift"),
            encoding: .utf8
        )

        let verifiedCoordinatorOwnedStores: [String: String] = [
            "bitchat/App/AppRuntime.swift": "CashuWalletStore.shared",
            "bitchat/Services/Courier/MessageOutboxStore.swift": "messageRouter.wipeOutbox()",
            "bitchat/Services/Courier/MessageOutboxPages.swift": "messageRouter.wipeOutbox()",
            "bitchat/Services/EncryptedHistoryStore.swift": "encryptedHistoryStore.wipe()",
            "bitchat/Services/Gateway/BridgeDropDedupStore.swift": "BridgeCourierService.shared",
            "bitchat/Services/Groups/GroupOutboxStore.swift": "groupCoordinator.resetForPanic()",
            "bitchat/Services/Groups/GroupStore.swift": "groupStore.wipe()",
            "bitchat/Services/NostrPeerRouteStore.swift": "nostrPeerRouteStore.wipe()",
            "bitchat/Services/NostrProcessedEventStore.swift": "deduplicationService.clearAll()"
        ]

        for (storePath, wipeHook) in verifiedCoordinatorOwnedStores {
            let exists = registrySource.contains(wipeHook) || panicWipeSource.contains(wipeHook)
            #expect(exists, "Expected panic-wipe hook `\(wipeHook)` for \(storePath) is missing from PanicWipeRegistry / ChatViewModel+PanicWipe")
        }

        let files = try Self.swiftFiles(under: "bitchat")
        let storeInitRegex = try NSRegularExpression(pattern: #"\b(?:AppSupportFileStore|SealedFileStore)\s*\("#)
        let typeDeclRegex = try NSRegularExpression(pattern: #"\b(?:final\s+)?(?:class|struct|actor)\s+([A-Za-z0-9_]+)\b"#)

        var uncovered: [String] = []
        for file in files {
            let rel = Self.relativePath(of: file)
            if rel == "bitchat/Services/AppSupportFileStore.swift"
                || rel == "bitchat/Services/SealedFileStore.swift" {
                continue
            }
            let source = try String(contentsOf: file, encoding: .utf8)
            let range = NSRange(source.startIndex..., in: source)
            guard storeInitRegex.firstMatch(in: source, range: range) != nil else { continue }

            if verifiedCoordinatorOwnedStores[rel] != nil {
                continue
            }

            let declaredTypes: [String] = typeDeclRegex.matches(in: source, range: range).compactMap { match in
                guard let r = Range(match.range(at: 1), in: source) else { return nil }
                return String(source[r])
            }
            let registeredInPanicRegistry = declaredTypes.contains { typeName in
                registrySource.contains("extension \(typeName): PanicWipeable")
                    && registrySource.contains("\(typeName).shared")
            }
            if !registeredInPanicRegistry {
                uncovered.append(rel)
            }
        }

        #expect(
            uncovered.isEmpty,
            "New AppSupportFileStore/SealedFileStore file(s) must conform to PanicWipeable and register in PanicWipeRegistry (or wire an explicit wipe in ChatViewModel+PanicWipe and register here): \(uncovered)"
        )
    }

    // MARK: - 4. Monotonic Clock Rate-Limiter Contract (#2100, #2102, #2198, #2199, #2212)

    @Test("Protocol *Limiter*.swift rate limiters use ContinuousClock instead of wall-clock Date")
    func protocolRateLimitersUseMonotonicClock() throws {
        let files = try Self.swiftFiles(under: "bitchat")
        let limiterFiles = files.filter { url in
            let name = url.lastPathComponent
            // BLELogRateLimiter throttles debug console logs only (non-security).
            return name.contains("Limiter") && name != "BLELogRateLimiter.swift"
        }
        #expect(limiterFiles.count >= 4, "Expected protocol rate limiter files in bitchat/")

        let wallClockRegex = try NSRegularExpression(pattern: #"\bDate\s*\(\s*\)|Date\.now\b"#)
        var offenders: [String] = []
        for file in limiterFiles {
            let source = try String(contentsOf: file, encoding: .utf8)
            let rel = Self.relativePath(of: file)
            if !source.contains("ContinuousClock") {
                offenders.append("\(rel): missing ContinuousClock monotonic timebase")
            }
            for line in try Self.readLines(at: file) where !line.waived {
                let trimmed = line.text.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//") else { continue }
                let range = NSRange(line.text.startIndex..., in: line.text)
                if wallClockRegex.firstMatch(in: line.text, range: range) != nil {
                    offenders.append("\(rel):\(line.number): wall-clock Date() in rate limiter: \(trimmed)")
                }
            }
        }

        #expect(
            offenders.isEmpty,
            "Protocol/security *Limiter*.swift files must use ContinuousClock so backward wall-clock jumps cannot stall refills or expiry (#2198, #2212): \(offenders)"
        )
    }

    // MARK: - 5. SSRF URL Filter & Default Nostr Relay Contracts (#2288, #3053)

    @Test("NostrRelayURL validates encodedHost rather than percent-decoded host")
    func nostrRelayURLUsesEncodedHost() throws {
        let urlFile = Self.repoRoot.appendingPathComponent("bitchat/Nostr/NostrRelayURL.swift")
        let source = try String(contentsOf: urlFile, encoding: .utf8)
        #expect(source.contains(".encodedHost"), "NostrRelayURL must read URLComponents.encodedHost so percent-encoded hostnames cannot bypass SSRF checks (#2288)")

        let rawHostAccess = try NSRegularExpression(pattern: #"\bcomponents\.host\b|\burl\.host\b"#)
        let lines = try Self.readLines(at: urlFile)
        var offenders: [String] = []
        for line in lines where !line.waived {
            let trimmed = line.text.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("//") else { continue }
            let range = NSRange(line.text.startIndex..., in: line.text)
            if rawHostAccess.firstMatch(in: line.text, range: range) != nil {
                offenders.append("\(line.relativePath):\(line.number): \(trimmed)")
            }
        }
        #expect(offenders.isEmpty, "Use encodedHost instead of percent-decoded .host in NostrRelayURL: \(offenders)")
    }

    @Test("Built-in Nostr default relays are valid unique wss:// URLs and exclude Tor-blocked hosts")
    func builtInDefaultRelaysAreValidAndTorCompatible() {
        let relays = NostrRelayManager.builtInRelays
        #expect(relays.count >= 3, "At least 3 built-in default relays are required for redundancy")

        let knownTorBlockedHosts: Set<String> = [
            "offchain.pub",
            "relay.offchain.pub",
            "nos.lol"
        ]
        var seenNormalized: Set<String> = []
        for raw in relays {
            #expect(raw.hasPrefix("wss://"), "Built-in relay must use TLS (wss://): \(raw)")
            let normalized = NostrRelayURL.normalized(raw)
            #expect(normalized != nil, "Built-in relay failed NostrRelayURL normalization: \(raw)")
            if let normalized {
                #expect(seenNormalized.insert(normalized).inserted, "Duplicate built-in relay: \(raw)")
            }
            if let host = URLComponents(string: raw)?.encodedHost?.lowercased() {
                #expect(!knownTorBlockedHosts.contains(host), "Built-in relay \(raw) is known to block Tor exit nodes (#3053)")
            }
        }
    }

    // MARK: - 6. Coordinator Context Protocol-Extension Empty Default Ratchet (#1958)

    /// Scans `extension <Name>Context { ... }` blocks for silent no-op default
    /// method bodies (`func ... {}`). In #1958, an empty default on
    /// `ChatTransportEventContext` hid a deleted `ChatViewModel` method so the
    /// app compiled while read-receipt retries silently did nothing.
    static func scanEmptyContextExtensionMethods(in source: String, file: String) throws -> [String] {
        let extHeaderRegex = try NSRegularExpression(pattern: #"^extension\s+[A-Za-z0-9_]*Context\s*\{"#)
        let emptyMethodRegex = try NSRegularExpression(pattern: #"\bfunc\s+[A-Za-z0-9_]+\b[^\n]*\{\s*\}"#)
        let lines = source.components(separatedBy: .newlines)

        var offenders: [String] = []
        var inContextExt = false
        var depth = 0

        for (idx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("//") { continue }
            let range = NSRange(trimmed.startIndex..., in: trimmed)

            if !inContextExt, extHeaderRegex.firstMatch(in: trimmed, range: range) != nil {
                inContextExt = true
                depth = line.filter { $0 == "{" }.count - line.filter { $0 == "}" }.count
                if depth <= 0 { inContextExt = false }
                continue
            }

            guard inContextExt else { continue }
            if !line.contains(waiver), emptyMethodRegex.firstMatch(in: trimmed, range: range) != nil {
                offenders.append("\(file):\(idx + 1): \(trimmed)")
            }
            depth += line.filter { $0 == "{" }.count - line.filter { $0 == "}" }.count
            if depth <= 0 {
                inContextExt = false
            }
        }
        return offenders
    }

    @Test("Coordinator Context protocol extensions do not add silent no-op default methods (#1958)")
    func coordinatorContextExtensionsDoNotAddEmptyDefaults() throws {
        // Exact per-file counts for existing legacy empty default methods.
        // ChatTransportEventCoordinator.swift is intentionally absent (ceiling 0, per #1958).
        let legacyBaselines: [String: Int] = [
            "bitchat/ViewModels/ChatGroupContext.swift": 5,
            "bitchat/ViewModels/ChatLiveVoiceContext.swift": 2,
            "bitchat/ViewModels/ChatMediaTransferContext.swift": 1,
            "bitchat/ViewModels/ChatPeerIdentityCoordinator.swift": 1,
            "bitchat/ViewModels/ChatPrivateConversationContext.swift": 6,
            "bitchat/ViewModels/ChatSharedContexts.swift": 1,
            "bitchat/ViewModels/ChatVerificationCoordinator.swift": 1,
            "bitchat/ViewModels/ChatVouchCoordinator.swift": 1,
            "bitchat/ViewModels/GeohashSubscriptionManager.swift": 1,
            "bitchat/ViewModels/NostrInboundPipeline.swift": 5
        ]

        var actualCounts: [String: Int] = [:]
        var offenders: [String] = []

        for file in try Self.swiftFiles(under: "bitchat/ViewModels") {
            let rel = Self.relativePath(of: file)
            let source = try String(contentsOf: file, encoding: .utf8)
            let hits = try Self.scanEmptyContextExtensionMethods(in: source, file: rel)
            if !hits.isEmpty {
                actualCounts[rel] = hits.count
            }
            let ceiling = legacyBaselines[rel] ?? 0
            if hits.count > ceiling {
                offenders.append("\(rel): found \(hits.count) empty default method(s) (ceiling \(ceiling)): \(hits)")
            }
        }

        let staleEntries = legacyBaselines.compactMap { path, ceiling -> String? in
            let actual = actualCounts[path] ?? 0
            return actual < ceiling ? "\(path) (baseline \(ceiling), actual \(actual))" : nil
        }

        #expect(
            offenders.isEmpty,
            "Do not add empty default methods in coordinator Context protocol extensions — missing ChatViewModel members must fail to compile (#1958): \(offenders)"
        )
        #expect(
            staleEntries.isEmpty,
            "Tighten legacy empty-context-default baselines for cleaned files: \(staleEntries)"
        )
    }

    // MARK: - 7. Tightening Per-File Ratchets (#2998, #2999, #3069)

    private static func verifyPerFileRatchet(
        files: [URL],
        baselines: [String: Int],
        skipFile: (String, String) -> Bool = { _, _ in false },
        matchesLine: (SourceLine) -> Bool
    ) throws -> (offenders: [String], stale: [String]) {
        var actualCounts: [String: Int] = [:]
        var offenders: [String] = []

        for file in files {
            let rel = relativePath(of: file)
            let source = try String(contentsOf: file, encoding: .utf8)
            if skipFile(rel, source) { continue }

            var hits: [String] = []
            for line in try readLines(at: file) where !line.waived {
                let trimmed = line.text.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//") else { continue }
                if matchesLine(line) {
                    hits.append("\(rel):\(line.number): \(trimmed)")
                }
            }
            if !hits.isEmpty {
                actualCounts[rel] = hits.count
            }
            let ceiling = baselines[rel] ?? 0
            if hits.count > ceiling {
                offenders.append("\(rel): found \(hits.count) (ceiling \(ceiling)) -> \(hits)")
            }
        }

        let stale = baselines.keys.sorted().compactMap { path -> String? in
            let ceiling = baselines[path] ?? 0
            let actual = actualCounts[path] ?? 0
            return actual < ceiling ? "\(path) (baseline \(ceiling), actual \(actual))" : nil
        }
        return (offenders, stale)
    }

    @Test("Production files tighten legacy NSLock/NSRecursiveLock/DispatchSemaphore counts toward Synchronization.Mutex")
    func legacyLocksDoNotExpandBeyondAuditedBaseline() throws {
        let auditedBaseline: [String: Int] = [
            "bitchat/Features/media/ImageDownsampler.swift": 2,
            "bitchat/Features/voice/VoiceRecorder.swift": 1,
            "bitchat/Nostr/NostrRelayInboundRouter.swift": 1,
            "bitchat/Services/BLE/BLEIncomingFileStore.swift": 1,
            "bitchat/Services/BLE/BLEMeshEngine.swift": 6,
            "bitchat/Services/BLE/BLEPrivateMediaReceiptStore.swift": 1,
            "bitchat/Services/BLE/BLEPrivateMediaSessionStore.swift": 1,
            "bitchat/Services/Courier/MessageOutboxStore.swift": 1,
            "bitchat/Services/Push/NotificationServiceProcessor+Locking.swift": 1,
            "bitchat/Services/Spam/SpamFilter.swift": 1
        ]

        let lockRegex = try NSRegularExpression(pattern: #"\b(?:NSLock|NSRecursiveLock|DispatchSemaphore)\s*\("#)
        let result = try Self.verifyPerFileRatchet(
            files: try Self.swiftFiles(under: "bitchat"),
            baselines: auditedBaseline,
            matchesLine: { line in
                let range = NSRange(line.text.startIndex..., in: line.text)
                return lockRegex.firstMatch(in: line.text, range: range) != nil
            }
        )

        #expect(
            result.offenders.isEmpty,
            "Prefer Synchronization.Mutex over NSLock/NSRecursiveLock/DispatchSemaphore in production code (#2998, #2999): \(result.offenders)"
        )
        #expect(
            result.stale.isEmpty,
            "Tighten legacy lock baselines for migrated files: \(result.stale)"
        )
    }

    @Test("Test suite tightens Thread.sleep / usleep counts")
    func testSuiteDoesNotAddNewBlockingSleeps() throws {
        let auditedBaseline: [String: Int] = [
            "bitchatTests/AppRuntimeLifecycleAndDeepLinkTests.swift": 1,
            "bitchatTests/BLEServiceCoreTests.swift": 1,
            "bitchatTests/ChatLiveVoiceCoordinatorTests.swift": 1,
            "bitchatTests/ChatMediaTransferCoordinatorContextTests.swift": 3,
            "bitchatTests/Noise/NoiseSessionConcurrencyTests.swift": 1,
            "bitchatTests/Services/TorManagerDiagnosticsTests.swift": 1,
            "bitchatTests/Simulation/SimulatedMeshTests.swift": 1,
            "bitchatTests/ViewModels/ChatViewModelEncryptedHistoryTests.swift": 1
        ]

        let sleepRegex = try NSRegularExpression(pattern: #"\b(?:Thread\.sleep|usleep)\s*\("#)
        let result = try Self.verifyPerFileRatchet(
            files: try Self.swiftFiles(under: "bitchatTests"),
            baselines: auditedBaseline,
            skipFile: { rel, _ in rel == "bitchatTests/RegressionGuardrailTests.swift" },
            matchesLine: { line in
                let range = NSRange(line.text.startIndex..., in: line.text)
                return sleepRegex.firstMatch(in: line.text, range: range) != nil
            }
        )

        #expect(
            result.offenders.isEmpty,
            "Do not use Thread.sleep or usleep in unit tests; inject a clock/scheduler or await deterministic signals: \(result.offenders)"
        )
        #expect(
            result.stale.isEmpty,
            "Tighten blocking-sleep test baselines for cleaned files: \(result.stale)"
        )
    }

    @Test("Test files isolate UserDefaults and NotificationCenter instead of mutating process-wide globals")
    func testFilesIsolateProcessWideDefaultsAndNotifications() throws {
        let auditedDefaultsBaseline: [String: Int] = [
            "bitchatTests/App/ObservableStoresAndViewDITests.swift": 1
        ]
        let auditedNotificationBaseline: [String: Int] = [
            "bitchatTests/AuditFixes/CashuAuditFixTests.swift": 1,
            "bitchatTests/Services/ColdLaunchUpgradeSafetyTests.swift": 2
        ]

        let testFiles = try Self.swiftFiles(under: "bitchatTests")
        let skipSharedGated: (String, String) -> Bool = { rel, source in
            rel == "bitchatTests/RegressionGuardrailTests.swift" || source.contains("SharedStateTestGate")
        }

        let defaultsResult = try Self.verifyPerFileRatchet(
            files: testFiles,
            baselines: auditedDefaultsBaseline,
            skipFile: skipSharedGated,
            matchesLine: { $0.text.contains("UserDefaults.standard") }
        )
        let notificationsResult = try Self.verifyPerFileRatchet(
            files: testFiles,
            baselines: auditedNotificationBaseline,
            skipFile: skipSharedGated,
            matchesLine: { $0.text.contains("NotificationCenter.default") }
        )

        #expect(
            defaultsResult.offenders.isEmpty && notificationsResult.offenders.isEmpty,
            "Inject isolated UserDefaults(suiteName:) and NotificationCenter() instances (or guard with SharedStateTestGate) so parallel tests never race (#3069): defaults=\(defaultsResult.offenders) notifications=\(notificationsResult.offenders)"
        )
        #expect(
            defaultsResult.stale.isEmpty && notificationsResult.stale.isEmpty,
            "Tighten test-isolation baselines for cleaned files: defaults=\(defaultsResult.stale) notifications=\(notificationsResult.stale)"
        )
    }

    // MARK: - 8. Scanner Self-Tests (verify guardrails catch pre-fix regression shapes)

    @Test("Guardrail scanners catch synthetic regressions and respect valid patterns")
    func guardrailScannersCatchSyntheticRegressions() throws {
        // Multi-line `.installTap(` (matches PTTCaptureEngine.swift:291 shape) + BGTaskScheduler.
        let badObjCCallback = """
        @MainActor
        final class Example {
            func start() {
                BGTaskScheduler.shared.register(forTaskWithIdentifier: "x", using: nil) { _ in }
                inputNode.installTap(
                    onBus: 0,
                    bufferSize: 1024,
                    format: nil,
                    block: { _, _ in }
                )
            }
        }
        """
        let badObjCResult = Self.scanObjCBackgroundCallbackIsolation(in: badObjCCallback, file: "Bad.swift")
        #expect(badObjCResult.matchedSites == 2)
        #expect(badObjCResult.offenders.count == 2)

        let goodObjCCallback = """
        @MainActor
        final class Example {
            private nonisolated static func register() {
                BGTaskScheduler.shared.register(forTaskWithIdentifier: "x", using: nil) { _ in }
            }
            private nonisolated func attach() {
                inputNode.installTap(
                    onBus: 0,
                    bufferSize: 1024,
                    format: nil,
                    block: { _, _ in }
                )
            }
        }
        """
        let goodObjCResult = Self.scanObjCBackgroundCallbackIsolation(in: goodObjCCallback, file: "Good.swift")
        #expect(goodObjCResult.matchedSites == 2)
        #expect(goodObjCResult.offenders.isEmpty)

        // Pre-#3072 NostrPeerRouteStore shape: even WITH `if Thread.isMainThread` inside `.sink`,
        // forming the sink inside `@MainActor init()` crashes on closure entry in Swift 6.
        let badNotifSink = """
        @MainActor
        final class RouteStore {
            init(center: NotificationCenter) {
                center.publisher(for: .someEvent)
                    .sink { _ in
                        if Thread.isMainThread {
                            MainActor.assumeIsolated { self.refresh() }
                        }
                    }
            }
        }
        """
        let badNotifResult = Self.scanNonisolatedNotificationPublisherSinks(in: badNotifSink, file: "Bad.swift")
        #expect(badNotifResult.offenders.count == 1)

        // Neighboring `.receive(on:)` must NOT exempt a subsequent chain.
        let neighborReceiveLeak = """
        @MainActor
        final class RouteStore {
            init(center: NotificationCenter) {
                center.publisher(for: .first)
                    .receive(on: DispatchQueue.main)
                    .sink { _ in }
                center.publisher(for: .second)
                    .sink { _ in }
            }
        }
        """
        let neighborResult = Self.scanNonisolatedNotificationPublisherSinks(in: neighborReceiveLeak, file: "Neighbor.swift")
        #expect(neighborResult.matchedChains == 2)
        #expect(neighborResult.offenders.count == 1)

        let goodNotifSink = """
        @MainActor
        final class RouteStore {
            private nonisolated static func subscribe(center: NotificationCenter) {
                center.publisher(for: .someEvent)
                    .sink { _ in }
            }
        }
        """
        #expect(Self.scanNonisolatedNotificationPublisherSinks(in: goodNotifSink, file: "Good.swift").offenders.isEmpty)

        // One-line `MainThreadDeinit.invalidate(a)` must NOT exempt a bare `.invalidate()` on the next line.
        let badDeinitAfterOneLiner = """
        final class Holder {
            var timer: Timer?
            var retryTimer: Timer?
            deinit {
                MainThreadDeinit.invalidate(timer)
                retryTimer?.invalidate()
            }
        }
        """
        #expect(Self.scanUnsafeDeinitInvalidations(in: badDeinitAfterOneLiner, file: "Bad.swift").count == 1)

        let goodDeinitBlock = """
        final class Holder {
            var timer: Timer?
            var displayLink: CADisplayLink?
            deinit {
                MainThreadDeinit.invalidate(timer)
                MainThreadDeinit.perform(with: displayLink) { link in
                    link.invalidate()
                }
            }
        }
        """
        #expect(Self.scanUnsafeDeinitInvalidations(in: goodDeinitBlock, file: "Good.swift").isEmpty)

        // Pre-#1958 empty default method inside protocol extension.
        let badContextExt = """
        extension ChatTransportEventContext {
            func retryPendingReadReceiptsIfViewing(peerIDAliases: [PeerID]) {}
        }
        """
        #expect(try Self.scanEmptyContextExtensionMethods(in: badContextExt, file: "BadContext.swift").count == 1)
    }
}
