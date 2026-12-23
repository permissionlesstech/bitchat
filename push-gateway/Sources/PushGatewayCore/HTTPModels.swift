//
// HTTPModels.swift
// PushGatewayCore
//
// HTTP/1.1 request/response models and shutdown coordination for the BitChat Push Gateway.
//
// This is free and unencumbered software released into the public domain.
//

import Dispatch
import Foundation
import Synchronization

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
        case 413: return "Payload Too Large"
        case 429: return "Too Many Requests"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        case 505: return "HTTP Version Not Supported"
        default: return "Error"
        }
    }
}
