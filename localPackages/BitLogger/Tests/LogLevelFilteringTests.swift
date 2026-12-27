import XCTest
#if canImport(os.log)
import os.log
#endif
@testable import BitLogger

/// The public logging wrappers must not evaluate their message autoclosure
/// when the level is filtered out — hot paths log per packet/event, and
/// building a discarded interpolated string on each call is real overhead.
final class LogLevelFilteringTests: XCTestCase {
    private final class EvaluationCounter {
        var count = 0
        func message() -> String {
            count += 1
            return "expensive interpolation"
        }
    }

    private var originalLevel: SecureLogger.LogLevel = .info

    override func setUp() {
        super.setUp()
        originalLevel = SecureLogger.minimumLevel
        SecureLogger.clearBuffer()
    }

    override func tearDown() {
        SecureLogger.clearBuffer()
        SecureLogger.minimumLevel = originalLevel
        super.tearDown()
    }

    func testFilteredDebugMessageIsNeverEvaluated() {
        SecureLogger.minimumLevel = .info
        let counter = EvaluationCounter()

        SecureLogger.debug(counter.message())

        XCTAssertEqual(counter.count, 0, "Filtered debug message should not be constructed")
    }

    func testFilteredInfoMessageIsNeverEvaluated() {
        SecureLogger.minimumLevel = .error
        let counter = EvaluationCounter()

        SecureLogger.info(counter.message())

        XCTAssertEqual(counter.count, 0, "Filtered info message should not be constructed")
    }

    func testEnabledLevelStillEvaluatesMessage() {
        SecureLogger.minimumLevel = .debug
        let counter = EvaluationCounter()

        SecureLogger.warning(counter.message())

        XCTAssertEqual(counter.count, 1, "Enabled levels must still log")
    }

    func testFilteredErrorWithContextIsNeverEvaluated() {
        SecureLogger.minimumLevel = .fault
        let counter = EvaluationCounter()
        let err = NSError(domain: "BitLoggerTest", code: 1)

        SecureLogger.error(err, context: counter.message(), category: .ble)

        XCTAssertEqual(counter.count, 0, "Filtered error(error, context:) should not evaluate context")
    }

    func testRingBufferCapturesCategoryLevelAndSanitizesMessage() {
        SecureLogger.minimumLevel = .debug
        let fullFP = String(repeating: "a", count: 64)

        SecureLogger.info("Connected peer fp=\(fullFP)", category: .ble)
        SecureLogger.warning("Routing fallback", category: .routing)

        let entries = SecureLogger.recentEntries()
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].category, "ble")
        XCTAssertEqual(entries[0].level, .info)
        XCTAssertTrue(entries[0].message.contains("aaaaaaaa..."))
        XCTAssertFalse(entries[0].message.contains(fullFP))

        XCTAssertEqual(entries[1].category, "routing")
        XCTAssertEqual(entries[1].level, .warning)

        let routingOnly = SecureLogger.recentEntries(minLevel: .warning, category: "routing")
        XCTAssertEqual(routingOnly.count, 1)
        XCTAssertEqual(routingOnly[0].message, "Routing fallback")

        let exported = SecureLogger.exportLogText(header: "# test-header", minLevel: .info, category: "ble")
        XCTAssertTrue(exported.contains("# test-header"))
        XCTAssertTrue(exported.contains("[INFO] [ble]"))
        XCTAssertFalse(exported.contains("Routing fallback"))

        SecureLogger.clearBuffer()
        XCTAssertEqual(SecureLogger.bufferedEntryCount, 0)
    }

    func testAllBuiltInCategoriesResolveToKnownNames() {
        let pairs: [(OSLog, String)] = [
            (.ble, "ble"),
            (.routing, "routing"),
            (.noise, "noise"),
            (.nostr, "nostr"),
            (.sync, "sync"),
            (.media, "media"),
            (.voice, "voice"),
            (.courier, "courier"),
            (.tor, "tor"),
            (.push, "push"),
            (.security, "security"),
            (.encryption, "encryption"),
            (.keychain, "keychain"),
            (.session, "session")
        ]
        for (log, expected) in pairs {
            XCTAssertEqual(OSLog.categoryName(for: log), expected)
            XCTAssertTrue(OSLog.knownCategoryNames.contains(expected))
        }
    }
}
