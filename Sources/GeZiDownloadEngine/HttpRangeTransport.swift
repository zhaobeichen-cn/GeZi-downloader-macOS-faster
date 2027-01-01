// GeZi for macOS —— 多网盘下载器 (Multi-cloud downloader for macOS)
// Copyright (C) 2026 Yi Yuan (Original GeZi-downloader for Windows)
// Copyright (C) 2026 sumomoshinqi (macOS native port)
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU Affero General Public License for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/agpl-3.0>.

import Foundation
import Network
import Security
import GeZiCore

/// Result of preflight probing a download URL (`Range: bytes=0-0` / `HEAD`).
public struct PreflightInfo: Equatable, Sendable {
    public let finalUrl: String
    public let totalBytes: Int64
    public let supportsRange: Bool
    public let validator: String
    /// Negotiated HTTP protocol from `URLSessionTaskMetrics` (`"HTTP/2"`, `"HTTP/1.1"`, or `""`).
    public let negotiatedProtocol: String

    public init(
        finalUrl: String,
        totalBytes: Int64,
        supportsRange: Bool,
        validator: String,
        negotiatedProtocol: String = ""
    ) {
        self.finalUrl = finalUrl
        self.totalBytes = totalBytes
        self.supportsRange = supportsRange
        self.validator = validator
        self.negotiatedProtocol = negotiatedProtocol
    }
}

/// Transport-layer error classification so the engine distinguishes retriable interruptions,
/// expired direct links (401/403/410/412), rate limits (429/503), range-ignored responses,
/// 206 start mismatches, and read timeouts.
public enum RangeTransportError: LocalizedError, Sendable {
    case invalidUrl(String)
    case linkExpired(status: Int)
    case rateLimited(status: Int)
    case httpError(status: Int, message: String)
    case rangeIgnored
    case startMismatch(expected: Int64, got: Int64)
    case earlyEOF(received: Int64, expected: Int64)
    case readTimeout(String)
    case timeout(String)
    case connectionClosed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidUrl(let u): return "无效下载地址: \(u)"
        case .linkExpired(let s): return "直链已失效或无权限（HTTP \(s)）"
        case .rateLimited(let s): return "服务端限流或繁忙（HTTP \(s)）"
        case .httpError(let s, let m): return "HTTP \(s): \(m)"
        case .rangeIgnored: return "服务端忽略了 Range 请求头（返回了 200 全量流）"
        case .startMismatch(let e, let g): return "206 响应 Content-Range 起点不符（期望 \(e)，实际 \(g)）"
        case .earlyEOF(let r, let e): return "连接提前关闭（提前 EOF，已读 \(r)/\(e) 字节）"
        case .readTimeout(let m): return "读取数据超时：\(m)"
        case .timeout(let m): return "连接或读取超时：\(m)"
        case .connectionClosed(let m): return "传输中断：\(m)"
        }
    }

    public var isRetriable: Bool {
        switch self {
        case .rateLimited, .earlyEOF, .readTimeout, .timeout, .connectionClosed, .startMismatch:
            return true
        case .httpError(let s, _):
            return s == 408 || s >= 500
        case .invalidUrl, .linkExpired, .rangeIgnored:
            return false
        }
    }

    public var needsLinkRefresh: Bool {
        switch self {
        case .linkExpired: return true
        default: return false
        }
    }

    public var isConnectionFailure: Bool {
        switch self {
        case .earlyEOF, .readTimeout, .timeout, .connectionClosed: return true
        default: return false
        }
    }
}

/// Zero-copy `URLSessionDataDelegate` + `URLSessionTaskDelegate` streaming bridge supporting
/// multiple concurrent tasks per `URLSession`, 512 KB backpressure (`task.suspend()`/`resume()`),
/// per-read inactivity timeout, and `URLSessionTaskMetrics` protocol capture.
internal final class URLSessionStreamDelegate: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private static let highWatermarkBytes = 512 * 1024
    private static let lowWatermarkBytes = 256 * 1024
    private static let timerQueue = DispatchQueue(label: "com.sumomoshinqi.gezi.stream-timeout", qos: .userInitiated)

    internal final class TaskContext: @unchecked Sendable {
        let lock = NSLock()
        let task: URLSessionDataTask
        let inactivityTimeout: TimeInterval
        var onMetrics: (@Sendable (String) -> Void)?

        var response: HTTPURLResponse?
        var responseCont: CheckedContinuation<HTTPURLResponse, Error>?
        var negotiatedProtocol: String = ""
        var metricsCont: CheckedContinuation<String, Never>?
        var metricsCollected: Bool = false

        var buffer: [Data] = []
        var bufferHead: Int = 0
        var bufferedBytes: Int = 0
        var suspended: Bool = false
        var finished: Bool = false
        var terminalError: Error?
        var consumerCont: CheckedContinuation<Data?, Error>?
        var timer: DispatchSourceTimer?

        init(task: URLSessionDataTask, inactivityTimeout: TimeInterval, onMetrics: (@Sendable (String) -> Void)?) {
            self.task = task
            self.inactivityTimeout = max(3.0, inactivityTimeout)
            self.onMetrics = onMetrics
            armTimerLocked()
        }

        func armTimerLocked() {
            timer?.cancel()
            timer = nil
            guard !finished, !suspended else { return }
            let t = DispatchSource.makeTimerSource(queue: URLSessionStreamDelegate.timerQueue)
            t.schedule(deadline: .now() + inactivityTimeout)
            t.setEventHandler { [weak self] in
                self?.handleInactivityTimeout()
            }
            timer = t
            t.resume()
        }

        func disarmTimerLocked() {
            timer?.cancel()
            timer = nil
        }

        private func handleInactivityTimeout() {
            let err = RangeTransportError.readTimeout("超过 \(Int(inactivityTimeout)) 秒未收到数据")
            var respCont: CheckedContinuation<HTTPURLResponse, Error>?
            var dataCont: CheckedContinuation<Data?, Error>?

            lock.lock()
            if finished || suspended {
                lock.unlock()
                return
            }
            finished = true
            terminalError = err
            disarmTimerLocked()
            respCont = responseCont
            responseCont = nil
            dataCont = consumerCont
            consumerCont = nil
            lock.unlock()

            task.cancel()
            respCont?.resume(throwing: err)
            dataCont?.resume(throwing: err)
        }

        func waitForResponse() async throws -> HTTPURLResponse {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<HTTPURLResponse, Error>) in
                    lock.lock()
                    if let resp = response {
                        lock.unlock()
                        cont.resume(returning: resp)
                        return
                    }
                    if finished {
                        let err = terminalError ?? RangeTransportError.connectionClosed("未收到响应头连接即关闭")
                        lock.unlock()
                        cont.resume(throwing: err)
                        return
                    }
                    responseCont = cont
                    lock.unlock()
                }
            } onCancel: {
                self.cancel(with: CancellationError())
            }
        }

        func nextChunk() async throws -> Data? {
            try Task.checkCancellation()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data?, Error>) in
                    var resumeTask = false
                    lock.lock()
                    if bufferHead < buffer.count {
                        let chunk = buffer[bufferHead]
                        buffer[bufferHead] = Data()
                        bufferHead += 1
                        if bufferHead >= 32 && bufferHead * 2 >= buffer.count {
                            buffer.removeFirst(bufferHead)
                            bufferHead = 0
                        }
                        bufferedBytes -= chunk.count
                        if suspended && bufferedBytes <= URLSessionStreamDelegate.lowWatermarkBytes {
                            suspended = false
                            resumeTask = true
                            armTimerLocked()
                        }
                        lock.unlock()
                        if resumeTask { task.resume() }
                        cont.resume(returning: chunk)
                        return
                    }
                    if finished {
                        let err = terminalError
                        lock.unlock()
                        if let err {
                            cont.resume(throwing: err)
                        } else {
                            cont.resume(returning: nil)
                        }
                        return
                    }
                    consumerCont = cont
                    lock.unlock()
                }
            } onCancel: {
                self.cancel(with: CancellationError())
            }
        }

        func makeStream() -> AsyncThrowingStream<Data, Error> {
            AsyncThrowingStream<Data, Error> {
                try await self.nextChunk()
            }
        }

        func waitMetrics(maxWaitNs: UInt64 = 150_000_000) async -> String {
            let existing: (Bool, String) = lock.withLock { (metricsCollected, negotiatedProtocol) }
            if existing.0 { return existing.1 }

            let timeoutTask = Task {
                try? await Task.sleep(nanoseconds: maxWaitNs)
                let (c, proto): (CheckedContinuation<String, Never>?, String) = self.lock.withLock {
                    let cont = self.metricsCont
                    self.metricsCont = nil
                    return (cont, self.negotiatedProtocol)
                }
                c?.resume(returning: proto)
            }
            let result = await withTaskCancellationHandler {
                await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
                    self.lock.withLock {
                        if self.metricsCollected || Task.isCancelled {
                            cont.resume(returning: self.negotiatedProtocol)
                        } else {
                            self.metricsCont = cont
                        }
                    }
                }
            } onCancel: {
                let (c, proto): (CheckedContinuation<String, Never>?, String) = self.lock.withLock {
                    let cont = self.metricsCont
                    self.metricsCont = nil
                    return (cont, self.negotiatedProtocol)
                }
                c?.resume(returning: proto)
            }
            timeoutTask.cancel()
            return result
        }

        func cancel(with error: Error = CancellationError()) {
            var respCont: CheckedContinuation<HTTPURLResponse, Error>?
            var dataCont: CheckedContinuation<Data?, Error>?

            lock.lock()
            let wasFinished = finished
            finished = true
            if terminalError == nil { terminalError = error }
            disarmTimerLocked()
            respCont = responseCont
            responseCont = nil
            dataCont = consumerCont
            consumerCont = nil
            buffer.removeAll(keepingCapacity: false)
            bufferHead = 0
            bufferedBytes = 0
            lock.unlock()

            if !wasFinished {
                task.cancel()
            }
            respCont?.resume(throwing: error)
            dataCont?.resume(throwing: error)
        }
    }

    private let lock = NSLock()
    private var contexts: [Int: TaskContext] = [:]

    func register(task: URLSessionDataTask, inactivityTimeout: TimeInterval, onMetrics: (@Sendable (String) -> Void)? = nil) -> TaskContext {
        let ctx = TaskContext(task: task, inactivityTimeout: inactivityTimeout, onMetrics: onMetrics)
        lock.withLock { contexts[task.taskIdentifier] = ctx }
        return ctx
    }

    func unregister(taskId: Int) {
        lock.withLock { _ = contexts.removeValue(forKey: taskId) }
    }

    private func context(for task: URLSessionTask) -> TaskContext? {
        lock.withLock { contexts[task.taskIdentifier] }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let ctx = context(for: dataTask) else {
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            let err = RangeTransportError.connectionClosed("无效 HTTP 响应")
            ctx.cancel(with: err)
            completionHandler(.cancel)
            return
        }

        var cont: CheckedContinuation<HTTPURLResponse, Error>?
        ctx.lock.lock()
        ctx.response = http
        ctx.armTimerLocked()
        cont = ctx.responseCont
        ctx.responseCont = nil
        ctx.lock.unlock()

        cont?.resume(returning: http)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty, let ctx = context(for: dataTask) else { return }

        var directCont: CheckedContinuation<Data?, Error>?
        var shouldSuspend = false

        ctx.lock.lock()
        if ctx.finished {
            ctx.lock.unlock()
            return
        }
        if let c = ctx.consumerCont {
            ctx.consumerCont = nil
            ctx.armTimerLocked()
            directCont = c
        } else {
            ctx.buffer.append(data)
            ctx.bufferedBytes += data.count
            if ctx.bufferedBytes > Self.highWatermarkBytes && !ctx.suspended {
                ctx.suspended = true
                ctx.disarmTimerLocked()
                shouldSuspend = true
            } else {
                ctx.armTimerLocked()
            }
        }
        ctx.lock.unlock()

        if shouldSuspend {
            dataTask.suspend()
        }
        directCont?.resume(returning: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let ctx = context(for: task) else { return }
        let rawProto = metrics.transactionMetrics.last?.networkProtocolName?.lowercased() ?? ""
        let mapped: String
        if rawProto.hasPrefix("h2") || rawProto.hasPrefix("h3") {
            mapped = "HTTP/2"
        } else if !rawProto.isEmpty {
            mapped = "HTTP/1.1"
        } else {
            mapped = ""
        }

        var mCont: CheckedContinuation<String, Never>?
        var cb: (@Sendable (String) -> Void)?
        ctx.lock.lock()
        ctx.negotiatedProtocol = mapped
        ctx.metricsCollected = true
        mCont = ctx.metricsCont
        ctx.metricsCont = nil
        cb = ctx.onMetrics
        ctx.lock.unlock()

        mCont?.resume(returning: mapped)
        if !mapped.isEmpty {
            cb?(mapped)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let ctx = lock.withLock({ contexts.removeValue(forKey: task.taskIdentifier) }) else { return }

        let mappedError: Error?
        if let error {
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
                mappedError = CancellationError()
            } else if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorTimedOut {
                mappedError = RangeTransportError.readTimeout(error.localizedDescription)
            } else {
                mappedError = RangeTransportError.connectionClosed(error.localizedDescription)
            }
        } else {
            mappedError = nil
        }

        var respCont: CheckedContinuation<HTTPURLResponse, Error>?
        var dataCont: CheckedContinuation<Data?, Error>?
        var mCont: CheckedContinuation<String, Never>?
        var proto = ""

        ctx.lock.lock()
        ctx.finished = true
        ctx.disarmTimerLocked()
        if ctx.terminalError == nil {
            ctx.terminalError = mappedError
        }
        let finalErr = ctx.terminalError
        respCont = ctx.responseCont
        ctx.responseCont = nil
        dataCont = ctx.consumerCont
        ctx.consumerCont = nil
        if !ctx.metricsCollected {
            ctx.metricsCollected = true
            proto = ctx.negotiatedProtocol
            mCont = ctx.metricsCont
            ctx.metricsCont = nil
        }
        ctx.lock.unlock()

        if let respCont {
            respCont.resume(throwing: finalErr ?? RangeTransportError.connectionClosed("未收到响应头连接即关闭"))
        }
        if let dataCont {
            if let finalErr {
                dataCont.resume(throwing: finalErr)
            } else {
                dataCont.resume(returning: nil)
            }
        }
        mCont?.resume(returning: proto)
    }
}

/// High-concurrency HTTP/1.1 & URLSession Range transport.
///
/// Uses raw `Network.framework` (`NWConnection`) forcing ALPN `"http/1.1"` when direct H1 mode is active,
/// ensuring every worker receives an independent TCP socket. Uses zero-copy `URLSessionDataDelegate`
/// streaming with 512 KB backpressure and `URLSessionTaskMetrics` protocol capture for preflight,
/// proxy mode, full-stream fallback, and pooled HTTP/2 sessions.
public enum HttpRangeTransport {
    private static let nwQueue = DispatchQueue(label: "com.sumomoshinqi.gezi.nw", qos: .userInitiated, attributes: .concurrent)

    /// Probes the URL via `Range: bytes=0-0` to discover exact length, range support, validator
    /// (`ETag`/`Last-Modified`), and negotiated HTTP protocol (`"HTTP/2"` / `"HTTP/1.1"`) with zero extra requests.
    public static func preflightProbe(
        url urlString: String,
        headers: [String: String],
        useSystemProxy: Bool = false,
        timeout: TimeInterval = 20
    ) async throws -> PreflightInfo {
        guard let url = URL(string: urlString) else {
            throw RangeTransportError.invalidUrl(urlString)
        }
        let delegate = URLSessionStreamDelegate()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.urlCache = nil
        if !useSystemProxy { cfg.connectionProxyDictionary = [:] }
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "GET"
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("bytes=0-0", forHTTPHeaderField: "Range")

        let dataTask = session.dataTask(with: req)
        let ctx = delegate.register(task: dataTask, inactivityTimeout: timeout)
        dataTask.resume()
        defer {
            ctx.cancel()
            delegate.unregister(taskId: dataTask.taskIdentifier)
        }

        let http = try await ctx.waitForResponse()
        let status = http.statusCode
        if status == 401 || status == 403 || status == 410 || status == 412 {
            throw RangeTransportError.linkExpired(status: status)
        }
        if status == 429 || status == 503 {
            throw RangeTransportError.rateLimited(status: status)
        }
        guard status == 206 || status == 200 else {
            throw RangeTransportError.httpError(status: status, message: HTTPURLResponse.localizedString(forStatusCode: status))
        }

        // For 206 bytes=0-0, drain the 1-byte body cleanly so URLSessionTaskMetrics fires immediately.
        // For 200 (server ignored Range), cancel immediately and still wait briefly for metrics.
        if status == 206 {
            let stream = ctx.makeStream()
            for try await _ in stream { break }
        } else {
            ctx.cancel()
        }
        let negotiated = await ctx.waitMetrics(maxWaitNs: 150_000_000)

        let finalUrl = http.url?.absoluteString ?? urlString
        let etag = http.value(forHTTPHeaderField: "ETag") ?? ""
        let lastMod = http.value(forHTTPHeaderField: "Last-Modified") ?? ""
        let validator = !etag.isEmpty ? etag : lastMod

        if status == 206, let cr = http.value(forHTTPHeaderField: "Content-Range"),
           let total = parseContentRangeTotal(cr) {
            return PreflightInfo(
                finalUrl: finalUrl,
                totalBytes: total,
                supportsRange: true,
                validator: validator,
                negotiatedProtocol: negotiated
            )
        }

        let contentLen = http.expectedContentLength
        let acceptsRanges = (http.value(forHTTPHeaderField: "Accept-Ranges") ?? "").lowercased().contains("bytes")
        return PreflightInfo(
            finalUrl: finalUrl,
            totalBytes: contentLen > 0 ? contentLen : 0,
            supportsRange: status == 206 || acceptsRanges,
            validator: validator,
            negotiatedProtocol: negotiated
        )
    }

    private final class DataAccumulator: @unchecked Sendable {
        var data = Data()
        init(capacity: Int) { data.reserveCapacity(capacity) }
    }

    /// Fetches a small byte range into memory (used for MP4 `moov` probing and strict sampling verification).
    public static func fetchRangeData(
        url urlString: String,
        start: Int64,
        end: Int64,
        headers: [String: String],
        useSystemProxy: Bool = false,
        timeout: TimeInterval = 30
    ) async throws -> Data {
        let box = DataAccumulator(capacity: Int(min(end - start + 1, 4 * 1024 * 1024)))
        try await streamRange(
            url: urlString,
            start: start,
            end: end,
            headers: headers,
            useSystemProxy: useSystemProxy,
            timeout: timeout
        ) { chunk in
            box.data.append(chunk)
        }
        return box.data
    }

    /// Streams exact inclusive byte range `[start, end]` invoking `onData` for each network read.
    /// Guarantees strict Early-EOF detection and 206 `Content-Range` validation.
    public static func streamRange(
        url urlString: String,
        start: Int64,
        end: Int64,
        headers: [String: String],
        useSystemProxy: Bool = false,
        timeout: TimeInterval = 25,
        onData: @Sendable (Data) async throws -> Void
    ) async throws {
        if useSystemProxy {
            try await streamRangeViaEphemeralURLSession(
                url: urlString,
                start: start,
                end: end,
                headers: headers,
                useSystemProxy: true,
                timeout: timeout,
                onData: onData
            )
            return
        }

        try await streamRangeDirectH1(
            url: urlString,
            start: start,
            end: end,
            headers: headers,
            timeout: timeout,
            onData: onData
        )
    }

    /// Direct raw `NWConnection` HTTP/1.1 Range transport (ALPN `"http/1.1"`).
    internal static func streamRangeDirectH1(
        url urlString: String,
        start: Int64,
        end: Int64,
        headers: [String: String],
        timeout: TimeInterval = 25,
        onData: @Sendable (Data) async throws -> Void
    ) async throws {
        try await streamRangeViaNWConnection(
            url: urlString,
            start: start,
            end: end,
            headers: headers,
            timeout: timeout,
            redirectDepth: 0,
            onData: onData
        )
    }

    /// Streams a byte range on an existing `URLSession` + `URLSessionStreamDelegate` (used by `AdaptiveChunkTransport`
    /// H2/proxied pools) with zero-copy chunks, 512 KB backpressure, 206 validation, and metrics capture.
    internal static func streamRangeViaPooledSession(
        session: URLSession,
        delegate: URLSessionStreamDelegate,
        url urlString: String,
        start: Int64,
        end: Int64,
        headers: [String: String],
        timeout: TimeInterval = 30,
        onStatusCode: (@Sendable (Int) -> Void)? = nil,
        onMetrics: (@Sendable (String) -> Void)? = nil,
        onData: @Sendable (Data) async throws -> Void
    ) async throws -> String {
        guard let url = URL(string: urlString) else {
            throw RangeTransportError.invalidUrl(urlString)
        }

        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "GET"
        for (k, v) in headers {
            let kl = k.lowercased()
            if kl == "host" || kl == "range" || kl == "content-length" { continue }
            req.setValue(v, forHTTPHeaderField: k)
        }
        req.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

        let dataTask = session.dataTask(with: req)
        let ctx = delegate.register(task: dataTask, inactivityTimeout: timeout, onMetrics: onMetrics)
        dataTask.resume()
        defer {
            ctx.cancel()
            delegate.unregister(taskId: dataTask.taskIdentifier)
        }

        let http = try await ctx.waitForResponse()
        let status = http.statusCode
        onStatusCode?(status)

        if status == 401 || status == 403 || status == 410 || status == 412 {
            throw RangeTransportError.linkExpired(status: status)
        }
        if status == 429 || status == 503 {
            throw RangeTransportError.rateLimited(status: status)
        }

        let expected = end - start + 1
        if status == 200 {
            if start != 0 || http.expectedContentLength != expected {
                throw RangeTransportError.rangeIgnored
            }
        } else if status == 206 {
            let cr = http.value(forHTTPHeaderField: "Content-Range") ?? ""
            let parsed = parseContentRange(cr)
            guard let gotStart = parsed.start else {
                throw RangeTransportError.startMismatch(expected: start, got: -1)
            }
            if gotStart != start {
                throw RangeTransportError.startMismatch(expected: start, got: gotStart)
            }
        } else {
            throw RangeTransportError.httpError(status: status, message: HTTPURLResponse.localizedString(forStatusCode: status))
        }

        let etag = http.value(forHTTPHeaderField: "ETag") ?? ""
        let lastMod = http.value(forHTTPHeaderField: "Last-Modified") ?? ""
        let validator = !etag.isEmpty ? etag : lastMod

        var received: Int64 = 0
        let stream = ctx.makeStream()
        for try await chunk in stream {
            try Task.checkCancellation()
            if chunk.isEmpty { continue }
            let remaining = expected - received
            if remaining <= 0 { break }
            let take = Int(min(Int64(chunk.count), remaining))
            let slice = take == chunk.count ? chunk : chunk.prefix(take)
            received += Int64(slice.count)
            try await onData(slice)
            if received >= expected { break }
        }

        if received < expected {
            throw RangeTransportError.earlyEOF(received: received, expected: expected)
        }
        return validator
    }

    /// Streams a full non-Range download using zero-copy `URLSessionDataDelegate` streaming.
    public static func streamFull(
        url urlString: String,
        headers: [String: String],
        useSystemProxy: Bool = false,
        timeout: TimeInterval = 60,
        onData: @Sendable (Data) async throws -> Void
    ) async throws -> Int64 {
        guard let url = URL(string: urlString) else {
            throw RangeTransportError.invalidUrl(urlString)
        }
        let delegate = URLSessionStreamDelegate()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.urlCache = nil
        if !useSystemProxy { cfg.connectionProxyDictionary = [:] }
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "GET"
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }

        let dataTask = session.dataTask(with: req)
        let ctx = delegate.register(task: dataTask, inactivityTimeout: timeout)
        dataTask.resume()
        defer {
            ctx.cancel()
            delegate.unregister(taskId: dataTask.taskIdentifier)
        }

        let http = try await ctx.waitForResponse()
        let status = http.statusCode
        if status == 401 || status == 403 || status == 410 || status == 412 {
            throw RangeTransportError.linkExpired(status: status)
        }
        if status == 429 || status == 503 {
            throw RangeTransportError.rateLimited(status: status)
        }
        guard (200..<300).contains(status) else {
            throw RangeTransportError.httpError(status: status, message: HTTPURLResponse.localizedString(forStatusCode: status))
        }

        var totalRead: Int64 = 0
        let stream = ctx.makeStream()
        for try await chunk in stream {
            try Task.checkCancellation()
            guard !chunk.isEmpty else { continue }
            totalRead += Int64(chunk.count)
            try await onData(chunk)
        }
        return totalRead
    }

    // MARK: - Ephemeral URLSession Helper

    private static func streamRangeViaEphemeralURLSession(
        url urlString: String,
        start: Int64,
        end: Int64,
        headers: [String: String],
        useSystemProxy: Bool,
        timeout: TimeInterval,
        onData: @Sendable (Data) async throws -> Void
    ) async throws {
        let delegate = URLSessionStreamDelegate()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.urlCache = nil
        if !useSystemProxy { cfg.connectionProxyDictionary = [:] }
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        _ = try await streamRangeViaPooledSession(
            session: session,
            delegate: delegate,
            url: urlString,
            start: start,
            end: end,
            headers: headers,
            timeout: timeout,
            onData: onData
        )
    }

    // MARK: - Raw NWConnection HTTP/1.1 Transport

    private static func streamRangeViaNWConnection(
        url urlString: String,
        start: Int64,
        end: Int64,
        headers: [String: String],
        timeout: TimeInterval,
        redirectDepth: Int,
        onData: @Sendable (Data) async throws -> Void
    ) async throws {
        guard redirectDepth <= 6 else {
            throw RangeTransportError.httpError(status: 310, message: "重定向次数过多")
        }
        guard let url = URL(string: urlString),
              let host = url.host,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw RangeTransportError.invalidUrl(urlString)
        }

        let isHttps = (scheme == "https")
        let portNum = url.port ?? (isHttps ? 443 : 80)
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(portNum)) else {
            throw RangeTransportError.invalidUrl(urlString)
        }

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.connectionTimeout = max(5, Int(timeout))
        tcpOptions.noDelay = true

        let params: NWParameters
        if isHttps {
            let tlsOptions = NWProtocolTLS.Options()
            // Force HTTP/1.1 ALPN so every connection gets its own dedicated TCP stream & rate bucket
            sec_protocol_options_add_tls_application_protocol(tlsOptions.securityProtocolOptions, "http/1.1")
            sec_protocol_options_set_tls_server_name(tlsOptions.securityProtocolOptions, host)
            params = NWParameters(tls: tlsOptions, tcp: tcpOptions)
        } else {
            params = NWParameters(tls: nil, tcp: tcpOptions)
        }

        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        defer { conn.cancel() }

        try await connectNW(conn, timeout: timeout)

        let rawPath = url.path.isEmpty ? "/" : url.path
        let pathAndQuery: String
        if let q = url.query, !q.isEmpty {
            pathAndQuery = "\(rawPath)?\(q)"
        } else {
            pathAndQuery = rawPath
        }
        let hostHeader = url.port != nil ? "\(host):\(portNum)" : host

        var reqStr = "GET \(pathAndQuery) HTTP/1.1\r\n"
        reqStr += "Host: \(hostHeader)\r\n"
        reqStr += "Range: bytes=\(start)-\(end)\r\n"
        reqStr += "Connection: close\r\n"
        reqStr += "Accept-Encoding: identity\r\n"
        for (k, v) in headers {
            let kl = k.lowercased()
            if kl == "host" || kl == "range" || kl == "connection" || kl == "accept-encoding" { continue }
            reqStr += "\(k): \(v)\r\n"
        }
        reqStr += "\r\n"

        try await sendNW(conn, data: Data(reqStr.utf8))

        // Read response headers until "\r\n\r\n"
        let headerDelimiter = Data([13, 10, 13, 10])
        var headerBuf = Data()
        var initialBody = Data()

        while true {
            try Task.checkCancellation()
            let (chunk, isComplete) = try await receiveNW(conn, maxLen: 65536, timeout: timeout, isBodyRead: false)
            if let chunk, !chunk.isEmpty {
                headerBuf.append(chunk)
                if let range = headerBuf.range(of: headerDelimiter) {
                    let rawHeaders = headerBuf.subdata(in: 0..<range.lowerBound)
                    initialBody = headerBuf.subdata(in: range.upperBound..<headerBuf.count)
                    headerBuf = rawHeaders
                    break
                }
                if headerBuf.count > 128 * 1024 {
                    throw RangeTransportError.connectionClosed("HTTP 响应头过大")
                }
            }
            if isComplete {
                throw RangeTransportError.connectionClosed("未收到完整 HTTP 响应头连接即关闭")
            }
        }

        let (status, respHeaders) = parseHttpHeaderBlock(headerBuf)

        // Follow HTTP redirects
        if [301, 302, 303, 307, 308].contains(status),
           let location = respHeaders["location"], !location.isEmpty {
            let nextUrl = URL(string: location, relativeTo: url)?.absoluteString ?? location
            conn.cancel()
            try await streamRangeViaNWConnection(
                url: nextUrl,
                start: start,
                end: end,
                headers: headers,
                timeout: timeout,
                redirectDepth: redirectDepth + 1,
                onData: onData
            )
            return
        }

        if status == 401 || status == 403 || status == 410 || status == 412 {
            throw RangeTransportError.linkExpired(status: status)
        }
        if status == 429 || status == 503 {
            throw RangeTransportError.rateLimited(status: status)
        }

        let expectedBytes = end - start + 1
        if status == 200 {
            let cl = Int64(respHeaders["content-length"] ?? "") ?? -1
            if start != 0 || cl != expectedBytes {
                throw RangeTransportError.rangeIgnored
            }
        } else if status == 206 {
            let cr = respHeaders["content-range"] ?? ""
            let parsed = parseContentRange(cr)
            guard let gotStart = parsed.start else {
                throw RangeTransportError.startMismatch(expected: start, got: -1)
            }
            if gotStart != start {
                throw RangeTransportError.startMismatch(expected: start, got: gotStart)
            }
        } else {
            throw RangeTransportError.httpError(status: status, message: HTTPURLResponse.localizedString(forStatusCode: status))
        }

        var received: Int64 = 0

        if !initialBody.isEmpty {
            let take = Int(min(Int64(initialBody.count), expectedBytes))
            if take > 0 {
                let slice = take == initialBody.count ? initialBody : initialBody.prefix(take)
                received += Int64(slice.count)
                try await onData(slice)
            }
        }

        while received < expectedBytes {
            try Task.checkCancellation()
            let (chunk, isComplete) = try await receiveNW(conn, maxLen: 256 * 1024, timeout: timeout, isBodyRead: true)
            if let chunk, !chunk.isEmpty {
                let remaining = expectedBytes - received
                let take = Int(min(Int64(chunk.count), remaining))
                if take > 0 {
                    let slice = take == chunk.count ? chunk : chunk.prefix(take)
                    received += Int64(slice.count)
                    try await onData(slice)
                }
            }
            if received >= expectedBytes {
                break
            }
            if isComplete {
                throw RangeTransportError.earlyEOF(received: received, expected: expectedBytes)
            }
        }
    }

    // MARK: - NWConnection Async Bridges (race-free single-resume)

    private final class OnceBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false
        private var cont: CheckedContinuation<T, Error>?

        init(_ cont: CheckedContinuation<T, Error>) {
            self.cont = cont
        }

        func resume(returning value: T) {
            lock.lock()
            guard !resumed, let c = cont else { lock.unlock(); return }
            resumed = true
            cont = nil
            lock.unlock()
            c.resume(returning: value)
        }

        func resume(throwing error: Error) {
            lock.lock()
            guard !resumed, let c = cont else { lock.unlock(); return }
            resumed = true
            cont = nil
            lock.unlock()
            c.resume(throwing: error)
        }
    }

    private static func connectNW(_ conn: NWConnection, timeout: TimeInterval) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let box = OnceBox(cont)
                let timer = DispatchSource.makeTimerSource(queue: nwQueue)
                timer.schedule(deadline: .now() + timeout)
                timer.setEventHandler {
                    conn.cancel()
                    box.resume(throwing: RangeTransportError.timeout("TCP/TLS 连接超时"))
                }
                timer.resume()

                conn.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        timer.cancel()
                        conn.stateUpdateHandler = nil
                        box.resume(returning: ())
                    case .failed(let err):
                        timer.cancel()
                        conn.stateUpdateHandler = nil
                        box.resume(throwing: RangeTransportError.connectionClosed(err.localizedDescription))
                    case .cancelled:
                        timer.cancel()
                        conn.stateUpdateHandler = nil
                        box.resume(throwing: CancellationError())
                    default:
                        break
                    }
                }
                conn.start(queue: nwQueue)
            }
        } onCancel: {
            conn.cancel()
        }
    }

    private static func sendNW(_ conn: NWConnection, data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let box = OnceBox(cont)
            conn.send(content: data, completion: .contentProcessed { err in
                if let err {
                    box.resume(throwing: RangeTransportError.connectionClosed(err.localizedDescription))
                } else {
                    box.resume(returning: ())
                }
            })
        }
    }

    private static func receiveNW(
        _ conn: NWConnection,
        maxLen: Int,
        timeout: TimeInterval,
        isBodyRead: Bool
    ) async throws -> (Data?, Bool) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Data?, Bool), Error>) in
                let box = OnceBox(cont)
                let timer = DispatchSource.makeTimerSource(queue: nwQueue)
                timer.schedule(deadline: .now() + timeout)
                timer.setEventHandler {
                    conn.cancel()
                    if isBodyRead {
                        box.resume(throwing: RangeTransportError.readTimeout("读取响应数据超时"))
                    } else {
                        box.resume(throwing: RangeTransportError.timeout("读取响应头超时"))
                    }
                }
                timer.resume()

                conn.receive(minimumIncompleteLength: 1, maximumLength: maxLen) { data, _, isComplete, error in
                    timer.cancel()
                    if let error {
                        box.resume(throwing: RangeTransportError.connectionClosed(error.localizedDescription))
                    } else {
                        box.resume(returning: (data, isComplete))
                    }
                }
            }
        } onCancel: {
            conn.cancel()
        }
    }

    // MARK: - HTTP Header Parsing

    private static func parseHttpHeaderBlock(_ raw: Data) -> (Int, [String: String]) {
        let text = String(data: raw, encoding: .isoLatin1) ?? ""
        let lines = text.components(separatedBy: "\r\n")
        guard let first = lines.first else { return (-1, [:]) }
        let parts = first.split(separator: " ", maxSplits: 2)
        let status = parts.count >= 2 ? (Int(parts[1]) ?? -1) : -1
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
            let val = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            headers[key] = val
        }
        return (status, headers)
    }

    /// Parses `Content-Range: bytes <start>-<end>/<total>` into `(start, end, total)`.
    public static func parseContentRange(_ contentRange: String) -> (start: Int64?, end: Int64?, total: Int64?) {
        let trimmed = contentRange.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (nil, nil, nil) }

        var startVal: Int64?
        var endVal: Int64?
        var totalVal: Int64?

        let rangePart: String
        if let slash = trimmed.lastIndex(of: "/") {
            let totalStr = String(trimmed[trimmed.index(after: slash)...]).trimmingCharacters(in: .whitespaces)
            totalVal = Int64(totalStr)
            rangePart = String(trimmed[..<slash]).trimmingCharacters(in: .whitespaces)
        } else {
            rangePart = trimmed
        }

        let boundsPart: String
        if let sp = rangePart.firstIndex(of: " ") {
            boundsPart = String(rangePart[rangePart.index(after: sp)...]).trimmingCharacters(in: .whitespaces)
        } else {
            boundsPart = rangePart
        }

        if let dash = boundsPart.firstIndex(of: "-") {
            let sStr = String(boundsPart[..<dash]).trimmingCharacters(in: .whitespaces)
            let eStr = String(boundsPart[boundsPart.index(after: dash)...]).trimmingCharacters(in: .whitespaces)
            startVal = Int64(sStr)
            endVal = Int64(eStr)
        }
        return (startVal, endVal, totalVal)
    }

    public static func parseContentRangeTotal(_ contentRange: String) -> Int64? {
        parseContentRange(contentRange).total
    }
}
