import Foundation
import Testing

/// Guards against test runs that leave files in `~/Library/Preferences`.
///
/// `UserDefaults(suiteName:)` with a plain name writes
/// `~/Library/Preferences/<name>.plist`. `removePersistentDomain` does not
/// delete that file. A unique name then adds one file per test, per run.
/// Get the name from `TestEnvironment.scratchSuiteName` instead.
///
/// This is a text scan. It does not see every possible way to make a name.
struct TestDefaultsHygieneTests {
    private static let testsRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // TestUtilities
        .deletingLastPathComponent()  // bitchatTests

    @Test func testSuitesTakeTheirNamesFromTheHelper() throws {
        // A string or a UUID passed to the initializer, or a string assigned
        // to a variable such as `suiteName`.
        let plainName = try NSRegularExpression(
            pattern: #"UserDefaults\(suiteName:\s*(?:"|UUID\()|[Ss]uite(?:Name)?[0-9]?(?::\s*String\??)?\s*=\s*""#
        )
        let enumerator = FileManager.default.enumerator(
            at: Self.testsRoot,
            includingPropertiesForKeys: nil
        )

        var scanned = 0
        var offenders: [String] = []
        while let url = enumerator?.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            scanned += 1
            let lines = try String(contentsOf: url, encoding: .utf8)
                .components(separatedBy: .newlines)
            for (index, text) in lines.enumerated() {
                let range = NSRange(text.startIndex..., in: text)
                guard plainName.firstMatch(in: text, range: range) != nil else { continue }
                offenders.append("\(url.lastPathComponent):\(index + 1) — \(text.trimmingCharacters(in: .whitespaces))")
            }
        }

        #expect(scanned > 0, "hygiene scan found no test sources — check the path")
        #expect(
            offenders.isEmpty,
            """
            A plain suite name leaves a file in ~/Library/Preferences. Use \
            TestEnvironment.scratchSuiteName.

            \(offenders.joined(separator: "\n"))
            """
        )
    }
}
