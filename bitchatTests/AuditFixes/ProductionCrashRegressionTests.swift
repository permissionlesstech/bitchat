//
// ProductionCrashRegressionTests.swift
// bitchatTests
//
// Regression coverage for production Organizer crashes:
// 1. Invalidated URLSession NSGenericException ("Task created in a session
//    that has been invalidated") when TorURLSession.rebuild() / rotateSession()
//    races BoundedHTTPDataReader / NostrRelayConnection task creation.
// 2. Release builds that crash at launch without Swift field metadata.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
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

        let settledCount = await withTaskGroup(of: Int.self, returning: Int.self) { group in
            for i in 0..<40 {
                let req = request
                group.addTask {
                    do {
                        if i.isMultiple(of: 2) {
                            _ = try await BoundedHTTPDataReader.fetch(
                                request: req,
                                using: torSession,
                                context: .directory,
                                maximumBytes: 1024
                            )
                        } else {
                            _ = try await BoundedHTTPDataReader.fetchResponse(
                                request: req,
                                using: torSession,
                                context: .push,
                                maximumBytes: 1024
                            )
                        }
                        return 1
                    } catch {
                        return 1
                    }
                }
            }
            var total = 0
            for await value in group {
                total += value
            }
            return total
        }

        await mutator.value
        #expect(settledCount == 40)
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

    /// No CI job starts the Release app, so this test reads its settings.
    /// SwiftUI needs the field metadata of every view: at level `none`, the app
    /// crashed at launch (#1923, fixed in #1925). At level `without-names`, it
    /// crashed on iOS 17.0-17.3 (#2798).
    @Test("Release build keeps the Swift field metadata that its minimum iOS version needs")
    func releaseBuildKeepsSwiftFieldMetadata() throws {
        let release = try String(
            contentsOf: Self.repoRoot.appendingPathComponent("Configs/Release.xcconfig"),
            encoding: .utf8
        )
        let project = try String(
            contentsOf: Self.repoRoot.appendingPathComponent("bitchat.xcodeproj/project.pbxproj"),
            encoding: .utf8
        )
        let minimum = try #require(release.firstMatch(of: #/IPHONEOS_DEPLOYMENT_TARGET = ([0-9.]+)/#)?.1)
        let needsNames = minimum.compare("17.4", options: .numeric) == .orderedAscending

        for line in (release + project).components(separatedBy: .newlines)
        where line.contains("SWIFT_REFLECTION_METADATA_LEVEL") {
            #expect(!line.contains("none"), "Without field metadata, the Release app crashes at launch")
            #expect(!needsNames || !line.contains("without-names"), "Without field names, iOS \(minimum) crashes")
        }
    }
}
