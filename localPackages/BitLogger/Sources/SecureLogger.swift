//
// SecureLogger.swift
// BitLogger
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import Foundation
import Synchronization
#if canImport(os.log)
import os.log
#else
public struct OSLog {
    public let subsystem: String
    public let category: String

    public init(subsystem: String, category: String) {
        self.subsystem = subsystem
        self.category = category
    }
}

public struct OSLogType: CustomStringConvertible {
    private let label: String

    private init(_ label: String) {
        self.label = label
    }

    public var description: String { label }

    public static let debug = OSLogType("debug")
    public static let info = OSLogType("info")
    public static let `default` = OSLogType("default")
    public static let error = OSLogType("error")
    public static let fault = OSLogType("fault")
}

@usableFromInline
let secureLoggerFallbackFormatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
}()

@usableFromInline
func os_log(_ message: StaticString, log: OSLog, type: OSLogType, _ args: CVarArg...) {
    let rawFormat = String(describing: message)
    let format = rawFormat
        .replacingOccurrences(of: "%{public}@", with: "%@")
        .replacingOccurrences(of: "%{private}@", with: "%@")
    let formatted = String(format: format, arguments: args)
    let timestamp = secureLoggerFallbackFormatter.string(from: Date())
    // swiftlint:disable:next no_production_print
    print("[\(timestamp)] [\(log.subsystem)::\(log.category)] [\(type.description)] \(formatted)")
}
#endif

/// Centralized security-aware logging framework.
/// All emissions and ring-buffer storage are compiled out of Release builds (`#if DEBUG`).
public final class SecureLogger {

    // MARK: - Log Levels

    public enum LogLevel: String, CaseIterable, Sendable, Comparable {
        case debug
        case info
        case warning
        case error
        case fault

        fileprivate var order: Int {
            switch self {
            case .debug: return 0
            case .info: return 1
            case .warning: return 2
            case .error: return 3
            case .fault: return 4
            }
        }

        public static func < (lhs: LogLevel, rhs: LogLevel) -> Bool {
            lhs.order < rhs.order
        }

        public var shortLabel: String {
            switch self {
            case .debug: return "DEBUG"
            case .info: return "INFO"
            case .warning: return "WARN"
            case .error: return "ERROR"
            case .fault: return "FAULT"
            }
        }

        var osLogType: OSLogType {
            switch self {
            case .debug: return .debug
            case .info: return .info
            case .warning: return .default
            case .error: return .error
            case .fault: return .fault
            }
        }

        fileprivate static func parse(_ raw: String?) -> LogLevel? {
            guard let normalized = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !normalized.isEmpty else {
                return nil
            }
            switch normalized {
            case "debug": return .debug
            case "info": return .info
            case "warn", "warning": return .warning
            case "error": return .error
            case "fault": return .fault
            default: return nil
            }
        }
    }

    // MARK: - Buffered Entry (Debug-Only Diagnostics)

    public struct LogEntry: Identifiable, Sendable {
        public let id: UInt64
        public let timestamp: Date
        public let level: LogLevel
        public let category: String
        public let fileName: String
        public let line: Int
        public let function: String
        public let message: String

        public init(
            id: UInt64,
            timestamp: Date,
            level: LogLevel,
            category: String,
            fileName: String,
            line: Int,
            function: String,
            message: String
        ) {
            self.id = id
            self.timestamp = timestamp
            self.level = level
            self.category = category
            self.fileName = fileName
            self.line = line
            self.function = function
            self.message = message
        }
    }

    // MARK: - Formatters & Ring Buffer (DEBUG only)

    #if DEBUG
    private static let persistedLevelDefaultsKey = "bitchat.debug.minimumLogLevel"
    private static let maxBufferedEntries = 3_000

    private final class TimestampFormatters: @unchecked Sendable {
        let log: DateFormatter = {
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss.SSS"
            formatter.timeZone = TimeZone.current
            return formatter
        }()

        let export: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            return formatter
        }()
    }

    private static let timestampFormatters = Mutex(TimestampFormatters())

    private final class RingBuffer: Sendable {
        private struct State {
            var storage: [LogEntry?]
            var writeIndex: Int = 0
            var count: Int = 0
            var nextID: UInt64 = 1
        }

        private let capacity: Int
        private let state: Mutex<State>

        init(capacity: Int) {
            let bounded = max(1, capacity)
            self.capacity = bounded
            self.state = Mutex(State(storage: Array(repeating: nil, count: bounded)))
        }

        func append(
            timestamp: Date,
            level: LogLevel,
            category: String,
            fileName: String,
            line: Int,
            function: String,
            message: String
        ) {
            let capacity = self.capacity
            state.withLock { state in
                let entry = LogEntry(
                    id: state.nextID,
                    timestamp: timestamp,
                    level: level,
                    category: category,
                    fileName: fileName,
                    line: line,
                    function: function,
                    message: message
                )
                state.nextID &+= 1
                state.storage[state.writeIndex] = entry
                state.writeIndex = (state.writeIndex + 1) % capacity
                if state.count < capacity {
                    state.count += 1
                }
            }
        }

        var entryCount: Int {
            state.withLock { $0.count }
        }

        func snapshot(minLevel: LogLevel, category: String?, limit: Int?) -> [LogEntry] {
            let capacity = self.capacity
            let result: [LogEntry] = state.withLock { state in
                let currentCount = state.count
                guard currentCount > 0 else { return [] }
                let start = (state.writeIndex - currentCount + capacity) % capacity
                var entries: [LogEntry] = []
                entries.reserveCapacity(min(currentCount, limit ?? currentCount))
                for offset in 0..<currentCount {
                    if let entry = state.storage[(start + offset) % capacity] {
                        if entry.level >= minLevel && (category == nil || entry.category == category) {
                            entries.append(entry)
                        }
                    }
                }
                return entries
            }
            if let limit, limit >= 0, result.count > limit {
                return Array(result.suffix(limit))
            }
            return result
        }

        func clear() {
            let capacity = self.capacity
            state.withLock { state in
                for i in 0..<capacity {
                    state.storage[i] = nil
                }
                state.writeIndex = 0
                state.count = 0
            }
        }
    }

    private static let ringBuffer = RingBuffer(capacity: maxBufferedEntries)
    #endif

    // MARK: - Global Threshold

    private static let minimumLevelState = Mutex<LogLevel>({
        #if DEBUG
        if let envLevel = LogLevel.parse(ProcessInfo.processInfo.environment["BITCHAT_LOG_LEVEL"]) {
            return envLevel
        }
        if let persistedLevel = LogLevel.parse(UserDefaults.standard.string(forKey: persistedLevelDefaultsKey)) {
            return persistedLevel
        }
        return .info
        #else
        return .fault
        #endif
    }())

    /// Minimum level that will be logged.
    /// Precedence on startup: `BITCHAT_LOG_LEVEL` env var > persisted `#if DEBUG` override > `.info`.
    public static var minimumLevel: LogLevel {
        get { minimumLevelState.withLock { $0 } }
        set { minimumLevelState.withLock { $0 = newValue } }
    }

    /// Updates `minimumLevel` immediately and persists the choice across untethered Debug launches.
    public static func setPersistedMinimumLevel(_ level: LogLevel) {
        #if DEBUG
        minimumLevel = level
        UserDefaults.standard.set(level.rawValue, forKey: persistedLevelDefaultsKey)
        #endif
    }

    /// Whether the active launch environment explicitly forced `BITCHAT_LOG_LEVEL`.
    public static var hasEnvironmentLevelOverride: Bool {
        #if DEBUG
        return LogLevel.parse(ProcessInfo.processInfo.environment["BITCHAT_LOG_LEVEL"]) != nil
        #else
        return false
        #endif
    }

    private static func shouldLog(_ level: LogLevel) -> Bool {
        level.order >= minimumLevel.order
    }
}

// MARK: - Debug Buffer Accessors

public extension SecureLogger {
    static var bufferedEntryCount: Int {
        #if DEBUG
        return ringBuffer.entryCount
        #else
        return 0
        #endif
    }

    static func recentEntries(
        minLevel: LogLevel = .debug,
        category: String? = nil,
        limit: Int? = nil
    ) -> [LogEntry] {
        #if DEBUG
        return ringBuffer.snapshot(minLevel: minLevel, category: category, limit: limit)
        #else
        return []
        #endif
    }

    static func exportLogText(
        header: String? = nil,
        minLevel: LogLevel = .debug,
        category: String? = nil
    ) -> String {
        #if DEBUG
        let entries = ringBuffer.snapshot(minLevel: minLevel, category: category, limit: nil)
        var lines: [String] = []
        lines.reserveCapacity(entries.count + 4)
        if let header, !header.isEmpty {
            lines.append(header)
        }
        let activeLevel = minimumLevel.rawValue
        timestampFormatters.withLock { formatters in
            let exportedAt = formatters.export.string(from: Date())
            lines.append("# exported_utc=\(exportedAt) entries=\(entries.count) active_level=\(activeLevel)")
            for entry in entries {
                let ts = formatters.export.string(from: entry.timestamp)
                lines.append("\(ts) [\(entry.level.shortLabel)] [\(entry.category)] [\(entry.fileName):\(entry.line) \(entry.function)] \(entry.message)")
            }
        }
        return lines.joined(separator: "\n") + "\n"
        #else
        return ""
        #endif
    }

    static func clearBuffer() {
        #if DEBUG
        ringBuffer.clear()
        #endif
    }
}

// MARK: - Public Logging Methods

public extension SecureLogger {

    // Each wrapper checks the level BEFORE evaluating the autoclosure so
    // filtered messages never pay for string interpolation — this matters on
    // hot paths that log per packet/event. In Release builds (`#if !DEBUG`),
    // `@inlinable @inline(__always)` compiles the empty stub away across module
    // boundaries so callers never allocate autoclosure capture contexts.
    #if DEBUG
    static func debug(_ message: @autoclosure () -> String, category: OSLog = .noise,
                      file: String = #file, line: Int = #line, function: String = #function) {
        guard shouldLog(.debug) else { return }
        log(message(), category: category, level: .debug, file: file, line: line, function: function)
    }

    static func info(_ message: @autoclosure () -> String, category: OSLog = .noise,
                     file: String = #file, line: Int = #line, function: String = #function) {
        guard shouldLog(.info) else { return }
        log(message(), category: category, level: .info, file: file, line: line, function: function)
    }

    static func warning(_ message: @autoclosure () -> String, category: OSLog = .noise,
                        file: String = #file, line: Int = #line, function: String = #function) {
        guard shouldLog(.warning) else { return }
        log(message(), category: category, level: .warning, file: file, line: line, function: function)
    }

    static func error(_ message: @autoclosure () -> String, category: OSLog = .noise,
                      file: String = #file, line: Int = #line, function: String = #function) {
        guard shouldLog(.error) else { return }
        log(message(), category: category, level: .error, file: file, line: line, function: function)
    }

    /// Log errors with context
    static func error(_ error: Error, context: @autoclosure () -> String, category: OSLog = .noise,
                      file: String = #file, line: Int = #line, function: String = #function) {
        guard shouldLog(.error) else { return }
        let sanitizedContext = context().sanitized()
        let errorDesc = error.localizedDescription.sanitized()
        emitSanitized(
            "Error in \(sanitizedContext): \(errorDesc)",
            category: category,
            level: .error,
            file: file,
            line: line,
            function: function
        )
    }
    #else
    @inlinable @inline(__always)
    static func debug(_ message: @autoclosure () -> String, category: OSLog = .noise,
                      file: String = #file, line: Int = #line, function: String = #function) {}

    @inlinable @inline(__always)
    static func info(_ message: @autoclosure () -> String, category: OSLog = .noise,
                     file: String = #file, line: Int = #line, function: String = #function) {}

    @inlinable @inline(__always)
    static func warning(_ message: @autoclosure () -> String, category: OSLog = .noise,
                        file: String = #file, line: Int = #line, function: String = #function) {}

    @inlinable @inline(__always)
    static func error(_ message: @autoclosure () -> String, category: OSLog = .noise,
                      file: String = #file, line: Int = #line, function: String = #function) {}

    @inlinable @inline(__always)
    static func error(_ error: Error, context: @autoclosure () -> String, category: OSLog = .noise,
                      file: String = #file, line: Int = #line, function: String = #function) {}
    #endif
}

// MARK: Security Event Logging

public extension SecureLogger {

    enum SecurityEvent {
        case handshakeStarted(peerID: String)
        case handshakeCompleted(peerID: String)
        case handshakeFailed(peerID: String, error: String)
        case sessionExpired(peerID: String)
        case authenticationFailed(peerID: String)

        var message: String {
            switch self {
            case .handshakeStarted(let peerID):
                return "Handshake started with peer: \(peerID.sanitized())"
            case .handshakeCompleted(let peerID):
                return "Handshake completed with peer: \(peerID.sanitized())"
            case .handshakeFailed(let peerID, let error):
                return "Handshake failed with peer: \(peerID.sanitized()), error: \(error.sanitized())"
            case .sessionExpired(let peerID):
                return "Session expired for peer: \(peerID.sanitized())"
            case .authenticationFailed(let peerID):
                return "Authentication failed for peer: \(peerID.sanitized())"
            }
        }
    }

    static func info(_ event: SecurityEvent, file: String = #file, line: Int = #line, function: String = #function) {
        logSecurityEvent(event, level: .info, file: file, line: line, function: function)
    }

    static func warning(_ event: SecurityEvent, file: String = #file, line: Int = #line, function: String = #function) {
        logSecurityEvent(event, level: .warning, file: file, line: line, function: function)
    }

    static func error(_ event: SecurityEvent, file: String = #file, line: Int = #line, function: String = #function) {
        logSecurityEvent(event, level: .error, file: file, line: line, function: function)
    }
}

// MARK: - Convenience Extensions

public extension SecureLogger {

    enum KeyOperation: String, CustomStringConvertible {
        case load
        case create
        case generate
        case delete
        case save

        public var description: String { rawValue }
    }

    /// Log key management operations
    static func logKeyOperation(_ operation: KeyOperation, keyType: String, success: Bool = true,
                                file: String = #file, line: Int = #line, function: String = #function) {
        if success {
            debug("Key operation '\(operation)' for \(keyType) succeeded", category: .keychain, file: file, line: line, function: function)
        } else {
            error("Key operation '\(operation)' for \(keyType) failed", category: .keychain, file: file, line: line, function: function)
        }
    }
}

// MARK: - Private Helpers

private extension SecureLogger {
    /// Log general messages with automatic sensitive data filtering.
    /// Sanitizes the raw message *before* attaching timestamp/location so
    /// repeated messages actually hit `String.sanitized()`'s cache.
    static func log(_ message: @autoclosure () -> String, category: OSLog, level: LogLevel,
                    file: String, line: Int, function: String) {
        // All public wrappers are compiled out of release builds; this core
        // is gated too so no future call path can reintroduce production
        // logging. bitchat is privacy-first: release builds emit nothing.
        #if DEBUG
        guard shouldLog(level) else { return }
        let sanitizedMessage = message().sanitized()
        emitSanitized(
            sanitizedMessage,
            category: category,
            level: level,
            file: file,
            line: line,
            function: function
        )
        #endif
    }

    /// Log a security event
    static func logSecurityEvent(_ event: SecurityEvent, level: LogLevel = .info,
                                 file: String, line: Int, function: String) {
        #if DEBUG
        guard shouldLog(level) else { return }
        emitSanitized(
            event.message,
            category: .security,
            level: level,
            file: file,
            line: line,
            function: function
        )
        #endif
    }

    #if DEBUG
    static func emitSanitized(
        _ sanitizedMessage: String,
        category: OSLog,
        level: LogLevel,
        file: String,
        line: Int,
        function: String
    ) {
        let now = Date()
        let fileName = (file as NSString).lastPathComponent
        let timestamp = timestampFormatters.withLock { $0.log.string(from: now) }

        let formatted = "[\(timestamp)] [\(fileName):\(line) \(function)] \(sanitizedMessage)"
        os_log("%{public}@", log: category, type: level.osLogType, formatted)

        ringBuffer.append(
            timestamp: now,
            level: level,
            category: OSLog.categoryName(for: category),
            fileName: fileName,
            line: line,
            function: function,
            message: sanitizedMessage
        )
    }
    #endif
}
