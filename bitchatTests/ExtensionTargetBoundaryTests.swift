//
// ExtensionTargetBoundaryTests.swift
// bitchatTests
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import Testing

struct ExtensionTargetBoundaryTests {
    /// Local Swift package modules available in `Package.swift`'s main `bitchat` target.
    /// App-extension targets in `bitchat.xcodeproj` link only a strict subset (or none)
    /// of these products, so `swift test` must reject unlinked package imports in any
    /// Swift file shared with an app extension.
    private static let workspaceLocalPackageModules: Set<String> = [
        "BitFoundation",
        "BitLogger",
        "BitNostrCore",
        "BitSecp256k1",
        "Tor"
    ]

    private struct ExtensionTargetSpec {
        let name: String
        let allowedLocalModules: Set<String>
        let swiftFileRelativePaths: [String]
    }

    @Test func appExtensionSwiftSourcesOnlyImportLinkedLocalPackages() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // bitchatTests
            .deletingLastPathComponent() // repo root

        let specs = try Self.loadAppExtensionSpecs(repoRoot: repoRoot)
        let byName = Dictionary(uniqueKeysWithValues: specs.map { ($0.name, $0) })

        let nse = try #require(byName["bitchatNotificationServiceExtension"])
        #expect(nse.allowedLocalModules == ["BitNostrCore", "BitSecp256k1"])
        #expect(nse.swiftFileRelativePaths.contains("bitchatNotificationServiceExtension/NotificationService.swift"))
        #expect(nse.swiftFileRelativePaths.contains("bitchat/Services/Push/NotificationServiceProcessor.swift"))

        let share = try #require(byName["bitchatShareExtension"])
        #expect(share.allowedLocalModules.isEmpty)
        #expect(share.swiftFileRelativePaths.contains("bitchatShareExtension/ShareViewController.swift"))
        #expect(share.swiftFileRelativePaths.contains("bitchat/Services/SharedContentHandoff.swift"))

        for spec in specs {
            #expect(!spec.swiftFileRelativePaths.isEmpty, "\(spec.name) resolved no Swift sources")

            for relativePath in spec.swiftFileRelativePaths {
                let fileURL = repoRoot.appendingPathComponent(relativePath)
                let source = try String(contentsOf: fileURL, encoding: .utf8)
                let violations = Self.forbiddenLocalImports(
                    in: source,
                    allowedLocalModules: spec.allowedLocalModules
                )
                #expect(
                    violations.isEmpty,
                    "\(relativePath) is compiled into \(spec.name) and imports unlinked local package(s): \(violations.joined(separator: ", "))"
                )
            }
        }
    }

    @Test func detectsForbiddenLocalImportsAndIgnoresCommentsAndStrings() {
        let sample = """
        // import BitFoundation
        /*
         import BitLogger
         /* nested import Tor */
        */
        import Foundation
        import BitSecp256k1
        @preconcurrency import UserNotifications
        @testable import BitFoundation
        #if DEBUG
        internal import struct BitLogger.SecureLogger
        #endif
        let note = "import Tor"
        let block = \"\"\"
        import Tor
        \"\"\"
        """

        let modules = Self.importedModules(in: sample)
        #expect(modules == ["Foundation", "BitSecp256k1", "UserNotifications", "BitFoundation", "BitLogger"])
        #expect(
            Self.forbiddenLocalImports(in: sample, allowedLocalModules: ["BitSecp256k1"])
                == ["BitFoundation", "BitLogger"]
        )
        #expect(
            Self.forbiddenLocalImports(in: sample, allowedLocalModules: [])
                == ["BitFoundation", "BitLogger", "BitSecp256k1"]
        )
    }

    // MARK: - Xcode Project Graph Reader

    private static func forbiddenLocalImports(
        in source: String,
        allowedLocalModules: Set<String>
    ) -> [String] {
        let forbidden = workspaceLocalPackageModules.subtracting(allowedLocalModules)
        return importedModules(in: source).intersection(forbidden).sorted()
    }

    private static func loadAppExtensionSpecs(repoRoot: URL) throws -> [ExtensionTargetSpec] {
        let pbxprojURL = repoRoot
            .appendingPathComponent("bitchat.xcodeproj")
            .appendingPathComponent("project.pbxproj")
        let data = try Data(contentsOf: pbxprojURL)
        let plist = try #require(
            PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        )
        let objects = try #require(plist["objects"] as? [String: [String: Any]])

        var rootGroupPaths: [String: String] = [:]
        for (id, obj) in objects where (obj["isa"] as? String) == "PBXFileSystemSynchronizedRootGroup" {
            if let path = obj["path"] as? String {
                rootGroupPaths[id] = path
            }
        }

        var exceptionsByTarget: [String: [(rootPath: String, entries: [String])]] = [:]
        for (groupID, obj) in objects where (obj["isa"] as? String) == "PBXFileSystemSynchronizedRootGroup" {
            guard let rootPath = rootGroupPaths[groupID],
                  let exceptionIDs = obj["exceptions"] as? [String] else {
                continue
            }
            for excID in exceptionIDs {
                guard let excObj = objects[excID],
                      (excObj["isa"] as? String) == "PBXFileSystemSynchronizedBuildFileExceptionSet",
                      let targetID = excObj["target"] as? String,
                      let entries = excObj["membershipExceptions"] as? [String] else {
                    continue
                }
                exceptionsByTarget[targetID, default: []].append((rootPath: rootPath, entries: entries))
            }
        }

        var specs: [ExtensionTargetSpec] = []
        for (targetID, obj) in objects where (obj["isa"] as? String) == "PBXNativeTarget" {
            guard (obj["productType"] as? String) == "com.apple.product-type.app-extension",
                  let name = obj["name"] as? String else {
                continue
            }

            let depIDs = obj["packageProductDependencies"] as? [String] ?? []
            var allowedLocalModules: Set<String> = []
            for depID in depIDs {
                if let productName = objects[depID]?["productName"] as? String,
                   workspaceLocalPackageModules.contains(productName) {
                    allowedLocalModules.insert(productName)
                }
            }

            let directGroupIDs = Set(obj["fileSystemSynchronizedGroups"] as? [String] ?? [])
            var directGroupPaths: Set<String> = []
            var excludedWithinDirectGroup: [String: Set<String>] = [:]

            for groupID in directGroupIDs {
                if let path = rootGroupPaths[groupID] {
                    directGroupPaths.insert(path)
                }
            }
            for record in exceptionsByTarget[targetID] ?? [] where directGroupPaths.contains(record.rootPath) {
                excludedWithinDirectGroup[record.rootPath, default: []].formUnion(record.entries)
            }

            var swiftFiles: Set<String> = []

            for groupPath in directGroupPaths {
                let excluded = excludedWithinDirectGroup[groupPath] ?? []
                let groupURL = repoRoot.appendingPathComponent(groupPath)
                for rel in try swiftFilesUnderDirectory(groupURL) where !excluded.contains(rel) {
                    swiftFiles.insert("\(groupPath)/\(rel)")
                }
            }

            for record in exceptionsByTarget[targetID] ?? [] where !directGroupPaths.contains(record.rootPath) {
                for entry in record.entries where entry.hasSuffix(".swift") {
                    swiftFiles.insert("\(record.rootPath)/\(entry)")
                }
            }

            specs.append(
                ExtensionTargetSpec(
                    name: name,
                    allowedLocalModules: allowedLocalModules,
                    swiftFileRelativePaths: swiftFiles.sorted()
                )
            )
        }

        return specs.sorted { $0.name < $1.name }
    }

    private static func swiftFilesUnderDirectory(_ dirURL: URL) throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: dirURL.path)
            .filter { path in
                path.hasSuffix(".swift")
                    && !path.split(separator: "/").contains(where: { $0.hasPrefix(".") })
            }
    }

    // MARK: - Swift Import Scanner

    private static func importedModules(in source: String) -> Set<String> {
        let stripped = stripCommentsAndStrings(from: source)
        var modules: Set<String> = []

        let modifiers: Set<String> = [
            "@testable", "@preconcurrency", "@_exported", "@_implementationOnly",
            "public", "internal", "package", "fileprivate", "private"
        ]
        let importKinds: Set<String> = [
            "typealias", "struct", "class", "enum", "protocol", "let", "var", "func"
        ]

        for rawLine in stripped.split(whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == ";" }) {
            let tokens = rawLine.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard !tokens.isEmpty else { continue }

            var idx = 0
            while idx < tokens.count && modifiers.contains(tokens[idx]) {
                idx += 1
            }
            guard idx < tokens.count, tokens[idx] == "import" else { continue }
            idx += 1

            if idx < tokens.count && importKinds.contains(tokens[idx]) {
                idx += 1
            }
            guard idx < tokens.count else { continue }

            let moduleToken = tokens[idx]
            let moduleName = moduleToken.split(separator: ".", maxSplits: 1).first.map(String.init) ?? moduleToken
            if !moduleName.isEmpty {
                modules.insert(moduleName)
            }
        }

        return modules
    }

    private static func stripCommentsAndStrings(from source: String) -> String {
        let chars = Array(source.unicodeScalars)
        var out = String.UnicodeScalarView()
        out.reserveCapacity(chars.count)

        var i = 0
        let n = chars.count
        var blockCommentDepth = 0

        while i < n {
            let c = chars[i]

            if blockCommentDepth > 0 {
                if c == "/", i + 1 < n, chars[i + 1] == "*" {
                    blockCommentDepth += 1
                    i += 2
                } else if c == "*", i + 1 < n, chars[i + 1] == "/" {
                    blockCommentDepth -= 1
                    i += 2
                } else {
                    if c == "\n" { out.append("\n") }
                    i += 1
                }
                continue
            }

            if c == "/", i + 1 < n, chars[i + 1] == "/" {
                i += 2
                while i < n && chars[i] != "\n" {
                    i += 1
                }
                continue
            }

            if c == "/", i + 1 < n, chars[i + 1] == "*" {
                blockCommentDepth = 1
                i += 2
                continue
            }

            if c == "\"", i + 2 < n, chars[i + 1] == "\"", chars[i + 2] == "\"" {
                out.append(" ")
                i += 3
                while i < n {
                    if chars[i] == "\\", i + 1 < n {
                        if chars[i + 1] == "\n" { out.append("\n") }
                        i += 2
                    } else if chars[i] == "\"", i + 2 < n, chars[i + 1] == "\"", chars[i + 2] == "\"" {
                        i += 3
                        break
                    } else {
                        if chars[i] == "\n" { out.append("\n") }
                        i += 1
                    }
                }
                continue
            }

            if c == "\"" {
                out.append(" ")
                i += 1
                while i < n && chars[i] != "\"" && chars[i] != "\n" {
                    if chars[i] == "\\", i + 1 < n {
                        i += 2
                    } else {
                        i += 1
                    }
                }
                if i < n && chars[i] == "\"" {
                    i += 1
                }
                continue
            }

            out.append(c)
            i += 1
        }

        return String(out)
    }
}
