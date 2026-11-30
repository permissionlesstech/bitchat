import Foundation

/// Chunked, strictly byte-bounded HTTP body reader.
/// Avoids byte-by-byte `AsyncBytes` suspensions while enforcing `maximumBytes`
/// before unbounded memory allocation and refusing HTTP redirects before
/// following them (preventing HTTPS→HTTP downgrades, auth/proof leakage, and
/// redirect-based SSRF).
final class BoundedHTTPDataReader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let expectedURL: URL?
    private let maximumBytes: Int
    private let requireSuccessStatus: Bool
    private let lock = NSLock()
    private var buffer = Data()
    private var httpResponse: HTTPURLResponse?
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
    private var settled = false
    private weak var task: URLSessionDataTask?

    private init(expectedURL: URL?, maximumBytes: Int, requireSuccessStatus: Bool) {
        self.expectedURL = expectedURL
        self.maximumBytes = maximumBytes
        self.requireSuccessStatus = requireSuccessStatus
    }

    static func fetch(
        request: URLRequest,
        using session: URLSession,
        maximumBytes: Int
    ) async throws -> Data {
        let (data, _) = try await fetchInternal(
            request: request,
            using: session,
            maximumBytes: maximumBytes,
            requireSuccessStatus: true
        )
        return data
    }

    /// Executes `request` on `session` without following HTTP redirects,
    /// enforcing `maximumBytes` on the response body and returning both body
    /// bytes and `HTTPURLResponse` (rejecting any `3xx` redirect status).
    static func fetchResponse(
        request: URLRequest,
        using session: URLSession,
        maximumBytes: Int
    ) async throws -> (Data, HTTPURLResponse) {
        try await fetchInternal(
            request: request,
            using: session,
            maximumBytes: maximumBytes,
            requireSuccessStatus: false
        )
    }

    private static func fetchInternal(
        request: URLRequest,
        using session: URLSession,
        maximumBytes: Int,
        requireSuccessStatus: Bool
    ) async throws -> (Data, HTTPURLResponse) {
        let reader = BoundedHTTPDataReader(
            expectedURL: request.url,
            maximumBytes: maximumBytes,
            requireSuccessStatus: requireSuccessStatus
        )
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let dataTask = session.dataTask(with: request)
                reader.start(task: dataTask, continuation: continuation)
            }
        } onCancel: {
            reader.cancel()
        }
    }

    private func start(
        task: URLSessionDataTask,
        continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>
    ) {
        lock.lock()
        if settled {
            lock.unlock()
            task.cancel()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.task = task
        self.continuation = continuation
        lock.unlock()

        task.delegate = self
        task.resume()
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
        _ = request
        completionHandler(nil)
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
        guard http.url == expectedURL else {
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
            buffer.reserveCapacity(Int(http.expectedContentLength))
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
