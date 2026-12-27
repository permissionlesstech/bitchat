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

    // MARK: - 1. Swift 6 Off-Main Callback Safety (#3072)

    /// `BGTaskScheduler.shared.register(` and `AVAudioInputNode.installTap(onBus:`
    /// take non-`@Sendable` Objective-C closures that the OS invokes on background
    /// queues (BackgroundTasks serial queue / CoreAudio real-time render thread).
    /// Calling them from a `@MainActor` context causes Swift 6 to synthesize a
    /// main-actor isolation assertion on the closure and crash with
    /// `_dispatch_assert_queue_fail`.
    static func scanObjCBackgroundCallbackIsolation(in source: String, file: String) -> [String] {
        let lines = source.components(separatedBy: .newlines)
        var offenders: [String] = []
        let targetTokens = ["BGTaskScheduler.shared.register(", "installTap(onBus:"]

        for (idx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("//") else { continue }
            guard targetTokens.contains(where: { line.contains($0) }) else { continue }
            if line.contains(waiver) { continue }

            // Walk upward to the enclosing `func` declaration and verify it is `nonisolated`.
            var enclosingFuncLine: String?
            var back = idx
            while back >= 0 {
                let candidate = lines[back].trimmingCharacters(in: .whitespaces)
                if candidate.contains(waiver) {
                    enclosingFuncLine = "nonisolated"
                    break
                }
                if candidate.contains("func ") && !candidate.hasPrefix("//") {
                    enclosingFuncLine = candidate
                    // Also check one line above for standalone `nonisolated` modifier.
                    if back > 0, lines[back - 1].trimmingCharacters(in: .whitespaces) == "nonisolated" {
                        enclosingFuncLine = "nonisolated " + candidate
                    }
                    break
                }
                back -= 1
            }

            let isNonisolated = enclosingFuncLine?.contains("nonisolated") == true
            if !isNonisolated {
                offenders.append("\(file):\(idx + 1): \(trimmed)")
            }
        }
        return offenders
    }

    @Test("ObjC background callback APIs (BGTaskScheduler.register, installTap) are called only from nonisolated functions")
    func objcBackgroundCallbacksAreNonisolated() throws {
        let files = try Self.swiftFiles(under: "bitchat")
        #expect(!files.isEmpty)
        var offenders: [String] = []
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            offenders.append(contentsOf: Self.scanObjCBackgroundCallbackIsolation(in: source, file: Self.relativePath(of: file)))
        }
        #expect(
            offenders.isEmpty,
            "BGTaskScheduler.shared.register and installTap(onBus:) must be invoked from a `nonisolated` function so Swift 6 does not infer @MainActor on their ObjC callbacks (#3072): \(offenders)"
        )
    }

    /// Calling `MainActor.assumeIsolated` inside a `NotificationCenter.publisher(for:).sink`
    /// closure without `.receive(on: DispatchQueue.main)` or a `Thread.isMainThread`
    /// guard crashes under Swift 6 whenever that notification is posted off-main (#3072).
    static func scanUnguardedNotificationPublisherAssumeIsolated(in source: String, file: String) -> [String] {
        let lines = source.components(separatedBy: .newlines)
        var offenders: [String] = []
        for (idx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("//"),
                  trimmed.contains("MainActor.assumeIsolated"),
                  !line.contains(waiver) else { continue }
            let start = max(0, idx - 8)
            let window = lines[start...idx].joined(separator: "\n")
            guard window.contains(".publisher(for:") else { continue }
            let hasReceiveOnMain = window.contains("receive(on: DispatchQueue.main)")
                || window.contains("receive(on: RunLoop.main)")
            let hasMainThreadGuard = window.contains("Thread.isMainThread")
            if !hasReceiveOnMain && !hasMainThreadGuard {
                offenders.append("\(file):\(idx + 1): \(trimmed)")
            }
        }
        return offenders
    }

    @Test("NotificationCenter publisher sinks never call MainActor.assumeIsolated without a main-thread hop or guard")
    func notificationPublisherSinksGuardMainActorAssumeIsolated() throws {
        let files = try Self.swiftFiles(under: "bitchat")
        var offenders: [String] = []
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            offenders.append(contentsOf: Self.scanUnguardedNotificationPublisherAssumeIsolated(in: source, file: Self.relativePath(of: file)))
        }
        #expect(
            offenders.isEmpty,
            "NotificationCenter.publisher(for:).sink must hop to DispatchQueue.main or check Thread.isMainThread before MainActor.assumeIsolated (#3072): \(offenders)"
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

            if trimmed.contains("MainThreadDeinit.") {
                insideMainThreadDeinit = true
                mainThreadDeinitDepth = braceDepth + opens - closes
            } else if insideMainThreadDeinit {
                let nextDepth = braceDepth + opens - closes
                if nextDepth < mainThreadDeinitDepth {
                    insideMainThreadDeinit = false
                }
            }

            if trimmed.contains(".invalidate()"),
               !insideMainThreadDeinit,
               !trimmed.contains("MainThreadDeinit"),
               !line.contains(waiver) {
                offenders.append("\(file):\(idx + 1): \(trimmed)")
            }

            braceDepth += opens - closes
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

    // MARK: - 3. Panic Wipe & Persistent File Store Completeness (#2335, #2431, #2459, #2557)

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
            // Map nested singleton type names like `ImageDownsampler.DownsampledCache` -> `ImageDownsampler`
            return raw.split(separator: ".").first.map(String.init) ?? raw
        }
        #expect(!conformedTypes.isEmpty)

        // Extract body of `builtInParticipants()`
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
    func allPersistentFileStoresAreCoveredByPanicWipe() throws {
        let registrySource = try String(
            contentsOf: Self.repoRoot.appendingPathComponent("bitchat/Services/PanicWipeRegistry.swift"),
            encoding: .utf8
        )
        let panicWipeSource = try String(
            contentsOf: Self.repoRoot.appendingPathComponent("bitchat/ViewModels/Extensions/ChatViewModel+PanicWipe.swift"),
            encoding: .utf8
        )

        // Non-singleton persistent stores whose wipe runs through an owning coordinator/service
        // already verified in PanicWipeRegistry.swift or ChatViewModel+PanicWipe.swift.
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

        // Confirm every mapped wipe hook still exists in PanicWipeRegistry or ChatViewModel+PanicWipe.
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
            "New persistent store file(s) using AppSupportFileStore/SealedFileStore must conform to PanicWipeable and register in PanicWipeRegistry (or wire an explicit wipe in ChatViewModel+PanicWipe and register here): \(uncovered)"
        )
    }

    // MARK: - 4. Monotonic Clock Rate-Limiter Contract (#2100, #2102, #2198, #2199, #2212)

    @Test("Security and protocol rate limiters use ContinuousClock instead of wall-clock Date")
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
            "Protocol/security rate limiters must use ContinuousClock so backward wall-clock jumps cannot stall refills or expiry (#2198, #2212): \(offenders)"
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

    // MARK: - 6. Coordinator Context No-Op Default Contract (#1958)

    @Test("Coordinator context structs do not define silent empty closure defaults")
    func coordinatorContextsDoNotHaveEmptyClosureDefaults() throws {
        let files = try Self.swiftFiles(under: "bitchat/ViewModels")
            .filter { $0.lastPathComponent.contains("Context") }
        #expect(!files.isEmpty, "Expected coordinator context files in bitchat/ViewModels")

        let emptyDefaultRegex = try NSRegularExpression(pattern: #"=\s*\{\s*\}"#)
        var offenders: [String] = []
        for file in files {
            for line in try Self.readLines(at: file) where !line.waived {
                let trimmed = line.text.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//") else { continue }
                let range = NSRange(line.text.startIndex..., in: line.text)
                if emptyDefaultRegex.firstMatch(in: line.text, range: range) != nil {
                    offenders.append("\(line.relativePath):\(line.number): \(trimmed)")
                }
            }
        }
        #expect(
            offenders.isEmpty,
            "Coordinator context structs must require explicit dependency wiring instead of silent `= {}` no-op defaults (#1958): \(offenders)"
        )
    }

    // MARK: - 7. Synchronization.Mutex Ratchet (#2998, #2999, #3085)

    @Test("New production files use Synchronization.Mutex instead of legacy NSLock or DispatchSemaphore")
    func legacyLocksDoNotExpandBeyondAuditedBaseline() throws {
        // Legacy files remaining after Wave 4.1's Mutex migration. Shrink this
        // set as each file migrates; never add new files without a strong reason.
        let auditedBaseline: Set<String> = [
            "bitchat/Features/media/ImageDownsampler.swift",
            "bitchat/Features/voice/VoiceRecorder.swift",
            "bitchat/Nostr/NostrRelayInboundRouter.swift",
            "bitchat/Services/BLE/BLEIncomingFileStore.swift",
            "bitchat/Services/BLE/BLEMeshEngine.swift",
            "bitchat/Services/BLE/BLEPrivateMediaReceiptStore.swift",
            "bitchat/Services/BLE/BLEPrivateMediaSessionStore.swift",
            "bitchat/Services/Courier/MessageOutboxStore.swift",
            "bitchat/Services/Push/NotificationServiceProcessor+Locking.swift",
            "bitchat/Services/Spam/SpamFilter.swift"
        ]

        let lockRegex = try NSRegularExpression(pattern: #"\b(?:NSLock|NSRecursiveLock|DispatchSemaphore)\s*\("#)
        var offenders: [String] = []
        for file in try Self.swiftFiles(under: "bitchat") {
            let rel = Self.relativePath(of: file)
            if auditedBaseline.contains(rel) { continue }
            for line in try Self.readLines(at: file) where !line.waived {
                let trimmed = line.text.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//") else { continue }
                let range = NSRange(line.text.startIndex..., in: line.text)
                if lockRegex.firstMatch(in: line.text, range: range) != nil {
                    offenders.append("\(rel):\(line.number): \(trimmed)")
                }
            }
        }

        #expect(
            offenders.isEmpty,
            "Prefer Synchronization.Mutex over NSLock/NSRecursiveLock/DispatchSemaphore in new production code (#2998, #2999): \(offenders)"
        )
    }

    // MARK: - 8. Singleton `.shared` Init Cycle Detection (#1343)

    /// Detects direct circular `.shared` dependencies inside `static let shared = ...`
    /// initializers (the recursive `dispatch_once` launch crash fixed in #1343).
    static func detectSharedInitCycles(edges: [String: Set<String>]) -> [[String]] {
        var cycles: [[String]] = []
        var visited: Set<String> = []
        var stack: [String] = []
        var onStack: Set<String> = []

        func dfs(_ node: String) {
            visited.insert(node)
            stack.append(node)
            onStack.insert(node)
            for neighbor in (edges[node] ?? []).sorted() {
                if onStack.contains(neighbor), let idx = stack.firstIndex(of: neighbor) {
                    cycles.append(Array(stack[idx...]) + [neighbor])
                } else if !visited.contains(neighbor) {
                    dfs(neighbor)
                }
            }
            stack.removeLast()
            onStack.remove(node)
        }

        for node in edges.keys.sorted() where !visited.contains(node) {
            dfs(node)
        }
        return cycles
    }

    @Test("Singleton .shared initializers have no circular dependency cycles")
    func singletonSharedInitializersAreAcyclic() throws {
        let files = try Self.swiftFiles(under: "bitchat")
        let sharedDeclRegex = try NSRegularExpression(pattern: #"\bstatic\s+let\s+shared\b"#)
        let typeDeclRegex = try NSRegularExpression(pattern: #"\b(?:final\s+)?(?:class|struct|actor|enum)\s+([A-Za-z0-9_]+)\b"#)
        let sharedRefRegex = try NSRegularExpression(pattern: #"\b([A-Z][A-Za-z0-9_]*)\.shared\b"#)

        // Track direct `.shared` references inside single-line or multi-line `static let shared = ...` expressions.
        var edges: [String: Set<String>] = [:]
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: .newlines)
            var currentType: String?
            for (idx, line) in lines.enumerated() {
                let range = NSRange(line.startIndex..., in: line)
                if let typeMatch = typeDeclRegex.firstMatch(in: line, range: range),
                   let r = Range(typeMatch.range(at: 1), in: line) {
                    currentType = String(line[r])
                }
                guard let owner = currentType,
                      sharedDeclRegex.firstMatch(in: line, range: range) != nil else { continue }
                // Scan the initializer expression (up to 15 lines or until balanced parens).
                var parenDepth = 0
                var seenOpen = false
                for offset in 0..<min(15, lines.count - idx) {
                    let exprLine = lines[idx + offset]
                    let exprTrimmed = exprLine.trimmingCharacters(in: .whitespaces)
                    if exprTrimmed.hasPrefix("//") { continue }
                    // Ignore lazy closures `{ ... }` which do not execute synchronously during `dispatch_once`.
                    if exprLine.contains("{") && !exprLine.contains("}()") {
                        break
                    }
                    let exprRange = NSRange(exprLine.startIndex..., in: exprLine)
                    for ref in sharedRefRegex.matches(in: exprLine, range: exprRange) {
                        if let r = Range(ref.range(at: 1), in: exprLine) {
                            let target = String(exprLine[r])
                            if target != owner {
                                edges[owner, default: []].insert(target)
                            }
                        }
                    }
                    for ch in exprLine {
                        if ch == "(" { parenDepth += 1; seenOpen = true }
                        if ch == ")" { parenDepth -= 1 }
                    }
                    if seenOpen && parenDepth <= 0 { break }
                }
            }
        }

        let cycles = Self.detectSharedInitCycles(edges: edges)
        #expect(
            cycles.isEmpty,
            "Circular .shared singleton initialization causes a recursive dispatch_once crash at launch (#1343): \(cycles)"
        )
    }

    // MARK: - 9. Parallel Test Isolation Ratchet (#3069, #2813, #2810, #741)

    @Test("New test files do not call Thread.sleep or usleep")
    func testSuiteDoesNotAddNewBlockingSleeps() throws {
        // Audited existing files using brief sleep in concurrency/IO stress tests.
        let auditedBaseline: Set<String> = [
            "bitchatTests/AppRuntimeLifecycleAndDeepLinkTests.swift",
            "bitchatTests/BLEServiceCoreTests.swift",
            "bitchatTests/ChatLiveVoiceCoordinatorTests.swift",
            "bitchatTests/ChatMediaTransferCoordinatorContextTests.swift",
            "bitchatTests/Noise/NoiseSessionConcurrencyTests.swift",
            "bitchatTests/Services/TorManagerDiagnosticsTests.swift",
            "bitchatTests/Simulation/SimulatedMeshTests.swift",
            "bitchatTests/ViewModels/ChatViewModelEncryptedHistoryTests.swift"
        ]

        let sleepRegex = try NSRegularExpression(pattern: #"\b(?:Thread\.sleep|usleep)\s*\("#)
        var offenders: [String] = []
        for file in try Self.swiftFiles(under: "bitchatTests") {
            let rel = Self.relativePath(of: file)
            if rel == "bitchatTests/RegressionGuardrailTests.swift" || auditedBaseline.contains(rel) {
                continue
            }
            for line in try Self.readLines(at: file) where !line.waived {
                let trimmed = line.text.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//") else { continue }
                let range = NSRange(line.text.startIndex..., in: line.text)
                if sleepRegex.firstMatch(in: line.text, range: range) != nil {
                    offenders.append("\(rel):\(line.number): \(trimmed)")
                }
            }
        }

        #expect(
            offenders.isEmpty,
            "Do not use Thread.sleep or usleep in unit tests; inject a clock/scheduler or await deterministic signals: \(offenders)"
        )
    }

    @Test("New test files isolate UserDefaults and NotificationCenter instead of mutating process-wide globals")
    func newTestFilesIsolateProcessWideDefaultsAndNotifications() throws {
        // Legacy test files that serialize via SharedStateTestGate or restore standard globals.
        let auditedDefaultsBaseline: Set<String> = [
            "bitchatTests/App/ObservableStoresAndViewDITests.swift",
            "bitchatTests/AppArchitectureTests.swift",
            "bitchatTests/AuditFixes/Tier1BurnDownFixTests.swift",
            "bitchatTests/ChatViewModelTests.swift",
            "bitchatTests/PostExpiryTests.swift",
            "bitchatTests/PrivateConversationModelTests.swift",
            "bitchatTests/Services/BridgeDropDedupStoreTests.swift"
        ]
        let auditedNotificationBaseline: Set<String> = [
            "bitchatTests/AppArchitectureTests.swift",
            "bitchatTests/AuditFixes/CashuAuditFixTests.swift",
            "bitchatTests/CommandProcessorTests.swift",
            "bitchatTests/PeerListModelTests.swift",
            "bitchatTests/PrivateConversationModelTests.swift",
            "bitchatTests/Services/ColdLaunchUpgradeSafetyTests.swift",
            "bitchatTests/Services/UnifiedPeerServiceTests.swift",
            "bitchatTests/ViewModels/ChatViewModelEncryptedHistoryTests.swift"
        ]

        var offenders: [String] = []
        for file in try Self.swiftFiles(under: "bitchatTests") {
            let rel = Self.relativePath(of: file)
            if rel == "bitchatTests/RegressionGuardrailTests.swift" { continue }
            let source = try String(contentsOf: file, encoding: .utf8)
            let usesSharedGate = source.contains("SharedStateTestGate")
            for line in try Self.readLines(at: file) where !line.waived {
                let trimmed = line.text.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//") else { continue }
                if !auditedDefaultsBaseline.contains(rel), !usesSharedGate, line.text.contains("UserDefaults.standard") {
                    offenders.append("\(rel):\(line.number): unisolated UserDefaults.standard")
                }
                if !auditedNotificationBaseline.contains(rel), !usesSharedGate, line.text.contains("NotificationCenter.default") {
                    offenders.append("\(rel):\(line.number): unisolated NotificationCenter.default")
                }
            }
        }

        #expect(
            offenders.isEmpty,
            "Inject isolated UserDefaults(suiteName:) and NotificationCenter() instances (or guard with SharedStateTestGate) so parallel tests never race (#3069): \(offenders)"
        )
    }

    // MARK: - 10. Scanner Self-Tests (verify guardrails catch synthetic regressions)

    @Test("Guardrail scanners catch synthetic regressions and respect valid patterns")
    func guardrailScannersCatchSyntheticRegressions() {
        let badObjCCallback = """
        @MainActor
        final class Example {
            func start() {
                BGTaskScheduler.shared.register(forTaskWithIdentifier: "x", using: nil) { _ in }
                inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { _, _ in }
            }
        }
        """
        #expect(Self.scanObjCBackgroundCallbackIsolation(in: badObjCCallback, file: "Bad.swift").count == 2)

        let goodObjCCallback = """
        @MainActor
        final class Example {
            private nonisolated static func register() {
                BGTaskScheduler.shared.register(forTaskWithIdentifier: "x", using: nil) { _ in }
            }
            private nonisolated func attach() {
                inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { _, _ in }
            }
        }
        """
        #expect(Self.scanObjCBackgroundCallbackIsolation(in: goodObjCCallback, file: "Good.swift").isEmpty)

        let badNotifSink = """
        notificationCenter.publisher(for: .someEvent)
            .sink { _ in
                MainActor.assumeIsolated { self.refresh() }
            }
        """
        #expect(Self.scanUnguardedNotificationPublisherAssumeIsolated(in: badNotifSink, file: "Bad.swift").count == 1)

        let goodNotifSink = """
        notificationCenter.publisher(for: .someEvent)
            .receive(on: DispatchQueue.main)
            .sink { _ in
                MainActor.assumeIsolated { self.refresh() }
            }
        """
        #expect(Self.scanUnguardedNotificationPublisherAssumeIsolated(in: goodNotifSink, file: "Good.swift").isEmpty)

        let badDeinit = """
        final class Holder {
            var timer: Timer?
            deinit {
                timer?.invalidate()
            }
        }
        """
        #expect(Self.scanUnsafeDeinitInvalidations(in: badDeinit, file: "Bad.swift").count == 1)

        let goodDeinit = """
        final class Holder {
            var timer: Timer?
            deinit {
                MainThreadDeinit.invalidate(timer)
            }
        }
        """
        #expect(Self.scanUnsafeDeinitInvalidations(in: goodDeinit, file: "Good.swift").isEmpty)

        let cyclicEdges: [String: Set<String>] = [
            "ServiceA": ["ServiceB"],
            "ServiceB": ["ServiceA"]
        ]
        #expect(!Self.detectSharedInitCycles(edges: cyclicEdges).isEmpty)
        let acyclicEdges: [String: Set<String>] = [
            "ServiceA": ["ServiceB"],
            "ServiceB": []
        ]
        #expect(Self.detectSharedInitCycles(edges: acyclicEdges).isEmpty)
    }
}
