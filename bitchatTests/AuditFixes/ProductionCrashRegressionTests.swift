//
// ProductionCrashRegressionTests.swift
// bitchatTests
//
// Regression coverage for production Organizer crashes:
// 1. Invalidated URLSession NSGenericException ("Task created in a session
//    that has been invalidated") when TorURLSession.rebuild() / rotateSession()
//    races BoundedHTTPDataReader / NostrRelayConnection task creation.
// 2. iOS 17.0-17.3 Combine ObservableObject.objectWillChange EXC_BREAKPOINT
//    when Release builds strip Swift reflection metadata names.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import os
import Testing
@testable import Tor
@testable import bitchat

@Suite("Production Crash Regressions", .serialized)
struct ProductionCrashRegressionTests {
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // AuditFixes
        .deletingLastPathComponent()  // bitchatTests
        .deletingLastPathComponent()  // repo root

    @Test("BoundedHTTPDataReader survives concurrent TorURLSession invalidations without crashing or hanging")
    func boundedHTTPDataReaderSurvivesConcurrentTorSessionRebuilds() async throws {
        let torSession = TorURLSession(socksHost: "127.0.0.1", socksPort: 1, maxCachedGeoSessions: 2)
        defer { torSession.rebuild() }

        var request = URLRequest(url: try #require(URL(string: "https://127.0.0.1:1/relays.csv")))
        request.timeoutInterval = 2

        let mutator = Task.detached {
            for step in 0..<60 {
                if step.isMultiple(of: 2) {
                    torSession.rebuild()
                } else {
                    torSession.rotateSession(for: .directory)
                }
                await Task.yield()
            }
        }

        // A task group would wait for a stuck reader even after its deadline expired.
        let pending = OSAllocatedUnfairLock(initialState: Set(0..<40))
        let readers = (0..<40).map { i in
            Task.detached { [request] in
                defer { pending.withLock { _ = $0.remove(i) } }
                // Connection errors and cancellations are expected. Every reader must settle.
                if i.isMultiple(of: 2) {
                    _ = try? await BoundedHTTPDataReader.fetch(
                        request: request,
                        using: torSession,
                        context: .directory,
                        maximumBytes: 1024
                    )
                } else {
                    _ = try? await BoundedHTTPDataReader.fetchResponse(
                        request: request,
                        using: torSession,
                        context: .push,
                        maximumBytes: 1024
                    )
                }
            }
        }
        defer { readers.forEach { $0.cancel() } }

        await mutator.value
        let settled = await TestHelpers.waitUntil { pending.withLock { $0.isEmpty } }
        let missing = pending.withLock { $0.sorted() }
        #expect(settled, "Unsettled reader indices: \(missing)")
    }

    @Test("BoundedHTTPDataReader requireTorProxy fails closed in direct mode")
    func boundedHTTPDataReaderRequireTorProxyFailsClosedInDirectMode() async throws {
        let torSession = TorURLSession(socksHost: "127.0.0.1", socksPort: 1)
        defer { torSession.rebuild() }
        torSession.setProxyMode(useTor: false)

        let request = URLRequest(url: try #require(URL(string: "https://127.0.0.1:1/revoke")))
        do {
            _ = try await BoundedHTTPDataReader.fetchResponse(
                request: request,
                using: torSession,
                context: .push,
                maximumBytes: 1024,
                requireTorProxy: true
            )
            Issue.record("Expected URLError(.networkConnectionLost) when Tor proxy mode is off")
        } catch let error as URLError {
            #expect(error.code == .networkConnectionLost)
        }
    }

    @Test("Production code does not call TorURLSession.session(for:) directly outside Tor package")
    func productionCodeAvoidsDirectTorURLSessionLookups() throws {
        let appSourcesRoot = Self.repoRoot.appendingPathComponent("bitchat")
        let enumerator = FileManager.default.enumerator(
            at: appSourcesRoot,
            includingPropertiesForKeys: nil
        )
        var offenders: [String] = []
        while let url = enumerator?.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            let contents = try String(contentsOf: url, encoding: .utf8)
            for (index, line) in contents.components(separatedBy: .newlines).enumerated() {
                if line.contains("TorURLSession.shared.session(") || line.contains("torURLSession.session(") {
                    offenders.append("\(url.lastPathComponent):\(index + 1): \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        #expect(
            offenders.isEmpty,
            "Use TorURLSession.dataTask(for:with:delegate:), torOnlyDataTask(for:with:delegate:), or webSocketTask(for:with:) instead of .session(for:) to avoid racing rebuild(): \(offenders)"
        )
    }

    @Test("Release build keeps full Swift reflection metadata while iOS deployment target is below 17.4")
    func releaseBuildPreservesSwiftReflectionMetadataForIOS17Compatibility() throws {
        let releaseConfig = try String(
            contentsOf: Self.repoRoot.appendingPathComponent("Configs/Release.xcconfig"),
            encoding: .utf8
        )
        let targetLine = releaseConfig
            .components(separatedBy: .newlines)
            .first { $0.trimmingCharacters(in: .whitespaces).hasPrefix("IPHONEOS_DEPLOYMENT_TARGET") }
        let rawTarget = try #require(targetLine?.split(separator: "=").last)
            .trimmingCharacters(in: .whitespaces)
        let components = rawTarget.split(separator: ".").compactMap { Int($0) }
        let major = components.first ?? 0
        let minor = components.count > 1 ? components[1] : 0
        let supportsPre174 = major < 17 || (major == 17 && minor < 4)

        guard supportsPre174 else { return }

        let pbxproj = try String(
            contentsOf: Self.repoRoot.appendingPathComponent("bitchat.xcodeproj/project.pbxproj"),
            encoding: .utf8
        )
        let strippedPatterns = [
            "SWIFT_REFLECTION_METADATA_LEVEL = none",
            "SWIFT_REFLECTION_METADATA_LEVEL = \"none\"",
            "SWIFT_REFLECTION_METADATA_LEVEL = without-names",
            "SWIFT_REFLECTION_METADATA_LEVEL = \"without-names\""
        ]
        for pattern in strippedPatterns {
            #expect(
                !pbxproj.contains(pattern),
                "Stripping Swift reflection metadata (\(pattern)) crashes Combine ObservableObject.objectWillChange on iOS 17.0-17.3"
            )
            #expect(
                !releaseConfig.contains(pattern),
                "Release.xcconfig must not strip Swift reflection metadata (\(pattern)) while targeting iOS \(rawTarget)"
            )
        }
        #expect(
            pbxproj.contains("SWIFT_REFLECTION_METADATA_LEVEL = all;"),
            "Release configuration in project.pbxproj should explicitly set SWIFT_REFLECTION_METADATA_LEVEL = all;"
        )
    }
}
