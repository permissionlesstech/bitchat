//
// HTTPModels.swift
// PushGatewayCore
//
// HTTP/1.1 request/response models and shutdown coordination for the BitChat Push Gateway.
//
// This is free and unencumbered software released into the public domain.
//

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Dispatch
import Foundation
import Synchronization

/// Concurrency-safe, unbuffered standard I/O helpers that write directly to
/// `STDOUT_FILENO` / `STDERR_FILENO` without referencing non-Sendable C global
/// `stdout` / `stderr` pointers on Linux Swift 6.
public enum PushGatewayIO {
    public static func writeStderr(_ line: String) {
        writeAll(fd: STDERR_FILENO, text: "\(line)\n")
    }

    public static func writeStdout(_ line: String) {
        writeAll(fd: STDOUT_FILENO, text: "\(line)\n")
    }

    private static func writeAll(fd: Int32, text: String) {
        let bytes = Array(text.utf8)
        var written = 0
        while written < bytes.count {
            let n = bytes.withUnsafeBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return 0 }
                #if canImport(Darwin)
                return Darwin.write(fd, base.advanced(by: written), bytes.count - written)
                #elseif canImport(Glibc)
                return Glibc.write(fd, base.advanced(by: written), bytes.count - written)
                #else
                return bytes.count - written
                #endif
            }
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            written += n
        }
    }
}

/// Synchronizes signal-driven and normal-return shutdown paths so `store.flush()`
/// always executes exactly once and completes before the process exits.
public final class GracefulShutdownCoordinator: @unchecked Sendable {
    private let started = Mutex(false)
    private let completed = DispatchSemaphore(value: 0)
    private let action: @Sendable () -> Void

    public init(action: @escaping @Sendable () -> Void) {
        self.action = action
    }

    /// Runs the shutdown action once (if first caller) or blocks until the in-progress
    /// shutdown action finishes.
    public func runOnceAndWait() {
        let shouldRun: Bool = started.withLock { started in
            guard !started else { return false }
            started = true
            return true
        }
        if shouldRun {
            action()
            completed.signal()
        } else {
            completed.wait()
            completed.signal()
        }
    }
}

public struct HTTPRequest: Equatable, Sendable {
    public let method: String
    public let path: String
    public let query: String?
    public let headers: [String: String]
    public let body: Data
    public let remoteAddress: String?

    public init(
        method: String,
        path: String,
        headers: [String: String],
        body: Data,
        remoteAddress: String? = nil,
        query: String? = nil
    ) {
        self.method = method
        self.path = path
        self.query = query
        self.headers = headers
        self.body = body
        self.remoteAddress = remoteAddress
    }

    public func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }

    public func queryParam(_ name: String) -> String? {
        guard let query, !query.isEmpty else { return nil }
        var comps = URLComponents()
        comps.percentEncodedQuery = query
        return comps.queryItems?.first(where: { $0.name == name })?.value
    }
}

public struct HTTPResponse: Equatable, Sendable {
    public let statusCode: Int
    public let body: Data

    public init(statusCode: Int, body: Data) {
        self.statusCode = statusCode
        self.body = body
    }

    public init(statusCode: Int, json: [String: Any]) {
        self.statusCode = statusCode
        self.body = (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8)
    }

    public var statusText: String {
        switch statusCode {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 409: return "Conflict"
        case 413: return "Payload Too Large"
        case 429: return "Too Many Requests"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        case 505: return "HTTP Version Not Supported"
        default: return "Error"
        }
    }
}
