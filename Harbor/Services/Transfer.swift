import Foundation

/// HTTP uploads that notice a dead or crawling connection instead of
/// waiting on it. URLSession's timeout only fires after a stretch with no
/// data at all, so a link trickling a few KB/s keeps an upload "running"
/// for hours. Each request here runs next to a watchdog that measures the
/// real speed, logs it, and gives up on that request when it's too slow, so
/// the caller can retry just that piece.
enum Transfer {
    typealias Log = StorePromotion.Log

    struct Limits: Sendable {
        /// The speed is judged over this long…
        var window: Duration = .seconds(120)
        /// …and below this many bytes/s the request counts as stalled.
        var minBytesPerSecond: Int64 = 32 << 10
        /// Progress (with speed) is logged at least this often.
        var logEvery: Duration = .seconds(30)
        /// Tries per piece, waiting `backoff[i]` before try i + 2.
        var attempts = 5
        var backoff: [Duration] = [.seconds(5), .seconds(15), .seconds(30), .seconds(60)]
        /// URLSession's own idle timeout per request.
        var idleTimeout: TimeInterval = 90

        static let standard = Limits()
    }

    /// A request that sent too little in `Limits.window`.
    struct Stalled: LocalizedError {
        var bytesPerSecond: Int64
        var window: Duration
        var errorDescription: String? {
            "the upload slowed to \(Transfer.speed(bytesPerSecond)) for \(Transfer.duration(window))"
        }
    }

    enum Body: Sendable {
        case data(Data)
        case file(URL)
    }

    /// Where a request's bytes sit in the whole file, for progress lines.
    struct Span: Sendable {
        var label: String
        var offset: Int64
        var total: Int64
    }

    /// Sends one request with the watchdog. Redirects are not followed, so a
    /// resumable upload's 308 comes back as a response.
    static func send(_ request: URLRequest, body: Body, span: Span, limits: Limits = .standard,
                     log: @escaping Log) async throws -> (Data, HTTPURLResponse) {
        var timed = request
        timed.timeoutInterval = limits.idleTimeout
        let request = timed
        let meter = Meter()
        let pair = try await withThrowingTaskGroup(of: (Data, URLResponse)?.self) { group in
            group.addTask {
                switch body {
                case .data(let data): try await URLSession.shared.upload(for: request, from: data, delegate: meter)
                case .file(let url): try await URLSession.shared.upload(for: request, fromFile: url, delegate: meter)
                }
            }
            group.addTask {
                try await watch(meter, span: span, limits: limits, log: log)
                return nil
            }
            for try await result in group {
                if let result {
                    group.cancelAll()
                    return result
                }
            }
            throw CancellationError()
        }
        guard let http = pair.1 as? HTTPURLResponse else { throw HarborError("\(span.label): no HTTP response") }
        return (pair.0, http)
    }

    /// Runs `operation` until it succeeds, retrying only network failures,
    /// stalls and server errors, with a log line before each retry.
    static func retrying<T: Sendable>(_ what: String, limits: Limits = .standard, log: @escaping Log,
                                      _ operation: (_ attempt: Int) async throws -> T) async throws -> T {
        var attempt = 1
        while true {
            try Task.checkCancellation()
            do {
                return try await operation(attempt)
            } catch {
                guard isRetryable(error), attempt < limits.attempts else {
                    if isRetryable(error) {
                        throw HarborError("\(what) failed after \(attempt) tries (\(reason(error))). Check your connection, then Retry.")
                    }
                    throw error
                }
                let wait = limits.backoff[min(attempt - 1, limits.backoff.count - 1)]
                await log("! \(what): \(reason(error)). Retrying in \(duration(wait)) (try \(attempt + 1) of \(limits.attempts))…")
                try await Task.sleep(for: wait)
                attempt += 1
            }
        }
    }

    /// A server answer worth retrying (5xx, 408, 429).
    struct ServerBusy: LocalizedError {
        var status: Int
        var errorDescription: String? { "the server answered HTTP \(status)" }
        static func check(_ status: Int) throws {
            if status >= 500 || status == 408 || status == 429 { throw ServerBusy(status: status) }
        }
    }

    static func isRetryable(_ error: Error) -> Bool {
        if error is Stalled || error is ServerBusy { return true }
        guard let code = (error as? URLError)?.code else { return false }
        return [.networkConnectionLost, .timedOut, .notConnectedToInternet, .cannotConnectToHost,
                .cannotFindHost, .dnsLookupFailed, .secureConnectionFailed, .resourceUnavailable,
                .internationalRoamingOff, .dataNotAllowed, .callIsActive, .badServerResponse].contains(code)
    }

    static func speed(_ bytesPerSecond: Int64) -> String {
        bytesPerSecond < 1000 ? "\(max(bytesPerSecond, 0)) B/s"
            : ByteCountFormatter.string(fromByteCount: bytesPerSecond, countStyle: .file) + "/s"
    }

    static func duration(_ d: Duration) -> String {
        let s = d.components.seconds
        if s >= 60 && s % 60 == 0 { return "\(s / 60) min" }
        if s >= 1 { return "\(s)s" }
        return "\(d.components.attoseconds / 1_000_000_000_000_000) ms"
    }

    /// An error's message without its trailing period, to sit inside a sentence.
    static func reason(_ error: Error) -> String {
        var text = error.localizedDescription
        while text.hasSuffix(".") { text.removeLast() }
        return text
    }

    // MARK: - Watchdog

    /// Bytes the current request has sent, fed by URLSession's delegate.
    final class Meter: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var _sent: Int64 = 0
        var sent: Int64 { lock.withLock { _sent } }

        func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                        totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
            lock.withLock { _sent = totalBytesSent }
        }

        /// Hand redirects (a resumable upload's 308) back to the caller.
        // The completion-handler form: the async one crashes Swift 6.4's SILGen.
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    /// Returns only by throwing: `Stalled`, or CancellationError once the request finishes.
    private static func watch(_ meter: Meter, span: Span, limits: Limits, log: @escaping Log) async throws {
        let clock = ContinuousClock()
        let tick = Duration.seconds(5)
        var samples: [(ContinuousClock.Instant, Int64)] = [(clock.now, 0)]
        var lastLog = (clock.now, Int64(0))
        while true {
            try await Task.sleep(for: tick)
            let now = clock.now, sent = meter.sent
            samples.append((now, sent))
            samples.removeAll { now - $0.0 > limits.window + tick }

            if now - lastLog.0 >= limits.logEvery {
                let seconds = max((now - lastLog.0) / .seconds(1), 1)
                let rate = Int64(Double(sent - lastLog.1) / seconds)
                let done = span.offset + sent
                let percent = span.total > 0 ? done * 100 / span.total : 0
                await log("  \(span.label): \(percent)%, \(byteCount(done)) of \(byteCount(span.total)) at \(speed(rate))")
                lastLog = (now, sent)
            }

            // Judge only once a full window has passed for this request.
            if let first = samples.first, now - first.0 >= limits.window {
                let seconds = (now - first.0) / .seconds(1)
                let rate = Int64(Double(sent - first.1) / seconds)
                if rate < limits.minBytesPerSecond {
                    throw Stalled(bytesPerSecond: rate, window: limits.window)
                }
            }
        }
    }

    private static func byteCount(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
}

// MARK: - Google's resumable upload protocol

extension Transfer {
    /// Uploads `file` with Google's resumable protocol: one session, sent in
    /// chunks, so a dropped connection resumes from what Google already has
    /// instead of starting the whole file again. Returns the final response body.
    static func resumableUpload(start: URL, file: URL, contentType: String, token: @escaping @Sendable () async throws -> String,
                                label: String, chunkSize: Int64 = 8 << 20, limits: Limits = .standard,
                                log: @escaping Log) async throws -> Data {
        guard let total = StoreUpload.fileSize(file) else { throw HarborError("No file at \(file.path).") }
        // A multiple of 256 KiB, as Google requires for every chunk but the last.
        let chunk = max(chunkSize / (256 << 10), 1) * (256 << 10)

        // 1. Open the session; Google answers with its URL in Location.
        let session: URL = try await retrying("\(label): starting the upload", limits: limits, log: log) { _ in
            var request = URLRequest(url: start)
            request.httpMethod = "POST"
            request.timeoutInterval = limits.idleTimeout
            let bearer = try await token()
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
            request.setValue(contentType, forHTTPHeaderField: "X-Upload-Content-Type")
            request.setValue(String(total), forHTTPHeaderField: "X-Upload-Content-Length")
            request.setValue("0", forHTTPHeaderField: "Content-Length")
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            try ServerBusy.check(status)
            guard (200..<300).contains(status),
                  let location = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location"),
                  let url = URL(string: location) else {
                throw HarborError("\(label): couldn't start the upload (HTTP \(status)\(googleMessage(data).map { " — \($0)" } ?? ""))")
            }
            return url
        }

        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var offset: Int64 = 0
        var lastDecile = -1

        // 2. Chunks. After a failure, ask Google how much it has and go on from there.
        while true {
            try Task.checkCancellation()
            let step: Step = try await retrying("\(label): sending \(byteCountString(offset))–\(byteCountString(min(offset + chunk, total)))", limits: limits, log: log) { attempt in
                if attempt > 1 {
                    let resumed = try await status(of: session, total: total, label: label, limits: limits, token: token)
                    if case .next(let from) = resumed, from != offset {
                        await log("  \(label): Google has \(byteCountString(from)); resuming from there")
                    }
                    if case .next(let from) = resumed { offset = from } else { return resumed }
                }
                try handle.seek(toOffset: UInt64(offset))
                let body = try handle.read(upToCount: Int(min(chunk, total - offset))) ?? Data()
                var request = URLRequest(url: session)
                request.httpMethod = "PUT"
                let bearer = try await token()
                request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
                request.setValue(contentType, forHTTPHeaderField: "Content-Type")
                let last = offset + Int64(body.count) - 1
                request.setValue(body.isEmpty ? "bytes */\(total)" : "bytes \(offset)-\(last)/\(total)", forHTTPHeaderField: "Content-Range")
                let (data, response) = try await send(request, body: .data(body),
                                                      span: Span(label: label, offset: offset, total: total), limits: limits, log: log)
                return try interpret(data, response, label: label)
            }
            switch step {
            case .finished(let data):
                await log("  \(label): 100% (\(byteCountString(total)))")
                return data
            case .next(let from):
                offset = from
                let decile = Int(offset * 10 / max(total, 1))
                if decile > lastDecile {
                    lastDecile = decile
                    await log("  \(label): \(decile * 10)% (\(byteCountString(offset)))")
                }
            }
        }
    }

    private enum Step: Sendable { case next(Int64), finished(Data) }

    /// 308 → keep going from the end of `Range`; 2xx → done; else an error.
    private static func interpret(_ data: Data, _ response: HTTPURLResponse, label: String) throws -> Step {
        switch response.statusCode {
        case 200, 201:
            return .finished(data)
        case 308:
            // "bytes=0-1048575": Google has bytes up to and including the end.
            guard let range = response.value(forHTTPHeaderField: "Range"),
                  let end = range.split(separator: "-").last.flatMap({ Int64($0) }) else { return .next(0) }
            return .next(end + 1)
        default:
            try ServerBusy.check(response.statusCode)
            if response.statusCode == 404 || response.statusCode == 410 {
                throw HarborError("\(label): Google ended the upload session (HTTP \(response.statusCode)). Retry to start again.")
            }
            throw HarborError("\(label): HTTP \(response.statusCode)\(googleMessage(data).map { " — \($0)" } ?? "")")
        }
    }

    /// Asks the session how much it has received.
    private static func status(of session: URL, total: Int64, label: String, limits: Limits,
                               token: @Sendable () async throws -> String) async throws -> Step {
        var request = URLRequest(url: session)
        request.httpMethod = "PUT"
        request.timeoutInterval = limits.idleTimeout
        let bearer = try await token()
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        request.setValue("bytes */\(total)", forHTTPHeaderField: "Content-Range")
        let (data, response) = try await send(request, body: .data(Data()), span: Span(label: label, offset: 0, total: total),
                                              limits: limits, log: { _ in })
        return try interpret(data, response, label: label)
    }

    static func googleMessage(_ data: Data) -> String? {
        struct GError: Decodable { struct E: Decodable { var message: String? }; var error: E }
        return (try? JSONDecoder().decode(GError.self, from: data))?.error.message
    }

    private static func byteCountString(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
}
