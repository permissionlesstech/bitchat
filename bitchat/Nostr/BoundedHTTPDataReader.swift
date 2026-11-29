import Foundation

/// Chunked, strictly byte-bounded HTTP body reader for `GeoRelayDirectory`.
/// Avoids byte-by-byte `AsyncBytes` suspensions while enforcing `maximumBytes`
/// before unbounded memory allocation, rejecting HTTP errors, and refusing
/// HTTP redirects before following them.
final class BoundedHTTPDataReader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let expectedURL: URL?
    private let maximumBytes: Int
    private let lock = NSLock()
    private var buffer = Data()
    private var continuation: CheckedContinuation<Data, Error>?
    private var settled = false
    private weak var task: URLSessionDataTask?

    private init(expectedURL: URL?, maximumBytes: Int) {
        self.expectedURL = expectedURL
        self.maximumBytes = maximumBytes
    }

    static func fetch(
        request: URLRequest,
        using session: URLSession,
        maximumBytes: Int
    ) async throws -> Data {
        let reader = BoundedHTTPDataReader(expectedURL: request.url, maximumBytes: maximumBytes)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let dataTask = session.dataTask(with: request)
                reader.start(task: dataTask, continuation: continuation)
            }
        } onCancel: {
            reader.cancel()
        }
    }

    private func start(task: URLSessionDataTask, continuation: CheckedContinuation<Data, Error>) {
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
        let pendingContinuation: CheckedContinuation<Data, Error>?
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

    private func finish(with result: Result<Data, Error>) {
        let pendingContinuation: CheckedContinuation<Data, Error>?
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
        guard let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              http.url == expectedURL else {
            completionHandler(.cancel)
            finish(with: .failure(URLError(.badServerResponse)))
            return
        }
        guard http.expectedContentLength <= Int64(maximumBytes) else {
            completionHandler(.cancel)
            finish(with: .failure(URLError(.dataLengthExceedsMaximum)))
            return
        }
        if http.expectedContentLength > 0 {
            lock.lock()
            buffer.reserveCapacity(Int(http.expectedContentLength))
            lock.unlock()
        }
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
        lock.unlock()
        finish(with: .success(resultData))
    }
}
