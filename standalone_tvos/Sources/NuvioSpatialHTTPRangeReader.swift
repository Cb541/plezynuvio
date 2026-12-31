import Foundation

/// Validated range requests, without caching signed redirects or buffering an
/// entire file when the origin ignores Range. Only one requested byte window
/// is retained per transfer. The session is independent of MPV's network I/O.
@available(tvOS 26.0, *)
final class NuvioSpatialHTTPRangeReader: @unchecked Sendable {
    struct Result: Sendable {
        let data: Data
        let total: Int64
    }
    private let url: URL
    private let session: URLSession

    init(url: URL) {
        self.url = url
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 28
        configuration.httpMaximumConnectionsPerHost = 2
        session = URLSession(configuration: configuration)
    }

    deinit { session.invalidateAndCancel() }

    func read(_ range: Range<Int64>) async throws -> Result {
        try Task.checkCancellation()
        guard !range.isEmpty, range.lowerBound >= 0 else { throw NuvioSpatialRangeIssue.invalidRange }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        let header = "bytes=\(range.lowerBound)-\(range.upperBound - 1)"
        request.setValue(header, forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let transfer = Transfer(range: range, rangeHeader: header)
        let task = session.dataTask(with: request)
        task.delegate = transfer
        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                transfer.start(task, continuation: continuation)
            }
        } onCancel: { task.cancel() }
        try Task.checkCancellation()
        return result
    }

    private final class Transfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let requested: Range<Int64>
        private let rangeHeader: String
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Result, Error>?
        private var completed: Swift.Result<Result, Error>?
        private var proof: NuvioSpatialContentRange?
        private var failure: NuvioSpatialRangeIssue?
        private var bytes = Data()

        init(range: Range<Int64>, rangeHeader: String) {
            requested = range
            self.rangeHeader = rangeHeader
        }

        func start(_ task: URLSessionDataTask, continuation: CheckedContinuation<Result, Error>) {
            let previous = lock.withLock { () -> Swift.Result<Result, Error>? in
                if let completed { return completed }
                self.continuation = continuation
                return nil
            }
            if let previous { continuation.resume(with: previous) }
            else { task.resume() }
        }

        // CDN redirects can strip a Range header. Reapply only the nonsecret
        // byte-range and encoding headers; never forward credentials manually.
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            var redirected = request
            guard let scheme = redirected.url?.scheme?.lowercased(), ["http", "https"].contains(scheme) else {
                completionHandler(nil)
                return
            }
            redirected.setValue(rangeHeader, forHTTPHeaderField: "Range")
            redirected.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            completionHandler(redirected)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            let allow = lock.withLock {
                guard let http = response as? HTTPURLResponse else {
                    failure = .invalidRange
                    return false
                }
                guard http.statusCode == 206 else {
                    failure = .http(http.statusCode)
                    return false
                }
                guard let parsed = NuvioSpatialContentRange.parse(
                    http.value(forHTTPHeaderField: "Content-Range"), requested: requested),
                    (http.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity" else {
                    failure = .invalidRange
                    return false
                }
                proof = parsed
                return true
            }
            completionHandler(allow ? .allow : .cancel)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let allow = lock.withLock {
                guard let proof, data.count <= proof.range.count - bytes.count else {
                    failure = .invalidRange
                    return false
                }
                bytes.append(data)
                return true
            }
            if !allow { dataTask.cancel() }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let completion: (CheckedContinuation<Result, Error>?, Swift.Result<Result, Error>) = lock.withLock {
                let result: Swift.Result<Result, Error>
                if let failure { result = .failure(failure) }
                else if let urlError = error as? URLError, urlError.code == .cancelled {
                    result = .failure(CancellationError())
                } else if error != nil { result = .failure(NuvioSpatialRangeIssue.network) }
                else if let proof {
                    result = bytes.count == proof.range.count ?
                        .success(Result(data: bytes, total: proof.total)) :
                        .failure(NuvioSpatialRangeIssue.shortRead)
                } else { result = .failure(NuvioSpatialRangeIssue.invalidRange) }
                completed = result
                defer { continuation = nil }
                return (continuation, result)
            }
            completion.0?.resume(with: completion.1)
        }
    }
}
