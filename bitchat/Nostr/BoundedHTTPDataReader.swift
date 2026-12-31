import Foundation
import Synchronization
import Tor

/// Chunked, strictly byte-bounded HTTP body reader.
/// Avoids byte-by-byte `AsyncBytes` suspensions while enforcing `maximumBytes`
/// before unbounded memory allocation and refusing HTTP redirects before
/// following them (preventing HTTPS→HTTP downgrades, auth/proof leakage, and
/// redirect-based SSRF).
final class BoundedHTTPDataReader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let maxValidatedRedirects = 3

    private struct State: @unchecked Sendable {
        var expectedURL: URL?
        var redirectCount = 0
        var buffer = Data()
        var httpResponse: HTTPURLResponse?
        var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
        var settled = false
        weak var task: URLSessionDataTask?
    }

    private let maximumBytes: Int
    private let requireSuccessStatus: Bool
    private let allowValidatedHTTPSRedirects: Bool
    private let originalMethod: String
    private let state: Mutex<State>

    private init(
        expectedURL: URL?,
        maximumBytes: Int,
        requireSuccessStatus: Bool,
        allowValidatedHTTPSRedirects: Bool,
        originalMethod: String
    ) {
        self.state = Mutex(State(expectedURL: expectedURL))
        self.maximumBytes = maximumBytes
        self.requireSuccessStatus = requireSuccessStatus
        self.allowValidatedHTTPSRedirects = allowValidatedHTTPSRedirects
        self.originalMethod = originalMethod
    }

    static func fetch(
        request: URLRequest,
        using session: URLSession,
        maximumBytes: Int
    ) async throws -> Data {
        let (data, _) = try await fetchInternal(
            request: request,
            maximumBytes: maximumBytes,
            requireSuccessStatus: true,
            allowValidatedHTTPSRedirects: false,
            makeTask: { request, delegate in
                let task = session.dataTask(with: request)
                task.delegate = delegate
                return task
            }
        )
        return data
    }

    static func fetch(
        request: URLRequest,
        using torURLSession: TorURLSession,
        context: TorURLSession.IsolationContext,
        maximumBytes: Int
    ) async throws -> Data {
        let (data, _) = try await fetchInternal(
            request: request,
            maximumBytes: maximumBytes,
            requireSuccessStatus: true,
            allowValidatedHTTPSRedirects: false,
            makeTask: { request, delegate in
                torURLSession.dataTask(for: context, with: request, delegate: delegate)
            }
        )
        return data
    }

    /// Executes `request` on `session` enforcing `maximumBytes` on the response
    /// body and returning both body bytes and `HTTPURLResponse`.
    ///
    /// By default (`allowValidatedHTTPSRedirects == false`), all HTTP redirects
    /// are refused before following (preventing HTTPS→HTTP downgrades, auth/proof
    /// leakage, and redirect-based SSRF). Callers fetching unauthenticated
    /// content-addressed media (e.g., SHA-256-verified Blossom GETs that servers
    /// redirect to CDNs) may opt into `allowValidatedHTTPSRedirects: true`,
    /// which follows at most 3 `GET` redirects whose targets pass
    /// `NostrProtocol.validatedRemoteHTTPSURL` while stripping `Authorization`
    /// and `Cookie` headers.
    static func fetchResponse(
        request: URLRequest,
        using session: URLSession,
        maximumBytes: Int,
        allowValidatedHTTPSRedirects: Bool = false
    ) async throws -> (Data, HTTPURLResponse) {
        try await fetchInternal(
            request: request,
            maximumBytes: maximumBytes,
            requireSuccessStatus: false,
            allowValidatedHTTPSRedirects: allowValidatedHTTPSRedirects,
            makeTask: { request, delegate in
                let task = session.dataTask(with: request)
                task.delegate = delegate
                return task
            }
        )
    }

    /// Executes `request` atomically through `torURLSession` for `context`,
    /// creating the `URLSessionDataTask` and attaching its delegate under
    /// `TorURLSession`'s lock so concurrent `rebuild()` / `rotateSession(for:)`
    /// calls cannot invalidate the session before task creation.
    static func fetchResponse(
        request: URLRequest,
        using torURLSession: TorURLSession,
        context: TorURLSession.IsolationContext,
        maximumBytes: Int,
        allowValidatedHTTPSRedirects: Bool = false,
        requireTorProxy: Bool = false
    ) async throws -> (Data, HTTPURLResponse) {
        try await fetchInternal(
            request: request,
            maximumBytes: maximumBytes,
            requireSuccessStatus: false,
            allowValidatedHTTPSRedirects: allowValidatedHTTPSRedirects,
            makeTask: { request, delegate in
                if requireTorProxy {
                    guard let task = torURLSession.torOnlyDataTask(
                        for: context,
                        with: request,
                        delegate: delegate
                    ) else {
                        throw URLError(.networkConnectionLost)
                    }
                    return task
                }
                return torURLSession.dataTask(for: context, with: request, delegate: delegate)
            }
        )
    }

    private static func fetchInternal(
        request: URLRequest,
        maximumBytes: Int,
        requireSuccessStatus: Bool,
        allowValidatedHTTPSRedirects: Bool,
        makeTask: @escaping @Sendable (URLRequest, BoundedHTTPDataReader) throws -> URLSessionDataTask
    ) async throws -> (Data, HTTPURLResponse) {
        let method = (request.httpMethod ?? "GET").uppercased()
        let hasAuthHeader = request.value(forHTTPHeaderField: "Authorization") != nil
        let reader = BoundedHTTPDataReader(
            expectedURL: request.url,
            maximumBytes: maximumBytes,
            requireSuccessStatus: requireSuccessStatus,
            allowValidatedHTTPSRedirects: allowValidatedHTTPSRedirects && method == "GET" && !hasAuthHeader,
            originalMethod: method
        )
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                reader.start(continuation: continuation) {
                    try makeTask(request, reader)
                }
            }
        } onCancel: {
            reader.cancel()
        }
    }

    private func start(
        continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>,
        makeTask: () throws -> URLSessionDataTask
    ) {
        let alreadySettled = state.withLock { state -> Bool in
            if state.settled {
                return true
            }
            state.continuation = continuation
            return false
        }
        if alreadySettled {
            continuation.resume(throwing: CancellationError())
            return
        }

        let createdTask: URLSessionDataTask
        do {
            createdTask = try makeTask()
        } catch {
            finish(with: .failure(error))
            return
        }

        let cancelledBeforeStart = state.withLock { state -> Bool in
            if state.settled {
                return true
            }
            state.task = createdTask
            return false
        }
        if cancelledBeforeStart {
            createdTask.cancel()
            return
        }

        createdTask.resume()
    }

    private func cancel() {
        let (activeTask, pendingContinuation) = state.withLock { state -> (URLSessionDataTask?, CheckedContinuation<(Data, HTTPURLResponse), Error>?) in
            let task = state.task
            if !state.settled {
                state.settled = true
                let cont = state.continuation
                state.continuation = nil
                return (task, cont)
            }
            return (task, nil)
        }

        activeTask?.cancel()
        pendingContinuation?.resume(throwing: CancellationError())
    }

    private func finish(with result: Result<(Data, HTTPURLResponse), Error>) {
        let pendingContinuation = state.withLock { state -> CheckedContinuation<(Data, HTTPURLResponse), Error>? in
            guard !state.settled else { return nil }
            state.settled = true
            let cont = state.continuation
            state.continuation = nil
            return cont
        }

        pendingContinuation?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        _ = session
        _ = task
        _ = response
        guard allowValidatedHTTPSRedirects,
              originalMethod == "GET",
              let targetURL = request.url,
              NostrProtocol.validatedRemoteHTTPSURL(targetURL.absoluteString) != nil else {
            completionHandler(nil)
            return
        }

        let allowed = state.withLock { state -> Bool in
            guard state.redirectCount < Self.maxValidatedRedirects else {
                return false
            }
            state.redirectCount += 1
            state.expectedURL = targetURL
            return true
        }
        guard allowed else {
            completionHandler(nil)
            return
        }

        var sanitized = URLRequest(url: targetURL)
        sanitized.httpMethod = "GET"
        sanitized.timeoutInterval = request.timeoutInterval
        sanitized.cachePolicy = request.cachePolicy
        sanitized.httpShouldHandleCookies = false
        completionHandler(sanitized)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        _ = session
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(with: .failure(URLError(.badServerResponse)))
            return
        }
        if (300...399).contains(http.statusCode) {
            completionHandler(.cancel)
            finish(with: .failure(URLError(.badServerResponse)))
            return
        }
        let currentExpectedURL = state.withLock { $0.expectedURL }
        guard http.url == currentExpectedURL else {
            completionHandler(.cancel)
            finish(with: .failure(URLError(.badServerResponse)))
            return
        }
        if requireSuccessStatus, !(200...299).contains(http.statusCode) {
            completionHandler(.cancel)
            finish(with: .failure(URLError(.badServerResponse)))
            return
        }
        guard http.expectedContentLength <= Int64(maximumBytes) else {
            completionHandler(.cancel)
            finish(with: .failure(URLError(.dataLengthExceedsMaximum)))
            return
        }
        state.withLock { state in
            state.httpResponse = http
            if http.expectedContentLength > 0 {
                // Cap initial pre-allocation so an untrusted server advertising a
                // large Content-Length and stalling cannot force multi-MiB heap
                // allocation before sending payload bytes.
                let initialReserve = min(Int(http.expectedContentLength), 64 * 1024)
                state.buffer.reserveCapacity(initialReserve)
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        _ = session
        let exceeded = state.withLock { state -> Bool in
            guard !state.settled else { return false }
            if state.buffer.count + data.count > maximumBytes {
                return true
            }
            state.buffer.append(data)
            return false
        }
        if exceeded {
            dataTask.cancel()
            finish(with: .failure(URLError(.dataLengthExceedsMaximum)))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        _ = session
        _ = task
        if let error {
            finish(with: .failure(error))
            return
        }
        let (resultData, response) = state.withLock { ($0.buffer, $0.httpResponse) }
        guard let response else {
            finish(with: .failure(URLError(.badServerResponse)))
            return
        }
        finish(with: .success((resultData, response)))
    }
}
