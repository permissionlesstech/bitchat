import Testing
import Foundation
@testable import bitchat

/// Guards against locale gaps in the string catalogs: every translatable key
/// must have a localization for every supported locale, so no user ever sees
/// an English fallback (see PR #1391 review).
struct LocalizationCoverageTests {
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // bitchatTests
        .deletingLastPathComponent()  // repo root

    private struct Catalog {
        /// key -> set of locales with a localization entry
        let coverage: [String: Set<String>]
        /// all locales appearing anywhere in the catalog
        var allLocales: Set<String> { coverage.values.reduce(into: []) { $0.formUnion($1) } }
    }

    /// The catalog's `strings` table: key -> entry.
    private static func loadStrings(_ relativePath: String) throws -> [String: Any] {
        let data = try Data(contentsOf: repoRoot.appendingPathComponent(relativePath))
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try #require(root["strings"] as? [String: Any])
    }

    private static func loadCatalog(_ relativePath: String) throws -> Catalog {
        loadCatalog(strings: try loadStrings(relativePath))
    }

    private static func loadCatalog(strings: [String: Any]) -> Catalog {
        var coverage: [String: Set<String>] = [:]
        for (key, value) in strings {
            guard let entry = value as? [String: Any] else { continue }
            if entry["shouldTranslate"] as? Bool == false { continue }
            let localizations = entry["localizations"] as? [String: Any] ?? [:]
            var locales: Set<String> = []
            for (locale, loc) in localizations {
                guard let loc = loc as? [String: Any] else { continue }
                // A localization counts if it has a non-empty stringUnit value
                // or uses variations/substitutions (plural forms).
                if let unit = loc["stringUnit"] as? [String: Any],
                   let unitValue = unit["value"] as? String, !unitValue.isEmpty {
                    locales.insert(locale)
                } else if loc["variations"] != nil || loc["substitutions"] != nil {
                    locales.insert(locale)
                }
            }
            coverage[key] = locales
        }
        return Catalog(coverage: coverage)
    }

    @Test func mainCatalogCoversAllLocalesForEveryKey() throws {
        let catalog = try Self.loadCatalog("bitchat/Localizable.xcstrings")
        let expected = catalog.allLocales
        #expect(expected.count > 1, "catalog should declare more locales than the source language")
        for (key, locales) in catalog.coverage.sorted(by: { $0.key < $1.key }) {
            let missing = expected.subtracting(locales).sorted()
            #expect(missing.isEmpty, "\(key) is missing locales: \(missing.joined(separator: ", "))")
        }
    }

    @Test func shareExtensionCatalogCoversAllLocalesForEveryKey() throws {
        let catalog = try Self.loadCatalog("bitchatShareExtension/Localization/Localizable.xcstrings")
        let expected = catalog.allLocales
        for (key, locales) in catalog.coverage.sorted(by: { $0.key < $1.key }) {
            let missing = expected.subtracting(locales).sorted()
            #expect(missing.isEmpty, "\(key) is missing locales: \(missing.joined(separator: ", "))")
        }
    }

    @Test func shareExtensionSupportsSameLocalesAsMainApp() throws {
        let main = try Self.loadCatalog("bitchat/Localizable.xcstrings")
        let shareExt = try Self.loadCatalog("bitchatShareExtension/Localization/Localizable.xcstrings")
        let missing = main.allLocales.subtracting(shareExt.allLocales).sorted()
        #expect(missing.isEmpty, "share extension is missing locales: \(missing.joined(separator: ", "))")
    }

    @Test func notificationServiceExtensionCatalogCoversAllLocalesForEveryKey() throws {
        let catalog = try Self.loadCatalog(Self.nseCatalogPath)
        let expected = catalog.allLocales
        #expect(expected.count > 1, "NSE catalog should declare more locales than the source language")
        for (key, locales) in catalog.coverage.sorted(by: { $0.key < $1.key }) {
            let missing = expected.subtracting(locales).sorted()
            #expect(missing.isEmpty, "NSE key \(key) is missing locales: \(missing.joined(separator: ", "))")
        }
    }

    @Test func notificationServiceExtensionSupportsSameLocalesAsMainApp() throws {
        let main = try Self.loadCatalog(Self.mainCatalogPath)
        let nse = try Self.loadCatalog(Self.nseCatalogPath)
        let missing = main.allLocales.subtracting(nse.allLocales).sorted()
        #expect(missing.isEmpty, "NSE catalog is missing locales: \(missing.joined(separator: ", "))")
    }

    @Test func everyNotificationServiceProcessorKeyExistsInNSECatalog() throws {
        let source = try String(
            contentsOf: Self.repoRoot.appendingPathComponent("bitchat/Services/Push/NotificationServiceProcessor.swift"),
            encoding: .utf8
        )
        let pattern = try NSRegularExpression(pattern: #"localized\(\s*"([^"]+)""#)
        let range = NSRange(source.startIndex..., in: source)
        var referencedKeys = Set<String>()
        pattern.enumerateMatches(in: source, range: range) { match, _, _ in
            if let match, let r = Range(match.range(at: 1), in: source) {
                referencedKeys.insert(String(source[r]))
            }
        }
        #expect(!referencedKeys.isEmpty)
        let nseStrings = try Self.loadStrings(Self.nseCatalogPath)
        let missing = referencedKeys.subtracting(nseStrings.keys).sorted()
        #expect(missing.isEmpty, "NotificationServiceProcessor keys missing from NSE catalog: \(missing.joined(separator: ", "))")
    }

    /// SwiftPM's default build system on Swift 6.4+ (swiftbuild) generates a
    /// Swift symbol for every manually managed catalog key, and fails the
    /// whole build on a key it cannot name ("%@", "#%@", "%lld/%lld"). CI may
    /// still run the native build system, which never generates symbols, so
    /// check the rule here rather than wait for the runner image to move.
    /// This covers nameability only: the tool also fails on two manual keys
    /// that generate the same symbol ("1" and "_1") and on skipped positional
    /// arguments ("%1$@ %3$@"), which this does not check.
    @Test func everyManualKeyCanDeriveAGeneratedSymbol() throws {
        for path in [
            Self.mainCatalogPath,
            Self.shareExtensionCatalogPath,
            Self.nseCatalogPath,
            Self.infoPlistCatalogPath
        ] {
            let unnameable = try Self.loadStrings(path).compactMap { key, value -> String? in
                guard (value as? [String: Any])?["extractionState"] as? String == "manual" else { return nil }
                return Self.canDeriveSymbol(from: key) ? nil : key
            }.sorted()
            #expect(
                unnameable.isEmpty,
                """
                manual keys in \(path) that string catalog symbol generation \
                cannot name, which breaks `swift build`: \(unnameable). Use \
                Text(verbatim:) at the call site, or give the key a name.
                """
            )
        }
    }

    /// Mirrors `xcstringstool generate-symbols`: printf-style format specifiers
    /// split the key into words, and a character (grapheme cluster) can only
    /// be part of the symbol name if every scalar in it can be part of a Swift
    /// identifier. This approximates that, erring towards rejection, with
    /// letters, numbers, marks, `_`, `$`, the joiners ZWJ and ZWNJ, and emoji
    /// outside the Basic Multilingual Plane. So 🔒, 👋🏽 and 🧑‍🎄 count, but BMP
    /// emoji (✅ ⚡ ❤️) and sequences built on one (🏃‍♂️ ✌🏽) do not.
    private static func canDeriveSymbol(from key: String) -> Bool {
        let words = key.replacingOccurrences(
            of: #"%(\d+\$)?[-+0]*\d*(\.\d+)?(hh|h|ll|l|q|L|z|t|j)?[@dDiuUxXoOfFeEgGcCsSpaA]|%%"#,
            with: " ",
            options: .regularExpression
        )
        return words.contains { character in
            character.unicodeScalars.allSatisfy { scalar in
                switch scalar.properties.generalCategory {
                case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                     .decimalNumber, .letterNumber, .otherNumber,
                     .nonspacingMark, .spacingMark, .enclosingMark:
                    return true
                default:
                    return scalar == "_" || scalar == "$" || scalar == "\u{200C}" || scalar == "\u{200D}"
                        || (scalar.value >= 0x10000 && scalar.properties.isEmoji)
                }
            }
        }
    }

    /// The catalog tests above validate the CATALOG; this one validates the
    /// CODE. A `String(localized:)` whose key is absent from the catalog its
    /// target actually ships compiles and runs fine — it just silently ships
    /// its English `defaultValue` to all 29 non-source locales. That blind
    /// spot let the entire notices/board composer (10 keys), two delivery
    /// states, and two media-failure reasons go untranslated while the
    /// coverage tests stayed green. Interpolated keys can't be checked
    /// statically and are skipped; every literal key must resolve.
    ///
    /// The catalogs are checked per target, not as a union: the share
    /// extension bundles only its own catalog, so a key it references that
    /// lives solely in the app catalog is just as untranslated there as one
    /// that exists nowhere.
    @Test func everyCodeReferencedKeyExistsInItsOwnCatalog() throws {
        let main = try Self.loadCatalog(Self.mainCatalogPath)
        let shareExt = try Self.loadCatalog(Self.shareExtensionCatalogPath)
        let mainKeys = Set(main.coverage.keys)
        let shareKeys = Set(shareExt.coverage.keys)

        // Files under `bitchat/` that the share extension also compiles have to
        // resolve in both catalogs, since each target bundles only its own.
        let sharedSources = try Self.shareExtensionMembershipExceptions()

        for (sourceRoot, ownKeys, otherKeys, ownCatalog, otherCatalog) in [
            ("bitchat", mainKeys, shareKeys, Self.mainCatalogPath, Self.shareExtensionCatalogPath),
            ("bitchatShareExtension", shareKeys, mainKeys,
             Self.shareExtensionCatalogPath, Self.mainCatalogPath)
        ] {
            let references = try Self.localizedKeyReferences(in: sourceRoot)

            let missing = references
                .filter { !ownKeys.contains($0.key) }
                .map { reference -> String in
                    let note = otherKeys.contains(reference.key)
                        ? " (present in \(otherCatalog), which this target does not bundle)"
                        : " (present in no catalog)"
                    return "\(reference.location) \(reference.key)\(note)"
                }

            #expect(
                missing.isEmpty,
                """
                keys referenced under \(sourceRoot)/ but absent from \(ownCatalog) — \
                these ship English to all non-source locales:
                \(missing.sorted().joined(separator: "\n"))
                """
            )

            guard sourceRoot == "bitchat" else { continue }
            let missingInBoth = references
                .filter { sharedSources.contains($0.location.prefix(while: { $0 != ":" }).description) }
                .filter { !shareKeys.contains($0.key) }
                .map { "\($0.location) \($0.key)" }

            #expect(
                missingInBoth.isEmpty,
                """
                keys referenced from files the share extension also compiles, but absent \
                from \(Self.shareExtensionCatalogPath) — these ship English inside the \
                extension:
                \(missingInBoth.sorted().joined(separator: "\n"))
                """
            )
        }
    }

    /// Since #1928 the app targets no longer compile `Localizable.xcstrings`
    /// into `.lproj` tables: plain strings ship only inside the compressed
    /// `Localizations.zlib`, and only this module's `String(localized:)`
    /// overload reads it. A SwiftUI initializer handed a string literal —
    /// `Text("…")`, `Label("…", …)`, `TextField("…", …)` — or an explicit
    /// `LocalizedStringKey("…")` resolves through `Bundle.main`'s default
    /// table instead, finds none, and renders the raw key in every locale,
    /// even when the catalog translates it. The catalog tests above can't see
    /// this, because the key may be present and fully covered.
    ///
    /// Pass `String(localized:)` instead (or `Text(verbatim:)` for text that
    /// is not UI copy). Empty labels, comments, and `#Preview` blocks are
    /// exempt. The share extension is not checked: it still bundles its own
    /// catalog as `.lproj` tables, so bare keys resolve there.
    @Test func noSwiftUILiteralKeysBypassTheCompressedCatalog() throws {
        let offenders = try Self.swiftUILiteralKeyReferences(in: "bitchat")
            .map { "\($0.location) \"\($0.key)\"" }

        #expect(
            offenders.isEmpty,
            """
            SwiftUI literal keys under bitchat/ that skip the compressed catalog and \
            render untranslated in every locale — use String(localized:), or \
            Text(verbatim:) for non-UI text:
            \(offenders.sorted().joined(separator: "\n"))
            """
        )
    }

    /// `CompressedLocalizations` shadows only two `StaticString` overloads on
    /// `String`: `init(localized:comment:)` and `init(localized:defaultValue:comment:)`.
    /// Any `String(localized:)` call using string interpolation in its key or
    /// `defaultValue:`, or passing `table:`, `bundle:`, `locale:`, or `options:`,
    /// silently dispatches to Foundation's overload against `Bundle.main`'s
    /// removed `.lproj` table and ships untranslated English. `NSLocalizedString`
    /// and `LocalizedStringResource` bypass `CompressedLocalizations` the same way.
    @Test func noStringLocalizedCallsBypassTheCompressedCatalog() throws {
        let rootURL = Self.repoRoot.appendingPathComponent("bitchat")
        let enumerator = try #require(FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: nil
        ))

        var offenders: [String] = []
        var usedExemptions: Set<String> = []
        for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
            let source = try String(contentsOf: fileURL, encoding: .utf8)
            let relativePath = fileURL.path.replacingOccurrences(
                of: Self.repoRoot.path + "/", with: ""
            )
            let exemptCalls = Self.compressedCatalogBypassExemptions[relativePath] ?? []
            let hits = try Self.compressedCatalogStringLocalizedBypasses(
                in: source,
                relativePath: relativePath
            )
            for hit in hits {
                if let call = exemptCalls.first(where: { hit.hasSuffix(" \($0)") }) {
                    usedExemptions.insert("\(relativePath) \(call)")
                } else {
                    offenders.append(hit)
                }
            }
        }

        #expect(
            offenders.isEmpty,
            """
            Localization calls under bitchat/ that bypass CompressedLocalizations' \
            StaticString overloads and ship untranslated English — use literal \
            String(localized:defaultValue:comment:) paired with String(format:..., locale: .current, ...):
            \(offenders.sorted().joined(separator: "\n"))
            """
        )

        let allExemptions = Set(Self.compressedCatalogBypassExemptions.flatMap { path, calls in
            calls.map { "\(path) \($0)" }
        })
        #expect(
            usedExemptions == allExemptions,
            "Stale compressed-catalog exemptions: \(allExemptions.subtracting(usedExemptions).sorted())"
        )
    }

    /// Calls that may bypass `CompressedLocalizations` on purpose, by file.
    /// `NotificationServiceProcessor` also runs in the Notification Service
    /// Extension, which ships its own `.lproj` tables, so it looks strings up
    /// with `NSLocalizedString` in a given bundle (#2108). Every entry must
    /// still match a call, so a stale exemption fails the test.
    private static let compressedCatalogBypassExemptions: [String: Set<String>] = [
        "bitchat/Services/Push/NotificationServiceProcessor.swift": ["NSLocalizedString"]
    ]

    @Test func compressedCatalogBypassScannerHandlesEdgeCases() throws {
        let snippet = """
        let a = String(localized: "k", defaultValue: "Registered on \\(host)")
        let b = String(localized: "hello \\(name)")
        let c = String(localized: "k", table: "Other")
        let d = String(localized: "k", bundle: .main)
        let e = String(localized: "k", locale: .current)
        let f = String(localized: "k", options: .init())
        let g = NSLocalizedString("k", comment: "")
        let h = LocalizedStringResource("k")
        let i = String (localized: "k", bundle: .main)
        let j = String.init(localized: "k", bundle: .main)
        let k = String(localized: #"hello \\#(name)"#)
        let l = String(localized: ##"hello \\##(name)"##)
        let ok1 = String(localized: "k", defaultValue: "Button (iOS) :)", comment: "mentions table: safely")
        let ok2 = String(localized: flag ? "a" : "b", comment: "c")
        let ok3 = String(localized: "k", defaultValue: #"literal \\(not interp) "quoted" \\#" table: safe"#)
        let ok4 = String(localized: "k", defaultValue: ##"literal \\#(not interp) "# still inside"##)
        // String(localized: "k", defaultValue: "x \\(y)")
        #Preview {
            Text(String(localized: "k", defaultValue: "x \\(y)"))
        }
        """

        let hits = try Self.compressedCatalogStringLocalizedBypasses(
            in: snippet,
            relativePath: "Sample.swift"
        )

        let expected = [
            "Sample.swift:1 String(localized:) uses string interpolation",
            "Sample.swift:2 String(localized:) uses string interpolation",
            "Sample.swift:3 String(localized:) passes table:",
            "Sample.swift:4 String(localized:) passes bundle:",
            "Sample.swift:5 String(localized:) passes locale:",
            "Sample.swift:6 String(localized:) passes options:",
            "Sample.swift:7 NSLocalizedString",
            "Sample.swift:8 LocalizedStringResource",
            "Sample.swift:9 String(localized:) passes bundle:",
            "Sample.swift:10 String(localized:) passes bundle:",
            "Sample.swift:11 String(localized:) uses string interpolation",
            "Sample.swift:12 String(localized:) uses string interpolation"
        ]
        #expect(hits.count == expected.count)
        #expect(Set(hits) == Set(expected))
    }

    private static func compressedCatalogStringLocalizedBypasses(
        in rawSource: String,
        relativePath: String
    ) throws -> [String] {
        enum ScanState: Equatable {
            case code(Int)
            case string(rawHashes: Int)
        }

        let source = Self.blankingCommentsAndPreviews(in: rawSource)
        let fullRange = NSRange(source.startIndex..., in: source)
        var findings: [String] = []

        func matchHashes(from start: String.Index, count: Int) -> String.Index? {
            var cursor = start
            for _ in 0..<count {
                guard cursor < source.endIndex, source[cursor] == "#" else { return nil }
                cursor = source.index(after: cursor)
            }
            return cursor
        }

        let legacyPattern = try NSRegularExpression(
            pattern: #"\b(NSLocalizedString|LocalizedStringResource)\s*\("#
        )
        legacyPattern.enumerateMatches(in: source, range: fullRange) { match, _, _ in
            guard let match,
                  let nameRange = Range(match.range(at: 1), in: source),
                  let matchStart = Range(match.range, in: source)?.lowerBound
            else { return }
            let line = source[source.startIndex..<matchStart].count(where: { $0 == "\n" }) + 1
            findings.append("\(relativePath):\(line) \(source[nameRange])")
        }

        let localizedPattern = try NSRegularExpression(pattern: #"(?<![\w])String(?:\.init)?\s*\(\s*localized:"#)
        let unshadowedLabels = ["table:", "bundle:", "locale:", "options:"]
        localizedPattern.enumerateMatches(in: source, range: fullRange) { match, _, _ in
            guard let match,
                  let matchRange = Range(match.range, in: source),
                  let openParen = source[matchRange].firstIndex(of: "(")
            else { return }

            let line = source[source.startIndex..<matchRange.lowerBound].count(where: { $0 == "\n" }) + 1
            var stack: [ScanState] = [.code(1)]
            var index = source.index(after: openParen)
            var hasInterpolation = false
            var matchedLabels: [String] = []

            while index < source.endIndex, let top = stack.last {
                let character = source[index]
                switch top {
                case .code(let depth):
                    if character == "\"" {
                        stack.append(.string(rawHashes: 0))
                    } else if character == "#" {
                        var cursor = index
                        var hashes = 0
                        while cursor < source.endIndex, source[cursor] == "#" {
                            hashes += 1
                            cursor = source.index(after: cursor)
                        }
                        if cursor < source.endIndex, source[cursor] == "\"" {
                            stack.append(.string(rawHashes: hashes))
                            index = source.index(after: cursor)
                            continue
                        }
                    } else if character == "(" {
                        stack[stack.count - 1] = .code(depth + 1)
                    } else if character == ")" {
                        if depth == 1 {
                            stack.removeLast()
                        } else {
                            stack[stack.count - 1] = .code(depth - 1)
                        }
                    } else if stack.count == 1 && depth == 1,
                              character == "t" || character == "b" || character == "l" || character == "o" {
                        let isWordBefore: Bool
                        if index > source.startIndex {
                            let previous = source[source.index(before: index)]
                            isWordBefore = previous.isLetter || previous.isNumber || previous == "_"
                        } else {
                            isWordBefore = false
                        }
                        if !isWordBefore,
                           let label = unshadowedLabels.first(where: { source[index...].hasPrefix($0) }),
                           !matchedLabels.contains(label) {
                            matchedLabels.append(label)
                        }
                    }
                    index = source.index(after: index)

                case .string(let rawHashes):
                    if character == "\"" {
                        let afterQuote = source.index(after: index)
                        if let afterClose = matchHashes(from: afterQuote, count: rawHashes) {
                            stack.removeLast()
                            index = afterClose
                        } else {
                            index = afterQuote
                        }
                    } else if character == "\\" {
                        let afterSlash = source.index(after: index)
                        if let afterHashes = matchHashes(from: afterSlash, count: rawHashes) {
                            if afterHashes < source.endIndex {
                                if source[afterHashes] == "(" {
                                    hasInterpolation = true
                                    stack.append(.code(1))
                                }
                                index = source.index(after: afterHashes)
                            } else {
                                index = afterHashes
                            }
                        } else {
                            index = afterSlash
                        }
                    } else {
                        index = source.index(after: index)
                    }
                }
            }

            if hasInterpolation {
                findings.append("\(relativePath):\(line) String(localized:) uses string interpolation")
            }
            for label in matchedLabels {
                findings.append("\(relativePath):\(line) String(localized:) passes \(label)")
            }
        }

        return findings
    }

    /// Every non-empty string literal handed to a SwiftUI initializer or
    /// modifier that treats a literal as a `LocalizedStringKey`, plus explicit
    /// `LocalizedStringKey("…")`, outside comments and `#Preview` blocks.
    private static func swiftUILiteralKeyReferences(in sourceRoot: String) throws -> [KeyReference] {
        let initializers = [
            "Text", "Label", "Button", "TextField", "SecureField", "Toggle", "Section",
            "Picker", "Menu", "Link", "LabeledContent", "ProgressView", "Stepper",
            "DatePicker", "ShareLink", "ContentUnavailableView", "LocalizedStringKey",
            "navigationTitle", "help", "accessibilityLabel", "accessibilityHint",
            "accessibilityValue", "alert", "confirmationDialog"
        ].joined(separator: "|")
        let pattern = try NSRegularExpression(
            pattern: #"(?<![\w])\.?(?:"# + initializers + #")\(\s*"((?:[^"\\]|\\.)*)""#
        )
        let rootURL = repoRoot.appendingPathComponent(sourceRoot)
        let enumerator = try #require(FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: nil
        ))

        var references: [KeyReference] = []
        for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
            let source = Self.blankingCommentsAndPreviews(
                in: try String(contentsOf: fileURL, encoding: .utf8)
            )
            let relativePath = fileURL.path.replacingOccurrences(
                of: repoRoot.path + "/", with: ""
            )
            let range = NSRange(source.startIndex..., in: source)
            pattern.enumerateMatches(in: source, range: range) { match, _, _ in
                guard let match,
                      let keyRange = Range(match.range(at: 1), in: source),
                      let matchStart = Range(match.range, in: source)?.lowerBound,
                      !source[keyRange].isEmpty
                else { return }
                let line = source[source.startIndex..<matchStart].count(where: { $0 == "\n" }) + 1
                references.append(KeyReference(
                    key: String(source[keyRange]),
                    location: "\(relativePath):\(line)"
                ))
            }
        }
        return references
    }

    /// Blanks out whole-line `//` comments and `#Preview { … }` bodies while
    /// keeping every newline, so reported line numbers still match the file.
    private static func blankingCommentsAndPreviews(in source: String) -> String {
        var lines = source.components(separatedBy: "\n").map { line -> String in
            line.trimmingCharacters(in: .whitespaces).hasPrefix("//") ? "" : line
        }
        var index = 0
        while index < lines.count {
            guard lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("#Preview") else {
                index += 1
                continue
            }
            // Brace counting ignores braces inside string literals, which
            // preview bodies here don't contain; it only has to find the end.
            var depth = 0
            var opened = false
            while index < lines.count {
                for character in lines[index] {
                    if character == "{" { depth += 1; opened = true }
                    if character == "}" { depth -= 1 }
                }
                lines[index] = ""
                index += 1
                if opened && depth <= 0 { break }
            }
        }
        return lines.joined(separator: "\n")
    }

    /// The files under `bitchat/` that the share-extension target compiles, read
    /// from the project's membership exceptions so this cannot drift when the
    /// set changes.
    private static func shareExtensionMembershipExceptions() throws -> Set<String> {
        let marker = #"Exceptions for "bitchat" folder in "bitchatShareExtension" target"#
        guard let items = try? pbxprojParenthesizedItems(
            listDeclaration: "membershipExceptions = (",
            after: marker
        ) else {
            return []
        }

        return Set(
            items
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { $0.hasSuffix(".swift") }
                .map { "bitchat/\($0)" }
        )
    }

    private static func pbxprojParenthesizedItems(
        listDeclaration: String,
        after marker: String? = nil
    ) throws -> [Substring] {
        let project = try String(
            contentsOf: repoRoot.appendingPathComponent("bitchat.xcodeproj/project.pbxproj"),
            encoding: .utf8
        )
        let searchStart: String.Index
        if let marker {
            searchStart = try #require(project.range(of: marker)).upperBound
        } else {
            searchStart = project.startIndex
        }
        let listStart = try #require(
            project.range(of: listDeclaration, range: searchStart..<project.endIndex)
        )
        let listEnd = try #require(
            project.range(of: ");", range: listStart.upperBound..<project.endIndex)
        )
        return project[listStart.upperBound..<listEnd.lowerBound].split(separator: ",")
    }

    private static let mainCatalogPath = "bitchat/Localizable.xcstrings"
    private static let pluralsCatalogPath = "bitchat/Resources/LocalizablePlurals.xcstrings"
    private static let infoPlistCatalogPath = "bitchat/Resources/InfoPlist.xcstrings"
    private static let shareExtensionCatalogPath =
        "bitchatShareExtension/Localization/Localizable.xcstrings"
    private static let nseCatalogPath =
        "bitchatNotificationServiceExtension/Localization/Localizable.xcstrings"
    private static let nonLatinLocales: [String] = [
        "am", "ar", "be", "bg", "bn", "ckb", "el", "fa", "gu", "he",
        "hi", "ja", "ka", "kk", "km", "kn", "ko", "ml", "mr", "my",
        "ne", "pa", "ps", "ru", "si", "sr", "ta", "te", "th", "uk",
        "ur", "zh-HK", "zh-Hans", "zh-Hant"
    ]
    private static let pluralPlaceholderRegexPattern = #"%(\d+\$)?#@([^@]+)@"#

    /// Ensures `LocalizablePlurals.xcstrings` stays strictly in sync with all
    /// plural/substitution entries in `bitchat/Localizable.xcstrings`.
    /// Regenerate with:
    /// `python3 scripts/compress_localizations.py --input bitchat/Localizable.xcstrings --plurals-out bitchat/Resources/LocalizablePlurals.xcstrings`
    @Test func localizablePluralsMatchesMainCatalog() throws {
        let mainStrings = try Self.loadStrings(Self.mainCatalogPath)
        let pluralStrings = try Self.loadStrings(Self.pluralsCatalogPath)

        let expectedPluralKeys = Set(mainStrings.compactMap { key, value -> String? in
            guard let entry = value as? [String: Any],
                  let locs = entry["localizations"] as? [String: Any]
            else { return nil }
            let hasPlural = locs.values.contains { rawLoc in
                guard let loc = rawLoc as? [String: Any] else { return false }
                return loc["variations"] != nil || loc["substitutions"] != nil
            }
            return hasPlural ? key : nil
        })

        #expect(Set(pluralStrings.keys) == expectedPluralKeys)
        for key in expectedPluralKeys.sorted() {
            let mainData = try JSONSerialization.data(
                withJSONObject: try #require(mainStrings[key]),
                options: [.sortedKeys]
            )
            let pluralData = try JSONSerialization.data(
                withJSONObject: try #require(pluralStrings[key]),
                options: [.sortedKeys]
            )
            #expect(
                mainData == pluralData,
                "LocalizablePlurals.xcstrings entry for '\(key)' drifted from Localizable.xcstrings"
            )
        }
    }

    /// Ensures every locale in `LocalizablePlurals.xcstrings` matches English's
    /// plural structure — either named substitution placeholders (`%#@name@` /
    /// `%2$#@name@`) with matching argument positions, `argNum`, and
    /// `formatSpecifier`, or direct top-level `variations.plural` — and
    /// provides a non-empty CLDR `other` plural variant so runtime
    /// pluralization never falls back to English or renders raw placeholders.
    @Test func pluralKeysDefineSubstitutionsForEveryLocale() throws {
        let pluralStrings = try Self.loadStrings(Self.pluralsCatalogPath)
        let issues = try Self.pluralSubstitutionIssues(in: pluralStrings)

        #expect(
            issues.isEmpty,
            "Plural substitution issues:\n\(issues.joined(separator: "\n"))"
        )
    }

    @Test func pluralSubstitutionValidatorCatchesMalformedEntries() throws {
        let validOther: [String: Any] = [
            "other": ["stringUnit": ["state": "translated", "value": "%d people"]]
        ]
        let validEn: [String: Any] = [
            "stringUnit": ["state": "translated", "value": "%1$@ [%2$#@people@]"],
            "substitutions": [
                "people": [
                    "argNum": 2,
                    "formatSpecifier": "lld",
                    "variations": ["plural": validOther]
                ]
            ]
        ]
        let singleArgEn: [String: Any] = [
            "stringUnit": ["state": "translated", "value": "%#@people@"],
            "substitutions": [
                "people": [
                    "argNum": 1,
                    "formatSpecifier": "lld",
                    "variations": ["plural": validOther]
                ]
            ]
        ]
        let sample: [String: Any] = [
            "sample.plural": [
                "localizations": [
                    "en": validEn,
                    "ar": [
                        "variations": ["plural": validOther]
                    ],
                    "de": [
                        "stringUnit": ["state": "translated", "value": "%1$@ (%2$lld)"],
                        "substitutions": [:]
                    ],
                    "es": [
                        "stringUnit": ["state": "translated", "value": "%1$@ [%1$#@people@]"],
                        "substitutions": [
                            "people": [
                                "argNum": 2,
                                "formatSpecifier": "lld",
                                "variations": ["plural": validOther]
                            ]
                        ]
                    ],
                    "fr": [
                        "stringUnit": ["state": "translated", "value": "%1$@ [%2$#@people@]"],
                        "substitutions": [
                            "people": [
                                "argNum": 1,
                                "formatSpecifier": "d",
                                "variations": ["plural": ["one": ["stringUnit": ["value": "%d"]]]]
                            ]
                        ]
                    ],
                    "it": [
                        "stringUnit": ["state": "translated", "value": "%1$@ [%#@people@]"],
                        "substitutions": [
                            "people": [
                                "argNum": 2,
                                "formatSpecifier": "lld",
                                "variations": ["plural": validOther]
                            ]
                        ]
                    ],
                    "ja": validEn
                ]
            ],
            "sample.single_arg": [
                "localizations": [
                    "en": singleArgEn,
                    "de": [
                        "stringUnit": ["state": "translated", "value": "%2$#@people@"],
                        "substitutions": [
                            "people": [
                                "argNum": 1,
                                "formatSpecifier": "lld",
                                "variations": ["plural": validOther]
                            ]
                        ]
                    ],
                    "fr": [
                        "stringUnit": ["state": "translated", "value": "%1$#@people@"],
                        "substitutions": [
                            "people": [
                                "argNum": 1,
                                "formatSpecifier": "lld",
                                "variations": ["plural": validOther]
                            ]
                        ]
                    ]
                ]
            ],
            "sample.top_level_valid": [
                "localizations": [
                    "en": ["variations": ["plural": validOther]],
                    "fr": ["variations": ["plural": validOther]]
                ]
            ],
            "sample.top_level_missing_other": [
                "localizations": [
                    "en": ["variations": ["plural": validOther]],
                    "de": [
                        "variations": [
                            "plural": ["one": ["stringUnit": ["state": "translated", "value": "%d Person"]]]
                        ]
                    ],
                    "es": [:]
                ]
            ],
            "sample.device_variation": [
                "localizations": [
                    "en": [
                        "variations": [
                            "device": [
                                "iphone": ["stringUnit": ["state": "translated", "value": "Tap here"]],
                                "mac": ["stringUnit": ["state": "translated", "value": "Click here"]]
                            ]
                        ]
                    ],
                    "fr": [
                        "variations": [
                            "device": [
                                "iphone": ["stringUnit": ["state": "translated", "value": "Touchez ici"]],
                                "mac": ["stringUnit": ["state": "translated", "value": "Cliquez ici"]]
                            ]
                        ]
                    ]
                ]
            ],
            "sample.unnumbered_second_valid": [
                "localizations": [
                    "en": [
                        "stringUnit": ["state": "translated", "value": "%@ [%#@people@]"],
                        "substitutions": [
                            "people": [
                                "argNum": 2,
                                "formatSpecifier": "lld",
                                "variations": ["plural": validOther]
                            ]
                        ]
                    ],
                    "fr": [
                        "stringUnit": ["state": "translated", "value": "%@ [%#@people@]"],
                        "substitutions": [
                            "people": [
                                "argNum": 2,
                                "formatSpecifier": "lld",
                                "variations": ["plural": validOther]
                            ]
                        ]
                    ]
                ]
            ],
            "sample.unnumbered_second_wrong_argnum": [
                "localizations": [
                    "en": [
                        "stringUnit": ["state": "translated", "value": "%@ [%#@people@]"],
                        "substitutions": [
                            "people": [
                                "argNum": 1,
                                "formatSpecifier": "lld",
                                "variations": ["plural": validOther]
                            ]
                        ]
                    ]
                ]
            ],
            "sample.escaped_percent_valid": [
                "localizations": [
                    "en": [
                        "stringUnit": ["state": "translated", "value": "%% %#@people@"],
                        "substitutions": [
                            "people": [
                                "argNum": 1,
                                "formatSpecifier": "lld",
                                "variations": ["plural": validOther]
                            ]
                        ]
                    ]
                ]
            ],
            "sample.repeated_placeholder": [
                "localizations": [
                    "en": [
                        "stringUnit": ["state": "translated", "value": "%1$#@people@ / %1$#@people@ (%2$@)"],
                        "substitutions": [
                            "people": [
                                "argNum": 1,
                                "formatSpecifier": "lld",
                                "variations": ["plural": validOther]
                            ]
                        ]
                    ],
                    "fr": [
                        "stringUnit": ["state": "translated", "value": "(%2$@) %1$#@people@ — %1$#@people@"],
                        "substitutions": [
                            "people": [
                                "argNum": 1,
                                "formatSpecifier": "lld",
                                "variations": ["plural": validOther]
                            ]
                        ]
                    ],
                    "de": [
                        "stringUnit": ["state": "translated", "value": "%1$#@people@ (%2$@)"],
                        "substitutions": [
                            "people": [
                                "argNum": 1,
                                "formatSpecifier": "lld",
                                "variations": ["plural": validOther]
                            ]
                        ]
                    ],
                    "es": [
                        "stringUnit": ["state": "translated", "value": "%1$#@people@ %1$#@people@ %1$#@people@ (%2$@)"],
                        "substitutions": [
                            "people": [
                                "argNum": 1,
                                "formatSpecifier": "lld",
                                "variations": ["plural": validOther]
                            ]
                        ]
                    ]
                ]
            ]
        ]

        let issues = try Self.pluralSubstitutionIssues(in: sample)
        #expect(issues.contains("sample.plural [ar] missing stringUnit.value"))
        #expect(issues.contains("sample.plural [de] missing placeholder 'people'"))
        #expect(issues.contains("sample.plural [de] missing substitution 'people'"))
        #expect(issues.contains("sample.plural [es] placeholder '%1$#@people@' position mismatch (expected 2, got 1)"))
        #expect(issues.contains("sample.plural [fr] substitution 'people' argNum mismatch (expected 2, got 1)"))
        #expect(issues.contains("sample.plural [fr] substitution 'people' formatSpecifier mismatch (expected 'lld', got 'd')"))
        #expect(issues.contains("sample.plural [fr] substitution 'people' missing non-empty plural 'other' value"))
        #expect(issues.contains("sample.plural [it] placeholder '%#@people@' position mismatch (expected 2, got unnumbered)"))
        #expect(issues.contains("sample.single_arg [de] placeholder '%2$#@people@' position mismatch (expected 1, got 2)"))
        #expect(issues.contains("sample.top_level_missing_other [de] missing non-empty plural 'other' value"))
        #expect(issues.contains("sample.top_level_missing_other [es] missing non-empty plural 'other' value"))
        #expect(issues.contains("sample.unnumbered_second_wrong_argnum [en] placeholder '%#@people@' position mismatch (expected 1, got 2)"))
        #expect(issues.contains("sample.repeated_placeholder [de] placeholder 'people' occurrence count mismatch (expected 2, got 1)"))
        #expect(issues.contains("sample.repeated_placeholder [es] placeholder 'people' occurrence count mismatch (expected 2, got 3)"))
        #expect(!issues.contains { $0.hasPrefix("sample.plural [ja]") })
        #expect(!issues.contains { $0.hasPrefix("sample.single_arg [fr]") })
        #expect(!issues.contains { $0.hasPrefix("sample.top_level_valid ") })
        #expect(!issues.contains { $0.hasPrefix("sample.device_variation ") })
        #expect(!issues.contains { $0.hasPrefix("sample.unnumbered_second_valid ") })
        #expect(!issues.contains { $0.hasPrefix("sample.escaped_percent_valid ") })
        #expect(!issues.contains { $0.hasPrefix("sample.repeated_placeholder [en]") })
        #expect(!issues.contains { $0.hasPrefix("sample.repeated_placeholder [fr]") })
    }

    private static func pluralSubstitutionIssues(in pluralStrings: [String: Any]) throws -> [String] {
        let formatTokenPattern = try NSRegularExpression(
            pattern: #"%%|%(\d+\$)?#@([^@]+)@|%(\d+\$)?[-+ #0']*(\d+|\*(?:\d+\$)?)?(?:\.(\d+|\*(?:\d+\$)?))?(?:hh|h|ll|l|q|L|z|t|j)?[@dDiuUxXoOfFeEgGcCsSpaA]"#
        )
        var issues: [String] = []

        struct PlaceholderRef: Hashable {
            let name: String
            let explicitPos: Int?
            let resolvedPos: Int?

            var formatted: String {
                if let explicitPos {
                    return "%\(explicitPos)$#@\(name)@"
                }
                return "%#@\(name)@"
            }
        }

        func placeholders(in value: String) -> [PlaceholderRef] {
            var rawRefs: [(name: String, explicitPos: Int?, sequentialPos: Int?)] = []
            var nextSequentialArg = 1
            var sawNumberedSpecifier = false
            let range = NSRange(value.startIndex..., in: value)

            formatTokenPattern.enumerateMatches(in: value, range: range) { match, _, _ in
                guard let match, let tokenRange = Range(match.range, in: value) else { return }
                let token = value[tokenRange]
                if token == "%%" { return }

                if match.range(at: 2).location != NSNotFound,
                   let nameRange = Range(match.range(at: 2), in: value) {
                    let name = String(value[nameRange])
                    if match.range(at: 1).location != NSNotFound,
                       let posRange = Range(match.range(at: 1), in: value) {
                        sawNumberedSpecifier = true
                        rawRefs.append((name, Int(value[posRange].dropLast()), nil))
                    } else {
                        rawRefs.append((name, nil, nextSequentialArg))
                        nextSequentialArg += 1
                    }
                    return
                }

                if match.range(at: 3).location != NSNotFound {
                    sawNumberedSpecifier = true
                } else {
                    if match.range(at: 4).location != NSNotFound,
                       let widthRange = Range(match.range(at: 4), in: value),
                       value[widthRange] == "*" {
                        nextSequentialArg += 1
                    }
                    if match.range(at: 5).location != NSNotFound,
                       let precRange = Range(match.range(at: 5), in: value),
                       value[precRange] == "*" {
                        nextSequentialArg += 1
                    }
                    nextSequentialArg += 1
                }
            }

            return rawRefs.map { ref in
                let resolvedPos: Int?
                if let explicitPos = ref.explicitPos {
                    resolvedPos = explicitPos
                } else if sawNumberedSpecifier {
                    resolvedPos = nil
                } else {
                    resolvedPos = ref.sequentialPos
                }
                return PlaceholderRef(
                    name: ref.name,
                    explicitPos: ref.explicitPos,
                    resolvedPos: resolvedPos
                )
            }
        }

        func hasNonEmptyPluralOther(in container: [String: Any]) -> Bool {
            let pluralVariations = (container["variations"] as? [String: Any])?["plural"] as? [String: Any]
            let otherUnit = (pluralVariations?["other"] as? [String: Any])?["stringUnit"] as? [String: Any]
            let otherValue = (otherUnit?["value"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return !otherValue.isEmpty
        }

        for (key, rawEntry) in pluralStrings.sorted(by: { $0.key < $1.key }) {
            guard let entry = rawEntry as? [String: Any],
                  let locs = entry["localizations"] as? [String: Any]
            else { continue }

            guard let enLoc = locs["en"] as? [String: Any] else {
                issues.append("\(key) [en] missing localization entry")
                continue
            }

            if enLoc["stringUnit"] == nil && enLoc["substitutions"] == nil,
               let enVariations = enLoc["variations"] as? [String: Any],
               !enVariations.isEmpty {
                if enVariations["plural"] != nil {
                    for (locale, rawLoc) in locs.sorted(by: { $0.key < $1.key }) {
                        guard let loc = rawLoc as? [String: Any],
                              hasNonEmptyPluralOther(in: loc)
                        else {
                            issues.append("\(key) [\(locale)] missing non-empty plural 'other' value")
                            continue
                        }
                    }
                }
                continue
            }

            guard let enUnit = enLoc["stringUnit"] as? [String: Any],
                  let enValue = enUnit["value"] as? String
            else {
                issues.append("\(key) [en] missing stringUnit.value")
                continue
            }

            let enSubstitutions = enLoc["substitutions"] as? [String: Any] ?? [:]
            let enRefs = placeholders(in: enValue)
            let expectedCountsByName = Dictionary(enRefs.map { ($0.name, 1) }, uniquingKeysWith: +)
            let expectedPlaceholderNames = Set(expectedCountsByName.keys)

            for (locale, rawLoc) in locs.sorted(by: { $0.key < $1.key }) {
                guard let loc = rawLoc as? [String: Any],
                      let unit = loc["stringUnit"] as? [String: Any],
                      let value = unit["value"] as? String
                else {
                    issues.append("\(key) [\(locale)] missing stringUnit.value")
                    continue
                }

                let localeRefs = placeholders(in: value)
                let localeCountsByName = Dictionary(localeRefs.map { ($0.name, 1) }, uniquingKeysWith: +)
                let localePlaceholderNames = Set(localeCountsByName.keys)
                for name in expectedPlaceholderNames.union(localePlaceholderNames).sorted() {
                    let expectedCount = expectedCountsByName[name, default: 0]
                    let localeCount = localeCountsByName[name, default: 0]
                    if expectedCount > 0 && localeCount == 0 {
                        issues.append("\(key) [\(locale)] missing placeholder '\(name)'")
                    } else if expectedCount == 0 && localeCount > 0 {
                        issues.append("\(key) [\(locale)] unexpected placeholder '\(name)'")
                    } else if localeCount != expectedCount {
                        issues.append(
                            "\(key) [\(locale)] placeholder '\(name)' occurrence count mismatch (expected \(expectedCount), got \(localeCount))"
                        )
                    }
                }

                for ref in localeRefs {
                    guard let enSub = enSubstitutions[ref.name] as? [String: Any],
                          let expectedPos = (enSub["argNum"] as? NSNumber)?.intValue
                    else { continue }
                    if ref.resolvedPos != expectedPos {
                        let got = ref.resolvedPos.map(String.init) ?? "unnumbered"
                        issues.append(
                            "\(key) [\(locale)] placeholder '\(ref.formatted)' position mismatch (expected \(expectedPos), got \(got))"
                        )
                    }
                }

                let substitutions = loc["substitutions"] as? [String: Any] ?? [:]
                for name in expectedPlaceholderNames.union(localePlaceholderNames).sorted() {
                    guard let sub = substitutions[name] as? [String: Any] else {
                        issues.append("\(key) [\(locale)] missing substitution '\(name)'")
                        continue
                    }

                    if let enSub = enSubstitutions[name] as? [String: Any] {
                        let enArgNum = (enSub["argNum"] as? NSNumber)?.intValue
                        let locArgNum = (sub["argNum"] as? NSNumber)?.intValue
                        if enArgNum == nil || locArgNum != enArgNum {
                            issues.append(
                                "\(key) [\(locale)] substitution '\(name)' argNum mismatch (expected \(enArgNum.map(String.init) ?? "nil"), got \(locArgNum.map(String.init) ?? "nil"))"
                            )
                        }

                        let enSpec = enSub["formatSpecifier"] as? String
                        let locSpec = sub["formatSpecifier"] as? String
                        if enSpec == nil || locSpec != enSpec {
                            issues.append(
                                "\(key) [\(locale)] substitution '\(name)' formatSpecifier mismatch (expected '\(enSpec ?? "nil")', got '\(locSpec ?? "nil")')"
                            )
                        }
                    }

                    if !hasNonEmptyPluralOther(in: sub) {
                        issues.append("\(key) [\(locale)] substitution '\(name)' missing non-empty plural 'other' value")
                    }
                }
            }
        }

        return issues
    }

    /// Guards against English placeholder text being copied verbatim into
    /// non-English locales just to satisfy locale coverage checks.
    @Test func noUntranslatedEnglishPlaceholdersInMainCatalog() throws {
        let mainStrings = try Self.loadStrings(Self.mainCatalogPath)
        let pluralPlaceholderPattern = try NSRegularExpression(pattern: Self.pluralPlaceholderRegexPattern)
        let allowedVerbatimKeys: Set<String> = [
            "app_info.app_name",
            "app_info.settings.relays.placeholder",
            "app_info.tagline",
            "common.ok",
            "content.input.group_placeholder",
            "friend_invite.paste_placeholder",
            "groups.transport.mesh",
            "groups.transport.nostr",
            "location_channels.custom_geohash_placeholder",
            "location_channels.mesh_label",
            "notices.source.mesh",
            "notices.tab.mesh",
            "place_feed.badge.pow",
            "place_feed.badge.tor",
            "place_feed.filter.pow",
            "push.wakeup.gateway_placeholder"
        ]

        var offenders: [String] = []
        var usedAllowlistKeys: Set<String> = []
        for (key, rawEntry) in mainStrings.sorted(by: { $0.key < $1.key }) {
            guard let entry = rawEntry as? [String: Any],
                  entry["shouldTranslate"] as? Bool != false,
                  let locs = entry["localizations"] as? [String: Any],
                  let enUnit = (locs["en"] as? [String: Any])?["stringUnit"] as? [String: Any],
                  let enValue = enUnit["value"] as? String
            else { continue }

            let enNormalized = enValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let enWithoutPluralPlaceholders = pluralPlaceholderPattern.stringByReplacingMatches(
                in: enNormalized,
                range: NSRange(enNormalized.startIndex..., in: enNormalized),
                withTemplate: ""
            )
            guard enWithoutPluralPlaceholders.range(of: #"[a-z]{2,}"#, options: .regularExpression) != nil else {
                continue
            }

            let matchingNonLatin = Self.verbatimNonLatinLocales(in: locs, matching: enNormalized)

            guard !matchingNonLatin.isEmpty else { continue }
            if allowedVerbatimKeys.contains(key) {
                usedAllowlistKeys.insert(key)
                continue
            }
            offenders.append("\(key): verbatim English in \(matchingNonLatin.joined(separator: ", "))")
        }

        #expect(
            offenders.isEmpty,
            """
            Untranslated English placeholders found in non-Latin locales:
            \(offenders.joined(separator: "\n"))
            """
        )

        let staleAllowlistKeys = allowedVerbatimKeys.subtracting(usedAllowlistKeys).sorted()
        #expect(
            staleAllowlistKeys.isEmpty,
            "Stale allowedVerbatimKeys entries: \(staleAllowlistKeys.joined(separator: ", "))"
        )
    }

    private static func stringUnitValue(for locale: String, in localizations: [String: Any]) -> String? {
        ((localizations[locale] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
    }

    private static func verbatimNonLatinLocales(
        in localizations: [String: Any],
        matching normalizedEnglish: String
    ) -> [String] {
        nonLatinLocales.filter { locale in
            guard let value = stringUnitValue(for: locale, in: localizations) else { return false }
            return value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalizedEnglish
        }
    }

    @Test func infoPlistCatalogCoversAllUsageDescriptionsAndLocales() throws {
        let plist = try AppInfoPlistContractTests.loadAppInfoPlist()
        let usageKeys = plist.keys.filter { $0.hasSuffix("UsageDescription") }.sorted()
        #expect(!usageKeys.isEmpty)

        let main = try Self.loadCatalog(Self.mainCatalogPath)
        let infoStrings = try Self.loadStrings(Self.infoPlistCatalogPath)
        let infoCatalog = Self.loadCatalog(strings: infoStrings)

        #expect(
            infoCatalog.allLocales == main.allLocales,
            "InfoPlist.xcstrings locales drifted from Localizable.xcstrings"
        )

        for key in usageKeys {
            let locales = infoCatalog.coverage[key] ?? []
            let missing = main.allLocales.subtracting(locales).sorted()
            #expect(missing.isEmpty, "InfoPlist key \(key) missing locales: \(missing.joined(separator: ", "))")

            let plistEn = try #require(plist[key] as? String)
            let locs = try #require((infoStrings[key] as? [String: Any])?["localizations"] as? [String: Any])
            let catalogEn = try #require(Self.stringUnitValue(for: "en", in: locs))
            #expect(catalogEn == plistEn, "InfoPlist.xcstrings 'en' value for \(key) drifted from Info.plist")

            let enNormalized = plistEn.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let verbatimNonLatin = Self.verbatimNonLatinLocales(in: locs, matching: enNormalized)
            #expect(
                verbatimNonLatin.isEmpty,
                "InfoPlist key \(key) has untranslated English in: \(verbatimNonLatin.joined(separator: ", "))"
            )
        }
    }

    @Test func projectKnownRegionsMatchMainCatalogLocales() throws {
        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\""))
        let regions = Set(
            try Self.pbxprojParenthesizedItems(listDeclaration: "knownRegions = (")
                .map { $0.trimmingCharacters(in: trimSet) }
                .filter { !$0.isEmpty && $0 != "Base" }
        )

        let main = try Self.loadCatalog(Self.mainCatalogPath)
        #expect(main.allLocales.contains("pt-PT"))
        #expect(main.allLocales.contains("pt-BR"))
        #expect(!main.allLocales.contains("pt"))
        #expect(
            regions == main.allLocales,
            """
            project.pbxproj knownRegions drifted from Localizable.xcstrings — \
            missing: \(main.allLocales.subtracting(regions).sorted()), \
            extra: \(regions.subtracting(main.allLocales).sorted())
            """
        )
    }

    /// Exercises raw-deflate decompression, multi-locale lookup, English
    /// fallback, and (when hosted inside the app bundle) runtime resolution of
    /// both compressed plain strings and native CLDR plural strings.
    @Test func compressedLocalizationsRoundTripAndBundleResolution() throws {
        let payload: [String: Any] = [
            "k": ["common.cancel", "only.en"],
            "l": [
                "en": ["cancel", "english only"],
                "es": ["cancelar", ""],
                "fa": ["لغو", ""],
                "ja": ["キャンセル", ""],
                "ar": ["إلغاء", ""]
            ]
        ]
        let raw = try JSONSerialization.data(withJSONObject: payload)
        let compressed = try (raw as NSData).compressed(using: .zlib) as Data

        let spanish = CompressedLocalizations(compressedData: compressed, preferredLanguages: ["es-MX"])
        #expect(spanish.lookup("common.cancel") == "cancelar")
        #expect(spanish.lookup("only.en") == "english only")
        #expect(spanish.lookup("missing.key") == nil)

        let farsi = CompressedLocalizations(compressedData: compressed, preferredLanguages: ["fa"])
        #expect(farsi.lookup("common.cancel") == "لغو")

        let japanese = CompressedLocalizations(compressedData: compressed, preferredLanguages: ["ja-JP"])
        #expect(japanese.lookup("common.cancel") == "キャンセル")

        let arabic = CompressedLocalizations(compressedData: compressed, preferredLanguages: ["ar"])
        #expect(arabic.lookup("common.cancel") == "إلغاء")

        let unsupported = CompressedLocalizations(compressedData: compressed, preferredLanguages: ["xx"])
        #expect(unsupported.lookup("common.cancel") == "cancel")

        if Bundle.main.bundlePath.hasSuffix(".app") {
            #expect(CompressedLocalizations.shared.lookup("common.cancel") != nil)
            #expect(String(localized: "common.cancel") != "common.cancel")
            #expect(!String(localized: "common.cancel").isEmpty)

            let onePerson = String(
                format: String(localized: "app_info.settings.bridge.cell_people"),
                locale: Locale(identifier: "en"),
                "9q8yy",
                1
            )
            let twoPeople = String(
                format: String(localized: "app_info.settings.bridge.cell_people"),
                locale: Locale(identifier: "en"),
                "9q8yy",
                2
            )
            #expect(onePerson.contains("1"))
            #expect(twoPeople.contains("2"))
            #expect(onePerson != twoPeople)

            let mainCatalog = try Self.loadCatalog(Self.mainCatalogPath)
            #expect(Set(AppLanguageSettings.availableLanguages) == mainCatalog.allLocales)
        }
    }

    @Test func languageEndonymsUseNormalCaseForMenuDisplay() {
        #expect(AppLanguageSettings.endonym(for: "en") == "English")
        #expect(AppLanguageSettings.endonym(for: "de") == "Deutsch")
        #expect(AppLanguageSettings.endonym(for: "es") == "Español")
        #expect(AppLanguageSettings.endonym(for: "fr") == "Français")
        #expect(AppLanguageSettings.endonym(for: "pt-BR") == "Português (Brasil)")
        #expect(AppLanguageSettings.endonym(for: "pt") == "Português (Portugal)")
        #expect(AppLanguageSettings.endonym(for: "ka") == "ქართული")
        #expect(AppLanguageSettings.endonym(for: "ru") == "Русский")
        #expect(AppLanguageSettings.endonym(for: "vi") == "Tiếng Việt")
    }

    @Test func portugueseUsesExplicitRegionalCodeAndMigratesLegacyOverride() throws {
        let suiteName = "chat.bitchat.tests.language-migration.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set("pt", forKey: AppLanguageSettings.overrideKey)
        defaults.set(["pt"], forKey: "AppleLanguages")
        AppLanguageSettings.migrateLegacyOverrideIfNeeded(defaults: defaults, domainName: suiteName)

        #expect(defaults.string(forKey: AppLanguageSettings.overrideKey) == "pt-PT")
        #expect(defaults.stringArray(forKey: "AppleLanguages") == ["pt-PT"])
    }

    @Test func readmeDoesNotInstructWritingZlibIntoSynchronizedSourceTree() throws {
        let readme = try String(
            contentsOf: Self.repoRoot.appendingPathComponent("README.md"),
            encoding: .utf8
        )
        #expect(
            !readme.contains("--zlib-out bitchat/"),
            """
            README.md must not instruct writing Localizations.zlib inside bitchat/: \
            bitchat is a PBXFileSystemSynchronizedRootGroup, so a file at \
            bitchat/Resources/Localizations.zlib collides with the Compress Localizations \
            Xcode build phase output.
            """
        )
        for target in ["bitchat_iOS", "bitchat_macOS"] {
            let exceptions = try Self.pbxprojParenthesizedItems(
                listDeclaration: "membershipExceptions = (",
                after: #"Exceptions for "bitchat" folder in "\#(target)" target"#
            ).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            #expect(exceptions.contains("Resources/Localizations.zlib"), "Stale source artifact would be bundled by \(target)")
        }
    }

    @Test func plainKeysPreserveFormatSpecifiersAcrossAllLocales() throws {
        for path in [
            Self.mainCatalogPath,
            Self.infoPlistCatalogPath,
            Self.shareExtensionCatalogPath,
            Self.nseCatalogPath
        ] {
            let issues = try Self.plainFormatSpecifierIssues(in: Self.loadStrings(path))
            #expect(
                issues.isEmpty,
                """
                Printf format-specifier mismatches in \(path):
                \(issues.joined(separator: "\n"))
                """
            )
        }
    }

    @Test func formatSpecifierValidatorCatchesMismatchedPlaceholders() throws {
        let malformed: [String: Any] = [
            "dropped_specifier": [
                "localizations": [
                    "en": ["stringUnit": ["value": "Hello %@"]],
                    "fr": ["stringUnit": ["value": "Bonjour"]]
                ]
            ],
            "dropped_dynamic_width": [
                "localizations": [
                    "en": ["stringUnit": ["value": "%*d %@"]],
                    "fr": ["stringUnit": ["value": "%@"]]
                ]
            ],
            "dynamic_precision_replaced_by_constant": [
                "localizations": [
                    "en": ["stringUnit": ["value": "%2$.*1$f"]],
                    "fr": ["stringUnit": ["value": "%2$.2f"]]
                ]
            ],
            "valid_reordering": [
                "localizations": [
                    "en": ["stringUnit": ["value": "%*.*f %@ %%"]],
                    "fr": ["stringUnit": ["value": "%4$@ %3$*1$.*2$f %%"]]
                ]
            ],
            "swapped_type": [
                "localizations": [
                    "en": ["stringUnit": ["value": "Sent %1$@ to %2$lld peers"]],
                    "de": ["stringUnit": ["value": "%2$lld Empfänger erhielten %1$d"]]
                ]
            ]
        ]
        let issues = try Self.plainFormatSpecifierIssues(in: malformed)
        #expect(issues.map { $0.prefix(while: { $0 != "[" }) } == [
            "dropped_dynamic_width", "dropped_specifier", "dynamic_precision_replaced_by_constant", "swapped_type"
        ])
    }

    private static func plainFormatSpecifierIssues(in strings: [String: Any]) throws -> [String] {
        let pattern = try NSRegularExpression(
            pattern: #"%(?:(\d+)\$)?[-+0 #]*(?:(\*(?:(\d+)\$)?)|\d+)?(?:\.(?:(\*(?:(\d+)\$)?)|\d*))?(hh|h|ll|l|q|L|z|t|j)?([@dDiuUxXoOfFeEgGcCsSpaA])|%%"#
        )

        func normalizedSpecifiers(in text: String) -> [String] {
            var result: [String] = []
            var nextImplicitIndex = 1
            let nsRange = NSRange(text.startIndex..., in: text)
            pattern.enumerateMatches(in: text, range: nsRange) { match, _, _ in
                guard let match, let wholeRange = Range(match.range, in: text) else { return }
                if text[wholeRange] == "%%" { return }
                func argumentIndex(_ positionGroup: Int) -> Int {
                    if let range = Range(match.range(at: positionGroup), in: text),
                       let parsed = Int(text[range]) {
                        return parsed
                    }
                    defer { nextImplicitIndex += 1 }
                    return nextImplicitIndex
                }
                // Width and precision stars are C int arguments, consumed before the value.
                if match.range(at: 2).location != NSNotFound {
                    result.append("\(argumentIndex(3)):d")
                }
                if match.range(at: 4).location != NSNotFound {
                    result.append("\(argumentIndex(5)):d")
                }
                let index = argumentIndex(1)
                let length = Range(match.range(at: 6), in: text).map { String(text[$0]) } ?? ""
                var conversion = Range(match.range(at: 7), in: text).map { String(text[$0]) } ?? ""
                if conversion == "i" { conversion = "d" }
                result.append("\(index):\(length)\(conversion)")
            }
            return result.sorted()
        }

        var issues: [String] = []
        for (key, rawEntry) in strings.sorted(by: { $0.key < $1.key }) {
            guard let entry = rawEntry as? [String: Any],
                  entry["shouldTranslate"] as? Bool != false,
                  let locs = entry["localizations"] as? [String: Any],
                  !locs.values.contains(where: {
                      guard let loc = $0 as? [String: Any] else { return false }
                      return loc["variations"] != nil || loc["substitutions"] != nil
                  }),
                  let enValue = stringUnitValue(for: "en", in: locs)
            else { continue }

            let expected = normalizedSpecifiers(in: enValue)
            for (locale, rawLoc) in locs.sorted(by: { $0.key < $1.key }) where locale != "en" {
                guard let loc = rawLoc as? [String: Any],
                      let unit = loc["stringUnit"] as? [String: Any],
                      let value = unit["value"] as? String
                else { continue }
                let actual = normalizedSpecifiers(in: value)
                if actual != expected {
                    issues.append("\(key)[\(locale)] expected \(expected), got \(actual)")
                }
            }
        }
        return issues
    }

    /// A literal `String(localized:)` key, with where it was written.
    private struct KeyReference {
        let key: String
        /// `path/to/File.swift:line`, relative to the repository root.
        let location: String
    }

    /// Every literal `String(localized:)` key under `sourceRoot`, with its
    /// repo-relative file and line so a failure points at the call site
    /// instead of just naming a file.
    private static func localizedKeyReferences(in sourceRoot: String) throws -> [KeyReference] {
        let pattern = try NSRegularExpression(pattern: #"String\(\s*localized:\s*"([^"\\]+)""#)
        let rootURL = repoRoot.appendingPathComponent(sourceRoot)
        let enumerator = try #require(FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: nil
        ))

        var references: [KeyReference] = []
        for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
            let source = try String(contentsOf: fileURL, encoding: .utf8)
            let relativePath = fileURL.path.replacingOccurrences(
                of: repoRoot.path + "/", with: ""
            )
            let range = NSRange(source.startIndex..., in: source)
            pattern.enumerateMatches(in: source, range: range) { match, _, _ in
                guard let match,
                      let keyRange = Range(match.range(at: 1), in: source),
                      let matchStart = Range(match.range, in: source)?.lowerBound
                else { return }
                let line = source[source.startIndex..<matchStart].count(where: { $0 == "\n" }) + 1
                references.append(KeyReference(
                    key: String(source[keyRange]),
                    location: "\(relativePath):\(line)"
                ))
            }
        }
        return references
    }
}
