import Foundation
import Tor

/// Chunked, strictly byte-bounded HTTP body reader.
/// Avoids byte-by-byte `AsyncBytes` suspensions while enforcing `maximumBytes`
/// before unbounded memory allocation and refusing HTTP redirects before
/// following them (preventing HTTPS→HTTP downgrades, auth/proof leakage, and
/// redirect-based SSRF).
final class BoundedHTTPDataReader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let maxValidatedRedirects = 3

    private var expectedURL: URL?
    private let maximumBytes: Int
    private let requireSuccessStatus: Bool
    private let allowValidatedHTTPSRedirects: Bool
    private let originalMethod: String
    private let lock = NSLock()
    private var redirectCount = 0
    private var buffer = Data()
    private var httpResponse: HTTPURLResponse?
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
    private var settled = false
    private weak var task: URLSessionDataTask?

    private init(
        expectedURL: URL?,
        maximumBytes: Int,
        requireSuccessStatus: Bool,
        allowValidatedHTTPSRedirects: Bool,
        originalMethod: String
    ) {
        self.expectedURL = expectedURL
        self.maximumBytes = maximumBytes
        self.requireSuccessStatus = requireSuccessStatus
        self.allowValidatedHTTPSRedirects = allowValidatedHTTPSRedirects
        self.originalMethod = originalMethod
    }

    // periphery:ignore - exercised by unit tests with stub URLProtocol sessions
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
    // periphery:ignore - exercised by unit tests with stub URLProtocol sessions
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
        lock.lock()
        if settled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation
        lock.unlock()

        let createdTask: URLSessionDataTask
        do {
            createdTask = try makeTask()
        } catch {
            finish(with: .failure(error))
            return
        }

        lock.lock()
        if settled {
            lock.unlock()
            createdTask.cancel()
            return
        }
        self.task = createdTask
        lock.unlock()

        createdTask.resume()
    }

    private func cancel() {
        let activeTask: URLSessionDataTask?
        let pendingContinuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
        lock.lock()
        activeTask = task
        if !settled {
            settled = true
            pendingContinuation = continuation
            continuation = nil
        } else {
            pendingContinuation = nil
        }
        lock.unlock()

        activeTask?.cancel()
        pendingContinuation?.resume(throwing: CancellationError())
    }

    private func finish(with result: Result<(Data, HTTPURLResponse), Error>) {
        let pendingContinuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
        lock.lock()
        guard !settled else {
            lock.unlock()
            return
        }
        settled = true
        pendingContinuation = continuation
        continuation = nil
        lock.unlock()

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

        lock.lock()
        guard redirectCount < Self.maxValidatedRedirects else {
            lock.unlock()
            completionHandler(nil)
            return
        }
        redirectCount += 1
        expectedURL = targetURL
        lock.unlock()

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
        lock.lock()
        let currentExpectedURL = expectedURL
        lock.unlock()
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
        lock.lock()
        httpResponse = http
        if http.expectedContentLength > 0 {
            // Cap initial pre-allocation so an untrusted server advertising a
            // large Content-Length and stalling cannot force multi-MiB heap
            // allocation before sending payload bytes.
            let initialReserve = min(Int(http.expectedContentLength), 64 * 1024)
            buffer.reserveCapacity(initialReserve)
        }
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        _ = session
        lock.lock()
        guard !settled else {
            lock.unlock()
            return
        }
        if buffer.count + data.count > maximumBytes {
            lock.unlock()
            dataTask.cancel()
            finish(with: .failure(URLError(.dataLengthExceedsMaximum)))
            return
        }
        buffer.append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        _ = session
        _ = task
        if let error {
            finish(with: .failure(error))
            return
        }
        lock.lock()
        let resultData = buffer
        let response = httpResponse
        lock.unlock()
        guard let response else {
            finish(with: .failure(URLError(.badServerResponse)))
            return
        }
        finish(with: .success((resultData, response)))
    }
}
